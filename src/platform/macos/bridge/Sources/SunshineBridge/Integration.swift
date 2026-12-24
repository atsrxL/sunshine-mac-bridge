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
    guard args.count == 1 else { return 2 }
    let op = String(arg.dropFirst("--bridge-".count))
    do {
        switch op {
        case "watch":
            // Do not register the idle watchdog as a second GUI application.
            try FileHandle.standardOutput.write(contentsOf: Data([1]))
            if (try FileHandle.standardInput.read(upToCount: 1))?.isEmpty != false {
                try recoverLocally()
            }
        case "inspect":
            print(try DisplayManager.diagnostics())
        case "status", "pause", "unpause", "recover":
            do { print(try paths.control(op)) }
            catch where op == "recover" {
                try recoverLocally()
                print("restored or already idle")
            }
        default:
            fputs("Sunshine --bridge-{status,inspect,pause,unpause,recover}\n", stderr)
            return 2
        }
        return 0
    } catch {
        fputs("Sunshine display bridge: \(error)\n", stderr)
        return 1
    }
}

// NSApplication.delegate is weak. The host owns this object for its lifetime.
private var running: MenuDelegate?

/// Start the in-process display manager before any GameStream listener is opened.
@_cdecl("sdb_start")
public func startBridge(_ webPort: Int32, _ videoReady: Int32) -> Int32 {
    precondition(Thread.isMainThread)
    do {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let menu = MenuDelegate()
        app.delegate = menu
        try menu.start(port: Int(webPort), videoReady: videoReady != 0)
        running = menu
        return 0
    } catch {
        fputs("Sunshine display bridge: \(error)\n", stderr)
        return 1
    }
}

/// Restore on shutdown after stream workers have relinquished their leases.
@_cdecl("sdb_stop")
public func stopBridge() {
    do {
        try running?.stop()
        running = nil
    } catch {
        // Leaving the pipe open makes our independent watcher retry at EOF.
        fputs("Sunshine display restore pending: \(error)\n", stderr)
    }
}
