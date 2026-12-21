import AppKit
import DesignSystem
import XCTest
@testable import Overlay

final class GalleryTests: XCTestCase {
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
