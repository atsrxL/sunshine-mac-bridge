import Foundation
import XCTest
@testable import BridgeCore

/// @brief Validate PiKVM policy and recovery without changing real displays.
final class MirrorTests: XCTestCase {
    private let mode = Mode(w: 800, h: 501, pixelsW: 1600, pixelsH: 1002, refresh: 120, number: 8)
    private let target = Target(width: 1600, height: 1002, hz: 120, hiDPI: true)

    /// @brief Generate a directed mirror whose receiver is online but inactive.
    private func pair() -> (Journal, Screen, Screen) {
        let panel = Screen(uuid: "panel", id: 3, x: 0, y: 0,
                           mode: Mode(w: 1920, h: 1080, pixelsW: 1920, pixelsH: 1080, refresh: 50, number: 48),
                           active: true, online: true, main: true, mirrored: false, mirrors: 0)
        let source = Screen(uuid: "bridge", id: 179, x: 0, y: 0, mode: mode, active: true,
                            online: true, main: true, mirrored: true, mirrors: 0)
        var sink = panel
        sink.main = false
        sink.active = false
        sink.mirrored = true
        sink.mirrors = source.id
        sink.mode = mode
        let journal = Journal(original: [panel], mirrorRequested: true, virtualUUID: source.uuid,
                              ownedLayout: [source, sink])
        return (journal, source, sink)
    }

    /// @brief Retry missing HDMI modes, retaining neither stale IDs nor partial topology snapshots.
    func testTransientReceiverModeReadback() throws {
        let (record, source, sink) = pair()
        var attempts = 0
        var waited = 0.0
        let live = try Screen.readDuringTransition(snapshot: {
            attempts += 1
            if attempts < 3 { throw Failure("mode_unavailable_3") }
            return [sink, source]
        }, remaining: { 0.62 - waited }, pause: { waited += $0 })
        XCTAssertTrue(record.ownsMirror(live))
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(waited, 0.06, accuracy: 0.001)
        waited = 0
        XCTAssertThrowsError(try Screen.readDuringTransition(snapshot: {
            throw Failure("mode_unavailable_3")
        }, remaining: { 0.62 - waited }, pause: { waited += $0 })) {
            XCTAssertEqual($0 as? Failure, Failure("mode_unavailable_3"))
        }
        XCTAssertEqual(waited, 0.62, accuracy: 0.001)
        waited = 0
        let slow = try Screen.readDuringTransition(snapshot: {
            guard waited > 1.5 else { throw Failure("mode_unavailable_3") }
            return [source, sink]
        }, remaining: { 2.5 - waited }, pause: { waited += $0 })
        XCTAssertTrue(record.ownsMirror(slow))
        XCTAssertThrowsError(try Screen.readDuringTransition(snapshot: {
            throw Failure("ambiguous_display")
        }, remaining: { 1 }, pause: { _ in XCTFail("Identity errors must not be retried") }))
    }

    /// @brief Use at most one independent probe per read and never invoke it for ambiguous identities.
    func testStaleModeCacheProbeIsBounded() throws {
        let (_, source, sink) = pair()
        var elapsed = 0.0
        var probes = 0
        let recovered = try Screen.readDuringTransition(snapshot: {
            throw Failure("mode_unavailable_3")
        }, remaining: { 1.0 - elapsed }, pause: { elapsed += $0 }, probe: {
            probes += 1
            return [source, sink]
        })
        XCTAssertEqual(recovered, [source, sink])
        XCTAssertEqual(probes, 1)
        elapsed = 0
        XCTAssertThrowsError(try Screen.readDuringTransition(snapshot: {
            throw Failure("mode_unavailable_3")
        }, remaining: { 2.0 - elapsed }, pause: { elapsed += $0 }, probe: {
            probes += 1
            return nil
        }))
        XCTAssertEqual(probes, 2)
        XCTAssertThrowsError(try Screen.readDuringTransition(snapshot: {
            throw Failure("ambiguous_display")
        }, remaining: { 2.0 }, pause: { _ in }, probe: {
            XCTFail("Never probe for identity errors")
            return nil
        }))
    }

    /// @brief Other panels never opt into a PiKVM mirror by substring.
    func testPiKVMName() {
        for name in ["PiKVM", "PiKVM V3", "  pikvm V4"] { XCTAssertTrue(Screen.isPiKVMName(name)) }
        for name in ["", "Monitor", "PiKVM-like", "My PiKVM"] { XCTAssertFalse(Screen.isPiKVMName(name)) }
    }

    /// @brief Only the approved source and receiver can remain attached across mode changes.
    func testDirectionIdentityAndIntent() throws {
        var (record, source, sink) = pair()
        let live = [source, sink]
        let restored = try JSONDecoder().decode(Journal.self, from: JSONEncoder().encode(record))
        XCTAssertTrue(restored.ownsMirror(live))
        sink.mode = record.original[0].mode
        XCTAssertEqual(try restored.reconfiguredLayout([source, sink], virtualID: source.id, target: target,
                                                        requiresRescue: false), [source, sink])
        XCTAssertThrowsError(try restored.reconfiguredLayout(live, virtualID: 4, target: target, requiresRescue: false))
        XCTAssertThrowsError(try restored.reconfiguredLayout(live, virtualID: source.id, target: Target(), requiresRescue: false))
        XCTAssertFalse(record.ownsMirror([source]))
        XCTAssertFalse(record.ownsMirror(live + [sink]))
        source.mirrored = false
        XCTAssertTrue(record.hasMirrorReceiver([source, sink]))
        XCTAssertFalse(record.ownsMirror([source, sink]))
        source.mirrored = true
        source.mirrors = sink.id
        XCTAssertFalse(record.ownsMirror([source, sink]))
        source.mirrors = 0
        sink.mirrors = 55
        XCTAssertFalse(record.ownsMirror([source, sink]))
        sink.mirrors = source.id
        sink.uuid = "other"
        XCTAssertFalse(record.ownsMirror([source, sink]))
        source.id = 99
        XCTAssertFalse(record.ownsMirror([source, live[1]]))
        record.disconnectSession = "login"
        XCTAssertFalse(record.ownsMirror(live))
        record.disconnectSession = nil
        record.mirrorRequested = nil
        XCTAssertFalse(record.ownsMirror(live))
    }

    /// @brief A third-party main display may appear before HDMI leaves the Sunshine mirror.
    func testJumpBecomesMainBeforePiKVMChangesSource() {
        var (record, source, sink) = pair()
        var jump = source
        jump.id = 198
        jump.uuid = "jump"
        jump.mirrored = false
        source.main = false
        source.x = 100
        let transition = [source, sink, jump]
        XCTAssertFalse(record.ownsMirror(transition))
        XCTAssertTrue(record.hasMirrorReceiver(transition))
        XCTAssertTrue(record.hasExternalMain(transition))
        XCTAssertFalse(record.panelRecovered(in: transition))
        XCTAssertFalse(record.canRestoreOrigins(transition))
        sink.mirrors = jump.id
        jump.mirrored = true
        XCTAssertFalse(record.hasMirrorReceiver([source, sink, jump]))
        XCTAssertTrue(record.panelRecovered(in: [source, sink, jump]))
        jump.active = false
        XCTAssertFalse(record.hasExternalMain([source, sink, jump]))
        record.mirrorRequested = nil
        XCTAssertFalse(record.hasMirrorReceiver(transition))
    }

    /// @brief Temporary HDMI timing and position changes permit reattachment but never a layout replay.
    func testReattachRequiresTheSameIndependentPair() {
        var (record, source, panel) = pair()
        source.mirrored = false
        panel.active = true
        panel.mirrored = false
        panel.mirrors = 0
        panel.x = -1600
        panel.y = 25
        XCTAssertTrue(record.canChangeMode(in: [source, panel], id: source.id))
        XCTAssertFalse(record.canRestoreOrigins([source, panel]))
        XCTAssertFalse(record.canChangeMode(in: [source], id: source.id))
        XCTAssertFalse(record.canChangeMode(in: [source, panel, panel], id: source.id))
        XCTAssertFalse(record.canChangeMode(in: [source, panel], id: panel.id))
        var altered = panel
        altered.id = 99
        XCTAssertFalse(record.canChangeMode(in: [source, altered], id: source.id))
        altered = panel
        altered.uuid = "other"
        XCTAssertFalse(record.canChangeMode(in: [source, altered], id: source.id))
        altered = panel
        altered.mirrors = 98
        XCTAssertFalse(record.canChangeMode(in: [source, altered], id: source.id))
        altered = panel
        altered.main = true
        XCTAssertFalse(record.canChangeMode(in: [source, altered], id: source.id))
        altered = panel
        altered.active = false
        XCTAssertFalse(record.canChangeMode(in: [source, altered], id: source.id))
        record.disconnectSession = "login"
        XCTAssertFalse(record.canChangeMode(in: [source, panel], id: source.id))
    }

    /// @brief A mode change on HDMI removal may be corrected only on the same sole virtual screen.
    func testOfflineAndRestoredTopology() throws {
        var (record, source, _) = pair()
        source.mirrored = false
        source.mode = record.original[0].mode
        var physical = record.original[0]
        physical.main = false
        physical.x = -1920
        XCTAssertTrue(record.canRestoreOrigins([source, physical]))
        XCTAssertFalse(record.isSoleVirtual([source, physical], id: source.id))
        XCTAssertTrue(record.isSoleVirtual([source], id: source.id))
        XCTAssertFalse(record.isSoleVirtual([source], id: 42))
        physical.x = -100
        XCTAssertFalse(record.canRestoreOrigins([source, physical]))
        physical.x = -1920
        physical.mode = mode
        XCTAssertFalse(record.canRestoreOrigins([source, physical]))
        source.uuid = "other"
        XCTAssertFalse(record.isSoleVirtual([source], id: source.id))
        record.mirrorRequested = nil
        XCTAssertFalse(record.canRestoreOrigins([source, physical]))
    }

    /// @brief Replay WindowServer restoring PiKVM immediately on attachment, before the first UUID save.
    func testAutomaticMirrorRequiresLiveOutputAndOriginalReceiver() throws {
        let (expected, source, sink) = pair()
        var pending = Journal(original: expected.original, attachingID: source.id)
        let live = [source, sink]
        let adopted = try XCTUnwrap(pending.automaticMirror(in: live, ownedID: source.id))
        XCTAssertTrue(adopted.ownsMirror(live))
        XCTAssertTrue(adopted.hasMirrorReceiver(live))
        XCTAssertFalse(adopted.panelRecovered(in: live))
        XCTAssertEqual(adopted.virtualUUID, source.uuid)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let recovered = try decoder.decode(Journal.self, from: encoder.encode(adopted))
        XCTAssertTrue(recovered.hasMirrorReceiver(live))
        let unowned = try decoder.decode(Journal.self, from: encoder.encode(pending))
        XCTAssertNil(unowned.automaticMirror(in: live, ownedID: source.id))
        XCTAssertNil(pending.automaticMirror(in: live, ownedID: source.id + 1))
        XCTAssertNil(pending.automaticMirror(in: live + [sink], ownedID: source.id))
        XCTAssertNil(pending.automaticMirror(in: [source], ownedID: source.id))
        var altered = sink
        altered.uuid = "different"
        XCTAssertNil(pending.automaticMirror(in: [source, altered], ownedID: source.id))
        altered = sink
        altered.id = 9
        XCTAssertNil(pending.automaticMirror(in: [source, altered], ownedID: source.id))
        altered = sink
        altered.mirrors = 198
        XCTAssertNil(pending.automaticMirror(in: [source, altered], ownedID: source.id))
        altered = source
        altered.mirrors = sink.id
        XCTAssertNil(pending.automaticMirror(in: [altered, sink], ownedID: source.id))
        altered = source
        altered.uuid = sink.uuid
        XCTAssertNil(pending.automaticMirror(in: [altered, sink], ownedID: source.id))
        pending.virtualUUID = "other"
        XCTAssertNil(pending.automaticMirror(in: live, ownedID: source.id))
        pending.virtualUUID = source.uuid
        XCTAssertNotNil(pending.automaticMirror(in: live, ownedID: source.id))
        pending.disconnectSession = "login"
        XCTAssertNil(pending.automaticMirror(in: live, ownedID: source.id))
    }

    /// @brief After a verified detach only the saved physical identity can be moved back to the left.
    func testAutomaticMirrorToExtendedLayout() throws {
        var (record, source, sink) = pair()
        record.mirrorRequested = nil
        sink.active = true
        sink.mirrored = false
        sink.mirrors = 0
        sink.x = 1700
        sink.mode = Mode(w: 2560, h: 1440, pixelsW: 2560, pixelsH: 1440, refresh: 60, number: 17)
        source.mirrored = false
        XCTAssertThrowsError(try record.plannedLayout([source, sink], adding: source.id, target: target, width: 1920))
        let layout = try record.plannedLayout([source, sink], adding: source.id, target: target,
                                              width: 1920, afterUnmirror: true)
        XCTAssertEqual(layout.first(where: { $0.id == sink.id })?.x, -2560)
        XCTAssertEqual(layout.first(where: { $0.id == sink.id })?.mode, sink.mode)
        sink.uuid = "other"
        XCTAssertThrowsError(try record.plannedLayout([source, sink], adding: source.id, target: target,
                                                       width: 1920, afterUnmirror: true))
    }
}
