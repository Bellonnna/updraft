import XCTest
import UpdraftCore
@testable import CUA

final class InputEventsTests: XCTestCase {
    func testCanonicalShortcutsReachSafetyGate() throws {
        let gate = SafetyGate()
        for input in ["Command + Q", "cmd+Backspace", "shift+command+delete", "Alt+CMD+Escape", "Enter"] {
            let canonical = try InputEvents.canonicalCombo(input)
            XCTAssertEqual(try InputEvents.canonicalCombo(canonical), canonical)
            let descriptor = ActionDescriptor(kind: "press_key", appBundleID: "com.apple.MobileSMS", text: canonical)
            guard case .confirm = gate.check(descriptor) else {
                XCTFail("Risky shortcut passed through: \(input)")
                continue
            }
        }
        XCTAssertEqual(try InputEvents.canonicalCombo("Command+A"), "cmd+a")
    }

    func testUnsupportedShortcutsFailClosed() {
        for input in ["", "cmd", "cmd++a", "unknown+q", "shift+unknown", "x+y"] {
            XCTAssertThrowsError(try InputEvents.canonicalCombo(input))
        }
    }

    func testUnicodeChunksPreserveSurrogatePairs() {
        let text = String(repeating: "中", count: 19) + "🌊" + String(repeating: "🧑‍💻", count: 8)
        let chunks = InputEvents.unicodeChunks(text)
        XCTAssertTrue(chunks.allSatisfy { (1...20).contains($0.count) })
        XCTAssertEqual(chunks.map { String(decoding: $0, as: UTF16.self) }.joined(), text)
        XCTAssertTrue(InputEvents.unicodeChunks("").isEmpty)
    }
}
