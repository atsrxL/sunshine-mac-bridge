import Foundation
import XCTest
@testable import BridgeCore

/// @brief Simulate both takeover directions without disconnecting a real viewer.
final class JumpDesktopTests: XCTestCase {
    private final class Driver: OutputDriver {
        var prepares = 0
        var restores = 0
        func prepare(_ target: Target, disconnectPhysical: Bool, deadline: Double) throws -> UInt32 {
            prepares += 1
            return 7
        }
        func check(_ id: UInt32, _ target: Target) -> Bool { id == 7 }
        func restore() throws { restores += 1 }
        func reconfigure(_ target: Target, from previous: Target, deadline: Double) throws -> UInt32 { 7 }
        func syncMode(_ id: UInt32, current target: Target) throws -> Target? { nil }
    }

    private var driver: Driver!
    private var session: Session!
    private var agent: pid_t = 0
    private var time: Double = 10
    private var online = true
    private var requests: [pid_t] = []
    private var stops: [String] = []

    override func setUp() {
        driver = Driver()
        session = Session(driver)
        session.clock = { [unowned self] in self.time }
        session.jump = JumpDesktop(viewers: { [unowned self] in
            JumpViewers(agent: self.agent, proxies: self.agent > 0 ? [self.agent] : [])
        }, disconnect: { [unowned self] viewers, _ in
            self.requests.append(viewers.agent)
            self.agent = 0
        }, prepareReadback: { { [unowned self] in self.online } }, clock: session.clock, wait: { [unowned self] in self.time += 0.1 })
        session.onJumpTakeover = { [unowned self] in self.stops.append($0) }
    }

    private func send(_ op: BridgeCore.Operation, session id: String = "first") -> Reply {
        session.handle(Request(op: op, session: id), owner: getpid(), received: time)
    }

    /// @brief Query only host permissions on status, even with Jump takeover disabled.
    func testStatusReportsHostPermissionsWithoutPromptingOnHandshake() throws {
        session.preferences.jumpExclusive = false
        XCTAssertNil(send(.status).screenCaptureAllowed)
        var probes = 0
        session.permissions = {
            probes += 1
            return (true, false)
        }
        XCTAssertTrue(send(.prepare).ok)
        XCTAssertTrue(send(.confirm).ok)
        XCTAssertEqual(probes, 0)
        let reply = try JSONDecoder().decode(Reply.self, from: JSONEncoder().encode(send(.status)))
        XCTAssertEqual(reply.screenCaptureAllowed, true)
        XCTAssertEqual(reply.accessibilityAllowed, false)
        XCTAssertEqual(probes, 1)
    }

    /// @brief Only a validated new prepare can displace an existing Jump connection.
    func testNewSunshineSessionDisconnectsJumpOnce() {
        agent = 55
        XCTAssertEqual(send(.status).jumpExclusive, true)
        XCTAssertEqual(send(.status).jumpSession, true)
        session.preferences.paused = true
        XCTAssertEqual(send(.prepare).error, "paused")
        session.preferences.paused = false
        let bad = Request(op: .prepare, session: "bad", width: 123, height: 720)
        XCTAssertFalse(session.handle(bad, owner: getpid(), received: time).ok)
        XCTAssertEqual(requests, [])
        XCTAssertTrue(send(.prepare).ok)
        XCTAssertTrue(send(.confirm).ok)
        XCTAssertTrue(send(.prepare).ok)
        XCTAssertEqual(requests, [55])
        XCTAssertEqual(driver.prepares, 1)
        XCTAssertEqual(stops, [])
    }

    /// @brief The menu agent may outlive a viewer, so recheck the proxy before disconnecting.
    func testJumpReconnectDuringPreflightWins() {
        agent = 55
        session.jump?.prepareReadback = { [unowned self] in
            self.agent = 77
            return { true }
        }
        XCTAssertEqual(send(.prepare).error, "jump_session_changed")
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(driver.prepares, 0)
    }

    /// @brief One viewer may leave before another, but no replacement or new proxy may be targeted.
    func testConcurrentViewerSnapshot() {
        let first = JumpViewers(agent: 4, proxies: [51, 52])
        XCTAssertTrue(first.contains(first))
        XCTAssertTrue(first.contains(JumpViewers(agent: 4, proxies: [52])))
        XCTAssertFalse(first.contains(JumpViewers(agent: 4, proxies: [52, 53])))
        XCTAssertFalse(first.contains(JumpViewers(agent: 5, proxies: [52])))
        XCTAssertFalse(first.contains(JumpViewers(agent: 0, proxies: [])))
    }

    /// @brief Refresh stale menu references and never act on newly arrived viewers.
    func testReopenMenuAfterEachDisconnect() throws {
        let original = JumpViewers(agent: 45, proxies: [51, 52])
        var live = original
        var limits = [Int]()
        try JumpMenu.disconnectOriginalViewers(original, current: { live }) { maximum in
            limits.append(maximum)
            live = JumpViewers(agent: 45, proxies: [52])
            return limits.count == 1 ? 2 : 1
        }
        XCTAssertEqual(limits, [32, 1])
        live = original
        var presses = 0
        XCTAssertThrowsError(try JumpMenu.disconnectOriginalViewers(original, current: { live }) { _ in
            presses += 1
            live = JumpViewers(agent: 45, proxies: [53])
            return 2
        })
        XCTAssertEqual(presses, 1)
    }

    /// @brief A new Jump viewer stops only the observed lease. Cleanup stays on the RTSP side.
    func testJumpWinsDuringHandshakeOrStream() {
        for id in ["first", "second"] {
            agent = 0
            XCTAssertTrue(send(.prepare, session: id).ok)
            if id == "second" { XCTAssertTrue(send(.confirm, session: id).ok) }
            session.observeJump()
            agent = 55
            session.observeJump()
            session.observeJump()
            for op in [BridgeCore.Operation.confirm, .sync, .reconfigure, .resize, .rotate] {
                XCTAssertEqual(send(op, session: id).error, "jump_took_control")
            }
            XCTAssertEqual(send(.prepare, session: id).error, "jump_took_control")
            XCTAssertEqual(session.lease?.session, id)
            XCTAssertEqual(stops.last, id)
            XCTAssertTrue(send(.restore, session: id).ok)
            session.observeJump()
        }
        XCTAssertEqual(stops, ["first", "second"])
        XCTAssertEqual(driver.restores, 2)
        XCTAssertTrue(requests.isEmpty)
    }

    /// @brief Disabling the policy suppresses both outgoing disconnects and incoming handoffs.
    func testDisabledPolicyNeverInteractsWithJump() {
        session.preferences.jumpExclusive = false
        session.jump?.viewers = { XCTFail("Unexpected Jump query"); return JumpViewers(agent: 55, proxies: [77]) }
        XCTAssertTrue(send(.prepare).ok)
        XCTAssertTrue(send(.confirm).ok)
        session.observeJump()
        XCTAssertTrue(requests.isEmpty)
        XCTAssertTrue(stops.isEmpty)
    }

    /// @brief Failure, timeout and a newer Jump viewer cannot trigger a second disconnect or start capture.
    func testFailClosedAndBoundedWait() {
        agent = -1
        XCTAssertEqual(send(.prepare).error, "jump_detection_failed")
        agent = 22
        online = false
        XCTAssertEqual(send(.prepare).error, "jump_disconnect_pending")
        XCTAssertLessThan(time, 14)
        agent = 55
        session.jump?.disconnect = { _, _ in throw Failure("jump_accessibility_required") }
        XCTAssertEqual(send(.prepare).error, "jump_accessibility_required")
        XCTAssertTrue(send(.restore).ok)
        XCTAssertEqual(send(.status).warning, "jump_accessibility_required")
        online = true
        session.jump?.disconnect = { [unowned self] viewers, _ in self.requests.append(viewers.agent); self.agent = 66 }
        XCTAssertEqual(send(.prepare).error, "jump_session_changed")
        XCTAssertEqual(requests, [22, 55])
        XCTAssertEqual(driver.prepares, 0)
        XCTAssertEqual(driver.restores, 0)
    }

    /// @brief Legacy settings opt in, while Web and menu changes persist an explicit opt-out.
    func testJumpPolicyRoundTripAcrossMenuAndLegacyAPI() throws {
        let dir = URL(fileURLWithPath: "/tmp/sdb-jump-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = Paths(root: dir)
        let service = try Service(paths: paths, driver: driver)
        XCTAssertTrue(service.preferences().jumpExclusive)
        try service.setJumpExclusive(false)
        XCTAssertFalse(try paths.readPreferences().jumpExclusive)
        let old = #"{"enabled":true,"disconnectPhysical":false,"width":0,"height":0,"fps":60,"hiDPI":true,"clients":[]}"#
        let result = handleDisplayConfig(json: old, service: service, paths: paths)
        let decoded = try JSONDecoder().decode(DisplayConfig.self, from: Data(result.utf8))
        XCTAssertEqual(decoded.jumpExclusive, false)
        let update = old.replacingOccurrences(of: "{", with: #"{"jumpExclusive":true,"#)
        _ = handleDisplayConfig(json: update, service: service, paths: paths)
        XCTAssertTrue(try paths.readPreferences().jumpExclusive)
    }

    /// @brief Reject labels that are not the bounded session count in the Connect status menu.
    func testJumpMenuSessionCount() {
        XCTAssertEqual(JumpMenu.viewerCount("1 user connected"), 1)
        XCTAssertEqual(JumpMenu.viewerCount("3 users connected"), 3)
        for title in ["", "Disconnect", "No active connections", "0 users connected", "1 users connected",
                      "10 users disconnected", "33 users connected", "Quit Jump Desktop Connect"] {
            XCTAssertNil(JumpMenu.viewerCount(title))
        }
        XCTAssertFalse(JumpMenu.verified(getpid()))
    }

    /// @brief Only a shared desktop or a single recoverable Jump mirror can be displaced.
    func testPanelPreflightRejectsAmbiguousDesktop() throws {
        let mode = Mode(w: 1920, h: 1080, pixelsW: 1920, pixelsH: 1080, refresh: 60, number: 1)
        var panel = Screen(uuid: "panel", id: 3, x: 0, y: 0, mode: mode,
                           active: true, online: true, main: true, mirrored: false, mirrors: 0)
        let isJump: (Screen) -> Bool = { $0.uuid == "jump" }
        XCTAssertEqual(try JumpDesktop.recoveryPanel(in: [panel], isJump: isJump), panel)
        var jump = panel
        jump.id = 198
        jump.uuid = "jump"
        XCTAssertThrowsError(try JumpDesktop.recoveryPanel(in: [jump], isJump: isJump))
        jump.mirrored = true
        panel.main = false
        panel.active = false
        panel.mirrored = true
        panel.mirrors = jump.id
        XCTAssertEqual(try JumpDesktop.recoveryPanel(in: [panel, jump], isJump: isJump), panel)
        XCTAssertThrowsError(try JumpDesktop.recoveryPanel(in: [panel, jump, panel], isJump: isJump))
        XCTAssertThrowsError(try JumpDesktop.recoveryPanel(in: [panel, jump], isJump: { _ in false }))
        panel.mirrors = 17
        XCTAssertThrowsError(try JumpDesktop.recoveryPanel(in: [panel, jump], isJump: isJump))
        agent = 55
        session.jump?.prepareReadback = { throw Failure("jump_layout_unsupported") }
        XCTAssertEqual(send(.prepare).error, "jump_layout_unsupported")
        XCTAssertTrue(requests.isEmpty)
    }
}
