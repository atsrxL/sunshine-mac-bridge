import Foundation
import XCTest
@testable import BridgeCore

private final class DynamicDriver: OutputDriver {
    var allocations = 0
    var reconfigures = 0
    var syncCalls = 0
    var restores = 0
    var currentDisplay: UInt32 = 0
    var currentTarget: Target?
    var nextReconfigureDisplay: UInt32?
    var healthy = true
    var failReconfigure = false
    var syncResult: Target?
    var failSync = false
    var history: [(Target, Target)] = []

    func prepare(_ target: Target, disconnectPhysical: Bool, deadline: Double) throws -> UInt32 {
        allocations += 1
        currentDisplay = UInt32(allocations)
        currentTarget = target
        return currentDisplay
    }

    func reconfigure(_ target: Target, from previous: Target, deadline: Double) throws -> UInt32 {
        reconfigures += 1
        history.append((previous, target))
        if failReconfigure { throw Failure("virtual_reconfigure") }
        let display = nextReconfigureDisplay ?? currentDisplay
        nextReconfigureDisplay = nil
        currentDisplay = display
        currentTarget = target
        return display
    }

    func syncMode(_ id: UInt32, current target: Target) throws -> Target? {
        syncCalls += 1
        if failSync || !healthy { throw Failure("display_changed") }
        if let syncResult {
            currentTarget = syncResult
            self.syncResult = nil
            return currentTarget
        }
        return nil
    }

    func check(_ id: UInt32, _ target: Target) -> Bool {
        healthy && id == currentDisplay && currentTarget == target
    }

    func restore() throws {
        restores += 1
        currentDisplay = 0
        currentTarget = nil
    }
}

final class DynamicResolutionTests: XCTestCase {
    func testModeInferredTargetValidation() throws {
        XCTAssertEqual(
            try Mode(w: 744, h: 1133, pixelsW: 1488, pixelsH: 2266, refresh: 120, number: 1).inferredTarget(),
            Target(width: 1488, height: 2266, hz: 120, hiDPI: true)
        )
        XCTAssertEqual(
            try Mode(w: 2266, h: 1488, pixelsW: 2266, pixelsH: 1488, refresh: 60, number: 2).inferredTarget(),
            Target(width: 2266, height: 1488, hz: 60, hiDPI: false)
        )
        // A 3840x2160 native alias doubled by WindowServer exceeds the encoder's pixel budget.
        XCTAssertThrowsError(try Mode(w: 3840, h: 2160, pixelsW: 7680, pixelsH: 4320, refresh: 60, number: 7).inferredTarget())
        // Fractional scaling, unsupported refresh rate and odd pixels must fail closed.
        XCTAssertThrowsError(try Mode(w: 1000, h: 600, pixelsW: 3000, pixelsH: 1800, refresh: 60, number: 3).inferredTarget())
        XCTAssertThrowsError(try Mode(w: 1520, h: 952, pixelsW: 3040, pixelsH: 1904, refresh: 90, number: 4).inferredTarget())
        XCTAssertThrowsError(try Mode(w: 1921, h: 1080, pixelsW: 1921, pixelsH: 1080, refresh: 60, number: 5).inferredTarget())
    }

    func testReconfiguredLayoutPreservesPhysicalInvariants() throws {
        let panel = Screen(
            uuid: "panel-1", id: 3, x: 0, y: 0,
            mode: Mode(w: 1920, h: 1080, pixelsW: 1920, pixelsH: 1080, refresh: 60, number: 1),
            active: true, online: true, main: true, mirrored: false, mirrors: 0
        )
        let portraitMode = Mode(w: 744, h: 1133, pixelsW: 1488, pixelsH: 2266, refresh: 120, number: 2)
        let landscapeMode = Mode(w: 1133, h: 744, pixelsW: 2266, pixelsH: 1488, refresh: 120, number: 3)
        let portraitTarget = Target(width: 1488, height: 2266, hz: 120, hiDPI: true)
        let landscapeTarget = Target(width: 2266, height: 1488, hz: 120, hiDPI: true)

        let virtualPortrait = Screen(
            uuid: "virt-1", id: 7, x: 1920, y: 0,
            mode: portraitMode, active: true, online: true, main: false, mirrored: false, mirrors: 0
        )
        var record = Journal(original: [panel], virtualUUID: virtualPortrait.uuid)
        let owned = try record.plannedLayout([panel, virtualPortrait], adding: 7, target: portraitTarget, width: 1920)
        record.ownedLayout = owned
        let ownedPhysical = try XCTUnwrap(owned.first(where: { $0.uuid == panel.uuid }))

        let virtualLandscape = Screen(
            uuid: "virt-1", id: 7, x: 0, y: 0,
            mode: landscapeMode, active: true, online: true, main: true, mirrored: false, mirrors: 0
        )

        // A concurrent Jump takeover must prevent both replacement and rollback.
        XCTAssertTrue(record.canChangeMode(in: [ownedPhysical, virtualLandscape], id: 7))
        XCTAssertFalse(record.canChangeMode(in: [ownedPhysical, virtualLandscape], id: 9))
        XCTAssertFalse(record.canChangeMode(in: [virtualLandscape], id: 7))
        XCTAssertFalse(record.canChangeMode(in: [ownedPhysical, virtualLandscape, panel], id: 7))
        var takeover = virtualLandscape
        takeover.mirrors = 198
        takeover.mirrored = true
        XCTAssertFalse(record.canChangeMode(in: [ownedPhysical, takeover], id: 7))
        record.disconnectSession = "session"
        XCTAssertTrue(record.canChangeMode(in: [virtualLandscape], id: 7))
        record.disconnectSession = nil

        // Online physical panel: exact physical + updated virtual passes and updates ownedLayout cleanly.
        let updatedOnline = try record.reconfiguredLayout(
            [ownedPhysical, virtualLandscape], virtualID: 7, target: landscapeTarget, requiresRescue: false
        )
        XCTAssertEqual(updatedOnline, [ownedPhysical, virtualLandscape].sorted { $0.uuid < $1.uuid })
        record.ownedLayout = updatedOnline
        XCTAssertTrue(record.canUndo([ownedPhysical, virtualLandscape].sorted { $0.uuid < $1.uuid }))

        // Soft-disconnected physical panel: single virtual screen passes while preserving ownedPhysical.
        let updatedDisconnected = try record.reconfiguredLayout(
            [virtualLandscape], virtualID: 7, target: landscapeTarget, requiresRescue: true
        )
        XCTAssertEqual(updatedDisconnected, updatedOnline)

        // Replacement virtual display with new ID + UUID also succeeds while keeping ownedPhysical.
        let replacementVirtual = Screen(
            uuid: "virt-2", id: 9, x: 0, y: 0,
            mode: landscapeMode, active: true, online: true, main: true, mirrored: false, mirrors: 0
        )
        let updatedReplaced = try record.reconfiguredLayout(
            [replacementVirtual], virtualID: 9, virtualUUID: "virt-2", target: landscapeTarget, requiresRescue: true
        )
        XCTAssertEqual(updatedReplaced, [ownedPhysical, replacementVirtual].sorted { $0.uuid < $1.uuid })

        // Tampering with physical position/mode, mirroring, or virtual origin/main must fail closed.
        var shiftedPhysical = ownedPhysical
        shiftedPhysical.x = -1800
        XCTAssertThrowsError(try record.reconfiguredLayout(
            [shiftedPhysical, virtualLandscape], virtualID: 7, target: landscapeTarget, requiresRescue: false
        ))
        XCTAssertThrowsError(try record.reconfiguredLayout(
            [virtualLandscape], virtualID: 7, target: landscapeTarget, requiresRescue: false
        ))
        var movedVirtual = virtualLandscape
        movedVirtual.x = 10
        XCTAssertThrowsError(try record.reconfiguredLayout(
            [ownedPhysical, movedVirtual], virtualID: 7, target: landscapeTarget, requiresRescue: false
        ))
        var mirroredVirtual = virtualLandscape
        mirroredVirtual.mirrored = true
        XCTAssertThrowsError(try record.reconfiguredLayout(
            [ownedPhysical, mirroredVirtual], virtualID: 7, target: landscapeTarget, requiresRescue: false
        ))
    }

    func testSessionReconfigureRotateResizeSyncAndRollback() throws {
        let driver = DynamicDriver()
        let session = Session(driver)
        session.preferences = Preferences(fps: 120, hiDPI: true)
        var time: Double = 100
        session.clock = { time }
        session.alive = { _ in true }

        // Cannot reconfigure/rotate/sync before an active confirmed stream exists.
        XCTAssertEqual(session.handle(Request(op: .rotate, session: "local"), owner: 10, received: time).error, "not_streaming")
        XCTAssertEqual(session.handle(Request(op: .reconfigure, session: "gen-1", width: 2266, height: 1488), owner: 10, received: time).error, "stale_session")
        XCTAssertEqual(session.handle(Request(op: .sync, session: "gen-1"), owner: 10, received: time).error, "stale_session")

        // Prepare portrait 1488x2266 @ 120Hz.
        let prep = session.handle(Request(op: .prepare, session: "gen-1", width: 1488, height: 2266, fps: 120, client: "roth"), owner: 10, received: time)
        XCTAssertTrue(prep.ok)
        XCTAssertEqual(prep.display, 1)
        XCTAssertEqual(prep.width, 1488)
        XCTAssertEqual(prep.height, 2266)
        XCTAssertEqual(prep.generation, 1)

        // Unconfirmed lease rejects reconfigure/rotate.
        XCTAssertEqual(session.handle(Request(op: .reconfigure, session: "gen-1", width: 2266, height: 1488), owner: 10, received: time).error, "stale_session")
        XCTAssertEqual(session.handle(Request(op: .rotate, session: "local"), owner: 10, received: time).error, "not_streaming")

        // Confirm stream.
        let conf = session.handle(Request(op: .confirm, session: "gen-1", fps: 120), owner: 10, received: time)
        XCTAssertTrue(conf.ok)
        XCTAssertEqual(conf.generation, 1)

        // Client-driven reconfigure to landscape 2266x1488 succeeds and bumps modeGeneration.
        let reconf = session.handle(Request(op: .reconfigure, session: "gen-1", width: 2266, height: 1488), owner: 10, received: time)
        XCTAssertTrue(reconf.ok)
        XCTAssertEqual(reconf.display, 1)
        XCTAssertEqual(reconf.width, 2266)
        XCTAssertEqual(reconf.height, 1488)
        XCTAssertEqual(reconf.fps, 120)
        XCTAssertEqual(reconf.hiDPI, true)
        XCTAssertEqual(reconf.generation, 2)
        XCTAssertEqual(driver.reconfigures, 1)
        XCTAssertNil(session.preferences.clients["roth"])

        // Idempotent reconfigure does not call driver.reconfigure or bump generation.
        let noop = session.handle(Request(op: .reconfigure, session: "gen-1", width: 2266, height: 1488), owner: 10, received: time)
        XCTAssertTrue(noop.ok)
        XCTAssertEqual(noop.generation, 2)
        XCTAssertEqual(driver.reconfigures, 1)

        // Rotate swaps 2266x1488 back to 1488x2266, including hot-swap display ID change.
        driver.nextReconfigureDisplay = 42
        let rot = session.handle(Request(op: .rotate, session: "local"), owner: 99, received: time)
        XCTAssertTrue(rot.ok)
        XCTAssertEqual(rot.display, 42)
        XCTAssertEqual(rot.width, 1488)
        XCTAssertEqual(rot.height, 2266)
        XCTAssertEqual(rot.generation, 3)
        XCTAssertEqual(session.lease?.display, 42)
        XCTAssertNil(session.preferences.clients["roth"])

        // Local CLI resize to 2560x1440 works, and invalid dimensions fail without tearing down.
        let badResize = session.handle(Request(op: .resize, session: "local", width: 1921, height: 1080), owner: 99, received: time)
        XCTAssertFalse(badResize.ok)
        XCTAssertEqual(badResize.error, "unsupported_dimensions")
        XCTAssertEqual(session.state, "streaming")
        XCTAssertEqual(driver.restores, 0)

        let goodResize = session.handle(Request(op: .resize, session: "local", width: 2560, height: 1440), owner: 99, received: time)
        XCTAssertTrue(goodResize.ok)
        XCTAssertEqual(goodResize.width, 2560)
        XCTAssertEqual(goodResize.height, 1440)
        XCTAssertEqual(goodResize.generation, 4)

        // Driver failure during reconfigure keeps the active lease alive at its previous target.
        driver.failReconfigure = true
        let failed = session.handle(Request(op: .reconfigure, session: "gen-1", width: 1920, height: 1080), owner: 10, received: time)
        XCTAssertFalse(failed.ok)
        XCTAssertEqual(failed.error, "virtual_reconfigure")
        XCTAssertEqual(session.lease?.target, Target(width: 2560, height: 1440, hz: 120, hiDPI: true))
        XCTAssertNil(session.preferences.clients["roth"])
        XCTAssertEqual(driver.restores, 0)
        driver.failReconfigure = false

        // Sync with no external change succeeds without bumping generation.
        let syncSame = session.handle(Request(op: .sync, session: "gen-1"), owner: 10, received: time)
        XCTAssertTrue(syncSame.ok)
        XCTAssertEqual(syncSame.generation, 4)
        XCTAssertEqual(syncSame.width, 2560)

        // Sync adopting a verified external mode change bumps generation and updates lease target.
        driver.syncResult = Target(width: 1920, height: 1080, hz: 60, hiDPI: false)
        let syncChanged = session.handle(Request(op: .sync, session: "gen-1"), owner: 10, received: time)
        XCTAssertTrue(syncChanged.ok)
        XCTAssertEqual(syncChanged.generation, 5)
        XCTAssertEqual(syncChanged.width, 1920)
        XCTAssertEqual(syncChanged.height, 1080)
        XCTAssertEqual(syncChanged.fps, 60)
        XCTAssertEqual(syncChanged.hiDPI, false)

        // Sync fails closed when display verification fails.
        driver.failSync = true
        let syncBad = session.handle(Request(op: .sync, session: "gen-1"), owner: 10, received: time)
        XCTAssertFalse(syncBad.ok)
        XCTAssertEqual(syncBad.error, "display_changed")
        driver.failSync = false

        // Status reports active dimensions and generation.
        let status = session.handle(Request(op: .status, session: "local"), owner: 99, received: time)
        XCTAssertTrue(status.ok)
        XCTAssertEqual(status.display, 42)
        XCTAssertEqual(status.width, 1920)
        XCTAssertEqual(status.height, 1080)
        XCTAssertEqual(status.generation, 5)

        time += 1
        XCTAssertTrue(session.handle(Request(op: .restore, session: "gen-1"), owner: 10, received: time).ok)
    }

    /// @brief A system scale change survives a restart while each handshake supplies its own size.
    func testSystemScaleSurvivesRestartWithoutPinningClientDimensions() throws {
        let dir = URL(fileURLWithPath: "/tmp/sdb-mode-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = Paths(root: dir)
        let driver = DynamicDriver()
        let session = Session(driver)
        session.save = paths.writePreferences
        session.preferences = Preferences(disconnectPhysical: true, fps: 120)
        let owner = getpid()
        var prepare = Request(op: .prepare, session: "first", width: 1920, height: 1080, client: "Tablet")
        XCTAssertTrue(session.handle(prepare, owner: owner, received: now()).ok)
        XCTAssertTrue(session.handle(Request(op: .confirm, session: "first"), owner: owner, received: now()).ok)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.settings.path))
        driver.syncResult = Target(width: 1488, height: 2266, hz: 60, hiDPI: false)
        XCTAssertTrue(session.handle(Request(op: .sync, session: "first"), owner: owner, received: now()).ok)
        try session.end()

        let service = try Service(paths: paths, driver: DynamicDriver())
        try service.start()
        defer { try? service.stop() }
        let saved = service.preferences()
        XCTAssertTrue(saved.disconnectPhysical)
        XCTAssertEqual(saved.fps, 120)
        XCTAssertTrue(saved.hiDPI)
        XCTAssertEqual(saved.clients["Tablet"], Resolution(width: 0, height: 0, hiDPI: false, inheritResolution: true))
        prepare.session = "next"
        prepare.width = 1516
        prepare.height = 1904
        let restored = try paths.exchange(prepare)
        XCTAssertEqual(restored.width, 1516)
        XCTAssertEqual(restored.height, 1904)
        XCTAssertEqual(restored.hiDPI, false)
        XCTAssertEqual(restored.fps, 120)
        XCTAssertTrue(try paths.exchange(Request(op: .confirm, session: "next")).ok)
        try service.update(client: "Tablet", resolution: Resolution(width: 1488, height: 2266))
        XCTAssertEqual(try paths.exchange(Request(op: .status, session: "next")).hiDPI, true)
        XCTAssertTrue(try paths.exchange(Request(op: .restore, session: "next")).ok)
        prepare.session = "other"
        prepare.width = 1920
        prepare.height = 1080
        prepare.client = "Phone"
        let other = try paths.exchange(prepare)
        XCTAssertEqual(other.width, 1920)
        XCTAssertEqual(other.height, 1080)
        XCTAssertEqual(other.hiDPI, true)
    }

    /// @brief A pinned client keeps its selection across transient changes and can resume following immediately.
    func testFixedSizeIsOptInAndFollowUsesLastClientRequest() throws {
        let dir = URL(fileURLWithPath: "/tmp/sdb-fixed-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = Paths(root: dir)
        let driver = DynamicDriver()
        let pinned = Resolution(width: 1600, height: 1002, hiDPI: false)
        try paths.writePreferences(Preferences(fps: 120, clients: ["Tablet": pinned]))
        let service = try Service(paths: paths, driver: driver)
        try service.start()
        defer { try? service.stop() }
        let request = Request(op: .prepare, session: "one", width: 1517, height: 1904, client: "Tablet")
        XCTAssertEqual(try paths.exchange(request).width, 1600)
        XCTAssertTrue(try paths.exchange(Request(op: .confirm, session: "one")).ok)
        let follow = Resolution(width: 0, height: 0, hiDPI: false)
        try service.update(client: "Tablet", resolution: follow)
        XCTAssertEqual(driver.currentTarget, Target(width: 1516, height: 1904, hz: 120, hiDPI: false))
        try service.update(client: "Tablet", resolution: pinned)
        let change = Request(op: .reconfigure, session: "one", width: 2266, height: 1489)
        XCTAssertEqual(try paths.exchange(change).width, 1600)
        XCTAssertEqual(driver.reconfigures, 2)
        _ = try paths.control("rotate")
        XCTAssertEqual(driver.currentTarget?.width, 1002)
        XCTAssertEqual(try paths.readPreferences().clients["Tablet"], pinned)
        try service.update(client: "Other", resolution: pinned)
        XCTAssertEqual(driver.currentTarget?.width, 1002)
        try service.update(client: "Tablet", resolution: follow)
        XCTAssertEqual(driver.currentTarget, Target(width: 2266, height: 1488, hz: 120, hiDPI: false))
        XCTAssertEqual(try paths.readPreferences().clients["Tablet"], follow)
    }

    /// @brief Learning a scale must not freeze a global size or bypass a future global override.
    func testScaleOnlyProfileTracksGlobalPolicyAndRoundTrips() throws {
        let session = Session(DynamicDriver())
        session.preferences = Preferences(width: 1920, height: 1080)
        let owner = getpid()
        let request = Request(op: .prepare, session: "one", width: 1516, height: 1904, client: "Tablet")
        XCTAssertTrue(session.handle(request, owner: owner, received: now()).ok)
        XCTAssertTrue(session.handle(Request(op: .confirm, session: "one"), owner: owner, received: now()).ok)
        let resize = Request(op: .resize, session: "local", width: 1002, height: 1600, hiDPI: false)
        XCTAssertTrue(session.handle(resize, owner: owner, received: now()).ok)
        let data = try JSONEncoder().encode(session.preferences.displayConfig)
        var saved = try Preferences(config: JSONDecoder().decode(DisplayConfig.self, from: data))
        XCTAssertEqual(saved, session.preferences)
        XCTAssertEqual(try saved.resolve(request), Target(width: 1920, height: 1080, hiDPI: false))
        saved.width = 0
        saved.height = 0
        XCTAssertEqual(try saved.resolve(request), Target(width: 1516, height: 1904, hiDPI: false))
        XCTAssertThrowsError(try saved.update(client: "Tablet", resolution:
            Resolution(width: 1600, height: 1002, inheritResolution: true)))
    }

    /// @brief Size-only requests, rotation and resize never produce stored dimensions for new clients.
    func testTemporarySizeNeverPinsNextConnection() throws {
        for name in ["", "Tablet"] {
            let session = Session(DynamicDriver())
            let owner = getpid()
            session.save = { _ in XCTFail("A size change must not persist a profile") }
            let prepare = Request(op: .prepare, session: "one", width: 1600, height: 1002, client: name)
            XCTAssertTrue(session.handle(prepare, owner: owner, received: now()).ok)
            XCTAssertTrue(session.handle(Request(op: .confirm, session: "one"), owner: owner, received: now()).ok)
            for change in [Request(op: .rotate, session: "local"),
                           Request(op: .resize, session: "local", width: 800, height: 1278),
                           Request(op: .reconfigure, session: "one", width: 2560, height: 1440)] {
                XCTAssertTrue(session.handle(change, owner: owner, received: now()).ok)
            }
            try session.end()
            let next = Request(op: .prepare, session: "two", width: 1516, height: 1904, client: name)
            let reply = session.handle(next, owner: owner, received: now())
            XCTAssertEqual(reply.width, 1516)
            XCTAssertEqual(reply.height, 1904)
            XCTAssertEqual(session.preferences, Preferences())
        }
    }

    /// @brief Explicit follow-client dimensions survive dynamic changes while tracking scale separately.
    func testFollowClientEntryRetainsDynamicDimensionsAndCanOverrideScale() throws {
        let session = Session(DynamicDriver())
        let owner = getpid()
        session.preferences = Preferences(width: 2560, height: 1440,
            clients: ["Tablet": Resolution(width: 0, height: 0)])
        var saves = 0
        session.save = { _ in saves += 1 }
        var request = Request(op: .prepare, session: "one", width: 1920, height: 1080, client: "Tablet")
        XCTAssertTrue(session.handle(request, owner: owner, received: now()).ok)
        XCTAssertTrue(session.handle(Request(op: .confirm, session: "one"), owner: owner, received: now()).ok)
        XCTAssertTrue(session.handle(Request(op: .rotate, session: "local"), owner: owner, received: now()).ok)
        XCTAssertEqual(saves, 0)
        let change = Request(op: .reconfigure, session: "one", hiDPI: false)
        XCTAssertTrue(session.handle(change, owner: owner, received: now()).ok)
        XCTAssertTrue(session.handle(change, owner: owner, received: now()).ok)
        XCTAssertEqual(saves, 1)
        try session.end()
        request.session = "two"
        request.width = 1280
        request.height = 720
        let next = session.handle(request, owner: owner, received: now())
        XCTAssertEqual(next.width, 1280)
        XCTAssertEqual(next.height, 720)
        XCTAssertEqual(next.hiDPI, false)
    }

    /// @brief Keep capture synchronized on a failed save and allow an anonymous client to retry.
    func testAnonymousResizeKeepsLiveModeOnSaveFailure() throws {
        let session = Session(DynamicDriver())
        let owner = getpid()
        session.save = { _ in throw Failure("local_io_failed") }
        XCTAssertTrue(session.handle(Request(op: .prepare, session: "one"), owner: owner, received: now()).ok)
        XCTAssertTrue(session.handle(Request(op: .confirm, session: "one"), owner: owner, received: now()).ok)
        let resize = Request(op: .resize, session: "local", width: 1920, height: 1080, hiDPI: false)
        let reply = session.handle(resize, owner: owner, received: now())
        XCTAssertTrue(reply.ok)
        XCTAssertEqual(reply.warning, "mode_save_failed")
        XCTAssertEqual(session.lease?.target, Target(width: 1920, height: 1080, hiDPI: false))
        XCTAssertEqual(session.preferences, Preferences())
        session.save = { _ in }
        XCTAssertNil(session.handle(resize, owner: owner, received: now()).warning)
        XCTAssertEqual(session.preferences, Preferences(hiDPI: false))
    }

    /// @brief An unrepresentable pairing name must never turn a resize into a global preference.
    func testInvalidPairingNameCannotChangeGlobalMode() throws {
        let session = Session(DynamicDriver())
        let owner = getpid()
        session.save = { _ in XCTFail("Invalid name must not persist a mode") }
        XCTAssertTrue(session.handle(Request(op: .prepare, session: "one", client: "", rememberMode: false),
                                     owner: owner, received: now()).ok)
        XCTAssertTrue(session.handle(Request(op: .confirm, session: "one"), owner: owner, received: now()).ok)
        XCTAssertTrue(session.handle(Request(op: .rotate, session: "local"), owner: owner, received: now()).ok)
        XCTAssertEqual(session.preferences, Preferences())
    }

    /// @brief A rejected live mode must never become the next startup mode.
    func testRejectedPreferenceKeepsVerifiedModeOnDiskAndInMemory() throws {
        let dir = URL(fileURLWithPath: "/tmp/sdb-reject-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = Paths(root: dir)
        let driver = DynamicDriver()
        let saved = Preferences(clients: ["Tablet": Resolution(width: 1920, height: 1080, hiDPI: false)])
        try paths.writePreferences(saved)
        let service = try Service(paths: paths, driver: driver)
        try service.start()
        defer { try? service.stop() }
        let request = Request(op: .prepare, session: "one", width: 1280, height: 720, client: "Tablet")
        XCTAssertTrue(try paths.exchange(request).ok)
        XCTAssertTrue(try paths.exchange(Request(op: .confirm, session: "one")).ok)
        driver.failReconfigure = true
        let bad = Target(width: 1600, height: 1002, hiDPI: true)
        var update = saved
        try update.update(client: "Tablet", target: bad)
        XCTAssertThrowsError(try service.replacePreferences(update))
        XCTAssertThrowsError(try service.update(client: "Tablet", resolution: update.clients["Tablet"]))
        XCTAssertThrowsError(try service.update(client: "Tablet", target: bad))
        XCTAssertEqual(driver.reconfigures, 3)
        XCTAssertEqual(driver.currentTarget, try saved.resolve(request))
        XCTAssertEqual(service.preferences(), saved)
        XCTAssertEqual(try paths.readPreferences(), saved)
        XCTAssertTrue(try paths.exchange(Request(op: .restore, session: "one")).ok)
        var next = request
        next.session = "two"
        let reply = try paths.exchange(next)
        XCTAssertEqual(reply.width, 1920)
        XCTAssertEqual(reply.hiDPI, false)
    }

    /// @brief A failed atomic settings write restores the last verified mode on the current lease.
    func testPreferenceWriteFailureRollsBackLiveMode() throws {
        let dir = URL(fileURLWithPath: "/tmp/sdb-save-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = Paths(root: dir)
        let driver = DynamicDriver()
        let service = try Service(paths: paths, driver: driver)
        try service.start()
        defer { try? service.stop() }
        let request = Request(op: .prepare, session: "one", width: 1920, height: 1080, client: "Tablet")
        XCTAssertTrue(try paths.exchange(request).ok)
        XCTAssertTrue(try paths.exchange(Request(op: .confirm, session: "one")).ok)
        // An existing directory cannot be atomically replaced by a preferences file.
        try FileManager.default.createDirectory(at: paths.settings, withIntermediateDirectories: false)
        XCTAssertThrowsError(try service.update(client: "Tablet", target: Target(width: 2560, height: 1440)))
        XCTAssertEqual(driver.reconfigures, 2)
        XCTAssertEqual(driver.currentTarget, Target(width: 1920, height: 1080))
        XCTAssertEqual(service.preferences(), Preferences())
        let status = try paths.exchange(Request(op: .status, session: "local"))
        XCTAssertEqual(status.state, "streaming")
        XCTAssertEqual(status.width, 1920)
    }

    /// @brief A single CLI request changes both size and scale without pinning future requests.
    func testLocalResizeScaleSelection() {
        XCTAssertEqual(Paths.resizeSelection(["3840x2160", "--hidpi"]), Resolution(width: 3840, height: 2160, hiDPI: true))
        XCTAssertEqual(Paths.resizeSelection(["1920X1080", "--no-hidpi"]), Resolution(width: 1920, height: 1080, hiDPI: false))
        XCTAssertEqual(Paths.resizeSelection(["2560x1440"]), Resolution(width: 2560, height: 1440))
        for invalid in [[], ["0x0"], ["1921x1080"], ["2x"], ["1920x1080", "--wrong"],
                        ["1920x1080", "--hidpi", "--no-hidpi"]] {
            XCTAssertNil(Paths.resizeSelection(invalid))
        }
    }

    func testServiceLivePreferenceSyncAndSocketRotateResize() throws {
        let dir = URL(fileURLWithPath: "/tmp/sdb-dyn-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = Paths(root: dir)
        let driver = DynamicDriver()
        let service = try Service(paths: paths, driver: driver)
        try service.start()
        defer { try? service.stop() }

        // Start a confirmed follow-client stream at 1488x2266 @ 60Hz 2x HiDPI.
        let prep = try paths.exchange(Request(op: .prepare, session: "s1", width: 1488, height: 2266, fps: 60, client: "roth"))
        XCTAssertTrue(prep.ok)
        XCTAssertEqual(prep.width, 1488)
        XCTAssertEqual(prep.height, 2266)
        XCTAssertTrue(try paths.exchange(Request(op: .confirm, session: "s1", fps: 60)).ok)

        // Toggling HiDPI and FPS while remaining in follow-client (0x0) keeps 1488x2266 and applies live!
        _ = try service.replacePreferences(Preferences(paused: false, disconnectPhysical: false, width: 0, height: 0, fps: 120, hiDPI: false, clients: [:]))
        XCTAssertEqual(driver.currentTarget, Target(width: 1488, height: 2266, hz: 120, hiDPI: false))
        XCTAssertEqual(driver.reconfigures, 1)

        // Setting a per-client override for the active client applies live!
        try service.update(client: "roth", resolution: Resolution(width: 2266, height: 1488))
        XCTAssertEqual(driver.currentTarget, Target(width: 2266, height: 1488, hz: 120, hiDPI: false))
        XCTAssertEqual(driver.reconfigures, 2)

        // Socket CLI rotate swaps back to 1488x2266.
        let rotatedJSON = try paths.control("rotate")
        XCTAssertTrue(rotatedJSON.contains("\"width\":1488"))
        XCTAssertTrue(rotatedJSON.contains("\"height\":2266"))

        // Socket CLI resize switches to 2560x1600.
        let resizedJSON = try paths.resize(width: 2560, height: 1600)
        XCTAssertTrue(resizedJSON.contains("\"width\":2560"))
        XCTAssertTrue(resizedJSON.contains("\"height\":1600"))

        // Pausing via replacePreferences does not reconfigure or kill the active stream.
        let beforeCount = driver.reconfigures
        _ = try service.replacePreferences(Preferences(paused: true, disconnectPhysical: false, width: 1920, height: 1080, fps: 60, hiDPI: true, clients: [:]))
        XCTAssertEqual(driver.reconfigures, beforeCount)
        XCTAssertEqual(driver.currentTarget, Target(width: 2560, height: 1600, hz: 120, hiDPI: false))

        XCTAssertTrue(try paths.exchange(Request(op: .restore, session: "s1")).ok)
    }
}
