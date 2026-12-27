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
}
