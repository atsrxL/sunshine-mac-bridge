import Foundation
import AppKit
import BridgeCore
import Darwin

let paths = Paths.standard
let args = Array(CommandLine.arguments.dropFirst())

// A fresh process retains no virtual display reference. EOF on the pipe
// survives SIGKILL, unlike an application termination notification.
final class Guardian {
    private let process = Process()
    private let life = Pipe()
    init() throws {
        let ready = Pipe()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--bridge-watch"]
        guard fcntl(life.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0
        else { throw NSError(domain: "guardian_pipe", code: Int(errno)) }
        process.standardInput = life
        process.standardOutput = ready
        try process.run()
        var started = false
        defer {
            if !started { try? life.fileHandleForWriting.close() }
        }
        var f = pollfd(fd: ready.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let deadline = ProcessInfo.processInfo.systemUptime + 2.5
        var result: Int32
        repeat {
            let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
            result = poll(&f, 1, Int32(remaining * 1000))
        } while result < 0 && errno == EINTR && ProcessInfo.processInfo.systemUptime < deadline
        guard result == 1, try ready.fileHandleForReading.read(upToCount: 1) == Data([1])
        else { throw NSError(domain: "guardian_not_ready", code: 1) }
        started = true
    }
    // A missing pulse lets the watcher reconnect the physical screen even
    // when the host is deadlocked and still owns the instance lock.
    func pulse() -> Bool {
        guard process.isRunning else { return false }
        do {
            try life.fileHandleForWriting.write(contentsOf: Data([1]))
            return true
        } catch { return false }
    }
    func finish() {
        if process.isRunning {
            try? life.fileHandleForWriting.write(contentsOf: Data([0]))
            try? life.fileHandleForWriting.close()
        }
    }
}

func recoverLocally() throws {
    let lock = try ExclusiveLock(paths)
    try withExtendedLifetime(lock) {
        paths.removeStaleSocket(holding: lock)
        try DisplayManager(directory: paths.root).restore()
    }
}

/// Run management commands before Sunshine opens configuration, logs or listeners.
/// A negative return delegates the invocation to the normal host entry point.
@_cdecl("sdb_control")
public func controlEntry() -> Int32 {
    guard let arg = args.first, arg.hasPrefix("--bridge-") else { return -1 }
    let op = String(arg.dropFirst("--bridge-".count))
    if op == "resize" {
        guard args.count == 2 else {
            fputs("Sunshine --bridge-resize <width>x<height>\n", stderr)
            return 2
        }
        let parts = args[1].lowercased().split(separator: "x", omittingEmptySubsequences: false)
        guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]) else {
            fputs("Sunshine --bridge-resize <width>x<height>\n", stderr)
            return 2
        }
        do {
            print(try paths.resize(width: width, height: height))
            return 0
        } catch {
            fputs("Sunshine display bridge: \(error)\n", stderr)
            return 1
        }
    }
    guard args.count == 1 else { return 2 }
    do {
        switch op {
        case "watch":
            // Do not register the idle watchdog as a second GUI application.
            try FileHandle.standardOutput.write(contentsOf: Data([1]))
            var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            while true {
                let result = poll(&input, 1, 10000)
                if result < 0 && errno == EINTR { continue }
                if result == 0 {
                    try? DisplayManager.rescuePhysical(directory: paths.root)
                    continue
                }
                guard result > 0, let byte = try FileHandle.standardInput.read(upToCount: 1)?.first else {
                    try recoverLocally()
                    break
                }
                if byte == 0 { break }
            }
        case "inspect":
            print(try DisplayManager.diagnostics())
        case "status", "pause", "unpause", "recover", "rotate":
            do { print(try paths.control(op)) }
            catch let failure as Failure where op == "recover" && failure.description == "bridge_not_running" {
                try recoverLocally()
                print("restored or already idle")
            }
        default:
            fputs("Sunshine --bridge-{status,inspect,pause,unpause,recover,rotate,resize <width>x<height>}\n", stderr)
            return 2
        }
        return 0
    } catch {
        fputs("Sunshine display bridge: \(error)\n", stderr)
        return 1
    }
}

// NSApplication.delegate is weak. The host owns this object for its lifetime.
private let bridgeLock = NSLock()
private var running: MenuDelegate?
private var activeService: Service?

/// Start the in-process display manager before any GameStream listener is opened.
@_cdecl("sdb_start")
public func startBridge(_ webPort: Int32, _ videoReady: Int32,
                        _ takeover: @escaping @convention(c) (UnsafePointer<CChar>) -> Void) -> Int32 {
    precondition(Thread.isMainThread)
    do {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let menu = MenuDelegate()
        app.delegate = menu
        try menu.start(port: Int(webPort), videoReady: videoReady != 0) { generation in
            generation.withCString { takeover($0) }
        }
        bridgeLock.lock()
        running = menu
        activeService = menu.activeService
        bridgeLock.unlock()
        return 0
    } catch {
        fputs("Sunshine display bridge: \(error)\n", stderr)
        return 1
    }
}

/// Restore on shutdown after stream workers have relinquished their leases.
@_cdecl("sdb_stop")
public func stopBridge() {
    bridgeLock.lock()
    let menu = running
    bridgeLock.unlock()
    do {
        try menu?.stop()
        bridgeLock.lock()
        running = nil
        activeService = nil
        bridgeLock.unlock()
    } catch {
        // Leaving the pipe open makes our independent watcher retry at EOF.
        fputs("Sunshine display restore pending: \(error)\n", stderr)
    }
}

/// Read or replace virtual display preferences as UTF-8 JSON.
/// Pass NULL for GET, or full UTF-8 JSON for POST. Caller must free() the returned string.
@_cdecl("sdb_display_config")
public func displayConfigEntry(_ json: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    bridgeLock.lock()
    let service = activeService
    bridgeLock.unlock()
    guard let service else { return nil }
    return sdbDisplayConfigCString(json, service: service, paths: paths)
}
