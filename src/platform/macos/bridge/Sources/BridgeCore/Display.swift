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
        let scale = target.hiDPI ? 2 : 1
        return w * scale == target.width && h * scale == target.height &&
            pixelsW == target.width && pixelsH == target.height &&
            abs(refresh - Double(target.hz)) < 0.1
    }

    func inferredTarget() throws -> Target {
        let hiDPI: Bool
        if w * 2 == pixelsW && h * 2 == pixelsH {
            hiDPI = true
        } else if w == pixelsW && h == pixelsH {
            hiDPI = false
        } else {
            throw Failure("unsupported_dimensions")
        }
        let roundedHz = Int(refresh.rounded())
        guard abs(refresh - Double(roundedHz)) < 0.1 else {
            throw Failure("unsupported_refresh_rate")
        }
        return try Target(width: pixelsW, height: pixelsH, hz: roundedHz, hiDPI: hiDPI).validated()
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

    /// @brief Use a short retry window for ordinary readbacks.
    static func read() throws -> [Screen] { try read(until: now() + 0.62) }

    /**
     * @brief Wait for HDMI mode discovery within the current transaction budget.
     * @param deadline Absolute uptime deadline, including any time spent in CoreGraphics.
     * @return A complete fresh display list, without sleeping on the AppKit thread.
     */
    static func read(until deadline: Double) throws -> [Screen] {
        if Thread.isMainThread { return try snapshot() }
        return try readDuringTransition(snapshot: { try snapshot() }, remaining: { deadline - now() },
                                        pause: Thread.sleep(forTimeInterval:),
                                        probe: { independentSnapshot(until: deadline) })
    }

    /**
     * @brief Retry only transient missing modes. Never combine records from different snapshots.
     * @param snapshot Read all displays and modes again on each attempt.
     * @param remaining Seconds left before the deadline.
     * @param pause Sleep on the worker while WindowServer finishes its transition.
     * @param probe Optional one-shot readback when this process has lost its CoreGraphics mode list.
     * @return A verified snapshot. Identity errors and persistent failures propagate.
     */
    static func readDuringTransition(snapshot: () throws -> [Screen], remaining: () -> Double,
                                     pause: (TimeInterval) -> Void,
                                     probe: () -> [Screen]? = { nil }) throws -> [Screen] {
        var delay = 0.02
        var probed = false
        while true {
            do { return try snapshot() }
            catch let failure as Failure where failure.description.hasPrefix("mode_unavailable_") {
                if delay >= 0.16, !probed, remaining() > 0.08 {
                    probed = true
                    if let verified = probe() { return verified }
                }
                let budget = remaining()
                guard budget > 0 else { throw failure }
                pause(min(budget, delay))
                delay = min(0.16, delay * 2)
            }
        }
    }

    /**
     * @brief Query the same executable without initializing its host, menu, listener or watchdog.
     *
     * @param deadline Remaining transaction deadline in system uptime.
     * @return A single complete snapshot verified against local state, or nil on disagreement or timeout.
     */
    private static func independentSnapshot(until deadline: Double) -> [Screen]? {
        guard let executable = Bundle.main.executableURL, executable.lastPathComponent == "Sunshine",
              !CommandLine.arguments.contains("--bridge-snapshot") else { return nil }
        let process = Process()
        let output = Pipe()
        let finished = DispatchSemaphore(value: 0)
        process.executableURL = executable
        process.arguments = ["--bridge-snapshot"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return nil }
        let budget = min(0.45, max(0, deadline - now()))
        guard finished.wait(timeout: .now() + budget) == .success else {
            if process.isRunning { process.terminate() }
            return nil
        }
        guard process.terminationStatus == 0,
              let data = try? output.fileHandleForReading.read(upToCount: 4096), data.count < 4096,
              let candidate = try? JSONDecoder().decode([Screen].self, from: data),
              let local = try? snapshot(confirming: candidate), now() < deadline,
              candidate == local else { return nil }
        return candidate
    }

    /**
     * @brief Enumerate all live identities and use a same-process mode whenever one is available.
     *
     * @param confirming Independent readback to cross-check when the current mode list is empty.
     * @return All online displays, sorted for exact comparison across processes.
     */
    static func snapshot(confirming: [Screen]? = nil) throws -> [Screen] {
        var ids = Array(repeating: UInt32(0), count: 64)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success,
              count > 0, count < ids.count else { throw Failure("enumeration_failed") }
        var result = [Screen]()
        for id in ids.prefix(Int(count)) {
            let bounds = CGDisplayBounds(id)
            let selected: Mode
            if let mode = CGDisplayCopyDisplayMode(id) {
                selected = Mode(mode)
            } else if let match = confirming?.first(where: { $0.id == id }),
                      bounds.width == CGFloat(match.mode.w), bounds.height == CGFloat(match.mode.h) {
                selected = match.mode
            } else {
                throw Failure("mode_unavailable_\(id)")
            }
            let uuid = SDBUUID(id)
            guard !uuid.isEmpty, !result.contains(where: { $0.uuid == uuid }) else {
                throw Failure("ambiguous_display")
            }
            let origin = bounds.origin
            result.append(Screen(uuid: uuid, id: id, x: Int32(origin.x), y: Int32(origin.y),
                                 mode: selected, active: CGDisplayIsActive(id) != 0,
                                 online: CGDisplayIsOnline(id) != 0, main: CGMainDisplayID() == id,
                                 mirrored: CGDisplayIsInMirrorSet(id) != 0, mirrors: CGDisplayMirrorsDisplay(id)))
        }
        result.sort { $0.uuid < $1.uuid }
        if let confirming, confirming != result { throw Failure("external_layout_changed") }
        return result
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
        throw Failure(target.hiDPI ? "exact_hidpi_mode_missing" : "exact_mode_missing")
    }
    try transaction { c in
        guard CGConfigureDisplayWithDisplayMode(c, id, selected, nil) == .success
        else { throw Failure("cg_mode") }
    }
}

struct Journal: Codable {
    let original: [Screen]
    var disconnectSession: String?
    /// Persist intent before a mirror commit so recovery can detach the receiver.
    var mirrorRequested: Bool?
    var virtualUUID: String?
    var ownedLayout: [Screen]?
    // Before UUID discovery, keep the ID across release timeouts in this process only.
    var attachingID: UInt32?
    private enum CodingKeys: String, CodingKey { case original, virtualUUID, ownedLayout, disconnectSession, mirrorRequested }

    func owns(_ screen: Screen) -> Bool {
        if let virtualUUID { return screen.uuid == virtualUUID }
        return screen.id == attachingID
    }

    /**
     * @brief Derive the extended layout from the pre-attach snapshot or a verified mirror detach.
     *
     * @param current Online displays after attachment.
     * @param id Owned virtual output.
     * @param target Requested pixel size, scaling and refresh.
     * @param width Original panel width in points.
     * @param afterUnmirror Allow origin and mode drift only for the original receiver just detached.
     * @return The validated pair with the virtual display at the origin.
     */
    func plannedLayout(_ current: [Screen], adding id: UInt32, target: Target, width: Int32,
                       afterUnmirror: Bool = false) throws -> [Screen] {
        guard original.count == 1, var physical = original.first, physical.id != id,
              width > 0, current.count == 2,
              var virtual = current.first(where: { $0.id == id }),
              virtual.uuid == virtualUUID, virtual.usable, virtual.mode.matches(target)
        else { throw Failure("external_layout_changed") }
        var panelWidth = width
        if afterUnmirror {
            guard let receiver = current.first(where: { $0.uuid == physical.uuid && $0.id == physical.id }),
                  receiver.usable, receiver.id != id, receiver.uuid != virtual.uuid,
                  let liveWidth = Int32(exactly: receiver.mode.w), liveWidth > 0 else {
                throw Failure("external_layout_changed")
            }
            physical = receiver
            panelWidth = liveWidth
        }
        physical.main = false
        physical.x = -panelWidth
        physical.y = 0
        virtual.main = true
        virtual.x = 0
        virtual.y = 0
        let planned = [physical, virtual].sorted { $0.uuid < $1.uuid }
        guard afterUnmirror || current == planned || current.filter({ $0.id != id }) == original else {
            throw Failure("external_layout_changed")
        }
        return planned
    }

    // Never replay a snapshot onto a new screen, changed mirror group, changed
    // user mode or external layout.
    func canUndo(_ current: [Screen]) -> Bool {
        guard let ownedLayout else { return false }
        return current == ownedLayout
    }

    /**
     * @brief Limit rollback and replacement to the same source and original physical arrangement.
     *
     * @param layout Snapshot excluding an optional newly created replacement.
     * @param id Currently owned virtual display.
     * @return True for the same verified source and receiver, allowing transient HDMI timing and origin changes during unmirroring.
     */
    func canChangeMode(in layout: [Screen], id: UInt32) -> Bool {
        guard let source = layout.first(where: owns), source.id == id,
              source.id == ownedLayout?.first(where: owns)?.id,
              source.usable, source.main, source.x == 0, source.y == 0 else { return false }
        if mirrorRequested == true {
            // Only during our own mirror transaction. The panel can renegotiate
            // its timing and origin, but must never switch identity or source.
            guard disconnectSession == nil, layout.count == 2, original.count == 1,
                  let panel = original.first, panel.id != id, panel.id != 0, id != 0,
                  !panel.uuid.isEmpty, virtualUUID == source.uuid, !source.uuid.isEmpty,
                  source.uuid != panel.uuid,
                  let sink = layout.first(where: { $0.id == panel.id && $0.uuid == panel.uuid })
            else { return false }
            return sink.usable && !sink.main
        }
        if disconnectSession != nil && layout.count == 1 { return true }
        guard let panel = ownedLayout?.first(where: { $0.uuid == original.first?.uuid }) else { return false }
        return layout.count == 2 && layout.contains(panel)
    }

    /// Derive the updated owned layout after reconfiguring or syncing the virtual
    /// display mode while proving the physical display never drifted.
    func reconfiguredLayout(
        _ current: [Screen],
        virtualID: UInt32,
        virtualUUID expectedVirtualUUID: String? = nil,
        target: Target,
        requiresRescue: Bool
    ) throws -> [Screen] {
        if mirrorRequested == true {
            guard !requiresRescue, ownsMirror(current),
                  let source = current.first(where: owns), source.id == virtualID,
                  expectedVirtualUUID == nil || expectedVirtualUUID == source.uuid,
                  source.mode.matches(target) else { throw Failure("external_layout_changed") }
            return current
        }
        guard original.count == 1, let originalPhysical = original.first,
              let ownedLayout, ownedLayout.count == 2,
              let ownedPhysical = ownedLayout.first(where: { $0.uuid == originalPhysical.uuid }),
              let virtualKey = expectedVirtualUUID ?? virtualUUID, !virtualKey.isEmpty,
              virtualKey != originalPhysical.uuid,
              virtualID != 0, virtualID != ownedPhysical.id,
              let virtual = current.first(where: { $0.id == virtualID && $0.uuid == virtualKey }),
              virtual.usable, virtual.main, virtual.x == 0, virtual.y == 0,
              virtual.mode.matches(target)
        else { throw Failure("external_layout_changed") }

        let others = current.filter { $0.id != virtualID }
        if requiresRescue {
            guard others.isEmpty || others == [ownedPhysical] else {
                throw Failure("external_layout_changed")
            }
        } else {
            guard others == [ownedPhysical] else {
                throw Failure("external_layout_changed")
            }
        }
        return [ownedPhysical, virtual].sorted { $0.uuid < $1.uuid }
    }
}

public final class DisplayManager: OutputDriver {
    private let file: URL
    private var owned: SDBOutput?
    private var journal: Journal?
    var pulse: () -> Bool = { false }
    var requiresRescue: Bool { journal?.disconnectSession != nil }

    /// Expose only a verified receiver, never an uncommitted mirror request.
    var mirrorSink: UInt32? {
        guard let journal, let layout = journal.ownedLayout, journal.ownsMirror(layout) else { return nil }
        return journal.original.first?.id
    }

    /// The independent watcher may enable the saved output, never remove
    /// the host's virtual display or take ownership of its journal.
    public static func rescuePhysical(directory: URL) throws {
        let file = directory.appendingPathComponent("layout.json")
        let record = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file))
        if record.disconnectSession != nil { try record.reconnectPhysical() }
    }

    private func reconnect(_ record: Journal, using io: PhysicalIO = .live) throws {
        guard record.disconnectSession != nil else { return }
        // WindowServer can briefly lose the UUID mapping while the output goes offline.
        var submitted = false
        try waitFor("physical_reconnect", until: now() + 2) {
            if !submitted {
                try record.reconnectPhysical(using: io)
                submitted = true
            }
            return try record.panelRecovered(in: io.readScreens())
        }
    }

    /// Disable HDMI only after arming recovery, then restore the requested
    /// mode if WindowServer loaded its single-display preferences.
    private func disconnect(_ record: inout Journal, output: SDBOutput, target: Target, until deadline: Double) throws {
        lastEvent = "守护进程或登录会话不可用，已保留物理屏"
        guard pulse(), let session = Journal.loginSession else { return }
        let id = output.displayID
        record.disconnectSession = session
        try save(record)
        do {
            try record.disconnectPhysical()
            let until = min(deadline, now() + 2.5)
            try waitFor("physical_disconnect", until: until) {
                try record.isSoleVirtual(Screen.read(), id: id)
            }
            try ensureVirtualModeAndSRGB(output: output, target: target, deadline: until)
            let live = try Screen.read()
            guard record.isSoleVirtual(live, id: id) else { throw Failure("physical_reconnected") }
            record.ownedLayout = try record.reconfiguredLayout(live, virtualID: id, target: target, requiresRescue: true)
            try save(record)
            lastEvent = "物理屏已断开"
        } catch {
            try reconnect(record)
            record.disconnectSession = nil
            try save(record)
            try ensureVirtualModeAndSRGB(output: output, target: target, deadline: deadline)
            lastEvent = "物理屏断开失败，已保留扩展屏（\(error)）"
        }
    }

    /// Commit a session-only mirror. The physical display is always the receiver.
    private func setMirror(_ panel: UInt32, source: UInt32) throws {
        try transaction { config in
            guard CGConfigureDisplayMirrorOfDisplay(config, panel, source) == .success else {
                throw Failure("cg_mirror")
            }
        }
    }

    /// Detach only our recorded pair. The receiver must become usable before
    /// the virtual source is released, including after a partial setup failure.
    private func detachMirror(_ record: Journal, using io: PhysicalIO = .live, deadline: Double = .infinity) throws {
        let current = try io.readScreens()
        guard record.hasMirrorReceiver(current), let panel = record.original.first else { return }
        guard now() < deadline else { throw Failure("expired") }
        try setMirror(panel.id, source: 0)
        try waitFor("unmirror_readback", until: min(deadline, now() + 2)) {
            try record.panelRecovered(in: io.readScreens())
        }
    }

    /// Preserve the virtual mode across mirror negotiation. A rejected mirror
    /// may fall back only to the original verified two-screen arrangement.
    private func mirror(_ record: inout Journal, output: SDBOutput, target: Target, until deadline: Double) throws {
        // Reserve time for the mirror transaction after HDMI enumeration.
        guard try record.canUndo(Screen.read(until: deadline - 2)) else {
            throw Failure("external_layout_changed")
        }
        let id = output.displayID
        let extended = record.ownedLayout
        record.mirrorRequested = true
        try save(record)
        do {
            try reattachMirror(record, output: output, target: target, deadline: min(deadline, now() + 2.5))
            record.ownedLayout = try record.reconfiguredLayout(Screen.read(), virtualID: id, target: target, requiresRescue: false)
            try save(record)
            lastEvent = "PiKVM 已镜像虚拟主屏"
        } catch {
            try detachMirror(record, deadline: deadline)
            record.mirrorRequested = nil
            record.ownedLayout = extended
            try save(record)
            try ensureVirtualModeAndSRGB(output: output, target: target, deadline: deadline)
            lastEvent = "PiKVM 镜像失败，已保留扩展屏（\(error)）"
        }
    }

    public private(set) var lastEvent = "idle"

    public init(directory: URL) {
        file = directory.appendingPathComponent("layout.json")
        CGDisplayRegisterReconfigurationCallback(notify, nil)
    }

    deinit { CGDisplayRemoveReconfigurationCallback(notify, nil) }

    /// @brief Return only the current layout for a local readback helper, without recursing into recovery.
    /// @return A bounded JSON document for the owning bridge process.
    public static func snapshotJSON() throws -> String {
        let layout = try Screen.snapshot()
        guard layout.count <= 3 else { throw Failure("multiple_existing_displays") }
        return String(decoding: try JSONEncoder().encode(layout), as: UTF8.self)
    }

    public static func diagnostics() throws -> String {
        let outputs = try Screen.read()
        var lines = ["CGVirtualDisplay available=\(SDBOutput.available()) jumpSession=\(jumpSessionActive)"]
        for s in outputs {
            let icc = URL(fileURLWithPath: SDBProfile(s.id)).lastPathComponent
            lines.append("id=\(s.id) main=\(s.main) online=\(s.online) active=\(s.active) mirror=\(s.mirrored) mirrors=\(s.mirrors) position=(\(s.x),\(s.y)) \(s.mode) ICC=\(icc)")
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

    /// @brief A viewer has an active desktop proxy in the current login.
    public static var jumpSessionActive: Bool { JumpViewers.read().agent > 0 }

    public static var canPrepare: Bool { (try? initialLayout()) != nil }

    func prepare(_ target: Target, disconnectPhysical: Bool, deadline: Double) throws -> UInt32 {
        guard owned == nil else { throw Failure("already_owned") }
        try restore()
        let before = try Self.initialLayout()
        let width = Int32(CGDisplayBounds(before[0].id).width)
        var record = Journal(original: before)
        try save(record)
        guard let output = SDBOutput(width: UInt32(target.width), height: UInt32(target.height),
                                     hz: Double(target.hz), hiDPI: target.hiDPI) else { throw Failure("virtual_create") }
        owned = output
        let id = output.displayID
        guard !before.contains(where: { $0.id == id }) else { throw Failure("id_collision") }
        record.attachingID = id
        journal = record
        let mirrorPiKVM = !disconnectPhysical && before[0].isPiKVM
        try waitFor("virtual_not_active", until: deadline) {
            let layout = try Screen.read(until: deadline)
            if let pair = record.automaticMirror(in: layout, ownedID: output.displayID), pair.ownsMirror(layout) {
                record = pair
                return true
            }
            guard let current = layout.first(where: { $0.id == id && $0.usable }) else { return false }
            record.virtualUUID = current.uuid
            return true
        }
        // Persist the receiver before mode selection, including if the system
        // finished restoring a cached mirror just after our first readback.
        if record.mirrorRequested != true,
           let pair = record.automaticMirror(in: try Screen.read(until: deadline - 2), ownedID: output.displayID) {
            record = pair
        }
        try save(record)
        let wasMirrored = record.mirrorRequested == true
        if wasMirrored {
            if mirrorPiKVM, let layout = record.ownedLayout, record.ownsMirror(layout),
               layout.first(where: record.owns)?.mode.matches(target) == true {
                try ensureVirtualModeAndSRGB(output: output, target: target, deadline: deadline)
                try waitFor("cached_mirror_readback", until: deadline) { self.check(id, target) }
                lastEvent = "PiKVM 已镜像虚拟主屏"
                return id
            }
            // A different target mode or soft disconnect requires independent
            // outputs. Never modify an unrelated source, sink or mirror group.
            try detachMirror(record, deadline: deadline)
            record.mirrorRequested = nil
            record.ownedLayout = nil
            try save(record)
        }
        try ensureVirtualModeAndSRGB(output: output, target: target, deadline: deadline)
        let current = try Screen.read(until: deadline - 2)
        let expected = try record.plannedLayout(current, adding: id, target: target, width: width,
                                                afterUnmirror: wasMirrored)
        record.ownedLayout = expected
        try save(record)
        if current != expected {
            try transaction { config in
                try setOrigin(config, id, 0, 0)
                for s in expected where s.id != id { try setOrigin(config, s.id, s.x, s.y) }
            }
        }
        try waitFor("layout_readback", until: deadline) { self.check(id, target) }
        lastEvent = "物理屏已保留"
        if disconnectPhysical {
            try disconnect(&record, output: output, target: target, until: deadline)
        } else if mirrorPiKVM {
            try mirror(&record, output: output, target: target, until: deadline)
        }
        try waitFor("stream_layout_readback", until: deadline) { self.check(id, target) }
        return id
    }

    private func ensureVirtualModeAndSRGB(output: SDBOutput, target: Target, deadline: Double) throws {
        let id = output.displayID
        try waitFor(target.hiDPI ? "hidpi_readback" : "mode_readback", until: deadline) {
            if let current = CGDisplayCopyDisplayMode(id), Mode(current).matches(target) { return true }
            try selectMode(id, target)
            return CGDisplayCopyDisplayMode(id).map { Mode($0).matches(target) } ?? false
        }
        try waitFor("srgb_readback", until: deadline) {
            if SDBProfile(id) == srgb { return true }
            guard output.useSRGB() else { throw Failure("srgb_assignment") }
            return SDBProfile(id) == srgb
        }
    }

    private func restoreVirtualOriginIfNeeded(
        record: Journal,
        virtualID: UInt32,
        virtualUUID: String,
        target: Target,
        deadline: Double
    ) throws -> [Screen] {
        guard let ownedPhysical = record.ownedLayout?.first(where: { $0.uuid == record.original.first?.uuid }) else {
            throw Failure("external_layout_changed")
        }
        let current = try Screen.read()
        if let planned = try? record.reconfiguredLayout(
            current,
            virtualID: virtualID,
            virtualUUID: virtualUUID,
            target: target,
            requiresRescue: requiresRescue
        ) {
            return planned
        }
        guard record.mirrorRequested != true else { throw Failure("external_layout_changed") }
        // WindowServer can temporarily shift origins during a virtual mode switch.
        // Only re-apply origins when display identities, usability and modes match.
        guard let virtual = current.first(where: { $0.id == virtualID && $0.uuid == virtualUUID }),
              virtual.usable, virtual.mode.matches(target)
        else { throw Failure("external_layout_changed") }
        let others = current.filter { $0.id != virtualID }
        if !others.isEmpty {
            guard others.count == 1, let physical = others.first,
                  physical.uuid == ownedPhysical.uuid, physical.id == ownedPhysical.id,
                  physical.usable, physical.mode == ownedPhysical.mode
            else { throw Failure("external_layout_changed") }
        }
        try transaction { config in
            try setOrigin(config, virtualID, 0, 0)
            if !others.isEmpty {
                try setOrigin(config, ownedPhysical.id, ownedPhysical.x, ownedPhysical.y)
            }
        }
        var verified: [Screen]?
        try waitFor("layout_readback", until: deadline) {
            let live = try Screen.read()
            verified = try record.reconfiguredLayout(
                live,
                virtualID: virtualID,
                virtualUUID: virtualUUID,
                target: target,
                requiresRescue: self.requiresRescue
            )
            return true
        }
        guard let verified else { throw Failure("layout_readback") }
        return verified
    }

    /// Rejoin the same two displays after an in-place mode switch.
    private func reattachMirror(_ record: Journal, output: SDBOutput, target: Target, deadline: Double) throws {
        let layout = try Screen.read(until: deadline)
        guard now() < deadline else { throw Failure("expired") }
        guard record.mirrorRequested == true, record.canChangeMode(in: layout, id: output.displayID),
              let panel = record.original.first else {
            throw Failure("external_layout_changed")
        }
        try setMirror(panel.id, source: output.displayID)
        try waitFor("mirror_readback", until: deadline) { try record.ownsMirror(Screen.read()) }
        try ensureVirtualModeAndSRGB(output: output, target: target, deadline: deadline)
    }

    private func reconfigureInPlace(
        output: SDBOutput,
        record: inout Journal,
        target: Target,
        deadline: Double
    ) throws -> UInt32 {
        let id = output.displayID
        guard let virtualUUID = record.virtualUUID else { throw Failure("external_layout_changed") }
        // Replacing the mode list while mirrored leaves WindowServer with a
        // stale receiver timing. Detach first and rejoin after selecting the mode.
        if record.mirrorRequested == true { try detachMirror(record, deadline: deadline) }
        guard try record.canChangeMode(in: Screen.read(), id: id) else { throw Failure("external_layout_changed") }
        guard now() < deadline else { throw Failure("expired") }
        guard output.applyWidth(UInt32(target.width), height: UInt32(target.height),
                                hz: Double(target.hz), hiDPI: target.hiDPI) else {
            throw Failure("virtual_reconfigure")
        }
        try ensureVirtualModeAndSRGB(output: output, target: target, deadline: deadline)
        if record.mirrorRequested == true {
            try reattachMirror(record, output: output, target: target, deadline: deadline)
        }
        let updatedLayout = try restoreVirtualOriginIfNeeded(
            record: record,
            virtualID: id,
            virtualUUID: virtualUUID,
            target: target,
            deadline: deadline
        )
        let live = try Screen.read()
        if requiresRescue && live.count == 2 {
            record.disconnectSession = nil
            lastEvent = "物理屏已被重新启用，保留在左侧"
        }
        record.ownedLayout = updatedLayout
        try save(record)
        try waitFor("layout_readback", until: deadline) { self.check(id, target) }
        return id
    }

    private func reconfigureByReplacement(
        oldOutput: SDBOutput,
        record: inout Journal,
        target: Target,
        deadline: Double
    ) throws -> UInt32 {
        guard let ownedPhysical = record.ownedLayout?.first(where: { $0.uuid == record.original.first?.uuid }) else {
            throw Failure("external_layout_changed")
        }
        let oldID = oldOutput.displayID
        guard try record.canChangeMode(in: Screen.read(), id: oldID) else { throw Failure("external_layout_changed") }
        guard let replacement = SDBOutput(width: UInt32(target.width), height: UInt32(target.height),
                                          hz: Double(target.hz), hiDPI: target.hiDPI, replacing: oldOutput) else {
            throw Failure("virtual_create")
        }
        let newID = replacement.displayID
        guard newID != 0, newID != oldID, newID != ownedPhysical.id else {
            throw Failure("id_collision")
        }
        var newUUID = ""
        try waitFor("virtual_not_active", until: deadline) {
            guard CGDisplayIsOnline(newID) != 0, CGDisplayIsActive(newID) != 0, CGDisplayIsInMirrorSet(newID) == 0,
                  let current = try Screen.read().first(where: { $0.id == newID && $0.usable }) else { return false }
            newUUID = current.uuid
            return !newUUID.isEmpty && newUUID != ownedPhysical.uuid && newUUID != record.virtualUUID
        }
        try ensureVirtualModeAndSRGB(output: replacement, target: target, deadline: deadline)
        let liveBeforeSwap = try Screen.read()
        guard liveBeforeSwap.contains(where: { $0.id == newID && $0.uuid == newUUID && $0.usable && $0.mode.matches(target) }),
              record.canChangeMode(in: liveBeforeSwap.filter { $0.id != newID }, id: oldID)
        else { throw Failure("external_layout_changed") }
        let physicalOnline = liveBeforeSwap.contains { $0.uuid == ownedPhysical.uuid }
        try transaction { config in
            try setOrigin(config, newID, 0, 0)
            if physicalOnline {
                try setOrigin(config, ownedPhysical.id, ownedPhysical.x, ownedPhysical.y)
            }
            try setOrigin(config, oldID, Int32(target.width), 0)
        }
        // Persist the replacement identity before dropping the old output so
        // restore() always recognizes the active virtual screen on error.
        record.virtualUUID = newUUID
        record.attachingID = newID
        try save(record)
        owned = replacement
        oldOutput.invalidate()
        try waitFor("release_pending", until: deadline) {
            let screens = try Screen.read()
            return !screens.contains(where: { $0.id == oldID }) &&
                screens.contains(where: { $0.id == newID && $0.usable && $0.main })
        }
        let updatedLayout = try restoreVirtualOriginIfNeeded(
            record: record,
            virtualID: newID,
            virtualUUID: newUUID,
            target: target,
            deadline: deadline
        )
        let liveAfterSwap = try Screen.read()
        if requiresRescue && liveAfterSwap.count == 2 {
            record.disconnectSession = nil
            lastEvent = "物理屏已被重新启用，保留在左侧"
        }
        record.ownedLayout = updatedLayout
        try save(record)
        try waitFor("layout_readback", until: deadline) { self.check(newID, target) }
        return newID
    }

    func reconfigure(_ target: Target, from previous: Target, deadline: Double) throws -> UInt32 {
        guard let output = owned, var record = journal else { throw Failure("not_streaming") }
        let id = output.displayID
        guard check(id, previous) else { throw Failure("display_changed") }
        // Leave time for one rollback inside the same IPC budget.
        let inPlaceDeadline = record.mirrorRequested == true ? deadline - 1.2 : min(deadline, now() + 1.8)
        guard now() < inPlaceDeadline else { throw Failure("expired") }
        do {
            return try reconfigureInPlace(output: output, record: &record, target: target, deadline: inPlaceDeadline)
        } catch {
            // Roll back in-place settings if replacement cannot run or fails.
            let rollback = {
                guard now() < deadline, !self.check(id, previous) else { return }
                if record.mirrorRequested == true {
                    do { try self.detachMirror(record, deadline: deadline) } catch { return }
                }
                guard let live = try? Screen.read(), record.canChangeMode(in: live, id: id),
                      now() < deadline,
                      output.applyWidth(UInt32(previous.width), height: UInt32(previous.height),
                                        hz: Double(previous.hz), hiDPI: previous.hiDPI) else { return }
                do {
                    try self.ensureVirtualModeAndSRGB(output: output, target: previous, deadline: deadline)
                    if record.mirrorRequested == true {
                        try self.reattachMirror(record, output: output, target: previous, deadline: deadline)
                    }
                } catch { return }
            }
            // Never swap out a live mirror source underneath its receiver.
            guard record.mirrorRequested != true, now() + 0.5 < deadline else {
                rollback()
                throw error
            }
            do {
                var replacementRecord = record
                return try reconfigureByReplacement(
                    oldOutput: output,
                    record: &replacementRecord,
                    target: target,
                    deadline: deadline
                )
            } catch let replacementError {
                if owned?.displayID == id {
                    rollback()
                }
                throw replacementError
            }
        }
    }

    func syncMode(_ id: UInt32, current target: Target) throws -> Target? {
        guard owned?.displayID == id, var record = journal else { throw Failure("display_changed") }
        let layout = try Screen.read()
        guard let screen = layout.first(where: { $0.id == id && $0.uuid == record.virtualUUID }),
              (screen.usable || record.ownsMirror(layout)), screen.main, screen.x == 0, screen.y == 0, SDBProfile(id) == srgb
        else { throw Failure("display_changed") }

        if screen.mode.matches(target) && check(id, target) {
            return nil
        }

        // WindowServer may expose a doubled native HiDPI alias beyond the
        // encoder's pixel limit. Restore the verified mode only on our output.
        guard let candidate = try? screen.mode.inferredTarget() else {
            guard record.ownsMirror(layout) || record.canChangeMode(in: layout, id: id) else {
                throw Failure("display_changed")
            }
            try selectMode(id, target)
            try waitFor("mode_recovery", until: now() + 1) { self.check(id, target) }
            lastEvent = "所选模式不受支持，已恢复上次可用模式"
            return target
        }
        let updatedLayout = try record.reconfiguredLayout(
            layout,
            virtualID: id,
            virtualUUID: record.virtualUUID,
            target: candidate,
            requiresRescue: requiresRescue
        )
        if requiresRescue && layout.count == 2 {
            record.disconnectSession = nil
            lastEvent = "物理屏已被重新启用，保留在左侧"
        }
        record.ownedLayout = updatedLayout
        try save(record)
        guard check(id, candidate) else { throw Failure("display_changed") }
        return candidate
    }

    /// Another display manager may bring the panel back after a successful
    /// commit. Accept only the exact dual-screen layout we already verified.
    @discardableResult
    func observeReconnect(_ current: [Screen]? = nil) -> Bool {
        guard requiresRescue, var record = journal, let panel = record.original.first,
              CGDisplayIsActive(panel.id) != 0,
              let layout = current ?? (try? Screen.read()), record.canUndo(layout) else { return false }
        record.disconnectSession = nil
        do { try save(record) } catch { return false }
        lastEvent = "物理屏已被重新启用，保留在左侧"
        return true
    }

    func check(_ id: UInt32, _ target: Target) -> Bool {
        guard owned?.displayID == id, let layout = try? Screen.read(),
              let screen = layout.first(where: { $0.id == id }), screen.uuid == journal?.virtualUUID,
              screen.mode.matches(target), SDBProfile(id) == srgb
        else { return false }
        if let journal, journal.mirrorRequested == true {
            // The HDMI timing can settle after the source. Its identity and
            // direction are binding, while its mode need not match our snapshot.
            return journal.ownsMirror(layout)
        }
        guard screen.usable else { return false }
        if requiresRescue {
            return screen.main && (layout == [screen] || observeReconnect(layout))
        }
        return screen.main && layout == journal?.ownedLayout &&
            layout.allSatisfy { $0.id == id || ($0.usable && $0.right <= 0) }
    }

    public func restore() throws {
        try restore(using: .live, retainedID: owned?.displayID)
    }

    /// @brief Release only this host's display and verify recovery again before retiring the journal.
    /// @param io Physical operations and readback, injectable for recovery replay.
    /// @param retainedID Live display ID from this process, never inferred from the persisted journal.
    func restore(using io: PhysicalIO, retainedID: UInt32? = nil) throws {
        if journal == nil && FileManager.default.fileExists(atPath: file.path) {
            journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: file))
        }
        guard var record = journal else { return }
        do {
            // An offline HDMI panel may leave zero readable displays. Bring
            // it back before any operation that requires a complete snapshot.
            try reconnect(record, using: io)
            if record.disconnectSession == nil, record.mirrorRequested != true, let retainedID,
               let pair = record.automaticMirror(in: try io.readScreens(), ownedID: retainedID) {
                record = pair
                journal = pair
            }
            if record.mirrorRequested == true { try detachMirror(record, using: io) }
        } catch {
            // The new desktop can need our source to disappear before it can
            // finish attaching HDMI. Keep the journal until the panel is verified.
            if let snapshot = try? io.readScreens(), record.hasExternalMain(snapshot) { owned = nil }
            throw error
        }
        let current = try io.readScreens()
        let verifyPanel = record.disconnectSession != nil || record.mirrorRequested == true
        guard !verifyPanel || record.panelRecovered(in: current) || record.hasExternalMain(current)
        else { throw Failure("no_recovery_output") }
        let others = current.filter { !record.owns($0) }
        guard others.contains(where: { $0.active && $0.online }) else { throw Failure("no_recovery_output") }

        // Removing a mirror or reconnecting HDMI can also reset the virtual
        // mode. Only restore origins when the physical mode still matches.
        let samePanelMode = record.original.first.map { panel in
            current.contains { $0.uuid == panel.uuid && $0.id == panel.id && $0.mode == panel.mode }
        } ?? false
        let exact = (samePanelMode && record.canUndo(current)) || record.canRestoreOrigins(current)
        if exact, let id = owned?.displayID {
            try transaction { config in
                for s in record.original { try setOrigin(config, s.id, s.x, s.y) }
                let rightEdge = record.original.map(\.right).max() ?? 0
                try setOrigin(config, id, rightEdge, 0)
            }
            try waitFor("physical_restore_readback", until: now() + 2) {
                try io.readScreens().filter { $0.id != id } == record.original
            }
        }
        owned = nil
        var after = [Screen]()
        try waitFor("release_pending", until: now() + 2) {
            after = try io.readScreens()
            return !after.contains(where: record.owns) &&
                after.contains(where: { $0.online && $0.active && $0.main }) &&
                (!verifyPanel || record.panelRecovered(in: after))
        }
        if exact && after != record.original { throw Failure("unexpected_restored_layout") }
        lastEvent = after == record.original ? "restored" : "external_layout_preserved"
        try FileManager.default.removeItem(at: file)
        journal = nil
    }
}
