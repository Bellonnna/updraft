import XCTest
@testable import UpdraftCore

final class SpokenConsentTests: XCTestCase {
    func testShortAgreementApproves() {
        for s in ["可以", "可以。", "嗯，可以删吧", "删吧", "发吧", "好的", "确认发送", "行", "OK", "yes, go ahead", "没问题", "直接删掉吧"] {
            XCTAssertEqual(SpokenConsent.parse(s), .yes, s)
        }
    }

    func testRefusalWins() {
        for s in ["不要", "不可以", "别发", "算了", "等一下", "取消吧", "先不删", "no", "wait", "不行，先等等"] {
            XCTAssertEqual(SpokenConsent.parse(s), .no, s)
        }
    }

    func testSentencesThatMerelyMentionConsentDoNothing() {
        for s in ["好像是这个", "可以帮我看一下这个文件吗", "这个可以以后再说", "我在跟别人说话", "", "。。。"] {
            XCTAssertNil(SpokenConsent.parse(s), s)
        }
    }

    func testMoneyNeedsAClick() {
        XCTAssertFalse(SpokenConsent.voiceAllowed(label: "立即付款", reason: "可能是不可逆操作"))
        XCTAssertFalse(SpokenConsent.voiceAllowed(label: "Buy now", reason: ""))
        XCTAssertTrue(SpokenConsent.voiceAllowed(label: "删除", reason: "可能是不可逆操作"))
        XCTAssertTrue(SpokenConsent.voiceAllowed(label: nil, reason: "在聊天应用里按回车会发送消息"))
    }
}
