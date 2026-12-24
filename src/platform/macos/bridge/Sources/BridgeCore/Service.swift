import Foundation
import DisplayNative
import OSLog

private let log = Logger(subsystem: "local.sunshine.DisplayBridge", category: "session")

public struct Paths {
    public let root: URL
    var socket: String { root.appendingPathComponent("control.sock").path }
    var settings: URL { root.appendingPathComponent("settings.json") }
    public static let standard = Paths(root: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".sunshine-display-bridge", isDirectory: true))
    public init(root: URL) { self.root = root }

    public func ensure() throws {
        if mkdir(root.path, 0o700) != 0 && errno != EEXIST { throw Failure("directory_create") }
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode == S_IFDIR | 0o700 else { throw Failure("unsafe_directory") }
    }

    public func removeStaleSocket(holding lock: ExclusiveLock) {
        var info = stat()
        if lstat(socket, &info) == 0, info.st_uid == geteuid(), (info.st_mode & S_IFMT) == S_IFSOCK {
            unlink(socket)
        }
    }

    public func readPreferences() throws -> Preferences {
        if !FileManager.default.fileExists(atPath: settings.path) { return Preferences() }
        return try JSONDecoder().decode(Preferences.self, from: Data(contentsOf: settings))
    }

    func writePreferences(_ prefs: Preferences) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(prefs).write(to: settings, options: .atomic)
    }

    public func control(_ op: String) throws -> String {
        guard let operation = Operation(rawValue: op), [.recover, .pause, .unpause, .status].contains(operation)
        else { throw Failure("unknown_command") }
        let request = Request(op: operation, session: "local")
        let reply = try exchange(request)
        guard reply.ok else { throw Failure(reply.error ?? "request_failed") }
        return String(decoding: try JSONEncoder().encode(reply), as: UTF8.self)
    }

    func exchange(_ request: Request) throws -> Reply {
        try ensure()
        let fd = SDBConnect(socket)
        guard fd >= 0 else { throw Failure("bridge_not_running") }
        defer { close(fd) }
        guard sendLine(fd, request), let reply: Reply = receiveLine(fd, 8400),
              reply.id == request.id, reply.v == 1 else { throw Failure("invalid_response") }
        return reply
    }
}

public final class ExclusiveLock {
    let fd: Int32
    public init(_ paths: Paths) throws {
        try paths.ensure()
        fd = open(paths.root.appendingPathComponent("instance.lock").path,
                  O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure("lock_open") }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            throw Failure("already_running")
        }
    }
    deinit { close(fd) }
}

private func receiveLine<T: Decodable>(_ fd: Int32, _ ms: Int32) -> T? {
    var bytes = [UInt8](repeating: 0, count: 4096)
    let n = SDBReadLine(fd, &bytes, bytes.count, ms)
    guard n > 0 else { return nil }
    return try? JSONDecoder().decode(T.self, from: Data(bytes.prefix(n)))
}

private func sendLine<T: Encodable>(_ fd: Int32, _ response: T) -> Bool {
    guard var data = try? JSONEncoder().encode(response), data.count < 4096 else { return false }
    data.append(10)
    return data.withUnsafeBytes { SDBWrite(fd, $0.baseAddress!, data.count, 500) }
}

public final class Service {
    let paths: Paths
    private let serial = DispatchQueue(label: "local.sunshine.display.session")
    private let io = DispatchQueue(label: "local.sunshine.display.socket")
    private let lock: ExclusiveLock
    private var listener: DispatchSourceRead?
    private var watchdog: DispatchSourceTimer?
    private let session: Session
    private var stopped = false
    private let slots = DispatchSemaphore(value: 8)
    public var onChange: ((String) -> Void)?

    public convenience init(paths: Paths = .standard) throws {
        try self.init(paths: paths, driver: DisplayManager(directory: paths.root))
    }

    init(paths: Paths, driver: OutputDriver) throws {
        self.paths = paths
        self.lock = try ExclusiveLock(paths)
        self.session = Session(driver)
        session.preferences = try paths.readPreferences()
        session.save = paths.writePreferences
    }

    public func start() throws {
        try serial.sync { try session.end() }
        let fd = SDBListen(paths.socket)
        guard fd >= 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            if fd >= 0 { close(fd) }
            throw Failure("listen_failed")
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: io)
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            let pid = SDBPeer(client)
            guard pid > 0, self.slots.wait(timeout: .now()) == .success else { close(client); return }
            let time = now()
            DispatchQueue.global().async {
                defer { close(client); self.slots.signal() }
                guard let request: Request = receiveLine(client, 900) else {
                    _ = sendLine(client, Reply(id: "", ok: false, error: "bad_request"))
                    return
                }
                // Only this host's own stream workers may acquire or end a lease.
                // The separate management CLI retains its four control commands.
                if !request.op.allowed(from: pid) {
                    _ = sendLine(client, Reply(id: String(request.id.prefix(64)), ok: false, error: "wrong_host"))
                    return
                }
                self.serial.sync {
                    guard !self.stopped else { return }
                    let response = self.session.handle(request, owner: pid, received: time)
                    let sent = sendLine(client, response)
                    if !sent && request.op == .prepare && response.ok &&
                        self.session.lease?.confirmed == false {
                        try? self.session.end()
                    }
                    if request.op != .status {
                        log.info("op=\(request.op.rawValue, privacy: .public) ok=\(response.ok) display=\(response.display ?? 0) ms=\(response.elapsedMS ?? 0) result=\(response.error ?? self.session.state, privacy: .public)")
                        self.publish()
                    }
                }
            }
        }
        listener = source
        source.resume()
        let timer = DispatchSource.makeTimerSource(queue: serial)
        timer.schedule(deadline: .now(), repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            let old = self.session.state
            do { try self.session.reap() }
            catch { self.session.lastFailure = "restore_pending" }
            if old != self.session.state { self.publish() }
        }
        watchdog = timer
        timer.resume()
        serial.async { self.publish() }
    }

    public func stop() throws {
        try serial.sync {
            // On failure keep recovery available until the host exits. The
            // independent watcher will retry if the host has to terminate.
            try session.end()
            stopped = true
            listener?.cancel()
            watchdog?.cancel()
            unlink(paths.socket)
        }
    }

    private func publish() {
        var text = session.state
        if let lease = session.lease { text += " · \(lease.target.width)×\(lease.target.height) · #\(lease.display)" }
        if let failure = session.lastFailure { text += " · \(failure)" }
        let message = text
        let handler = onChange
        DispatchQueue.main.async { handler?(message) }
    }

    public func update(client: String, target: Target?) throws {
        try serial.sync {
            var prefs = session.preferences
            try prefs.update(client: client, target: target)
            try session.save(prefs)
            session.preferences = prefs
        }
    }

    public func sleep(_ suspended: Bool) {
        serial.async {
            self.session.suspended = suspended
            if suspended { try? self.session.end() }
            else { try? self.session.reap() }
            self.publish()
        }
    }
}
