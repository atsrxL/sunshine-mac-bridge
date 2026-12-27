import Foundation

public struct Failure: Error, CustomStringConvertible, Equatable {
    public let description: String
    init(_ reason: String) { description = reason }
}

public struct Resolution: Codable, Equatable {
    public var width: Int
    public var height: Int
    public var inheritResolution: Bool?  ///< True for scale-only entries using the global sizing policy.
    public var hiDPI: Bool?  ///< Per-client scale, or nil to follow the global HiDPI switch.

    /**
     * @brief Build a saved display choice for one paired client.
     *
     * @param width Pixel width, or zero with a zero height to follow the client.
     * @param height Pixel height.
     * @param inheritResolution Use global sizing instead of an explicit client policy.
     * @param hiDPI Optional 2× or 1× scaling override.
     */
    public init(width: Int, height: Int, hiDPI: Bool? = nil, inheritResolution: Bool? = nil) {
        self.width = width
        self.height = height
        self.inheritResolution = inheritResolution
        self.hiDPI = hiDPI
    }

    /**
     * @brief Round a client's native pixel request down for 4:2:0 encoding.
     *
     * @param width Client pixel width.
     * @param height Client pixel height.
     * @return Even pixel dimensions, still subject to target validation.
     */
    static func clientPixels(width: Int, height: Int) -> Resolution {
        Resolution(width: width & ~1, height: height & ~1)
    }

    func validated(allowFollowClient: Bool = false) throws -> Resolution {
        if allowFollowClient && width == 0 && height == 0 { return self }
        guard inheritResolution != true else { throw Failure("unsupported_dimensions") }
        try Target.validateDimensions(width: width, height: height)
        return self
    }
}

public struct DisplayClientConfig: Codable, Equatable {
    public var name: String
    public var width: Int
    public var height: Int
    public var inheritResolution: Bool?  ///< True for scale-only entries using the global sizing policy.
    public var hiDPI: Bool?  ///< Absent for legacy clients inheriting global scaling.

    /**
     * @brief Represent a paired client's display settings in the Web API.
     *
     * @param name Case-sensitive pairing name.
     * @param width Pixel width or zero to follow the client.
     * @param height Pixel height or zero to follow the client.
     * @param inheritResolution Use global sizing instead of an explicit client policy.
     * @param hiDPI Optional scale override.
     */
    public init(name: String, width: Int, height: Int, hiDPI: Bool? = nil, inheritResolution: Bool? = nil) {
        self.name = name
        self.width = width
        self.height = height
        self.inheritResolution = inheritResolution
        self.hiDPI = hiDPI
    }

    /// @brief Convert an API entry to its on-disk value, retaining explicit 1× scaling.
    var resolution: Resolution {
        Resolution(width: width, height: height, hiDPI: hiDPI, inheritResolution: inheritResolution)
    }
}

public struct DisplayConfig: Codable, Equatable {
    public var enabled: Bool
    public var disconnectPhysical: Bool
    public var jumpExclusive: Bool?  ///< Missing for clients using the original Web API.
    public var width: Int
    public var height: Int
    public var fps: Int
    public var hiDPI: Bool
    public var clients: [DisplayClientConfig]

    public init(enabled: Bool = true,
                disconnectPhysical: Bool = false,
                jumpExclusive: Bool = true,
                width: Int = 0,
                height: Int = 0,
                fps: Int = 60,
                hiDPI: Bool = true,
                clients: [DisplayClientConfig] = []) {
        self.enabled = enabled
        self.disconnectPhysical = disconnectPhysical
        self.jumpExclusive = jumpExclusive
        self.width = width
        self.height = height
        self.fps = fps
        self.hiDPI = hiDPI
        self.clients = clients
    }
}

public struct Target: Codable, Equatable {
    public static let defaultWidth = 3040
    public static let defaultHeight = 1904

    public var width: Int
    public var height: Int
    public var hz: Int
    public var hiDPI: Bool

    public init(width: Int = Target.defaultWidth,
                height: Int = Target.defaultHeight,
                hz: Int = 60,
                hiDPI: Bool = true) {
        self.width = width
        self.height = height
        self.hz = hz
        self.hiDPI = hiDPI
    }

    private enum CodingKeys: String, CodingKey { case width, height, hz, hiDPI }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        width = try c.decode(Int.self, forKey: .width)
        height = try c.decode(Int.self, forKey: .height)
        hz = try c.decodeIfPresent(Int.self, forKey: .hz) ?? 60
        hiDPI = try c.decodeIfPresent(Bool.self, forKey: .hiDPI) ?? true
    }

    static func validateDimensions(width: Int, height: Int) throws {
        guard (640...7680).contains(width), (480...4320).contains(height),
              width % 2 == 0, height % 2 == 0, width * height <= 16_777_216 else {
            throw Failure("unsupported_dimensions")
        }
    }

    static func validateRefreshRate(_ hz: Int) throws {
        guard hz == 60 || hz == 120 else { throw Failure("unsupported_refresh_rate") }
    }

    func validated() throws -> Target {
        try Self.validateDimensions(width: width, height: height)
        try Self.validateRefreshRate(hz)
        return self
    }
}

public struct Preferences: Codable, Equatable {
    public var paused = false
    public var disconnectPhysical = false
    public var jumpExclusive = true  ///< Let the most recently connected remote desktop take control.
    public var width = 0
    public var height = 0
    public var fps = 60
    public var hiDPI = true
    public var clients: [String: Resolution] = [:]

    public init(paused: Bool = false,
                disconnectPhysical: Bool = false,
                jumpExclusive: Bool = true,
                width: Int = 0,
                height: Int = 0,
                fps: Int = 60,
                hiDPI: Bool = true,
                clients: [String: Resolution] = [:]) {
        self.paused = paused
        self.disconnectPhysical = disconnectPhysical
        self.jumpExclusive = jumpExclusive
        self.width = width
        self.height = height
        self.fps = fps
        self.hiDPI = hiDPI
        self.clients = clients
    }

    private enum CodingKeys: String, CodingKey {
        case paused, enabled, disconnectPhysical, jumpExclusive, width, height, fps, hiDPI, clients
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let paused = try c.decodeIfPresent(Bool.self, forKey: .paused) {
            self.paused = paused
        } else if let enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) {
            self.paused = !enabled
        } else {
            self.paused = false
        }
        disconnectPhysical = try c.decodeIfPresent(Bool.self, forKey: .disconnectPhysical) ?? false
        jumpExclusive = try c.decodeIfPresent(Bool.self, forKey: .jumpExclusive) ?? true
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 0
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 0
        fps = try c.decodeIfPresent(Int.self, forKey: .fps) ?? 60
        hiDPI = try c.decodeIfPresent(Bool.self, forKey: .hiDPI) ?? true
        if c.contains(.clients) {
            if let map = try? c.decode([String: Resolution].self, forKey: .clients) {
                clients = map
            } else {
                let list = try c.decode([DisplayClientConfig].self, forKey: .clients)
                var map = [String: Resolution]()
                map.reserveCapacity(list.count)
                for entry in list {
                    guard map[entry.name] == nil else { throw Failure("duplicate_client") }
                    map[entry.name] = entry.resolution
                }
                clients = map
            }
        } else {
            clients = [:]
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(paused, forKey: .paused)
        try c.encode(disconnectPhysical, forKey: .disconnectPhysical)
        try c.encode(jumpExclusive, forKey: .jumpExclusive)
        try c.encode(width, forKey: .width)
        try c.encode(height, forKey: .height)
        try c.encode(fps, forKey: .fps)
        try c.encode(hiDPI, forKey: .hiDPI)
        try c.encode(clients, forKey: .clients)
    }

    public func validated() throws -> Preferences {
        if width != 0 || height != 0 {
            try Target.validateDimensions(width: width, height: height)
        }
        try Target.validateRefreshRate(fps)
        guard clients.count <= 128 else { throw Failure("invalid_client") }
        for (name, res) in clients {
            guard Self.validClientKey(name) else { throw Failure("invalid_client") }
            _ = try res.validated(allowFollowClient: true)
        }
        return self
    }

    public var displayConfig: DisplayConfig {
        DisplayConfig(
            enabled: !paused,
            disconnectPhysical: disconnectPhysical,
            jumpExclusive: jumpExclusive,
            width: width,
            height: height,
            fps: fps,
            hiDPI: hiDPI,
            clients: clients.keys.sorted().compactMap { name in
                clients[name].map { DisplayClientConfig(name: name, width: $0.width, height: $0.height, hiDPI: $0.hiDPI,
                                                        inheritResolution: $0.inheritResolution) }
            }
        )
    }

    public init(config: DisplayConfig) throws {
        guard config.clients.count <= 128 else { throw Failure("invalid_client") }
        var map = [String: Resolution]()
        map.reserveCapacity(config.clients.count)
        for entry in config.clients {
            guard Self.validClientKey(entry.name) else { throw Failure("invalid_client") }
            guard map[entry.name] == nil else { throw Failure("duplicate_client") }
            map[entry.name] = try entry.resolution.validated(allowFollowClient: true)
        }
        let prefs = Preferences(
            paused: !config.enabled,
            disconnectPhysical: config.disconnectPhysical,
            jumpExclusive: config.jumpExclusive ?? true,
            width: config.width,
            height: config.height,
            fps: config.fps,
            hiDPI: config.hiDPI,
            clients: map
        )
        self = try prefs.validated()
    }

    public mutating func update(client: String, resolution: Resolution?) throws {
        guard Self.validClientKey(client), clients.count < 128 || clients[client] != nil
        else { throw Failure("invalid_client") }
        clients[client] = try resolution?.validated(allowFollowClient: true)
    }

    /**
     * @brief Save the selected pixel dimensions and scale, leaving the global refresh policy intact.
     *
     * @param client Pairing name.
     * @param target Verified target, or nil to remove this override.
     */
    public mutating func update(client: String, target: Target?) throws {
        if let target {
            let valid = try target.validated()
            try update(client: client, resolution: Resolution(width: valid.width, height: valid.height, hiDPI: valid.hiDPI))
        } else {
            try update(client: client, resolution: nil)
        }
    }

    static func validName(_ s: String) -> Bool {
        s.utf8.count <= 128 && s.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func validClientKey(_ s: String) -> Bool {
        !s.trimmingCharacters(in: .whitespaces).isEmpty && validName(s)
    }

    static func normalizeRequestFPS(_ raw: Int) throws -> Int? {
        switch raw {
        case 0: return nil
        case 60, 59940, 60000: return 60
        case 120, 119880, 120000: return 120
        default: throw Failure("unsupported_refresh_rate")
        }
    }

    /**
     * @brief Return only the dimensions explicitly pinned for a connection.
     *
     * @param client Authenticated pairing name.
     * @return Fixed pixels or nil to honor the client request.
     */
    func fixedSize(for client: String) throws -> Resolution? {
        if let entry = clients[client] {
            _ = try entry.validated(allowFollowClient: true)
            if entry.inheritResolution != true {
                return entry.width == 0 ? nil : Resolution(width: entry.width, height: entry.height)
            }
        }
        if width == 0 && height == 0 { return nil }
        return try Resolution(width: width, height: height).validated()
    }

    func resolve(_ r: Request) throws -> Target {
        guard !paused else { throw Failure("paused") }
        guard r.hdr != true else { throw Failure("only_sdr_supported") }
        try Target.validateRefreshRate(fps)
        let name = r.client ?? ""
        guard Self.validName(name) else { throw Failure("invalid_client") }
        let requestedHz: Int?
        do {
            requestedHz = try Self.normalizeRequestFPS(r.fps ?? 0)
        } catch {
            throw Failure(fps == 60 ? "only_60hz_supported" : "unsupported_refresh_rate")
        }
        if let requestedHz, requestedHz > fps {
            throw Failure(fps == 60 ? "only_60hz_supported" : "unsupported_refresh_rate")
        }
        let rw = r.width ?? 0, rh = r.height ?? 0
        guard (rw == 0 && rh == 0) || (rw > 0 && rh > 0) else {
            throw Failure("unsupported_dimensions")
        }
        let fallback = rw == 0 ? Resolution(width: Target.defaultWidth, height: Target.defaultHeight)
                               : Resolution.clientPixels(width: rw, height: rh)
        let size = try fixedSize(for: name) ?? fallback
        return try Target(width: size.width, height: size.height, hz: fps, hiDPI: clients[name]?.hiDPI ?? hiDPI).validated()
    }
}

enum Operation: String, Codable, CaseIterable {
    case prepare, confirm, restore, reconfigure, sync, resize, rotate, status, recover, pause, unpause

    func allowed(from pid: pid_t) -> Bool {
        switch self {
        case .prepare, .confirm, .restore, .reconfigure, .sync: return pid == getpid()
        case .resize, .rotate, .status, .recover, .pause, .unpause: return true
        }
    }
}

struct Request: Codable {
    var v = 1
    var id = UUID().uuidString
    var op: Operation
    var session: String
    var width: Int?
    var height: Int?
    var fps: Int?
    var hdr: Bool?
    var hiDPI: Bool?
    var client: String?
    var rememberMode: Bool?  ///< False when the host cannot safely represent the pairing name.

    func validate() throws {
        guard v == 1 else { throw Failure("protocol_version") }
        for value in [id, session] {
            guard (1...64).contains(value.utf8.count), value.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }) else { throw Failure("bad_identifier") }
        }
    }
}

struct Reply: Codable {
    var v = 1
    var id: String
    var ok: Bool
    var display: UInt32?
    var width: Int?
    var height: Int?
    var fps: Int?
    var hiDPI: Bool?
    var generation: UInt64?
    var physical: String?  ///< Latest verified physical-output status while the lease is active.
    var mirrorSink: UInt32?  ///< Physical output mirroring the virtual source, when present.
    var jumpExclusive: Bool?  ///< Whether the later remote desktop can take control.
    var jumpSession: Bool?  ///< Verified Jump session at the time of a status request.
    var screenCaptureAllowed: Bool?  ///< Permission reported by the running app, independent of the CLI caller.
    var accessibilityAllowed: Bool?  ///< Whether the host is trusted for keyboard, mouse and Jump menu control.
    var warning: String?  ///< Last management warning or pending recovery reason.
    var error: String?
    var state: String?
    var elapsedMS: Int?
}

struct Lease: Equatable {
    var session: String
    var pid: pid_t
    var target: Target
    var display: UInt32
    var confirmed = false
    var client: String = ""
    var rememberMode = true  ///< Permit scale persistence for a known or genuinely anonymous client.
    var requestedSize: Resolution?  ///< Latest client request, independent of temporary host changes or fixed sizing.
    func matches(_ r: Request, _ owner: pid_t) -> Bool { session == r.session && pid == owner }
}

protocol OutputDriver: AnyObject {
    func prepare(_ target: Target, disconnectPhysical: Bool, deadline: Double) throws -> UInt32
    func reconfigure(_ target: Target, from previous: Target, deadline: Double) throws -> UInt32
    func syncMode(_ id: UInt32, current target: Target) throws -> Target?
    func check(_ id: UInt32, _ target: Target) -> Bool
    func restore() throws
}

func now() -> Double { ProcessInfo.processInfo.systemUptime }

// All entry points run on the same serial queue. One host shares a generation
// across concurrent streams. Only the last stream asks to relinquish it.
final class Session {
    private(set) var lease: Lease?
    private(set) var needsRestore = false
    private(set) var modeGeneration: UInt64 = 0
    private var retired = [String]()
    var preferences = Preferences()
    var suspended = false
    let driver: OutputDriver
    var clock = now
    var alive: (pid_t) -> Bool = { kill($0, 0) == 0 }
    var save: (Preferences) throws -> Void = { _ in }
    var lastFailure: String?
    var permissions: (() -> (capture: Bool, accessibility: Bool))?  ///< Non-prompting access checks in the host.
    var jump: JumpDesktop?  ///< Live only in the integrated macOS service.
    var onJumpTakeover: ((String) -> Void)?  ///< Enqueues cleanup on the independent RTSP loop.
    private(set) var yieldingToJump = false

    /// @brief End this generation once when a later Jump viewer appears, including during RTSP setup.
    func observeJump() {
        guard !yieldingToJump, preferences.jumpExclusive, let current = lease,
              let jump, let onJumpTakeover, jump.viewers().agent > 0 else { return }
        yieldingToJump = true
        lastFailure = "jump_took_control"
        onJumpTakeover(current.session)
    }

    init(_ driver: OutputDriver) { self.driver = driver }

    var state: String {
        if needsRestore { return "restore_pending" }
        if let lease { return lease.confirmed ? "streaming" : "handshake" }
        return suspended ? "sleeping" : preferences.paused ? "paused" : "idle"
    }

    func end() throws {
        if let active = lease {
            if retired.count == 64 { retired.removeFirst() }
            retired.append(active.session)
        }
        lease = nil
        yieldingToJump = false
        needsRestore = true
        try driver.restore()
        needsRestore = false
        if lastFailure == "restore_pending" { lastFailure = nil }
    }

    func reap() throws {
        if needsRestore { try end() }
        if let owned = lease, !alive(owned.pid) {
            try end()
        }
    }

    private func populate(_ reply: inout Reply) {
        guard let active = lease else { return }
        reply.display = active.display
        reply.width = active.target.width
        reply.height = active.target.height
        reply.fps = active.target.hz
        reply.hiDPI = active.target.hiDPI
        reply.generation = modeGeneration
        if yieldingToJump { reply.warning = "jump_took_control" }
        if let manager = driver as? DisplayManager {
            reply.physical = manager.lastEvent
            reply.mirrorSink = manager.mirrorSink
        }
    }

    func applyReconfigure(_ target: Target, received: Double) throws {
        guard !suspended else { throw Failure("sleeping") }
        guard !needsRestore else { throw Failure("restore_pending") }
        guard let current = lease, current.confirmed else { throw Failure("not_streaming") }
        let valid = try target.validated()
        if valid == current.target {
            guard driver.check(current.display, current.target) else { throw Failure("display_changed") }
            return
        }
        let deadline = received + 4.8
        guard clock() < deadline, alive(current.pid) else { throw Failure("expired") }
        let display = try driver.reconfigure(valid, from: current.target, deadline: deadline)
        guard display > 0, clock() < deadline, alive(current.pid), driver.check(display, valid)
        else { throw Failure("verification_failed") }
        lease?.target = valid
        lease?.display = display
        modeGeneration += 1
    }

    /**
     * @brief Resolve live overrides with the same dimensions and scale rules as a reconnect.
     *
     * @param updated Validated preferences.
     * @return A changed display mode, or nil when no reconfiguration is necessary.
     */
    func resolveLiveTarget(for updated: Preferences) throws -> Target? {
        guard !suspended, !needsRestore, !updated.paused, let current = lease, current.confirmed else {
            return nil
        }
        let oldSize = try preferences.fixedSize(for: current.client)
        let newSize = try updated.fixedSize(for: current.client)
        var candidate = current.target
        if oldSize != newSize {
            let size = newSize ?? current.requestedSize ?? Resolution(width: Target.defaultWidth, height: Target.defaultHeight)
            candidate.width = size.width
            candidate.height = size.height
        }
        let oldScale = preferences.clients[current.client]?.hiDPI ?? preferences.hiDPI
        let newScale = updated.clients[current.client]?.hiDPI ?? updated.hiDPI
        if oldScale != newScale { candidate.hiDPI = newScale }
        if updated.fps != preferences.fps { candidate.hz = updated.fps }
        return candidate == current.target ? nil : try candidate.validated()
    }

    /**
     * @brief Preserve scaling without converting a transient stream size into a fixed resolution.
     *
     * @param request Verified live display request.
     * @param previous Mode before the request.
     */
    private func rememberScale(_ request: Request, previous: Target) throws {
        guard let current = lease, current.rememberMode,
              previous.hiDPI != current.target.hiDPI || request.hiDPI != nil else { return }
        var updated = preferences
        if current.client.isEmpty {
            updated.hiDPI = current.target.hiDPI
        } else {
            var entry = updated.clients[current.client] ?? Resolution(width: 0, height: 0, inheritResolution: true)
            entry.hiDPI = current.target.hiDPI
            try updated.update(client: current.client, resolution: entry)
        }
        guard updated != preferences else { return }
        try save(updated)
        preferences = updated
    }

    func handle(_ r: Request, owner: pid_t, received: Double) -> Reply {
        var reply = Reply(id: String(r.id.prefix(64)), ok: false)
        do {
            try r.validate()
            if r.op == .prepare || r.op == .confirm || r.op == .reconfigure || r.op == .sync || r.op == .resize || r.op == .rotate {
                try reap()
                observeJump()
                guard !yieldingToJump else { throw Failure("jump_took_control") }
            }
            let previous = lease?.target
            let acknowledgeOnly = r.op == .restore && !needsRestore && lease?.matches(r, owner) != true
            switch r.op {
            case .prepare:
                guard !suspended else { throw Failure("sleeping") }
                let target = try preferences.resolve(r)
                guard !retired.contains(r.session) else { throw Failure("stale_session") }
                if let active = lease {
                    if let requestedHz = try Preferences.normalizeRequestFPS(r.fps ?? 0),
                       requestedHz > active.target.hz {
                        throw Failure(active.target.hz == 60 ? "only_60hz_supported" : "unsupported_refresh_rate")
                    }
                    // A joining client uses the first stream's display, even with its own override.
                    guard active.matches(r, owner), active.confirmed || active.target == target else { throw Failure("busy") }
                    guard driver.check(active.display, active.target) else { throw Failure("display_changed") }
                } else {
                    var deadline = received + 6.8
                    guard clock() < deadline, alive(owner) else { throw Failure("expired") }
                    if preferences.jumpExclusive, let jump {
                        // Reserve time for WindowServer to create the new output.
                        if try jump.takeControl(until: min(deadline - 2.5, clock() + 3.5)) {
                            deadline = min(received + 10.3, clock() + 6.8)
                        }
                        guard clock() < deadline, alive(owner) else { throw Failure("expired") }
                    }
                    do {
                        // Drain temporary CoreGraphics references before a failed
                        // prepare tries to remove its virtual display in end().
                        let display = try autoreleasepool {
                            try driver.prepare(target, disconnectPhysical: preferences.disconnectPhysical, deadline: deadline)
                        }
                        guard display > 0, clock() < deadline, alive(owner), driver.check(display, target)
                        else { throw Failure("verification_failed") }
                        // Once delivered, the host's RAII claim covers application setup.
                        // The RTSP timer starts only when the client can connect.
                        lease = Lease(session: r.session, pid: owner, target: target, display: display,
                                      client: r.client ?? "", rememberMode: r.rememberMode ?? true,
                                      requestedSize: (r.width ?? 0) > 0 ? .clientPixels(width: r.width ?? 0, height: r.height ?? 0) : nil)
                        modeGeneration += 1
                    } catch {
                        try end()
                        throw error
                    }
                }
                populate(&reply)
            case .confirm:
                guard let current = lease, current.matches(r, owner) else { throw Failure("stale_session") }
                if let rawFPS = r.fps {
                    let requestedHz: Int?
                    do {
                        requestedHz = try Preferences.normalizeRequestFPS(rawFPS)
                    } catch {
                        if !current.confirmed { try end() }
                        throw Failure(current.target.hz == 60 ? "only_60hz_supported" : "unsupported_refresh_rate")
                    }
                    if let requestedHz, requestedHz > current.target.hz {
                        if !current.confirmed { try end() }
                        throw Failure(current.target.hz == 60 ? "only_60hz_supported" : "unsupported_refresh_rate")
                    }
                }
                guard driver.check(current.display, current.target) else {
                    // Reject a joining client without tearing down the active stream.
                    if !current.confirmed { try end() }
                    throw Failure("display_changed")
                }
                lease?.confirmed = true
                populate(&reply)
            case .reconfigure:
                guard let current = lease, current.confirmed, current.matches(r, owner) else {
                    throw Failure("stale_session")
                }
                let requestedHz: Int
                if let rawFPS = r.fps {
                    requestedHz = try Preferences.normalizeRequestFPS(rawFPS) ?? current.target.hz
                } else {
                    requestedHz = current.target.hz
                }
                var requested: Resolution?
                var nextTarget = current.target
                if r.width != nil || r.height != nil {
                    let size = try Resolution.clientPixels(width: r.width ?? current.target.width,
                                                           height: r.height ?? current.target.height).validated()
                    requested = size
                    let effective = try preferences.fixedSize(for: current.client) ?? size
                    nextTarget.width = effective.width
                    nextTarget.height = effective.height
                }
                nextTarget.hz = requestedHz
                nextTarget.hiDPI = r.hiDPI ?? current.target.hiDPI
                try applyReconfigure(nextTarget, received: received)
                if let requested { lease?.requestedSize = requested }
                populate(&reply)
            case .resize:
                guard let current = lease, current.confirmed else { throw Failure("not_streaming") }
                guard let width = r.width, let height = r.height else { throw Failure("unsupported_dimensions") }
                let requestedHz: Int
                if let rawFPS = r.fps {
                    requestedHz = try Preferences.normalizeRequestFPS(rawFPS) ?? current.target.hz
                } else {
                    requestedHz = current.target.hz
                }
                let nextTarget = Target(
                    width: width,
                    height: height,
                    hz: requestedHz,
                    hiDPI: r.hiDPI ?? current.target.hiDPI
                )
                try applyReconfigure(nextTarget, received: received)
                populate(&reply)
            case .rotate:
                guard let current = lease, current.confirmed else { throw Failure("not_streaming") }
                let rotated = Target(
                    width: current.target.height,
                    height: current.target.width,
                    hz: current.target.hz,
                    hiDPI: current.target.hiDPI
                )
                try applyReconfigure(rotated, received: received)
                populate(&reply)
            case .sync:
                guard let current = lease, current.confirmed, current.matches(r, owner) else {
                    throw Failure("stale_session")
                }
                if let synced = try driver.syncMode(current.display, current: current.target) {
                    lease?.target = synced
                    modeGeneration += 1
                }
                populate(&reply)
            case .restore:
                if needsRestore || lease?.matches(r, owner) == true { try end() }
            case .recover:
                try end()
            case .pause, .unpause:
                var updated = preferences
                updated.paused = r.op == .pause
                try save(updated)
                preferences = updated
                if updated.paused { try end() }
            case .status:
                populate(&reply)
                reply.jumpExclusive = preferences.jumpExclusive
                if let access = permissions?() {
                    reply.screenCaptureAllowed = access.capture
                    reply.accessibilityAllowed = access.accessibility
                }
                if let jump, preferences.jumpExclusive {
                    let pid = jump.viewers().agent
                    if pid >= 0 { reply.jumpSession = pid > 0 }
                }
                if needsRestore { reply.warning = lastFailure ?? "restore_pending" }
                else if lastFailure?.hasPrefix("jump_") == true { reply.warning = lastFailure }
            }
            reply.ok = true
            if r.op != .status && !acknowledgeOnly { lastFailure = nil }
            if let previous, r.op == .sync || r.op == .reconfigure || r.op == .resize || r.op == .rotate {
                do {
                    try rememberScale(r, previous: previous)
                } catch {
                    // Keep the host synchronized with the new display even if disk storage fails.
                    reply.warning = "mode_save_failed"
                    lastFailure = reply.warning
                }
            }
        } catch {
            reply.error = (error as? Failure)?.description ?? "local_io_failed"
            lastFailure = reply.error
        }
        reply.state = state
        reply.elapsedMS = Int((clock() - received) * 1000)
        return reply
    }
}
