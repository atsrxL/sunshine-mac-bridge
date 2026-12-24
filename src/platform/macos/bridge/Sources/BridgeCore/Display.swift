import Foundation
import CoreGraphics
import DisplayNative

struct Mode: Equatable, Codable, CustomStringConvertible {
    let w, h, pixelsW, pixelsH: Int
    let refresh: Double
    let number: Int32
}

extension Mode {
    init(_ mode: CGDisplayMode) {
        w = mode.width
        h = mode.height
        pixelsW = mode.pixelWidth
        pixelsH = mode.pixelHeight
        number = mode.ioDisplayModeID
        refresh = mode.refreshRate
    }

    func matches(_ target: Target) -> Bool {
        w * 2 == target.width && h * 2 == target.height &&
        pixelsW == target.width && pixelsH == target.height &&
        abs(refresh - Double(target.hz)) < 0.1
    }

    var description: String { "\(w)x\(h) @ \(pixelsW)x\(pixelsH) \(refresh)Hz" }
}

struct Screen: Codable, Equatable {
    var uuid: String
    var id: UInt32
    var x, y: Int32
    var mode: Mode
    var active, online, main, mirrored: Bool
    var mirrors: UInt32

    static func read() throws -> [Screen] {
        var ids = Array(repeating: UInt32(0), count: 64)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success,
              count > 0, count < ids.count else { throw Failure("enumeration_failed") }
        var result = [Screen]()
        for id in ids.prefix(Int(count)) {
            guard let mode = CGDisplayCopyDisplayMode(id) else { throw Failure("mode_unavailable_\(id)") }
            let uuid = SDBUUID(id)
            guard !uuid.isEmpty, !result.contains(where: { $0.uuid == uuid }) else {
                throw Failure("ambiguous_display")
            }
            let origin = CGDisplayBounds(id).origin
            result.append(Screen(uuid: uuid, id: id, x: Int32(origin.x), y: Int32(origin.y),
                                 mode: Mode(mode), active: CGDisplayIsActive(id) != 0,
                                 online: CGDisplayIsOnline(id) != 0, main: CGMainDisplayID() == id,
                                 mirrored: CGDisplayIsInMirrorSet(id) != 0, mirrors: CGDisplayMirrorsDisplay(id)))
        }
        return result.sorted { $0.uuid < $1.uuid }
    }

    var usable: Bool { online && active && !mirrored && mirrors == 0 }
    var right: Int32 { x + Int32(CGDisplayBounds(id).width) }
}

private let srgb = "/System/Library/ColorSync/Profiles/sRGB Profile.icc"
private let changes = DispatchSemaphore(value: 0)
private let notify: CGDisplayReconfigurationCallBack = { _, flags, _ in
    if !flags.contains(.beginConfigurationFlag) { changes.signal() }
}

private func waitFor(_ reason: String, until deadline: Double, _ attempt: () throws -> Bool) throws {
    var last: Error = Failure(reason)
    while now() < deadline {
        // The next read covers every change already queued, including events received while idle.
        while changes.wait(timeout: .now()) == .success && now() < deadline {}
        do { if try attempt() { return }; last = Failure(reason) }
        catch { last = error }
        // Changes wake immediately. ColorSync and active-list transitions
        // sometimes have no matching CG notification, so recheck by deadline.
        _ = changes.wait(timeout: .now() + min(0.16, max(0, deadline - now())))
    }
    throw Failure("\(reason):\(last)")
}

private func transaction(_ changes: (CGDisplayConfigRef) throws -> Void) throws {
    var config: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&config) == .success, let config else { throw Failure("cg_begin") }
    do { try changes(config) }
    catch { CGCancelDisplayConfiguration(config); throw error }
    guard CGCompleteDisplayConfiguration(config, .forSession) == .success else { throw Failure("cg_commit") }
}

private func setOrigin(_ c: CGDisplayConfigRef, _ id: UInt32, _ x: Int32, _ y: Int32) throws {
    guard CGConfigureDisplayOrigin(c, id, x, y) == .success else { throw Failure("cg_origin") }
}

private func selectMode(_ id: UInt32, _ target: Target) throws {
    let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
    guard let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode],
          let selected = modes.first(where: { Mode($0).matches(target) }) else {
        throw Failure("exact_hidpi_mode_missing")
    }
    try transaction { c in
        guard CGConfigureDisplayWithDisplayMode(c, id, selected, nil) == .success
        else { throw Failure("cg_mode") }
    }
}

struct Journal: Codable {
    let original: [Screen]
    var virtualUUID: String?
    var ownedLayout: [Screen]?
    // Before UUID discovery, keep the ID across release timeouts in this process only.
    var attachingID: UInt32?
    private enum CodingKeys: String, CodingKey { case original, virtualUUID, ownedLayout }

    func owns(_ screen: Screen) -> Bool {
        if let virtualUUID { return screen.uuid == virtualUUID }
        return screen.id == attachingID
    }

    /// WindowServer can restore the previous streaming arrangement during hot-plug.
    /// Derive it from the pre-attach snapshot, never from an untrusted new topology.
    func plannedLayout(_ current: [Screen], adding id: UInt32, target: Target, width: Int32) throws -> [Screen] {
        guard original.count == 1, var physical = original.first, physical.id != id,
              width > 0, current.count == 2,
              var virtual = current.first(where: { $0.id == id }),
              virtual.uuid == virtualUUID, virtual.usable, virtual.mode.matches(target)
        else { throw Failure("external_layout_changed") }
        physical.main = false
        physical.x = -width
        physical.y = 0
        virtual.main = true
        virtual.x = 0
        virtual.y = 0
        let planned = [physical, virtual].sorted { $0.uuid < $1.uuid }
        guard current == planned || current.filter({ $0.id != id }) == original else {
            throw Failure("external_layout_changed")
        }
        return planned
    }

    // Never replay a snapshot onto a new screen, changed mirror group, changed
    // user mode or external layout. The physical outputs stay online throughout.
    func canUndo(_ current: [Screen]) -> Bool {
        guard let ownedLayout else { return false }
        return current == ownedLayout
    }
}

public final class DisplayManager: OutputDriver {
    private let file: URL
    private var owned: SDBOutput?
    private var journal: Journal?
    public private(set) var lastEvent = "idle"

    public init(directory: URL) {
        file = directory.appendingPathComponent("layout.json")
        CGDisplayRegisterReconfigurationCallback(notify, nil)
    }

    deinit { CGDisplayRemoveReconfigurationCallback(notify, nil) }

    public static func diagnostics() throws -> String {
        let outputs = try Screen.read()
        var lines = ["CGVirtualDisplay available=\(SDBOutput.available())"]
        for s in outputs {
            let icc = URL(fileURLWithPath: SDBProfile(s.id)).lastPathComponent
            lines.append("id=\(s.id) main=\(s.main) online=\(s.online) active=\(s.active) mirror=\(s.mirrored) position=(\(s.x),\(s.y)) \(s.mode) ICC=\(icc)")
        }
        return lines.joined(separator: "\n")
    }

    private func save(_ record: Journal) throws {
        try JSONEncoder().encode(record).write(to: file, options: .atomic)
        journal = record
    }

    /// Perform the same read-only checks for the menu and stream admission.
    private static func initialLayout() throws -> [Screen] {
        guard SDBOutput.available() else { throw Failure("private_api_unavailable") }
        let before = try Screen.read()
        guard before.allSatisfy(\.usable), before.filter(\.main).count == 1 else {
            throw Failure("mirrored_or_inactive_topology")
        }
        // The production path intentionally accepts one existing output. A
        // second output may belong to another streamer or rescue session.
        guard before.count == 1 else { throw Failure("multiple_existing_displays") }
        return before
    }

    public static var canPrepare: Bool { (try? initialLayout()) != nil }

    func prepare(_ target: Target, deadline: Double) throws -> UInt32 {
        guard owned == nil else { throw Failure("already_owned") }
        try restore()
        let before = try Self.initialLayout()
        let width = Int32(CGDisplayBounds(before[0].id).width)
        var record = Journal(original: before)
        try save(record)
        guard let output = SDBOutput(width: UInt32(target.width), height: UInt32(target.height),
                                     hz: Double(target.hz)) else { throw Failure("virtual_create") }
        owned = output
        let id = output.displayID
        guard !before.contains(where: { $0.id == id }) else { throw Failure("id_collision") }
        journal?.attachingID = id
        try waitFor("virtual_not_active", until: deadline) {
            guard CGDisplayIsOnline(id) != 0, CGDisplayIsActive(id) != 0, CGDisplayIsInMirrorSet(id) == 0,
                  let current = try Screen.read().first(where: { $0.id == id && $0.usable }) else { return false }
            record.virtualUUID = current.uuid
            return true
        }
        try save(record)
        try waitFor("hidpi_readback", until: deadline) {
            if let current = CGDisplayCopyDisplayMode(id), Mode(current).matches(target) { return true }
            try selectMode(id, target)
            return CGDisplayCopyDisplayMode(id).map { Mode($0).matches(target) } ?? false
        }
        try waitFor("srgb_readback", until: deadline) {
            guard output.useSRGB() else { throw Failure("srgb_assignment") }
            return SDBProfile(id) == srgb
        }
        let current = try Screen.read()
        let expected = try record.plannedLayout(current, adding: id, target: target, width: width)
        record.ownedLayout = expected
        try save(record)
        if current != expected {
            try transaction { config in
                try setOrigin(config, id, 0, 0)
                for s in expected where s.id != id { try setOrigin(config, s.id, s.x, s.y) }
            }
        }
        try waitFor("layout_readback", until: deadline) { self.check(id, target) }
        lastEvent = "verified_srgb_hidpi_physical_connected"
        return id
    }

    func check(_ id: UInt32, _ target: Target) -> Bool {
        guard owned?.displayID == id, let layout = try? Screen.read(),
              let screen = layout.first(where: { $0.id == id }), screen.uuid == journal?.virtualUUID,
              screen.usable, screen.mode.matches(target), SDBProfile(id) == srgb
        else { return false }
        return screen.main && layout == journal?.ownedLayout &&
            layout.allSatisfy { $0.id == id || ($0.usable && $0.right <= 0) }
    }

    public func restore() throws {
        if journal == nil && FileManager.default.fileExists(atPath: file.path) {
            journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file))
        }
        guard let record = journal else { return }
        let current = try Screen.read()
        let others = current.filter { !record.owns($0) }
        guard others.contains(where: { $0.active && $0.online }) else { throw Failure("no_recovery_output") }

        let exact = record.canUndo(current)
        if exact, let id = owned?.displayID {
            // Original modes and mirroring were never modified. Identity and
            // mode are checked by canUndo, then checked again after release.
            try transaction { config in
                for s in record.original { try setOrigin(config, s.id, s.x, s.y) }
                let rightEdge = record.original.map(\.right).max() ?? 0
                try setOrigin(config, id, rightEdge, 0)
            }
            try waitFor("physical_restore_readback", until: now() + 2) {
                try Screen.read().filter { $0.id != id } == record.original
            }
        }
        owned = nil
        try waitFor("release_pending", until: now() + 2) {
            let screens = try Screen.read()
            return !screens.contains(where: record.owns) &&
                screens.contains(where: { $0.active && $0.main })
        }
        let after = try Screen.read()
        if exact && after != record.original { throw Failure("unexpected_restored_layout") }
        lastEvent = after == record.original ? "restored" : "external_layout_preserved"
        try FileManager.default.removeItem(at: file)
        journal = nil
    }
}
