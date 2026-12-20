import XCTest
@testable import Interaction
import UpdraftCore

final class ScheduleToolTests: XCTestCase {
    func testTriggerParsing() {
        if case .at(let d)? = InteractionController.triggerCondition("in_minutes", "10") {
            XCTAssertEqual(d.timeIntervalSinceNow, 600, accuracy: 2)
        } else { XCTFail("in_minutes") }
        XCTAssertNotNil(InteractionController.triggerCondition("at", "2026-12-20T10:00:00+08:00"))
        XCTAssertNotNil(InteractionController.triggerCondition("at", "2026-12-20 10:00:00"))
        XCTAssertEqual(InteractionController.triggerCondition("file_appears", "~/Downloads/a.zip"),
                       .fileAppears(path: NSHomeDirectory() + "/Downloads/a.zip"))
        XCTAssertEqual(InteractionController.triggerCondition("app_quit", "com.apple.dt.Xcode"), .appQuit(bundleID: "com.apple.dt.Xcode"))
        XCTAssertEqual(InteractionController.triggerCondition("task_finished", "t1"), .taskFinished(TaskID("t1")))
        XCTAssertNil(InteractionController.triggerCondition("in_minutes", "-5"))
        XCTAssertNil(InteractionController.triggerCondition("bogus", "x"))
        XCTAssertNil(InteractionController.triggerCondition("app_launched", "  "))
    }
}
