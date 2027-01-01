import XCTest
import DisplayNative
@testable import BridgeCore

private final class Fake: OutputDriver {
    var allocations = 0
    var reconfigures = 0
    var restores = 0
    var healthy = true
    var fail = false
    var failReconfigure = false
    var failRestore = false
    var syncedTarget: Target?
    func prepare(_ target: Target, disconnectPhysical: Bool, deadline: Double) throws -> UInt32 {
        allocations += 1
        if fail { throw Failure("probe_failed") }
        return UInt32(allocations)
    }
    func reconfigure(_ target: Target, from previous: Target, deadline: Double) throws -> UInt32 {
        reconfigures += 1
        if failReconfigure { throw Failure("virtual_reconfigure") }
        return UInt32(max(1, allocations))
    }
    func syncMode(_ id: UInt32, current target: Target) throws -> Target? {
        if !healthy { throw Failure("display_changed") }
        return syncedTarget
    }
    func check(_ id: UInt32, _ target: Target) -> Bool { healthy }
    func restore() throws {
        restores += 1
        if failRestore { throw Failure("no_recovery_output") }
    }
}

final class LeaseTests: XCTestCase {
    private var driver: Fake!
    private var session: Session!
    private var time: Double = 10

    override func setUp() {
        driver = Fake()
        session = Session(driver)
        session.clock = { [unowned self] in self.time }
        session.alive = { _ in true }
    }

    @discardableResult private func call(_ op: BridgeCore.Operation, _ token: String = "generation-1", pid: pid_t = 10) -> Reply {
        session.handle(Request(op: op, session: token), owner: pid, received: time)
    }

    func testLeaseIsReusableAndOldCallbacksAreHarmless() {
        XCTAssertEqual(call(.prepare).display, 1)
        XCTAssertEqual(call(.prepare).display, 1)
        XCTAssertEqual(call(.confirm, pid: 20).error, "stale_session")
        XCTAssertEqual(call(.confirm).display, 1)
        XCTAssertEqual(call(.confirm).display, 1)
        XCTAssertEqual(call(.prepare, "x").error, "busy")
        XCTAssertTrue(call(.restore, pid: 11).ok)
        XCTAssertEqual(call(.status).state, "streaming")
        XCTAssertTrue(call(.restore).ok)
        XCTAssertTrue(call(.restore).ok)
        XCTAssertEqual(driver.restores, 1)
        XCTAssertEqual(call(.prepare, "generation-2").display, 2)
        XCTAssertTrue(call(.restore).ok)
        XCTAssertEqual(call(.prepare).error, "stale_session")
        XCTAssertEqual(call(.status).display, 2)
        XCTAssertEqual(driver.allocations, 2)
    }

    func testJoiningClientCannotReleaseAnExistingStream() throws {
        XCTAssertEqual(call(.prepare).display, 1)
        XCTAssertEqual(call(.confirm).display, 1)
        driver.healthy = false
        XCTAssertEqual(call(.confirm).error, "display_changed")
        XCTAssertEqual(session.state, "streaming")
        XCTAssertEqual(driver.restores, 0)
        XCTAssertTrue(call(.restore).ok)
        XCTAssertEqual(driver.restores, 1)
    }

    func testFirstConfirmationFailureReleasesTheDisplay() {
        XCTAssertEqual(call(.prepare).display, 1)
        driver.healthy = false
        XCTAssertEqual(call(.confirm).error, "display_changed")
        XCTAssertEqual(session.state, "idle")
        XCTAssertEqual(driver.restores, 1)
    }

    func testEarlyReleaseRetainsIdentityAcrossRetriesOnlyInThisProcess() throws {
        let output = Screen(uuid: "output", id: 7, x: 0, y: 0,
            mode: Mode(w: 1520, h: 952, pixelsW: 3040, pixelsH: 1904, refresh: 60, number: 2),
            active: true, online: true, main: true, mirrored: false, mirrors: 0)
        var record = Journal(original: [], attachingID: output.id)
        // No UUID yet. After releasing the native object, both the timed-out
        // attempt and the next attempt must still see the pending output.
        for screens in [[output], [output], []] {
            XCTAssertEqual(screens.contains(where: record.owns), !screens.isEmpty)
        }
        let recovered = try JSONDecoder().decode(Journal.self, from: JSONEncoder().encode(record))
        XCTAssertNil(recovered.attachingID)
        XCTAssertFalse(recovered.owns(output))
        record.virtualUUID = "different"
        XCTAssertFalse(record.owns(output))
    }

    func testRememberedLayoutMustMatchExactly() throws {
        let panel = Screen(uuid: "a", id: 3, x: 0, y: 0,
            mode: Mode(w: 1920, h: 1080, pixelsW: 1920, pixelsH: 1080, refresh: 50, number: 48),
            active: true, online: true, main: true, mirrored: false, mirrors: 0)
        let output = Screen(uuid: "b", id: 7, x: 1920, y: 0,
            mode: Mode(w: 1520, h: 952, pixelsW: 3040, pixelsH: 1904, refresh: 60, number: 2),
            active: true, online: true, main: false, mirrored: false, mirrors: 0)
        var record = Journal(original: [panel], virtualUUID: output.uuid)
        func plan(_ current: [Screen]) throws -> [Screen] {
            try record.plannedLayout(current, adding: 7, target: Target(), width: 1920)
        }
        let planned = try plan([panel, output])
        XCTAssertEqual(planned.map { $0.x }, [-1920, 0])
        XCTAssertEqual(planned.map { $0.main }, [false, true])
        XCTAssertEqual(try plan(planned), planned)
        record.ownedLayout = planned
        XCTAssertTrue(record.canUndo(planned))
        XCTAssertEqual(record.original, [panel])
        XCTAssertThrowsError(try plan(planned + [output]))
        XCTAssertThrowsError(try plan([output]))
        for change: (inout [Screen]) -> Void in [
            { $0[0].uuid = "other" }, { $0[0].id = 4 }, { $0[0].mode = output.mode },
            { $0[0].x = -1800 }, { $0[0].y = 12 }, { $0[0].mirrored = true },
            { $0[1].uuid = "other" }, { $0[1].active = false }, { $0[1].mode = panel.mode }
        ] {
            var changed = planned
            change(&changed)
            XCTAssertThrowsError(try plan(changed))
            XCTAssertFalse(record.canUndo(changed))
        }
    }

    func testLongApplicationSetupDoesNotExpireTheDisplay() throws {
        XCTAssertEqual(call(.prepare).display, 1)
        time += 31
        try session.reap()
        XCTAssertEqual(call(.confirm).display, 1)
        XCTAssertEqual(driver.restores, 0)
        XCTAssertTrue(call(.restore).ok)
    }

    func testProcessDeathAndTimeouts() throws {
        call(.prepare)
        call(.confirm)
        time += 1000
        try session.reap()
        XCTAssertEqual(session.state, "streaming")
        session.alive = { _ in false }
        try session.reap()
        XCTAssertEqual(session.state, "idle")
        XCTAssertEqual(driver.restores, 1)
        XCTAssertEqual(call(.prepare, "dead").error, "expired")
        session.alive = { _ in true }
        let old = Request(op: .prepare, session: "too_old")
        XCTAssertEqual(session.handle(old, owner: 10, received: 0).error, "expired")
        XCTAssertEqual(driver.allocations, 1)
    }

    func testPendingRestoreIsNotAcknowledgedUntilItSucceeds() {
        XCTAssertEqual(call(.prepare).display, 1)
        driver.failRestore = true
        XCTAssertFalse(call(.restore).ok)
        XCTAssertFalse(call(.restore).ok)
        XCTAssertEqual(session.state, "restore_pending")
        driver.failRestore = false
        XCTAssertTrue(call(.restore).ok)
        XCTAssertEqual(session.state, "idle")
        XCTAssertEqual(driver.restores, 3)
    }

    /// @brief Preserve the initial cause when its rollback also fails, then retry recovery.
    func testPrepareReportsOriginalAndRecoveryFailures() throws {
        driver.fail = true
        driver.failRestore = true
        XCTAssertEqual(call(.prepare).error, "probe_failed:rollback:no_recovery_output")
        XCTAssertEqual(session.state, "restore_pending")
        XCTAssertEqual(call(.restore).error, "no_recovery_output")
        XCTAssertEqual(call(.status).warning, "probe_failed:rollback:no_recovery_output")
        driver.failRestore = false
        try session.reap()
        XCTAssertEqual(session.state, "idle")
        XCTAssertNil(session.lastFailure)
    }

    /// @brief Publish rejected handshakes to the menu even before a subsequent restore is sent.
    func testFailedPrepareUpdatesMenu() throws {
        let dir = URL(fileURLWithPath: "/tmp/sdb-notice-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = Paths(root: dir)
        let server = try Service(paths: paths, driver: driver)
        let notice = expectation(description: "menu failure")
        server.onChange = { message in
            if message.contains("invalid_stream_fps") { notice.fulfill() }
        }
        try server.start()
        defer { try? server.stop() }
        let bad = Request(op: .prepare, session: "bad", width: 1920, height: 1080, fps: -2)
        XCTAssertEqual(try paths.exchange(bad).error, "invalid_stream_fps")
        wait(for: [notice], timeout: 2)
    }

    func testRollbackAndRecoveryInterlock() throws {
        driver.fail = true
        XCTAssertFalse(call(.prepare).ok)
        XCTAssertEqual(driver.restores, 1)
        driver.fail = false
        driver.healthy = false
        XCTAssertEqual(call(.prepare).error, "verification_failed")
        driver.healthy = true
        call(.prepare)
        driver.healthy = false
        XCTAssertEqual(call(.confirm).error, "display_changed")
        driver.healthy = true
        call(.prepare, "two")
        driver.failRestore = true
        XCTAssertFalse(call(.restore, "two").ok)
        XCTAssertEqual(session.state, "restore_pending")
        XCTAssertFalse(call(.prepare, "three").ok)
        driver.failRestore = false
        try session.reap()
        XCTAssertEqual(session.state, "idle")
        XCTAssertTrue(call(.prepare, "three").ok)
    }

    func testPauseSleepAndInvalidCommands() {
        call(.prepare)
        XCTAssertEqual(call(.pause).state, "paused")
        XCTAssertFalse(call(.prepare, "next").ok)
        XCTAssertTrue(call(.unpause).ok)
        session.suspended = true
        XCTAssertEqual(call(.prepare, "sleep").error, "sleeping")
        session.suspended = false
        for token in ["", String(repeating: "a", count: 65), "\n", "../host"] {
            XCTAssertEqual(call(.prepare, token).error, "bad_identifier")
        }
        XCTAssertEqual(session.handle(Request(v: 9, op: .prepare, session: "a"), owner: 1, received: time).error, "protocol_version")
        XCTAssertEqual(driver.allocations, 1)
    }

    func testRequestBoundariesAndClientPreferences() throws {
        var p = Preferences()
        var r = Request(op: .prepare, session: "a")
        XCTAssertEqual(try p.resolve(r), Target())
        for fps in [0, 30, 60, 90, 120, 144, 60000, 59940] {
            r.fps = fps
            XCTAssertEqual(try p.resolve(r).hz, 60)
        }
        for fps in [1001, -1, 1, Int.max] {
            r.fps = fps
            XCTAssertThrowsError(try p.resolve(r))
        }
        r.fps = 60
        r.hdr = true
        XCTAssertThrowsError(try p.resolve(r))
        r.hdr = false
        r.height = 1904
        for width in [nil, -1, 639, 100000, Int.max] {
            r.width = width
            XCTAssertThrowsError(try p.resolve(r))
        }
        r.width = 3040
        try p.update(client: "Tablet", target: Target(width: 1920, height: 1080))
        r.client = "Tablet"
        XCTAssertEqual(try p.resolve(r).width, 1920)
        r.client = "Other"
        XCTAssertEqual(try p.resolve(r).width, 3040)
        r.client = "bad\nname"
        XCTAssertThrowsError(try p.resolve(r))
    }

    func testJoiningClientMustPassPolicyWithoutChangingTheSharedMode() {
        XCTAssertEqual(call(.prepare).display, 1)
        XCTAssertEqual(call(.confirm).display, 1)
        var join = Request(op: .prepare, session: "generation-1", width: 1920, height: 1080, fps: 120)
        XCTAssertEqual(session.handle(join, owner: 10, received: time).display, 1)
        join.fps = 60
        join.hdr = true
        XCTAssertEqual(session.handle(join, owner: 10, received: time).error, "only_sdr_supported")
        join.hdr = false
        XCTAssertEqual(session.handle(join, owner: 10, received: time).display, 1)
        XCTAssertEqual(session.lease?.target, Target())
        XCTAssertEqual(driver.allocations, 1)
        XCTAssertEqual(driver.restores, 0)
    }

    func testOnlyHostCanManageLeases() {
        for op in Operation.allCases {
            XCTAssertTrue(op.allowed(from: getpid()))
            XCTAssertEqual(op.allowed(from: getppid()), [.resize, .rotate, .status, .recover, .pause, .unpause].contains(op))
        }
    }

    /// @brief Startup waits only for transient lock owners and fails when another instance stays active.
    func testLockWaitDuringRestart() throws {
        let dir = URL(fileURLWithPath: "/tmp/sdb-lock-" + UUID().uuidString)
        let paths = Paths(root: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let previous = try ExclusiveLock(paths)
        XCTAssertThrowsError(try ExclusiveLock(paths, timeout: 0.03)) {
            XCTAssertEqual($0 as? Failure, Failure("already_running"))
        }
        let fd = previous.fd
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
            _ = flock(fd, LOCK_UN)
        }
        try withExtendedLifetime(previous) {
            let replacement = try ExclusiveLock(paths, timeout: 1)
            try withExtendedLifetime(replacement) {
                XCTAssertThrowsError(try ExclusiveLock(paths))
            }
        }
    }

    func testPrivateSocketAndFraming() throws {
        let dir = URL(fileURLWithPath: "/tmp/sdb-" + UUID().uuidString)
        let paths = Paths(root: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = try Service(paths: paths, driver: driver)
        XCTAssertThrowsError(try ExclusiveLock(paths))
        try server.start()
        defer { try? server.stop() }
        var st = stat()
        XCTAssertEqual(lstat(paths.socket, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        XCTAssertEqual(st.st_uid, getuid())
        let req = Request(op: .prepare, session: "x", width: 3040, height: 1904, fps: 60)
        XCTAssertEqual(try paths.exchange(req).display, 1)
        XCTAssertTrue(try paths.exchange(Request(op: .confirm, session: "x")).ok)
        XCTAssertEqual(try paths.exchange(Request(op: .status, session: "x")).state, "streaming")
        XCTAssertTrue(try paths.exchange(Request(op: .restore, session: "x")).ok)
        for line in ["{}\n", "X\n{}\n", String(repeating: " ", count: 4096)] {
            let fd = SDBConnect(paths.socket)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { close(fd) }
            let data = Data(line.utf8)
            XCTAssertTrue(data.withUnsafeBytes { SDBWrite(fd, $0.baseAddress!, $0.count, 500) })
            var bytes = [UInt8](repeating: 0, count: 4096)
            let n = SDBReadLine(fd, &bytes, bytes.count, 1100)
            XCTAssertGreaterThan(n, 0)
            let reply = try JSONDecoder().decode(Reply.self, from: Data(bytes.prefix(max(0, n))))
            XCTAssertFalse(reply.ok)
        }
        XCTAssertTrue(try paths.control("pause").contains("paused"))
        XCTAssertTrue(try paths.readPreferences().paused)
    }

    func testRejectUnsafeDirectoryAndSymlink() throws {
        let dir = URL(fileURLWithPath: "/tmp/sdb-" + UUID().uuidString)
        let link = dir.appendingPathExtension("link")
        defer { unlink(link.path); rmdir(dir.path) }
        let paths = Paths(root: dir)
        try paths.ensure()
        XCTAssertEqual(symlink(dir.path, link.path), 0)
        XCTAssertThrowsError(try Paths(root: link).ensure())
        XCTAssertEqual(chmod(dir.path, 0o755), 0)
        XCTAssertThrowsError(try paths.ensure())
    }

    /// @brief A pending startup restore keeps management available and gates new capture.
    func testStartupRestoreCanBeRetriedOverTheSocket() throws {
        let dir = URL(fileURLWithPath: "/tmp/sdb-start-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = Paths(root: dir)
        driver.failRestore = true
        let server = try Service(paths: paths, driver: driver)
        try server.start()
        defer { try? server.stop() }
        let status = Request(op: .status, session: "local")
        let prepare = Request(op: .prepare, session: "test")
        XCTAssertEqual(try paths.exchange(status).state, "restore_pending")
        XCTAssertFalse(try paths.exchange(prepare).ok)
        XCTAssertEqual(driver.allocations, 0)
        XCTAssertThrowsError(try paths.control("recover"))
        driver.failRestore = false
        XCTAssertTrue(try paths.exchange(Request(op: .recover, session: "local")).ok)
        XCTAssertEqual(try paths.exchange(status).state, "idle")
        XCTAssertTrue(try paths.exchange(prepare).ok)
    }

    func testFailedStopStillAcceptsRecovery() throws {
        let dir = URL(fileURLWithPath: "/tmp/sdb-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = Paths(root: dir)
        let server = try Service(paths: paths, driver: driver)
        try server.start()
        XCTAssertTrue(try paths.exchange(Request(op: .prepare, session: "active")).ok)
        driver.failRestore = true
        XCTAssertThrowsError(try server.stop())
        XCTAssertTrue(try paths.control("status").contains("restore_pending"))
        driver.failRestore = false
        XCTAssertTrue(try paths.control("recover").contains("idle"))
        try server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.socket))
    }

    func testPauseRejectsAutoReconnectUntilResumed() throws {
        call(.prepare)
        call(.confirm)
        XCTAssertEqual(call(.pause).state, "paused")
        XCTAssertEqual(driver.restores, 1)
        XCTAssertEqual(call(.prepare, "next").error, "paused")
        XCTAssertEqual(call(.unpause).state, "idle")
        XCTAssertEqual(call(.prepare, "next").display, 2)
        XCTAssertTrue(call(.restore).ok)
        XCTAssertEqual(call(.status).display, 2)
    }
}
