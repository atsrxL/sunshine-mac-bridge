import Darwin
import Foundation
import XCTest
@testable import BridgeCore

private final class ConfigFakeDriver: OutputDriver {
    var allocations = 0
    var reconfigures = 0
    var restores = 0
    var lastTarget: Target?
    var lastDisconnectPhysical: Bool?

    func prepare(_ target: Target, disconnectPhysical: Bool, deadline: Double) throws -> UInt32 {
        allocations += 1
        lastTarget = target
        lastDisconnectPhysical = disconnectPhysical
        return UInt32(allocations)
    }

    func reconfigure(_ target: Target, from previous: Target, deadline: Double) throws -> UInt32 {
        reconfigures += 1
        lastTarget = target
        return UInt32(max(1, allocations))
    }

    func syncMode(_ id: UInt32, current target: Target) throws -> Target? { nil }

    func check(_ id: UInt32, _ target: Target) -> Bool { true }

    func restore() throws {
        restores += 1
    }
}

final class DisplayConfigTests: XCTestCase {
    private func makeTempPaths() -> (URL, Paths) {
        let dir = URL(fileURLWithPath: "/tmp/sdb-cfg-" + UUID().uuidString)
        return (dir, Paths(root: dir))
    }

    private func callCString(_ json: String?, service: Service? = nil, paths: Paths) throws -> Data {
        let raw: UnsafeMutablePointer<CChar>?
        if let json {
            raw = json.withCString { sdbDisplayConfigCString($0, service: service, paths: paths) }
        } else {
            raw = sdbDisplayConfigCString(nil, service: service, paths: paths)
        }
        guard let raw else { throw Failure("null_response") }
        defer { free(raw) }
        return Data(String(cString: raw).utf8)
    }

    private func decodeError(_ data: Data) throws -> String? {
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return obj?["error"] as? String
    }

    func testDefaultPreferencesAndDisplayConfigContract() throws {
        let prefs = Preferences()
        XCTAssertFalse(prefs.paused)
        XCTAssertFalse(prefs.disconnectPhysical)
        XCTAssertTrue(prefs.jumpExclusive)
        XCTAssertEqual(prefs.width, 0)
        XCTAssertEqual(prefs.height, 0)
        XCTAssertEqual(prefs.fps, 60)
        XCTAssertTrue(prefs.hiDPI)
        XCTAssertTrue(prefs.clients.isEmpty)

        let expected = DisplayConfig(
            enabled: true,
            disconnectPhysical: false,
            width: 0,
            height: 0,
            fps: 60,
            hiDPI: true,
            clients: []
        )
        XCTAssertEqual(prefs.displayConfig, expected)
        XCTAssertEqual(try Preferences(config: expected), prefs)
    }

    func testHiDPI1xAnd2xModeMatchingAndLayout() throws {
        let mode2x60 = Mode(w: 1520, h: 952, pixelsW: 3040, pixelsH: 1904, refresh: 60, number: 1)
        let mode1x60 = Mode(w: 3040, h: 1904, pixelsW: 3040, pixelsH: 1904, refresh: 60, number: 2)
        let mode2x120 = Mode(w: 1280, h: 720, pixelsW: 2560, pixelsH: 1440, refresh: 120, number: 3)
        let mode1x120 = Mode(w: 2560, h: 1440, pixelsW: 2560, pixelsH: 1440, refresh: 120, number: 4)

        let target2x60 = Target(width: 3040, height: 1904, hz: 60, hiDPI: true)
        let target1x60 = Target(width: 3040, height: 1904, hz: 60, hiDPI: false)
        let target2x120 = Target(width: 2560, height: 1440, hz: 120, hiDPI: true)
        let target1x120 = Target(width: 2560, height: 1440, hz: 120, hiDPI: false)

        XCTAssertTrue(mode2x60.matches(target2x60))
        XCTAssertFalse(mode2x60.matches(target1x60))
        XCTAssertTrue(mode1x60.matches(target1x60))
        XCTAssertFalse(mode1x60.matches(target2x60))

        XCTAssertTrue(mode2x120.matches(target2x120))
        XCTAssertFalse(mode2x120.matches(target1x120))
        XCTAssertFalse(mode2x120.matches(Target(width: 2560, height: 1440, hz: 60, hiDPI: true)))

        XCTAssertTrue(mode1x120.matches(target1x120))
        XCTAssertFalse(mode1x120.matches(target2x120))
        XCTAssertFalse(mode1x120.matches(Target(width: 2560, height: 1440, hz: 60, hiDPI: false)))

        let panel = Screen(uuid: "a", id: 3, x: 0, y: 0,
            mode: Mode(w: 1920, h: 1080, pixelsW: 1920, pixelsH: 1080, refresh: 60, number: 10),
            active: true, online: true, main: true, mirrored: false, mirrors: 0)
        let virtual1x120 = Screen(uuid: "b", id: 8, x: 1920, y: 0,
            mode: mode1x120, active: true, online: true, main: false, mirrored: false, mirrors: 0)
        let record = Journal(original: [panel], virtualUUID: virtual1x120.uuid)
        let planned = try record.plannedLayout([panel, virtual1x120], adding: 8, target: target1x120, width: 1920)
        XCTAssertEqual(planned.map { $0.x }, [-1920, 0])
        XCTAssertEqual(planned.map { $0.main }, [false, true])
    }

    func testRefreshRate60And120PolicyOnPrepareAndConfirm() throws {
        let driver = ConfigFakeDriver()
        let session = Session(driver)
        session.clock = { 10 }
        session.alive = { _ in true }

        // Default 60 Hz rejects 120 Hz on prepare and confirm.
        var req = Request(op: .prepare, session: "gen-60", width: 2560, height: 1440, fps: 120)
        XCTAssertEqual(session.handle(req, owner: 10, received: 10).error, "only_60hz_supported")

        req.fps = 60
        XCTAssertEqual(session.handle(req, owner: 10, received: 10).display, 1)
        XCTAssertEqual(driver.lastTarget, Target(width: 2560, height: 1440, hz: 60, hiDPI: true))

        // Unconfirmed first client asking for 120 FPS tears down the lease.
        XCTAssertEqual(
            session.handle(Request(op: .confirm, session: "gen-60", fps: 120), owner: 10, received: 10).error,
            "only_60hz_supported"
        )
        XCTAssertEqual(session.state, "idle")
        XCTAssertEqual(driver.restores, 1)

        // Confirmed 60 Hz stream rejects a 120 FPS joining client without teardown.
        req.session = "gen-60b"
        XCTAssertEqual(session.handle(req, owner: 10, received: 10).display, 2)
        XCTAssertEqual(session.handle(Request(op: .confirm, session: "gen-60b", fps: 60), owner: 10, received: 10).display, 2)
        // Even if preferences switch to 120 Hz mid-stream, the active 60 Hz display rejects 120 FPS joiners.
        session.preferences.fps = 120
        XCTAssertEqual(
            session.handle(Request(op: .prepare, session: "gen-60b", width: 2560, height: 1440, fps: 120), owner: 10, received: 10).error,
            "only_60hz_supported"
        )
        XCTAssertEqual(
            session.handle(Request(op: .confirm, session: "gen-60b", fps: 120), owner: 10, received: 10).error,
            "only_60hz_supported"
        )
        XCTAssertEqual(session.state, "streaming")
        XCTAssertEqual(driver.restores, 1)
        XCTAssertTrue(session.handle(Request(op: .restore, session: "gen-60b"), owner: 10, received: 10).ok)

        // New stream with 120 Hz preference accepts 0, 60, 59940, 60000, 120, 119880, 120000 and rejects others.
        var prefs120 = Preferences(fps: 120, hiDPI: false)
        for validFPS in [0, 60, 59940, 60000, 120, 119880, 120000] {
            let resolved = try prefs120.resolve(Request(op: .prepare, session: "s", width: 1920, height: 1080, fps: validFPS))
            XCTAssertEqual(resolved, Target(width: 1920, height: 1080, hz: 120, hiDPI: false))
        }
        for invalidFPS in [-1, 1, 30, 90, 144, Int.max] {
            XCTAssertThrowsError(try prefs120.resolve(Request(op: .prepare, session: "s", width: 1920, height: 1080, fps: invalidFPS)))
        }

        session.preferences = prefs120
        let prep120 = Request(op: .prepare, session: "gen-120", width: 2560, height: 1440, fps: 120000)
        XCTAssertEqual(session.handle(prep120, owner: 10, received: 10).display, 3)
        XCTAssertEqual(driver.lastTarget, Target(width: 2560, height: 1440, hz: 120, hiDPI: false))
        XCTAssertEqual(session.handle(Request(op: .confirm, session: "gen-120", fps: 120), owner: 10, received: 10).display, 3)
        XCTAssertEqual(session.handle(Request(op: .confirm, session: "gen-120", fps: 60), owner: 10, received: 10).display, 3)
        XCTAssertTrue(session.handle(Request(op: .restore, session: "gen-120"), owner: 10, received: 10).ok)

        // Invalid mutated preference fps fails closed.
        prefs120.fps = 90
        XCTAssertThrowsError(try prefs120.resolve(Request(op: .prepare, session: "s")))
    }

    func testGlobalAndPerClientResolutionPrecedence() throws {
        var prefs = Preferences(width: 2560, height: 1440, fps: 120, hiDPI: false)
        try prefs.update(client: "iPad", resolution: Resolution(width: 3040, height: 1904))
        try prefs.update(client: "FollowMe", resolution: Resolution(width: 0, height: 0))

        // Unlisted client uses global fixed resolution.
        let regular = try prefs.resolve(Request(op: .prepare, session: "s", width: 1920, height: 1080, fps: 60, client: "Desktop"))
        XCTAssertEqual(regular, Target(width: 2560, height: 1440, hz: 120, hiDPI: false))

        // Named client override beats global fixed resolution and inherits global fps + hiDPI.
        let ipad = try prefs.resolve(Request(op: .prepare, session: "s", width: 1920, height: 1080, fps: 120, client: "iPad"))
        XCTAssertEqual(ipad, Target(width: 3040, height: 1904, hz: 120, hiDPI: false))

        // A fixed size overrides the native request, including odd pixel counts.
        let ipadOdd = try prefs.resolve(Request(op: .prepare, session: "s", width: 1179, height: 2556, fps: 60, client: "iPad"))
        XCTAssertEqual(ipadOdd, Target(width: 3040, height: 1904, hz: 120, hiDPI: false))

        // Per-client 0x0 override bypasses global fixed resolution and follows the client's requested size.
        let follow = try prefs.resolve(Request(op: .prepare, session: "s", width: 1920, height: 1080, fps: 60, client: "FollowMe"))
        XCTAssertEqual(follow, Target(width: 1920, height: 1080, hz: 120, hiDPI: false))

        let native = try prefs.resolve(Request(op: .prepare, session: "s", width: 1179, height: 2557, client: "FollowMe"))
        XCTAssertEqual(native, Target(width: 1178, height: 2556, hz: 120, hiDPI: false))

        // Per-client 0x0 with missing request dimensions falls back to 3040x1904.
        let followFallback = try prefs.resolve(Request(op: .prepare, session: "s", width: 0, height: 0, fps: 0, client: "FollowMe"))
        XCTAssertEqual(followFallback, Target(width: 3040, height: 1904, hz: 120, hiDPI: false))

        // Removing client override reverts to global fixed resolution.
        try prefs.update(client: "iPad", resolution: nil)
        let afterRemove = try prefs.resolve(Request(op: .prepare, session: "s", width: 1920, height: 1080, fps: 60, client: "iPad"))
        XCTAssertEqual(afterRemove, Target(width: 2560, height: 1440, hz: 120, hiDPI: false))

        // Global 0x0 follows client request, with 3040x1904 fallback when omitted.
        prefs.width = 0
        prefs.height = 0
        XCTAssertEqual(
            try prefs.resolve(Request(op: .prepare, session: "s", width: 3840, height: 2160, fps: 60)),
            Target(width: 3840, height: 2160, hz: 120, hiDPI: false)
        )
        XCTAssertEqual(
            try prefs.resolve(Request(op: .prepare, session: "s")),
            Target(width: 3040, height: 1904, hz: 120, hiDPI: false)
        )
    }

    /// @brief Round-trip explicit 1×, 2× and inherited scales through both supported settings shapes.
    func testClientScaleRoundTripAndInheritance() throws {
        var prefs = Preferences(width: 2560, height: 1440, fps: 120)
        try prefs.update(client: "Tablet", target: Target(width: 1920, height: 1080, hiDPI: false))
        try prefs.update(client: "Phone", resolution: Resolution(width: 0, height: 0, hiDPI: true))
        try prefs.update(client: "Legacy", resolution: Resolution(width: 1280, height: 720))
        let apiData = try JSONEncoder().encode(prefs.displayConfig)
        XCTAssertEqual(try JSONDecoder().decode(Preferences.self, from: apiData), prefs)
        XCTAssertEqual(try Preferences(config: JSONDecoder().decode(DisplayConfig.self, from: apiData)), prefs)
        XCTAssertEqual(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(prefs)), prefs)
        for global in [true, false] {
            prefs.hiDPI = global
            var request = Request(op: .prepare, session: "s", width: 1440, height: 2560, client: "Tablet")
            XCTAssertEqual(try prefs.resolve(request), Target(width: 1920, height: 1080, hz: 120, hiDPI: false))
            request.client = "Phone"
            XCTAssertEqual(try prefs.resolve(request), Target(width: 1440, height: 2560, hz: 120, hiDPI: true))
            request.client = "Legacy"
            XCTAssertEqual(try prefs.resolve(request), Target(width: 1280, height: 720, hz: 120, hiDPI: global))
        }
    }

    func testDisconnectPhysicalSwitchReachesOutputDriver() throws {
        let driver = ConfigFakeDriver()
        let session = Session(driver)
        session.clock = { 10 }
        session.alive = { _ in true }

        XCTAssertEqual(session.handle(Request(op: .prepare, session: "s1"), owner: 10, received: 10).display, 1)
        XCTAssertEqual(driver.lastDisconnectPhysical, false)
        XCTAssertTrue(session.handle(Request(op: .restore, session: "s1"), owner: 10, received: 10).ok)

        session.preferences.disconnectPhysical = true
        XCTAssertEqual(session.handle(Request(op: .prepare, session: "s2"), owner: 10, received: 10).display, 2)
        XCTAssertEqual(driver.lastDisconnectPhysical, true)
    }

    func testOldSettingsMigration() throws {
        let (dir, paths) = makeTempPaths()
        defer { try? FileManager.default.removeItem(at: dir) }
        try paths.ensure()

        // Legacy v1 settings.json (paused + clients map with hz, no new fields).
        let legacyJSON = """
        {
          "clients": {
            "iPad": { "width": 3040, "height": 1904, "hz": 60 },
            "MacBook": { "width": 2560, "height": 1440, "hz": 60 }
          },
          "paused": true
        }
        """
        try Data(legacyJSON.utf8).write(to: dir.appendingPathComponent("settings.json"))

        let migrated = try paths.readPreferences()
        XCTAssertTrue(migrated.paused)
        XCTAssertFalse(migrated.disconnectPhysical)
        XCTAssertTrue(migrated.jumpExclusive)
        XCTAssertEqual(migrated.width, 0)
        XCTAssertEqual(migrated.height, 0)
        XCTAssertEqual(migrated.fps, 60)
        XCTAssertTrue(migrated.hiDPI)
        XCTAssertEqual(migrated.clients, [
            "iPad": Resolution(width: 3040, height: 1904),
            "MacBook": Resolution(width: 2560, height: 1440),
        ])

        // GET returns the migrated full contract with sorted client list.
        let getData = try callCString(nil, paths: paths)
        let decoded = try JSONDecoder().decode(DisplayConfig.self, from: getData)
        XCTAssertEqual(decoded, DisplayConfig(
            enabled: false,
            disconnectPhysical: false,
            width: 0,
            height: 0,
            fps: 60,
            hiDPI: true,
            clients: [
                DisplayClientConfig(name: "MacBook", width: 2560, height: 1440),
                DisplayClientConfig(name: "iPad", width: 3040, height: 1904),
            ]
        ))

        // Writing migrated preferences persists the new schema without legacy per-client hz.
        try paths.writePreferences(migrated)
        let savedText = try String(contentsOf: dir.appendingPathComponent("settings.json"), encoding: .utf8)
        XCTAssertFalse(savedText.contains("\"hz\""))
        XCTAssertTrue(savedText.contains("\"disconnectPhysical\""))
        XCTAssertEqual(try paths.readPreferences(), migrated)

        // Minimal legacy / partial files also migrate with defaults.
        for partial in ["{}", "{\"paused\":false}", "{\"paused\":false,\"clients\":{}}"] {
            try Data(partial.utf8).write(to: dir.appendingPathComponent("settings.json"))
            XCTAssertEqual(try paths.readPreferences(), Preferences())
        }

        // Legacy Target JSON without hiDPI defaults to hiDPI = true.
        let legacyTarget = try JSONDecoder().decode(Target.self, from: Data(#"{"width":1920,"height":1080,"hz":60}"#.utf8))
        XCTAssertEqual(legacyTarget, Target(width: 1920, height: 1080, hz: 60, hiDPI: true))

        // Service starts cleanly from legacy v1 settings.json and serves migrated config via GET.
        try Data(legacyJSON.utf8).write(to: dir.appendingPathComponent("settings.json"))
        let server = try Service(paths: paths, driver: ConfigFakeDriver())
        try server.start()
        defer { try? server.stop() }
        let liveMigrated = try JSONDecoder().decode(DisplayConfig.self, from: try callCString(nil, service: server, paths: paths))
        XCTAssertEqual(liveMigrated, decoded)
    }

    func testCStringAPIContractPersistenceAndLiveServiceSync() throws {
        let (dir, paths) = makeTempPaths()
        defer { try? FileManager.default.removeItem(at: dir) }
        let driver = ConfigFakeDriver()

        let server = try Service(paths: paths, driver: driver)
        try server.start()
        defer { try? server.stop() }

        // Initial GET returns defaults.
        let initial = try JSONDecoder().decode(DisplayConfig.self, from: try callCString(nil, service: server, paths: paths))
        XCTAssertEqual(initial, DisplayConfig())

        // Full POST replaces all fields and sorts clients deterministically.
        let payload = """
        {"enabled":true,"disconnectPhysical":true,"width":2560,"height":1440,"fps":120,"hiDPI":false,"clients":[{"name":"zeta","width":1920,"height":1080},{"name":"abc","width":3040,"height":1904}]}
        """
        let postData = try callCString(payload, service: server, paths: paths)
        let updated = try JSONDecoder().decode(DisplayConfig.self, from: postData)
        XCTAssertEqual(updated, DisplayConfig(
            enabled: true,
            disconnectPhysical: true,
            width: 2560,
            height: 1440,
            fps: 120,
            hiDPI: false,
            clients: [
                DisplayClientConfig(name: "abc", width: 3040, height: 1904),
                DisplayClientConfig(name: "zeta", width: 1920, height: 1080),
            ]
        ))

        // Live stream immediately uses updated preferences (client override, 120Hz, 1x, disconnectPhysical).
        let prep = Request(op: .prepare, session: "live-1", width: 1920, height: 1080, fps: 120, client: "abc")
        XCTAssertEqual(try paths.exchange(prep).display, 1)
        XCTAssertEqual(driver.lastTarget, Target(width: 3040, height: 1904, hz: 120, hiDPI: false))
        XCTAssertEqual(driver.lastDisconnectPhysical, true)
        XCTAssertTrue(try paths.exchange(Request(op: .confirm, session: "live-1", fps: 120)).ok)

        // Disabling via POST (enabled=false -> paused=true) pauses new streams while keeping restore active.
        let disablePayload = """
        {"enabled":false,"disconnectPhysical":true,"width":2560,"height":1440,"fps":120,"hiDPI":false,"clients":[{"name":"abc","width":3040,"height":1904}]}
        """
        let disabled = try JSONDecoder().decode(DisplayConfig.self, from: try callCString(disablePayload, service: server, paths: paths))
        XCTAssertFalse(disabled.enabled)

        let blockedJoin = try paths.exchange(Request(op: .prepare, session: "live-1", width: 1920, height: 1080, fps: 60))
        XCTAssertFalse(blockedJoin.ok)
        XCTAssertEqual(blockedJoin.error, "paused")

        // Restore still works while disabled/paused.
        let restored = try paths.exchange(Request(op: .restore, session: "live-1"))
        XCTAssertTrue(restored.ok)
        XCTAssertEqual(restored.state, "paused")
        XCTAssertGreaterThanOrEqual(driver.restores, 2)

        // CLI unpause reflects in GET enabled=true and persists to settings.json.
        XCTAssertTrue(try paths.control("unpause").contains("idle"))
        let resumed = try JSONDecoder().decode(DisplayConfig.self, from: try callCString(nil, service: server, paths: paths))
        XCTAssertTrue(resumed.enabled)
        let onDisk = try paths.readPreferences()
        XCTAssertEqual(onDisk.displayConfig, DisplayConfig(
            enabled: true,
            disconnectPhysical: true,
            width: 2560,
            height: 1440,
            fps: 120,
            hiDPI: false,
            clients: [DisplayClientConfig(name: "abc", width: 3040, height: 1904)]
        ))
    }

    func testServiceReloadsPersistedSettingsOnStartup() throws {
        let (dir, paths) = makeTempPaths()
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = """
        {"enabled":true,"disconnectPhysical":true,"width":2560,"height":1440,"fps":120,"hiDPI":false,"clients":[{"name":"abc","width":3040,"height":1904}]}
        """
        let saved = try JSONDecoder().decode(DisplayConfig.self, from: try callCString(payload, paths: paths))
        XCTAssertEqual(saved.fps, 120)

        let driver = ConfigFakeDriver()
        let restarted = try Service(paths: paths, driver: driver)
        try restarted.start()
        defer { try? restarted.stop() }
        let persisted = try JSONDecoder().decode(DisplayConfig.self, from: try callCString(nil, service: restarted, paths: paths))
        XCTAssertEqual(persisted, saved)
    }

    func testConfigValidationErrorsAndCStringEdgeCases() throws {
        let (dir, paths) = makeTempPaths()
        defer { try? FileManager.default.removeItem(at: dir) }
        let driver = ConfigFakeDriver()
        let server = try Service(paths: paths, driver: driver)
        try server.start()

        // Invalid UTF-8 bytes.
        let badBytes: [CChar] = [CChar(bitPattern: 0xFF), CChar(bitPattern: 0xFE), 0]
        let badUTF8Raw = badBytes.withUnsafeBufferPointer { buf in
            sdbDisplayConfigCString(buf.baseAddress, service: server, paths: paths)
        }
        XCTAssertNotNil(badUTF8Raw)
        if let badUTF8Raw {
            defer { free(badUTF8Raw) }
            XCTAssertEqual(try decodeError(Data(String(cString: badUTF8Raw).utf8)), "invalid_utf8")
        }

        // Oversized payload (> 65536 bytes).
        let huge = String(repeating: " ", count: 65_537)
        XCTAssertEqual(try decodeError(try callCString(huge, service: server, paths: paths)), "payload_too_large")

        let invalidPayloads: [(String, String)] = [
            ("", "invalid_json"),
            ("{broken", "invalid_json"),
            ("{}", "invalid_json"),
            (#"{"enabled":true,"disconnectPhysical":false,"width":1920,"height":0,"fps":60,"hiDPI":true,"clients":[]}"#, "unsupported_dimensions"),
            (#"{"enabled":true,"disconnectPhysical":false,"width":0,"height":1080,"fps":60,"hiDPI":true,"clients":[]}"#, "unsupported_dimensions"),
            (#"{"enabled":true,"disconnectPhysical":false,"width":1921,"height":1080,"fps":60,"hiDPI":true,"clients":[]}"#, "unsupported_dimensions"),
            (#"{"enabled":true,"disconnectPhysical":false,"width":638,"height":480,"fps":60,"hiDPI":true,"clients":[]}"#, "unsupported_dimensions"),
            (#"{"enabled":true,"disconnectPhysical":false,"width":7680,"height":4320,"fps":60,"hiDPI":true,"clients":[]}"#, "unsupported_dimensions"),
            (#"{"enabled":true,"disconnectPhysical":false,"width":0,"height":0,"fps":90,"hiDPI":true,"clients":[]}"#, "unsupported_refresh_rate"),
            (#"{"enabled":true,"disconnectPhysical":false,"width":0,"height":0,"fps":0,"hiDPI":true,"clients":[]}"#, "unsupported_refresh_rate"),
            (#"{"enabled":true,"disconnectPhysical":false,"width":0,"height":0,"fps":60,"hiDPI":true,"clients":[{"name":"","width":1920,"height":1080}]}"#, "invalid_client"),
            (#"{"enabled":true,"disconnectPhysical":false,"width":0,"height":0,"fps":60,"hiDPI":true,"clients":[{"name":"   ","width":1920,"height":1080}]}"#, "invalid_client"),
            (#"{"enabled":true,"disconnectPhysical":false,"width":0,"height":0,"fps":60,"hiDPI":true,"clients":[{"name":"bad\nname","width":1920,"height":1080}]}"#, "invalid_client"),
            (#"{"enabled":true,"disconnectPhysical":false,"width":0,"height":0,"fps":60,"hiDPI":true,"clients":[{"name":"dup","width":1920,"height":1080},{"name":"dup","width":2560,"height":1440}]}"#, "duplicate_client"),
            (#"{"enabled":true,"disconnectPhysical":false,"width":0,"height":0,"fps":60,"hiDPI":true,"clients":[{"name":"c1","width":1920,"height":0}]}"#, "unsupported_dimensions"),
            (#"{"enabled":true,"disconnectPhysical":false,"width":0,"height":0,"fps":60,"hiDPI":true,"clients":[{"name":"c1","width":3041,"height":1904}]}"#, "unsupported_dimensions"),
        ]
        for (payload, expectedError) in invalidPayloads {
            XCTAssertEqual(try decodeError(try callCString(payload, service: server, paths: paths)), expectedError, payload)
        }

        // > 128 clients and > 128-byte UTF-8 client names rejected.
        let tooMany = (0...128).map { DisplayClientConfig(name: "c\($0)", width: 1920, height: 1080) }
        let tooManyData = try JSONEncoder().encode(DisplayConfig(clients: tooMany))
        let tooManyJSON = String(decoding: tooManyData, as: UTF8.self)
        XCTAssertEqual(try decodeError(try callCString(tooManyJSON, service: server, paths: paths)), "invalid_client")

        let longNameData = try JSONEncoder().encode(DisplayConfig(clients: [
            DisplayClientConfig(name: String(repeating: "é", count: 65), width: 1920, height: 1080),
        ]))
        let longNameJSON = String(decoding: longNameData, as: UTF8.self)
        XCTAssertEqual(try decodeError(try callCString(longNameJSON, service: server, paths: paths)), "invalid_client")

        // Preferences remain untouched after all rejected writes.
        XCTAssertEqual(server.preferences(), Preferences())

        // Exact 128-byte UTF-8 client name and per-client 0x0 override are accepted.
        let maxNameConfig = DisplayConfig(clients: [
            DisplayClientConfig(name: String(repeating: "é", count: 64), width: 0, height: 0),
        ])
        let maxNameJSON = String(decoding: try JSONEncoder().encode(maxNameConfig), as: UTF8.self)
        let accepted = try JSONDecoder().decode(DisplayConfig.self, from: try callCString(maxNameJSON, service: server, paths: paths))
        XCTAssertEqual(accepted, maxNameConfig)

        // Stopped service rejects POST cleanly.
        try server.stop()
        let validJSON = #"{"enabled":true,"disconnectPhysical":false,"width":0,"height":0,"fps":60,"hiDPI":true,"clients":[]}"#
        XCTAssertEqual(try decodeError(try callCString(validJSON, service: server, paths: paths)), "bridge_stopped")
    }
}
