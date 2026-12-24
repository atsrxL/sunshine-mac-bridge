import Foundation

struct Failure: Error, CustomStringConvertible, Equatable {
    let description: String
    init(_ reason: String) { description = reason }
}

public struct Target: Codable, Equatable {
    public var width: Int
    public var height: Int
    public var hz: Int
    public init(width: Int = 3040, height: Int = 1904, hz: Int = 60) {
        self.width = width
        self.height = height
        self.hz = hz
    }

    func validated() throws -> Target {
        guard (640...7680).contains(width), (480...4320).contains(height),
              width % 2 == 0, height % 2 == 0, width * height <= 16_777_216 else {
            throw Failure("unsupported_dimensions")
        }
        guard hz == 60 else { throw Failure("only_60hz_supported") }
        return self
    }
}

public struct Preferences: Codable {
    public var paused = false
    public var clients: [String: Target] = [:]
    public init() {}

    public mutating func update(client: String, target: Target?) throws {
        guard !client.isEmpty, Self.validName(client), clients.count < 128 || clients[client] != nil
        else { throw Failure("invalid_client") }
        clients[client] = try target?.validated()
    }

    static func validName(_ s: String) -> Bool {
        s.utf8.count <= 128 && s.rangeOfCharacter(from: .controlCharacters) == nil
    }

    func resolve(_ r: Request) throws -> Target {
        guard !paused else { throw Failure("paused") }
        guard r.hdr != true else { throw Failure("only_sdr_supported") }
        let name = r.client ?? ""
        guard Self.validName(name) else { throw Failure("invalid_client") }
        let fps = r.fps ?? 0
        guard [0, 60, 59940, 60000].contains(fps) else { throw Failure("only_60hz_supported") }
        let w = r.width ?? 0, h = r.height ?? 0
        let requested = try (w == 0 && h == 0 ? Target() : Target(width: w, height: h)).validated()
        return try (clients[name] ?? requested).validated()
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
    func prepare(_ target: Target, deadline: Double) throws -> UInt32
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
                    // A joining client uses the first stream's display, even with its own override.
                    guard active.matches(r, owner), active.confirmed || active.target == target else { throw Failure("busy") }
                    guard driver.check(active.display, active.target) else { throw Failure("display_changed") }
                } else {
                    let deadline = received + 6.8
                    guard clock() < deadline, alive(owner) else { throw Failure("expired") }
                    do {
                        let display = try driver.prepare(target, deadline: deadline)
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
