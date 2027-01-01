import ApplicationServices
import Foundation
import Darwin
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
        let decoded = try JSONDecoder().decode(Preferences.self, from: Data(contentsOf: settings))
        return try decoded.validated()
    }

    public func writePreferences(_ prefs: Preferences) throws {
        let valid = try prefs.validated()
        try ensure()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(valid).write(to: settings, options: .atomic)
    }

    public func control(_ op: String) throws -> String {
        guard let operation = Operation(rawValue: op),
              [.recover, .pause, .unpause, .status, .rotate].contains(operation)
        else { throw Failure("unknown_command") }
        let request = Request(op: operation, session: "local")
        let reply = try exchange(request)
        guard reply.ok else { throw Failure(reply.error ?? "request_failed") }
        return String(decoding: try JSONEncoder().encode(reply), as: UTF8.self)
    }

    /**
     * @brief Parse pixel dimensions with an optional explicit scale for the local resize command.
     *
     * @param arguments Arguments after --bridge-resize.
     * @return A validated size and optional scale, or nil for unsupported command syntax.
     */
    public static func resizeSelection(_ arguments: [String]) -> Resolution? {
        guard (1...2).contains(arguments.count) else { return nil }
        let scale: Bool?
        switch arguments.dropFirst().first {
        case nil: scale = nil
        case "--hidpi": scale = true
        case "--no-hidpi": scale = false
        default: return nil
        }
        let parts = arguments[0].lowercased().split(separator: "x", omittingEmptySubsequences: false)
        guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]) else { return nil }
        return try? Resolution(width: width, height: height, hiDPI: scale).validated()
    }

    public func resize(width: Int, height: Int, fps: Int? = nil, hiDPI: Bool? = nil) throws -> String {
        let request = Request(op: .resize, session: "local", width: width, height: height, fps: fps, hiDPI: hiDPI)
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
    /**
     * @brief Acquire the bridge instance lock, optionally allowing a previous watcher to finish recovery.
     *
     * @param paths Private bridge state directory.
     * @param timeout Maximum seconds to wait on contention. CLI and recovery callers fail immediately.
     */
    public init(_ paths: Paths, timeout: Double = 0) throws {
        try paths.ensure()
        let candidate = open(paths.root.appendingPathComponent("instance.lock").path,
                             O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard candidate >= 0 else { throw Failure("lock_open") }
        let deadline = now() + min(max(0, timeout), 2.5)
        while flock(candidate, LOCK_EX | LOCK_NB) != 0 {
            let error = errno
            let remaining = deadline - now()
            guard (error == EWOULDBLOCK || error == EINTR) && remaining > 0 else {
                close(candidate)
                throw Failure(error == EWOULDBLOCK ? "already_running" : "lock_failed")
            }
            Thread.sleep(forTimeInterval: min(remaining, 0.05))
        }
        fd = candidate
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

    public convenience init(paths: Paths = .standard, pulse: @escaping () -> Bool = { false },
                            onJumpTakeover: ((String) -> Void)? = nil) throws {
        let manager = DisplayManager(directory: paths.root)
        manager.pulse = pulse
        try self.init(paths: paths, driver: manager)
        session.permissions = { (CGPreflightScreenCaptureAccess(), AXIsProcessTrusted()) }
        session.jump = .live
        session.onJumpTakeover = onJumpTakeover
    }

    init(paths: Paths, driver: OutputDriver) throws {
        self.paths = paths
        self.lock = try ExclusiveLock(paths, timeout: 2.5)
        self.session = Session(driver)
        session.preferences = try paths.readPreferences()
        session.save = paths.writePreferences
    }

    public func start() throws {
        // A failed boot restore must gate capture, but leave local recovery reachable.
        serial.sync {
            do { try session.end() }
            catch { session.lastFailure = "restore_pending" }
        }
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
                    if !response.ok && (request.op == .prepare || request.op == .confirm) {
                        log.error("op=\(request.op.rawValue, privacy: .public) requested=\(request.width ?? 0)x\(request.height ?? 0) fps=\(request.fps ?? 0) ms=\(response.elapsedMS ?? 0) failure=\(response.error ?? "unknown", privacy: .public)")
                    } else if request.op != .status {
                        log.info("op=\(request.op.rawValue, privacy: .public) ok=\(response.ok) display=\(response.display ?? 0) ms=\(response.elapsedMS ?? 0) result=\(response.error ?? response.warning ?? self.session.state, privacy: .public)")
                    }
                    if request.op != .status { self.publish() }
                }
            }
        }
        listener = source
        source.resume()
        let timer = DispatchSource.makeTimerSource(queue: serial)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            let old = self.session.state
            self.session.observeJump()
            do {
                if let manager = self.session.driver as? DisplayManager, manager.requiresRescue {
                    let guardianAlive = manager.pulse()
                    if !self.session.needsRestore {
                        if manager.observeReconnect() { self.publish() }
                        else if !guardianAlive { try self.session.end() }
                    }
                }
                try self.session.reap()
            }
            catch {
                if self.session.lastFailure == nil { self.session.lastFailure = "restore_pending" }
            }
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
        if session.lease != nil, let manager = session.driver as? DisplayManager {
            text += " · " + manager.lastEvent
        }
        if let failure = session.lastFailure { text += " · \(failure)" }
        let message = text
        let handler = onChange
        DispatchQueue.main.async { handler?(message) }
    }

    public func preferences() -> Preferences {
        serial.sync { session.preferences }
    }

    /**
     * @brief Verify a live mode before committing settings from the menu or Web API.
     *
     * @param updated Complete proposed settings on the serial session queue.
     * @return The persisted settings.
     */
    @discardableResult
    private func commit(_ updated: Preferences) throws -> Preferences {
        guard !stopped else { throw Failure("bridge_stopped") }
        let valid = try updated.validated()
        if valid.jumpExclusive { session.observeJump() }
        guard !session.yieldingToJump else { throw Failure("jump_took_control") }
        let previous = session.lease?.target
        var displaySettings = valid
        displaySettings.jumpExclusive = session.preferences.jumpExclusive
        displaySettings.disconnectPhysical = session.preferences.disconnectPhysical
        let next = displaySettings == session.preferences ? nil : try session.resolveLiveTarget(for: valid)
        defer { publish() }
        if let next { try session.applyReconfigure(next, received: now()) }
        do {
            try session.save(valid)
        } catch {
            if next != nil, let previous {
                do { try session.applyReconfigure(previous, received: now()) }
                catch {
                    session.lastFailure = "mode_rollback_failed"
                    throw Failure("mode_rollback_failed")
                }
            }
            throw error
        }
        session.preferences = valid
        if next != nil || (!valid.paused && session.lastFailure == "paused") {
            session.lastFailure = nil
        }
        return valid
    }

    /// @brief Keep an explicit opt-out when an older Web client omits the new setting.
    public func replacePreferences(_ updated: Preferences, preserveJumpPolicy: Bool = false) throws -> Preferences {
        try serial.sync {
            var prefs = updated
            if preserveJumpPolicy { prefs.jumpExclusive = session.preferences.jumpExclusive }
            return try commit(prefs)
        }
    }

    /// @brief Change the Jump Desktop takeover policy without overwriting other settings.
    public func setJumpExclusive(_ enabled: Bool) throws {
        try serial.sync {
            var prefs = session.preferences
            prefs.jumpExclusive = enabled
            try commit(prefs)
        }
    }

    public func update(client: String, resolution: Resolution?) throws {
        try serial.sync {
            var prefs = session.preferences
            try prefs.update(client: client, resolution: resolution)
            try commit(prefs)
        }
    }

    public func update(client: String, target: Target?) throws {
        try serial.sync {
            var prefs = session.preferences
            try prefs.update(client: client, target: target)
            try commit(prefs)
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

private struct ConfigErrorReply: Codable {
    let error: String
}

private let maxDisplayConfigBytes = 65_536

private func encodeCompactJSON<T: Encodable>(_ value: T) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    if let data = try? encoder.encode(value),
       let text = String(data: data, encoding: .utf8) {
        return text
    }
    return "{\"error\":\"encoding_failed\"}"
}

private func encodeConfigError(_ message: String) -> String {
    encodeCompactJSON(ConfigErrorReply(error: message))
}

public func handleDisplayConfig(
    json: String?,
    service: Service? = nil,
    paths: Paths = .standard
) -> String {
    do {
        guard let json else {
            let prefs = try service?.preferences() ?? paths.readPreferences()
            return encodeCompactJSON(prefs.displayConfig)
        }
        guard let data = json.data(using: .utf8) else {
            return encodeConfigError("invalid_utf8")
        }
        let decoded: DisplayConfig
        do {
            decoded = try JSONDecoder().decode(DisplayConfig.self, from: data)
        } catch {
            return encodeConfigError("invalid_json")
        }
        var updated = try Preferences(config: decoded)
        let saved: Preferences
        if let service {
            saved = try service.replacePreferences(updated, preserveJumpPolicy: decoded.jumpExclusive == nil)
        } else {
            if decoded.jumpExclusive == nil { updated.jumpExclusive = try paths.readPreferences().jumpExclusive }
            try paths.writePreferences(updated)
            saved = updated
        }
        return encodeCompactJSON(saved.displayConfig)
    } catch let failure as Failure {
        return encodeConfigError(failure.description)
    } catch {
        return encodeConfigError("local_io_failed")
    }
}

public func sdbDisplayConfigCString(
    _ rawJSON: UnsafePointer<CChar>?,
    service: Service? = nil,
    paths: Paths = .standard
) -> UnsafeMutablePointer<CChar>? {
    let response: String
    if let rawJSON {
        let length = strnlen(rawJSON, maxDisplayConfigBytes + 1)
        if length > maxDisplayConfigBytes {
            response = encodeConfigError("payload_too_large")
        } else {
            let data = Data(bytes: rawJSON, count: length)
            if let text = String(data: data, encoding: .utf8) {
                response = handleDisplayConfig(json: text, service: service, paths: paths)
            } else {
                response = encodeConfigError("invalid_utf8")
            }
        }
    } else {
        response = handleDisplayConfig(json: nil, service: service, paths: paths)
    }
    return strdup(response)
}
