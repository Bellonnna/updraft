import XCTest
@testable import Interaction

final class ConsentEchoTests: XCTestCase {
    func testAssistantVoiceCannotAnswerItsOwnQuestion() {
        let now = Date()
        XCTAssertFalse(InteractionController.mayBeConsent("可以", assistantSpeaking: true, lastAssistant: "", doneAt: nil, now: now))
        // "可以吗？" echoed back through the speakers right after it was said.
        XCTAssertFalse(InteractionController.mayBeConsent("可以", assistantSpeaking: false, lastAssistant: "这样可以吗？",
                                                          doneAt: now.addingTimeInterval(-1), now: now))
        XCTAssertTrue(InteractionController.mayBeConsent("可以", assistantSpeaking: false, lastAssistant: "要删掉吗？",
                                                         doneAt: now.addingTimeInterval(-1), now: now))
        XCTAssertTrue(InteractionController.mayBeConsent("可以", assistantSpeaking: false, lastAssistant: "这样可以吗？",
                                                         doneAt: now.addingTimeInterval(-6), now: now))
    }

    func testSystemKeysReadInTheLog() {
        XCTAssertEqual(InteractionController.actionRecord("quick_keys", ["keys": "cmd+space", "text": "计算器"],
                                                          result: #"{"result":"已按 cmd+space"}"#).0, "聚焦搜索「计算器」")
        XCTAssertEqual(InteractionController.actionRecord("quick_keys", ["keys": "ctrl+up"], result: #"{"result":"ok"}"#).0,
                       "按 ctrl+up")
    }
}
