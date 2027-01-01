import CoreGraphics
import XCTest
@testable import BridgeCore

private final class DisplayRig {
    struct Entry {
        var screen: Screen
    }

    var entries: [Entry]
    var uuidLookup: ((String) -> UInt32?)?
    var uuidOverride: [UInt32: String] = [:]
    var onlineOverride: [UInt32: Bool] = [:]
    var activeOverride: [UInt32: Bool] = [:]
    var setEnabledError: Error?
    var applyStateChange = true
    var calls: [(UInt32, Bool)] = []

    init(_ screens: [Screen]) {
        self.entries = screens.map { Entry(screen: $0) }
    }

    var io: PhysicalIO {
        PhysicalIO(
            readScreens: { [unowned self] in
                let online = self.entries.map(\.screen).filter(\.online)
                guard !online.isEmpty else { throw Failure("enumeration_failed") }
                return online.sorted { $0.uuid < $1.uuid }
            },
            onlineDisplayIDs: { [unowned self] in
                self.entries.map(\.screen).filter(\.online).map(\.id)
            },
            displayIDForUUID: { [unowned self] uuid in
                if let uuidLookup = self.uuidLookup { return uuidLookup(uuid) }
                return self.entries.first(where: { $0.screen.uuid == uuid })?.screen.id
            },
            uuidForDisplayID: { [unowned self] id in
                if let forced = self.uuidOverride[id] { return forced }
                return self.entries.first(where: { $0.screen.id == id })?.screen.uuid ?? ""
            },
            isOnline: { [unowned self] id in
                if let forced = self.onlineOverride[id] { return forced }
                return self.entries.first(where: { $0.screen.id == id })?.screen.online ?? false
            },
            isActive: { [unowned self] id in
                if let forced = self.activeOverride[id] { return forced }
                return self.entries.first(where: { $0.screen.id == id })?.screen.active ?? false
            },
            setEnabled: { [unowned self] id, enabled in
                self.calls.append((id, enabled))
                if let error = self.setEnabledError { throw error }
                if self.applyStateChange, let idx = self.entries.firstIndex(where: { $0.screen.id == id }) {
                    self.entries[idx].screen.online = enabled
                    self.entries[idx].screen.active = enabled
                }
            }
        )
    }
}

final class PhysicalTests: XCTestCase {
    private let panelMode = Mode(w: 1920, h: 1080, pixelsW: 1920, pixelsH: 1080, refresh: 60, number: 1)
    private let virtualMode = Mode(w: 1520, h: 952, pixelsW: 3040, pixelsH: 1904, refresh: 60, number: 2)

    private func makeFixture() throws -> (Journal, Screen, Screen) {
        let originalPhysical = Screen(
            uuid: "11111111-1111-1111-1111-111111111111", id: 3, x: 0, y: 0,
            mode: panelMode, active: true, online: true, main: true, mirrored: false, mirrors: 0
        )
        let attachedVirtual = Screen(
            uuid: "22222222-2222-2222-2222-222222222222", id: 7, x: 1920, y: 0,
            mode: virtualMode, active: true, online: true, main: false, mirrored: false, mirrors: 0
        )
        var record = Journal(original: [originalPhysical], virtualUUID: attachedVirtual.uuid)
        let owned = try record.plannedLayout([originalPhysical, attachedVirtual], adding: 7, target: Target(), width: 1920)
        record.ownedLayout = owned
        let physical = try XCTUnwrap(owned.first(where: { $0.uuid == originalPhysical.uuid }))
        let virtual = try XCTUnwrap(owned.first(where: { $0.uuid == attachedVirtual.uuid }))
        return (record, physical, virtual)
    }

    private func assertFailure(_ expected: String, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Void) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            XCTAssertEqual(error as? Failure, Failure(expected), file: file, line: line)
        }
    }

    func testCoreGraphicsSymbolResolvesAtRuntime() {
        XCTAssertTrue(PhysicalIO.hasConfigureDisplayEnabled)
    }

    func testApplyDisplayEnabledTransactionAndForSession() throws {
        let fakeConfig = OpaquePointer(bitPattern: 0x1234)!

        var began = 0
        var cancelled = 0
        var completedOption: CGConfigureOption?
        var configuredArgs: (UInt32, Bool)?

        try PhysicalIO.applyDisplayEnabled(
            3, false,
            configure: { config, id, enabled in
                XCTAssertEqual(config, fakeConfig)
                configuredArgs = (id, enabled)
                return CGError.success.rawValue
            },
            begin: { began += 1; return (.success, fakeConfig) },
            cancel: { _ in cancelled += 1 },
            complete: { config, option in
                XCTAssertEqual(config, fakeConfig)
                completedOption = option
                return .success
            }
        )
        XCTAssertEqual(began, 1)
        XCTAssertEqual(cancelled, 0)
        XCTAssertEqual(configuredArgs?.0, 3)
        XCTAssertEqual(configuredArgs?.1, false)
        XCTAssertEqual(completedOption, .forSession)

        // Missing runtime symbol never starts a configuration transaction.
        began = 0
        assertFailure("private_api_unavailable") {
            try PhysicalIO.applyDisplayEnabled(
                3, true,
                configure: nil,
                begin: { began += 1; return (.success, fakeConfig) },
                cancel: { _ in XCTFail("should not cancel") },
                complete: { _, _ in XCTFail("should not complete"); return .success }
            )
        }
        XCTAssertEqual(began, 0)

        // Failed begin aborts before configure or cancel.
        assertFailure("cg_begin") {
            try PhysicalIO.applyDisplayEnabled(
                3, false,
                configure: { _, _, _ in XCTFail("should not configure"); return CGError.success.rawValue },
                begin: { (.failure, nil) },
                cancel: { _ in XCTFail("should not cancel") },
                complete: { _, _ in XCTFail("should not complete"); return .success }
            )
        }

        // Failed configure cancels the transaction and never commits.
        for (enabled, expectedError) in [(false, "cg_disable"), (true, "cg_enable")] {
            var cancelTarget: CGDisplayConfigRef?
            assertFailure(expectedError) {
                try PhysicalIO.applyDisplayEnabled(
                    3, enabled,
                    configure: { _, _, _ in CGError.failure.rawValue },
                    begin: { (.success, fakeConfig) },
                    cancel: { cancelTarget = $0 },
                    complete: { _, _ in XCTFail("should not complete"); return .success }
                )
            }
            XCTAssertEqual(cancelTarget, fakeConfig)
        }

        // Failed commit consumes the transaction and must not cancel again.
        var commitOption: CGConfigureOption?
        assertFailure("cg_commit") {
            try PhysicalIO.applyDisplayEnabled(
                3, true,
                configure: { _, _, _ in CGError.success.rawValue },
                begin: { (.success, fakeConfig) },
                cancel: { _ in XCTFail("must not cancel after complete") },
                complete: { _, option in commitOption = option; return .failure }
            )
        }
        XCTAssertEqual(commitOption, .forSession)
    }

    func testDisconnectPhysicalSucceedsOnExactOwnedLayout() throws {
        let (record, physical, virtual) = try makeFixture()
        let rig = DisplayRig([physical, virtual])

        try record.disconnectPhysical(using: rig.io)

        XCTAssertEqual(rig.calls.count, 1)
        XCTAssertEqual(rig.calls.first?.0, physical.id)
        XCTAssertEqual(rig.calls.first?.1, false)
    }

    func testDisconnectPhysicalRejectsMalformedJournalAndLayoutDrift() throws {
        let (record, physical, virtual) = try makeFixture()
        let extra = Screen(
            uuid: "33333333-3333-3333-3333-333333333333", id: 9, x: 1520, y: 0,
            mode: panelMode, active: true, online: true, main: false, mirrored: false, mirrors: 0
        )

        // Malformed journals.
        var badJournals = [Journal]()
        var j = record; j.virtualUUID = nil; badJournals.append(j)
        j = record; j.virtualUUID = ""; badJournals.append(j)
        j = record; j.virtualUUID = physical.uuid; badJournals.append(j)
        j = record; j.ownedLayout = nil; badJournals.append(j)
        j = record; j.ownedLayout = [virtual]; badJournals.append(j)
        j = record; j.ownedLayout = [physical, virtual, extra]; badJournals.append(j)
        badJournals.append(Journal(original: [], virtualUUID: virtual.uuid, ownedLayout: [physical, virtual]))
        badJournals.append(Journal(original: [physical, extra], virtualUUID: virtual.uuid, ownedLayout: [physical, virtual]))

        for bad in badJournals {
            let rig = DisplayRig([physical, virtual])
            assertFailure("external_layout_changed") { try bad.disconnectPhysical(using: rig.io) }
            XCTAssertTrue(rig.calls.isEmpty)
        }

        // Single-screen and three-screen live layouts must be rejected.
        for screens in [[virtual], [physical], [physical, virtual, extra]] {
            let rig = DisplayRig(screens)
            assertFailure("external_layout_changed") { try record.disconnectPhysical(using: rig.io) }
            XCTAssertTrue(rig.calls.isEmpty)
        }

        // Any single field drift from ownedLayout must be rejected.
        let mutations: [(inout Screen, inout Screen) -> Void] = [
            { p, _ in p.x = -1800 },
            { p, _ in p.y = 10 },
            { p, _ in p.id = 4 },
            { p, _ in p.uuid = extra.uuid },
            { p, _ in p.mode = self.virtualMode },
            { p, _ in p.active = false },
            { p, _ in p.mirrored = true },
            { p, _ in p.mirrors = 7 },
            { p, _ in p.main = true },
            { _, v in v.x = 1 },
            { _, v in v.id = 8 },
            { _, v in v.uuid = extra.uuid },
            { _, v in v.mode = self.panelMode },
            { _, v in v.active = false },
            { _, v in v.mirrored = true },
            { _, v in v.mirrors = 3 },
            { _, v in v.main = false }
        ]
        for mutate in mutations {
            var p = physical, v = virtual
            mutate(&p, &v)
            let rig = DisplayRig([p, v])
            assertFailure("external_layout_changed") { try record.disconnectPhysical(using: rig.io) }
            XCTAssertTrue(rig.calls.isEmpty)
        }

        // Even if ownedLayout itself were corrupted to match current, role/usability/ID invariants still hold.
        let corruptedPairs: [(inout Screen, inout Screen) -> Void] = [
            { p, v in p.main = true; v.main = false },
            { p, v in p.main = true; v.main = true },
            { p, v in p.main = false; v.main = false },
            { _, v in v.active = false },
            { _, v in v.mirrored = true },
            { _, v in v.mirrors = 3 },
            { p, _ in p.active = false },
            { p, _ in p.mirrored = true },
            { p, _ in p.mirrors = 7 },
            { p, _ in p.id = 99 },
            { p, v in v.id = p.id }
        ]
        for corrupt in corruptedPairs {
            var p = physical, v = virtual
            corrupt(&p, &v)
            let pair = [p, v].sorted { $0.uuid < $1.uuid }
            var tampered = record
            tampered.ownedLayout = pair
            let rig = DisplayRig(pair)
            assertFailure("external_layout_changed") { try tampered.disconnectPhysical(using: rig.io) }
            XCTAssertTrue(rig.calls.isEmpty)
        }
    }

    func testDisconnectPhysicalRejectsLiveUUIDMismatchAndVirtualLoss() throws {
        let (record, physical, virtual) = try makeFixture()

        let physicalMismatch = DisplayRig([physical, virtual])
        physicalMismatch.uuidOverride[physical.id] = "99999999-9999-9999-9999-999999999999"
        assertFailure("display_uuid_mismatch") { try record.disconnectPhysical(using: physicalMismatch.io) }
        XCTAssertTrue(physicalMismatch.calls.isEmpty)

        let virtualMismatch = DisplayRig([physical, virtual])
        virtualMismatch.uuidOverride[virtual.id] = "99999999-9999-9999-9999-999999999999"
        assertFailure("display_uuid_mismatch") { try record.disconnectPhysical(using: virtualMismatch.io) }
        XCTAssertTrue(virtualMismatch.calls.isEmpty)

        let virtualDropped = DisplayRig([physical, virtual])
        virtualDropped.activeOverride[virtual.id] = false
        assertFailure("virtual_not_usable") { try record.disconnectPhysical(using: virtualDropped.io) }
        XCTAssertTrue(virtualDropped.calls.isEmpty)
    }

    func testReconnectPhysicalRecoversOfflineAndIsIdempotent() throws {
        let (record, physical, virtual) = try makeFixture()
        var offlinePhysical = physical
        offlinePhysical.online = false
        offlinePhysical.active = false

        // Standard offline recovery via UUID lookup and original ID.
        let rig = DisplayRig([offlinePhysical, virtual])
        try record.reconnectPhysical(using: rig.io)
        XCTAssertEqual(rig.calls.count, 1)
        XCTAssertEqual(rig.calls[0].0, physical.id)
        XCTAssertEqual(rig.calls[0].1, true)

        // Second call is an idempotent no-op once online and active.
        try record.reconnectPhysical(using: rig.io)
        XCTAssertEqual(rig.calls.count, 1)

        // Recovery still works when UUID-to-ID lookup returns nil (fallback to recorded ID + UUID verify)
        // and even when the virtual display is already gone (0 online displays).
        let headlessRig = DisplayRig([offlinePhysical])
        headlessRig.uuidLookup = { _ in nil }
        try record.reconnectPhysical(using: headlessRig.io)
        XCTAssertEqual(headlessRig.calls.count, 1)
        XCTAssertEqual(headlessRig.calls[0].0, physical.id)
        XCTAssertEqual(headlessRig.calls[0].1, true)
    }

    /// @brief Restore the only physical panel before reading topology when the virtual output disappeared.
    func testRestoreWithRetainedVirtualObjectAndZeroOnlineDisplays() throws {
        var (record, _, virtual) = try makeFixture()
        var panel = try XCTUnwrap(record.original.first)
        record.disconnectSession = "session"
        panel.online = false
        panel.active = false
        virtual.online = false
        virtual.active = false
        let rig = DisplayRig([panel, virtual])
        XCTAssertThrowsError(try rig.io.readScreens())
        let dir = URL(fileURLWithPath: "/tmp/sdb-zero-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Paths(root: dir).ensure()
        let journal = dir.appendingPathComponent("layout.json")
        try JSONEncoder().encode(record).write(to: journal)
        let manager = DisplayManager(directory: dir)
        try manager.restore(using: rig.io, retainedID: virtual.id)
        XCTAssertEqual(rig.calls.map { $0.0 }, [panel.id])
        XCTAssertTrue(rig.calls[0].1)
        XCTAssertEqual(try rig.io.readScreens(), record.original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    }

    func testUnmappedHDMIIDIsScopedToTheLoginThatDisabledIt() throws {
        var (record, physical, virtual) = try makeFixture()
        let rig = DisplayRig([virtual])
        record.disconnectSession = "another-login"
        assertFailure("physical_display_missing") { try record.reconnectPhysical(using: rig.io) }
        guard let session = Journal.loginSession else { throw XCTSkip("No WindowServer session") }
        record.disconnectSession = session
        rig.uuidOverride[physical.id] = "other-panel"
        assertFailure("physical_display_missing") { try record.reconnectPhysical(using: rig.io) }
        rig.uuidOverride.removeAll()
        try record.reconnectPhysical(using: rig.io)
        XCTAssertEqual(rig.calls.map { $0.0 }, [physical.id])
        XCTAssertTrue(rig.calls[0].1)
    }

    /// @brief Replay a third-party takeover both before and after the old host exited.
    func testExternalMirrorSurvivesRecoveryWithoutEnablingItsSink() throws {
        var (record, panel, virtual) = try makeFixture()
        record.disconnectSession = "previous"
        var external = virtual
        external.uuid = "jump"
        external.id = 198
        external.mirrored = true
        panel.mirrored = true
        panel.mirrors = external.id
        panel.active = false
        virtual.mirrored = true
        virtual.mirrors = external.id
        virtual.active = false
        virtual.main = false
        let rig = DisplayRig([virtual, panel, external])
        try record.reconnectPhysical(using: rig.io)
        XCTAssertTrue(record.panelRecovered(in: try rig.io.readScreens()))
        XCTAssertFalse(panel.usable)
        XCTAssertFalse(external.usable)
        XCTAssertFalse(record.canRestoreOrigins(try rig.io.readScreens()))
        XCTAssertTrue(rig.calls.isEmpty)
        // The external mirror can be active before WindowServer promotes it to main.
        external.main = false
        XCTAssertTrue(record.panelRecovered(in: [panel, virtual, external]))
        external.main = true
        rig.entries.removeFirst()
        let dir = URL(fileURLWithPath: "/tmp/sdb-replay-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("layout.json")
        let manager = DisplayManager(directory: dir)
        for wasMirror in [false, true] {
            record.mirrorRequested = wasMirror
            record.disconnectSession = wasMirror ? nil : "previous"
            try JSONEncoder().encode(record).write(to: file)
            try manager.restore(using: rig.io)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertEqual(manager.lastEvent, "external_layout_preserved")
            XCTAssertTrue(rig.calls.isEmpty)
        }
        XCTAssertEqual(rig.entries.map(\.screen), [panel, external])
    }

    /// @brief Never treat a partial group, an inactive source or our own source as recovery.
    func testInvalidMirrorWaitsWithoutWritingToWindowServer() throws {
        var (record, panel, source) = try makeFixture()
        record.disconnectSession = "session"
        panel.active = false
        panel.mirrored = true
        panel.mirrors = source.id
        source.mirrored = true
        let rig = DisplayRig([panel, source])
        for mutate in [
            { (_: inout Screen) in },
            { (s: inout Screen) in s.uuid = "other"; s.active = false },
            { (s: inout Screen) in s.uuid = "other"; s.id = 99 },
            { (s: inout Screen) in s.uuid = "other"; s.mirrors = panel.id },
            { (s: inout Screen) in s.uuid = "other"; s.mirrored = false },
            { (s: inout Screen) in s.uuid = "other"; s.online = false }
        ] {
            rig.entries[1].screen = source
            mutate(&rig.entries[1].screen)
            assertFailure("mirror_transition") { try record.reconnectPhysical(using: rig.io) }
            XCTAssertTrue(rig.calls.isEmpty)
        }
    }

    func testReconnectPhysicalRecoversOnlineInactiveDisplay() throws {
        let (record, physical, virtual) = try makeFixture()
        var inactivePhysical = physical
        inactivePhysical.online = true
        inactivePhysical.active = false

        let rig = DisplayRig([inactivePhysical, virtual])
        try record.reconnectPhysical(using: rig.io)
        XCTAssertEqual(rig.calls.count, 1)
        XCTAssertEqual(rig.calls[0].0, physical.id)
        XCTAssertEqual(rig.calls[0].1, true)

        // Subsequent call after activation does nothing.
        try record.reconnectPhysical(using: rig.io)
        XCTAssertEqual(rig.calls.count, 1)
    }

    func testReconnectPhysicalGuardsAgainstIDReuseAndUnrelatedOutputs() throws {
        let (record, physical, virtual) = try makeFixture()

        // Recorded ID 3 was reused by an unrelated offline display; physical display is gone.
        let reusedByOther = Screen(
            uuid: "44444444-4444-4444-4444-444444444444", id: physical.id, x: 0, y: 0,
            mode: panelMode, active: false, online: false, main: false, mirrored: false, mirrors: 0
        )
        let missingRig = DisplayRig([reusedByOther, virtual])
        missingRig.uuidLookup = { _ in nil }
        assertFailure("physical_display_missing") { try record.reconnectPhysical(using: missingRig.io) }
        XCTAssertTrue(missingRig.calls.isEmpty)

        // Recorded ID 3 was reused by an unrelated display while physical moved offline to ID 11.
        var movedOffline = physical
        movedOffline.id = 11
        movedOffline.online = false
        movedOffline.active = false
        let movedRig = DisplayRig([reusedByOther, virtual, movedOffline])
        try record.reconnectPhysical(using: movedRig.io)
        XCTAssertEqual(movedRig.calls.count, 1)
        XCTAssertEqual(movedRig.calls[0].0, 11)
        XCTAssertEqual(movedRig.calls[0].1, true)

        // Recorded ID 3 reused while physical is online+inactive at ID 12 and UUID lookup returns stale ID 3.
        var movedInactive = physical
        movedInactive.id = 12
        movedInactive.online = true
        movedInactive.active = false
        let staleLookupRig = DisplayRig([reusedByOther, virtual, movedInactive])
        staleLookupRig.uuidLookup = { _ in physical.id }
        try record.reconnectPhysical(using: staleLookupRig.io)
        XCTAssertEqual(staleLookupRig.calls.count, 1)
        XCTAssertEqual(staleLookupRig.calls[0].0, 12)
        XCTAssertEqual(staleLookupRig.calls[0].1, true)

        // Unrelated inactive display is untouched when the physical display is already online and active.
        let unrelatedInactive = Screen(
            uuid: "55555555-5555-5555-5555-555555555555", id: 15, x: 0, y: 0,
            mode: panelMode, active: false, online: true, main: false, mirrored: false, mirrors: 0
        )
        let unaffectedRig = DisplayRig([physical, virtual, unrelatedInactive])
        try record.reconnectPhysical(using: unaffectedRig.io)
        XCTAssertTrue(unaffectedRig.calls.isEmpty)

        // Ambiguous duplicate UUID across two display IDs is rejected without touching either.
        let duplicateRig = DisplayRig([movedInactive, physical, virtual])
        assertFailure("ambiguous_display") { try record.reconnectPhysical(using: duplicateRig.io) }
        XCTAssertTrue(duplicateRig.calls.isEmpty)
    }

    func testReconnectPhysicalRejectsInvalidJournal() throws {
        let (record, physical, virtual) = try makeFixture()
        let rig = DisplayRig([physical, virtual])

        assertFailure("invalid_physical_journal") {
            try Journal(original: [], virtualUUID: virtual.uuid).reconnectPhysical(using: rig.io)
        }
        assertFailure("invalid_physical_journal") {
            try Journal(original: [physical, virtual], virtualUUID: virtual.uuid).reconnectPhysical(using: rig.io)
        }
        var emptyUUID = physical; emptyUUID.uuid = ""
        assertFailure("invalid_physical_journal") {
            try Journal(original: [emptyUUID], virtualUUID: virtual.uuid).reconnectPhysical(using: rig.io)
        }
        var zeroID = physical; zeroID.id = 0
        assertFailure("invalid_physical_journal") {
            try Journal(original: [zeroID], virtualUUID: virtual.uuid).reconnectPhysical(using: rig.io)
        }
        var colliding = record; colliding.virtualUUID = physical.uuid
        assertFailure("invalid_physical_journal") {
            try colliding.reconnectPhysical(using: rig.io)
        }
        var emptyVirtual = record; emptyVirtual.virtualUUID = ""
        assertFailure("invalid_physical_journal") {
            try emptyVirtual.reconnectPhysical(using: rig.io)
        }
        XCTAssertTrue(rig.calls.isEmpty)
    }

    func testDisconnectAndRollbackFlow() throws {
        let (record, physical, virtual) = try makeFixture()
        let rig = DisplayRig([physical, virtual])

        // 1. Disconnect succeeds on verified two-display layout.
        try record.disconnectPhysical(using: rig.io)
        XCTAssertEqual(rig.calls.count, 1)
        XCTAssertEqual(rig.calls[0].0, physical.id)
        XCTAssertEqual(rig.calls[0].1, false)

        // 2. Repeating disconnect while physical is offline is rejected.
        assertFailure("external_layout_changed") { try record.disconnectPhysical(using: rig.io) }
        XCTAssertEqual(rig.calls.count, 1)

        // 3. Reconnect re-enables the physical display; repeat is idempotent.
        try record.reconnectPhysical(using: rig.io)
        XCTAssertEqual(rig.calls.count, 2)
        XCTAssertEqual(rig.calls[1].0, physical.id)
        XCTAssertEqual(rig.calls[1].1, true)
        try record.reconnectPhysical(using: rig.io)
        XCTAssertEqual(rig.calls.count, 2)

        // 4. Failed disconnect commit can be rolled back cleanly via reconnectPhysical.
        rig.setEnabledError = Failure("cg_commit")
        rig.applyStateChange = false
        assertFailure("cg_commit") { try record.disconnectPhysical(using: rig.io) }
        rig.setEnabledError = nil
        rig.applyStateChange = true
        // Display stayed online+active, so rollback is an idempotent no-op.
        try record.reconnectPhysical(using: rig.io)
        XCTAssertEqual(rig.calls.count, 3)
    }
}
