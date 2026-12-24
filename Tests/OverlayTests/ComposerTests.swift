import AppKit
import DesignSystem
import XCTest
@testable import Overlay

@MainActor
final class ComposerTests: XCTestCase {
    func testReturnSendsTrimmedTextAndShiftReturnBreaksTheLine() {
        XCTAssertFalse(ComposerTextView.breaksLine([]))
        XCTAssertTrue(ComposerTextView.breaksLine(.shift))
        XCTAssertTrue(ComposerTextView.breaksLine(.option))
        XCTAssertFalse(ComposerTextView.breaksLine(.command))

        let card = ComposerCard(speaks: false)
        var sent: [(String, Bool)] = []
        card.onSubmit = { text, speaks, _ in sent.append((text, speaks)) }
        card.text = "   "
        card.submit()
        XCTAssertTrue(sent.isEmpty, "blank input sends nothing")
        card.text = "  这个报错什么意思 \n"
        card.speakSwitch.performClick(nil)   // the user wants it spoken too
        card.submit()
        XCTAssertEqual(sent.map(\.0), ["这个报错什么意思"])
        XCTAssertEqual(sent.map(\.1), [true])
        XCTAssertEqual(card.text, "", "sent text leaves the box")
    }

    func testBoxGrowsWithTheTextUpToItsLimit() {
        let card = ComposerCard(speaks: false)
        let one = card.cardSize.height
        XCTAssertEqual(card.cardSize.width, DS.Composer.width)
        var resized = 0
        card.onResize = { resized += 1 }
        card.text = "一\n二\n三"
        XCTAssertGreaterThan(card.cardSize.height, one)
        XCTAssertEqual(resized, 1)
        card.text = Array(repeating: "行", count: 30).joined(separator: "\n")
        let capped = card.cardSize.height
        card.text = Array(repeating: "行", count: 60).joined(separator: "\n")
        XCTAssertEqual(card.cardSize.height, capped, "past maxLines it scrolls instead of growing")
        card.text = String(repeating: "字", count: DS.Composer.maxCharacters + 50)
        XCTAssertEqual(card.text.count, DS.Composer.maxCharacters)
    }

    func testSelectionChipCanBeDroppedBeforeSending() {
        let card = ComposerCard(speaks: false)
        let plain = card.cardSize.height
        card.attachment = "附带 备忘录 里选中的 42 字"
        XCTAssertGreaterThan(card.cardSize.height, plain, "the chip takes a row")
        var attached: [Bool] = []
        card.onSubmit = { _, _, a in attached.append(a) }
        card.text = "这段什么意思"
        card.submit()
        XCTAssertEqual(attached, [true])
        XCTAssertNil(card.attachment, "an attachment goes with one question only")
        XCTAssertEqual(card.cardSize.height, plain)
        card.attachment = "附带 备忘录 里选中的 42 字"
        card.chipClose.performClick(nil)
        card.text = "算了，换个问题"
        card.submit()
        XCTAssertEqual(attached, [true, false])
    }

    func testKeyboardButtonShowsWheneverThePillIsOpen() {
        let hud = HUDView()
        hud.update(.standby, count: 0)
        XCTAssertTrue(hud.keyboard.isHidden, "the collapsed dot has no buttons")
        hud.hover(true)
        XCTAssertFalse(hud.keyboard.isHidden)
        XCTAssertTrue(hud.button.isHidden, "nothing to stop in standby")
        hud.hover(false)
        hud.update(.typing, count: 0)
        XCTAssertFalse(hud.keyboard.isHidden)
        XCTAssertEqual(hud.statusText, "等你输入")
        var composed = 0
        hud.onCompose = { composed += 1 }
        hud.keyboard.performClick(nil)
        XCTAssertEqual(composed, 1)
    }
}
