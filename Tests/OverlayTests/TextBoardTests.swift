import AppKit
import DesignSystem
import XCTest
@testable import Overlay

@MainActor
final class TextBoardTests: XCTestCase {
    func testPlainTextDropsMarkupForTheClipboard() {
        let text = "1. 退出 **Xcode**\n```\nrm -rf build\n```\n- 用 `⌘B` 编译"
        XCTAssertEqual(BoardText.plain(text), "1. 退出 Xcode\nrm -rf build\n- 用 ⌘B 编译")
        let shown = BoardText.attributed(text).string
        XCTAssertFalse(shown.contains("```") || shown.contains("**") || shown.contains("`"))
        XCTAssertTrue(shown.contains("•\t用 ⌘B 编译"))
    }

    func testInlineCodeUsesMonospacedFont() {
        let line = BoardText.inline("运行 `ls` 看看", font: DS.Font.body)
        XCTAssertEqual(line.string, "运行 ls 看看")
        let font = line.attribute(.font, at: 3, effectiveRange: nil) as? NSFont
        XCTAssertEqual(font, DS.Font.code)
    }

    func testCaptionKeepsTheEndOfLongSpeech() {
        let long = String(repeating: "很长的一句话，", count: 40) + "最后几个字"
        let tail = BoardText.tail(long, font: DS.Font.subtitle, width: 400, lines: 2)
        XCTAssertTrue(tail.hasPrefix("…"))
        XCTAssertTrue(tail.hasSuffix("最后几个字"))
        XCTAssertLessThan(tail.count, long.count)
        XCTAssertEqual(BoardText.tail("短句", font: DS.Font.subtitle, width: 400, lines: 2), "短句")
    }

    func testBoardUpdatesInPlaceAndGrows() {
        _ = NSApplication.shared
        let card = BoardCard(title: "步骤", text: "- 一")
        let small = card.cardSize
        card.update(title: "步骤", text: "- 一\n- 二\n- 三")
        XCTAssertEqual(card.cardSize.width, DS.Board.width)
        XCTAssertGreaterThan(card.cardSize.height, small.height)
        XCTAssertEqual(card.plain, "- 一\n- 二\n- 三")
    }

    func testControllerKeepsAtMostThreeBoards() {
        _ = NSApplication.shared
        let overlay = OverlayController(showHUD: false)
        defer { overlay.close() }
        for i in 1...4 { overlay.showBoard(id: "b\(i)", title: nil, text: "第 \(i) 张") }
        XCTAssertEqual(overlay.boardIDs, ["b2", "b3", "b4"])
        overlay.showBoard(id: "b3", title: "改过", text: "更新")
        XCTAssertEqual(overlay.boardIDs, ["b2", "b3", "b4"])
        overlay.removeBoard("b2")
        XCTAssertEqual(overlay.boardIDs, ["b3", "b4"])
        overlay.clearBoards()
        XCTAssertEqual(overlay.boardIDs, [])
    }
}

@MainActor
final class HUDClickTests: XCTestCase {
    func testSmallMovesAreClicksAndTitlesShowActivity() {
        XCTAssertTrue(HUDState.isClick(from: .zero, to: CGPoint(x: 2, y: 2)))
        XCTAssertFalse(HUDState.isClick(from: .zero, to: CGPoint(x: 4, y: 0)))
        var state = HUDState()
        state.status = .acting
        XCTAssertEqual(state.title(detail: "打开 www.google.com"), "打开 www.google.com")
        XCTAssertEqual(state.title(detail: nil), "正在操作")
        state.status = .listening
        XCTAssertEqual(state.title(detail: "后台：搜索金价"), "在听")
        state.status = .standby
        XCTAssertEqual(state.title(detail: "后台：搜索金价"), "后台：搜索金价")
    }

    func testGlyphIsATemplateWithInk() throws {
        for style in [UpdraftGlyph.Style.active, .standby, .paused] {
            let image = UpdraftGlyph.image(size: 18, style: style)
            XCTAssertTrue(image.isTemplate)
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 36, pixelsHigh: 36, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = NSSize(width: 18, height: 18)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
            NSGraphicsContext.restoreGraphicsState()
            var inked = 0
            for x in 0..<36 { for y in 0..<36 where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.2 { inked += 1 } }
            XCTAssertGreaterThan(inked, 120, "\(style)")
            XCTAssertLessThan(inked, 36 * 36 * 3 / 4, "\(style)")
        }
    }
}
