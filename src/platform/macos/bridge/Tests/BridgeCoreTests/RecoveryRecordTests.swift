import Foundation
import XCTest
@testable import BridgeCore

final class RecoveryRecordTests: XCTestCase {
    func testOldJournalDoesNotRequestPhysicalChanges() throws {
        let data = Data(#"{"original":[]}"#.utf8)
        let record = try JSONDecoder().decode(Journal.self, from: data)
        XCTAssertNil(record.disconnectSession)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("layout.json")
        try data.write(to: file)
        try DisplayManager.rescuePhysical(directory: directory)
        XCTAssertEqual(try Data(contentsOf: file), data)
    }

    func testRecoveryIntentSurvivesHostExit() throws {
        var record = Journal(original: [])
        record.disconnectSession = "test-session"
        let data = try JSONEncoder().encode(record)
        let saved = try JSONDecoder().decode(Journal.self, from: data)
        XCTAssertEqual(saved.disconnectSession, "test-session")
        XCTAssertFalse(DisplayManager(directory: FileManager.default.temporaryDirectory).pulse())
    }
}
