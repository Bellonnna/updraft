import XCTest
@testable import UpdraftCore

final class UserPrivacyTests: XCTestCase {
    func testUserDeniedAppsJoinTheBuiltIns() {
        let d = UserDefaults.standard
        let saved = d.stringArray(forKey: SafetyGate.userDeniedKey)
        defer { d.set(saved, forKey: SafetyGate.userDeniedKey) }
        d.set(["com.example.diary"], forKey: SafetyGate.userDeniedKey)

        let gate = SafetyGate()
        XCTAssertTrue(gate.deniedApps.contains("com.example.diary"))
        XCTAssertTrue(gate.deniedApps.isSuperset(of: SafetyGate.builtInDeniedApps))
        let step = ActionDescriptor(kind: "click", appBundleID: "com.example.diary", targetLabel: "Open")
        guard case .deny = gate.check(step) else { return XCTFail("a listed app must be denied") }

        d.removeObject(forKey: SafetyGate.userDeniedKey)
        XCTAssertFalse(SafetyGate().deniedApps.contains("com.example.diary"))
        XCTAssertEqual(SafetyGate().deniedApps, SafetyGate.builtInDeniedApps)
    }

    func testClearNotesForgetsEverythingOnDisk() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let ledger = ContextLedger(notesURL: url)
        _ = try await ledger.writeNote(key: "name", text: "叫我小林")
        _ = try await ledger.writeNote(key: "apps", text: "Figma")
        await ledger.record(role: "user", text: "hi")

        let cleared = try await ledger.clearNotes()
        XCTAssertEqual(cleared, 2)
        let left = await ledger.allNotes()
        XCTAssertTrue(left.isEmpty)
        let turns = await ledger.turnCount
        XCTAssertEqual(turns, 1, "this session's turns stay")
        let reopened = ContextLedger(notesURL: url)
        let reloaded = await reopened.allNotes()
        XCTAssertTrue(reloaded.isEmpty)
    }
}
