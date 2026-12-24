import XCTest
@testable import Interaction

final class ActionRecordTests: XCTestCase {
    func testQuickActStepsReadAsOneLine() {
        let a: [String: Any] = ["app": "com.apple.Safari",
                                "steps": [["type": "click", "index": 3], ["type": "type_text", "value": "updraft github"],
                                          ["type": "press_key", "value": "return"]]]
        let (line, ok) = InteractionController.actionRecord("quick_act", a, result: #"{"result":"完成 3/3 步"}"#)
        XCTAssertTrue(ok)
        XCTAssertEqual(line, "操作 Safari：点击、输入「updraft github」、按 return")
    }

    func testFailureKeepsTheFailingLine() {
        let a: [String: Any] = ["app": "Mail", "steps": #"[{"type":"click","index":9}]"#]
        let (line, ok) = InteractionController.actionRecord("quick_act", a,
                                                            result: #"{"error":"完成 0/1 步\n第 1 步失败：用户没有允许"}"#)
        XCTAssertFalse(ok)
        XCTAssertEqual(line, "操作 Mail：点击（第 1 步失败：用户没有允许）")
    }

    func testQuickOpenUsesTheHUDWording() {
        let (line, ok) = InteractionController.actionRecord("quick_open", ["url": "https://github.com/x"], result: #"{"result":"ok"}"#)
        XCTAssertTrue(ok)
        XCTAssertEqual(line, "打开 github.com")
    }
}
