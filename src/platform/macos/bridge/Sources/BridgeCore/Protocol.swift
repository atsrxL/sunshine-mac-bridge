import Foundation

struct Failure: Error, CustomStringConvertible, Equatable {
    let description: String
    init(_ reason: String) { description = reason }
}

public struct Resolution: Codable, Equatable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    func validated(allowFollowClient: Bool = false) throws -> Resolution {
        if allowFollowClient && width == 0 && height == 0 { return self }
        try Target.validateDimensions(width: width, height: height)
        return self
    }
}

public struct DisplayClientConfig: Codable, Equatable {
    public var name: String
    public var width: Int
    public var height: Int

    public init(name: String, width: Int, height: Int) {
        self.name = name
        self.width = width
        self.height = height
    }
}

public struct DisplayConfig: Codable, Equatable {
    public var enabled: Bool
    public var disconnectPhysical: Bool
    public var width: Int
    public var height: Int
    public var fps: Int
    public var hiDPI: Bool
    public var clients: [DisplayClientConfig]

    public init(enabled: Bool = true,
                disconnectPhysical: Bool = false,
                width: Int = 0,
                height: Int = 0,
                fps: Int = 60,
                hiDPI: Bool = true,
                clients: [DisplayClientConfig] = []) {
        self.enabled = enabled
        self.disconnectPhysical = disconnectPhysical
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
    public var width = 0
    public var height = 0
    public var fps = 60
    public var hiDPI = true
    public var clients: [String: Resolution] = [:]

    public init(paused: Bool = false,
                disconnectPhysical: Bool = false,
                width: Int = 0,
                height: Int = 0,
                fps: Int = 60,
                hiDPI: Bool = true,
                clients: [String: Resolution] = [:]) {
        self.paused = paused
        self.disconnectPhysical = disconnectPhysical
        self.width = width
        self.height = height
        self.fps = fps
        self.hiDPI = hiDPI
        self.clients = clients
    }

    private enum CodingKeys: String, CodingKey {
        case paused, enabled, disconnectPhysical, width, height, fps, hiDPI, clients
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
                    map[entry.name] = Resolution(width: entry.width, height: entry.height)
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
            width: width,
            height: height,
            fps: fps,
            hiDPI: hiDPI,
            clients: clients.keys.sorted().compactMap { name in
                clients[name].map { DisplayClientConfig(name: name, width: $0.width, height: $0.height) }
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
            map[entry.name] = try Resolution(width: entry.width, height: entry.height).validated(allowFollowClient: true)
        }
        let prefs = Preferences(
            paused: !config.enabled,
            disconnectPhysical: config.disconnectPhysical,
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

    public mutating func update(client: String, target: Target?) throws {
        if let target {
            let valid = try target.validated()
            try update(client: client, resolution: Resolution(width: valid.width, height: valid.height))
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
        let size: Resolution
        if !name.isEmpty, let override = clients[name] {
            let validOverride = try override.validated(allowFollowClient: true)
            if validOverride.width == 0 && validOverride.height == 0 {
                size = rw == 0 && rh == 0
                    ? Resolution(width: Target.defaultWidth, height: Target.defaultHeight)
                    : try Resolution(width: rw, height: rh).validated(allowFollowClient: false)
            } else {
                size = validOverride
            }
        } else if width != 0 || height != 0 {
            size = try Resolution(width: width, height: height).validated(allowFollowClient: false)
        } else if rw == 0 && rh == 0 {
            size = Resolution(width: Target.defaultWidth, height: Target.defaultHeight)
        } else {
            size = try Resolution(width: rw, height: rh).validated(allowFollowClient: false)
        }
        return try Target(width: size.width, height: size.height, hz: fps, hiDPI: hiDPI).validated()
    }
}

enum Operation: String, Codable, CaseIterable {
    case prepare, confirm, restore, status, recover, pause, unpause

    func allowed(from pid: pid_t) -> Bool {
        switch self {
        case .prepare, .confirm, .restore: return pid == getpid()
        case .status, .recover, .pause, .unpause: return true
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
    var client: String?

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
    func matches(_ r: Request, _ owner: pid_t) -> Bool { session == r.session && pid == owner }
}

protocol OutputDriver: AnyObject {
    func prepare(_ target: Target, disconnectPhysical: Bool, deadline: Double) throws -> UInt32
    func check(_ id: UInt32, _ target: Target) -> Bool
    func restore() throws
}

func now() -> Double { ProcessInfo.processInfo.systemUptime }

// All entry points run on the same serial queue. One host shares a generation
// across concurrent streams. Only the last stream asks to relinquish it.
final class Session {
    private(set) var lease: Lease?
    private(set) var needsRestore = false
    private var retired = [String]()
    var preferences = Preferences()
    var suspended = false
    let driver: OutputDriver
    var clock = now
    var alive: (pid_t) -> Bool = { kill($0, 0) == 0 }
    var save: (Preferences) throws -> Void = { _ in }
    var lastFailure: String?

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
        needsRestore = true
        try driver.restore()
        needsRestore = false
    }

    func reap() throws {
        if needsRestore { try end() }
        if let owned = lease, !alive(owned.pid) {
            try end()
        }
    }

    func handle(_ r: Request, owner: pid_t, received: Double) -> Reply {
        var reply = Reply(id: String(r.id.prefix(64)), ok: false)
        do {
            try r.validate()
            if r.op == .prepare || r.op == .confirm { try reap() }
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
                    let deadline = received + 6.8
                    guard clock() < deadline, alive(owner) else { throw Failure("expired") }
                    do {
                        let display = try driver.prepare(target, disconnectPhysical: preferences.disconnectPhysical, deadline: deadline)
                        guard display > 0, clock() < deadline, alive(owner), driver.check(display, target)
                        else { throw Failure("verification_failed") }
                        // Once delivered, the host's RAII claim covers application setup.
                        // The RTSP timer starts only when the client can connect.
                        lease = Lease(session: r.session, pid: owner, target: target, display: display)
                    } catch {
                        try end()
                        throw error
                    }
                }
                reply.display = lease?.display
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
                reply.display = current.display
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
                reply.display = lease?.display
            }
            reply.ok = true
            if r.op != .status { lastFailure = nil }
        } catch {
            reply.error = (error as? Failure)?.description ?? "local_io_failed"
            lastFailure = reply.error
        }
        reply.state = state
        reply.elapsedMS = Int((clock() - received) * 1000)
        return reply
    }
}
