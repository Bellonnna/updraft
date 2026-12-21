import AppKit
import DesignSystem
import XCTest
@testable import Overlay

final class GalleryTests: XCTestCase {
    @MainActor
    func testCardTransitionsRespectMotionPreference() async throws {
        _ = NSApplication.shared
        let card = ApprovalCard(.init(title: "请求打开", detail: "查看文档", source: "Codex", targets: ["文档"]))
        card.frame = CGRect(origin: .zero, size: card.cardSize)
        card.layoutSubtreeIfNeeded()
        card.appear()
        let layer = try XCTUnwrap(card.layer)
        XCTAssertNotNil(layer.animation(forKey: "appear"))
        for key in ["scale", "drop", "blur"] {
            XCTAssertEqual(layer.animation(forKey: key) == nil, DS.Motion.reduced)
        }
        let times = card.entranceRows.compactMap { $0.layer?.animation(forKey: "stagger")?.beginTime }
        XCTAssertEqual(times.count, DS.Motion.reduced ? 0 : 4)
        for (a, b) in zip(times, times.dropFirst()) { XCTAssertGreaterThan(b, a) }
        card.disappear()
        let exit = try XCTUnwrap(layer.animation(forKey: "dismiss") as? CAAnimationGroup)
        XCTAssertEqual(exit.duration, DS.Motion.exit)
        XCTAssertEqual(exit.animations?.count, DS.Motion.reduced ? 1 : 2)
    }

    func testPreviewFitsSmallSecondaryScreenWithoutOverlap() {
        let area = CGRect(x: -800, y: -100, width: 800, height: 400)
        let columns = [(5, 180, 36), (4, 420, 72), (2, 380, 180), (3, 48, 48)]
            .map { Array(repeating: CGSize(width: $0.1, height: $0.2), count: $0.0) }
        let frames = OverlayGallery.previewFrames(columns, in: area)
        XCTAssertEqual(frames.count, 14)
        for (index, frame) in frames.enumerated() {
            XCTAssertTrue(area.contains(frame))
            XCTAssertFalse(frames.prefix(index).contains { $0.intersects(frame) })
        }
        let grid = frames.reduce(CGRect.null) { $0.union($1) }
        XCTAssertEqual(grid.midX, area.midX, accuracy: 1)
        XCTAssertEqual(grid.midY, area.midY, accuracy: 1)
    }

    @MainActor
    func testToastIconIsCenteredOnFirstLine() async throws {
        _ = NSApplication.shared
        let card = ToastCard("第一行\n第二行\n第三行", kind: .warning)
        card.frame = CGRect(origin: .zero, size: card.cardSize)
        card.layoutSubtreeIfNeeded()
        let icon = try XCTUnwrap(card.icon)
        let label = card.label.frame
        XCTAssertGreaterThan(label.height, DS.Space.l * 2)
        let firstCenter = card.content.isFlipped ? label.minY + label.height / 6 : label.maxY - label.height / 6
        XCTAssertEqual(icon.frame.midY, firstCenter, accuracy: 1)
    }

    func testReducedMotionLandsImmediately() {
        var cursor = AgentCursor()
        let screen = CGRect(x: 0, y: 0, width: 200, height: 200)
        cursor.move(to: .zero, rect: nil, kind: "click", visible: true, screens: [screen], now: 1)
        let next = CGPoint(x: 100, y: 100)
        cursor.move(to: next, rect: nil, kind: "click", visible: true, screens: [screen], now: 2, reduced: true)
        XCTAssertEqual(cursor.target, next)
        XCTAssertEqual(cursor.landing, 2)
    }

    @MainActor
    func testLongToastWrapsWithinBounds() async {
        _ = NSApplication.shared
        let one = ToastCard("完成", kind: .info)
        let many = ToastCard(String(repeating: "任务已完成", count: 100), kind: .success)
        let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: DS.Font.callout))
        XCTAssertEqual(many.cardSize.width, DS.Toast.maxWidth)
        XCTAssertGreaterThan(many.cardSize.height, one.cardSize.height)
        XCTAssertLessThanOrEqual(many.cardSize.height, lineHeight * CGFloat(DS.Toast.maxLines) + 2 * DS.Space.m)
    }

    func testToastDurationAndHover() {
        var clock = ToastClock(text: "已完成", now: 0)
        XCTAssertEqual(clock.remaining, 2.8, accuracy: 0.001)
        clock.pause(at: 1)
        clock.pause(at: 10)
        XCTAssertEqual(clock.resume(at: 20) ?? 0, 1.8, accuracy: 0.001)
        XCTAssertNil(clock.resume(at: 21))
        clock.pause(at: 22)
        XCTAssertEqual(clock.remaining, 0)
        XCTAssertEqual(ToastClock(text: String(repeating: "好", count: 100), now: 0).remaining, 8)
    }

    @MainActor
    func testGallery() async throws {
        let export = ProcessInfo.processInfo.environment["OVERLAY_GALLERY_DIR"]
        let dir = export.map { URL(fileURLWithPath: $0) } ??
            FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { if export == nil { try? FileManager.default.removeItem(at: dir) } }
        let files = try OverlayGallery.render(to: dir)
        XCTAssertEqual(files.count, 28)
        XCTAssertEqual(Set(files).count, 28)
        for file in files {
            let rep = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file)))
            XCTAssertGreaterThan(rep.pixelsWide, 0)
            XCTAssertGreaterThan(rep.pixelsHigh, 0)
            if file.lastPathComponent.hasSuffix("hud-standby.png") {
                XCTAssertEqual(rep.pixelsWide, 152)
                XCTAssertEqual(rep.pixelsHigh, 152)
            }
        }
    }
}
