import XCTest
import ImageIO
@testable import CUA

@MainActor
final class WindowSnapshotTests: XCTestCase {
    func testCaptureRejectsStripAtSelectionOrDuringCaptureBeforeResizing() {
        let full = CGRect(x: 20, y: 40, width: 900, height: 720)
        let strip = CGRect(x: -80, y: 490, width: 137, height: 159)
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let cases: [(CGRect, CGSize, CGRect, CGSize?)] = [
            (strip, strip.size, strip, full.size), // SCWindow and filter both shrunk
            (full, strip.size, full, full.size),   // only filter shrunk
            (full, full.size, strip, full.size),   // CG changed during capture
            (strip, strip.size, strip, nil)        // AX unavailable
        ]
        for (frame, content, live, ax) in cases {
            let source = WindowSnapshots.CaptureGeometry(frame: frame, contentSize: content, axSize: ax,
                                                          displays: [display])
            XCTAssertThrowsError(try source.validate(windowID: 72, live: .init(onScreen: true, bounds: live))) {
                XCTAssertEqual(($0 as? WindowSnapshots.ThumbnailError)?.windowID, 72)
                XCTAssertTrue(String(describing: $0).contains("缩略图"))
            }
        }
    }

    func testCaptureAcceptsSmallWindowsAcrossSpacesAndScreens() {
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let second = display.offsetBy(dx: -1440, dy: 0)
        for frame in [CGRect(x: -80, y: 490, width: 137, height: 159),
                      CGRect(x: 30, y: 50, width: 120, height: 75), display] {
            let source = WindowSnapshots.CaptureGeometry(frame: frame, contentSize: frame.size, axSize: nil,
                                                          displays: [display, second])
            XCTAssertNoThrow(try source.validate(windowID: 72, live: .init(onScreen: false, bounds: frame)))
            XCTAssertThrowsError(try source.validate(windowID: 72, live: nil))
        }
    }

    func testThumbnailUsesEitherDimensionAndRequiresKnownAXSize() {
        let ax = CGSize(width: 627, height: 877)
        func snapshot(_ sc: CGSize, _ actual: CGSize?) -> WindowSnapshot {
            WindowSnapshot(jpeg: Data(), windowID: 1, windowTitle: "Draft", axSize: actual, scSize: sc)
        }
        let sidebar = CGSize(width: 53, height: 108)
        XCTAssertTrue(snapshot(sidebar, ax).isThumbnail)
        XCTAssertTrue(snapshot(CGSize(width: 313, height: 877), ax).isThumbnail)
        XCTAssertTrue(snapshot(CGSize(width: 627, height: 438), ax).isThumbnail)
        XCTAssertFalse(snapshot(CGSize(width: 313.5, height: 438.5), ax).isThumbnail)
        XCTAssertFalse(snapshot(ax, ax).isThumbnail)
        XCTAssertFalse(snapshot(sidebar, nil).isThumbnail)
        XCTAssertFalse(snapshot(sidebar, .zero).isThumbnail)
    }

    func testFocusedThenMainThenLargestDocumentExcludingMenuBars() {
        let display = CGRect(x: -1440, y: -120, width: 1440, height: 900)
        let windows = [
            WindowChoice(id: 1, title: "未命名", frame: CGRect(x: -40, y: 10, width: 40, height: 32)),
            WindowChoice(id: 2, title: "main", frame: CGRect(x: 0, y: 0, width: 120, height: 90)),
            WindowChoice(id: 3, title: "bg-codex.rtf", frame: CGRect(x: 0, y: 0, width: 200, height: 130)),
            WindowChoice(id: 4, title: "menu", frame: CGRect(x: 0, y: 0, width: 1440, height: 20)),
            WindowChoice(id: 5, title: " ", frame: CGRect(x: -1440, y: -120, width: 1440, height: 80)),
            WindowChoice(id: 6, title: nil, frame: CGRect(x: 0, y: 0, width: 55, height: 800))
        ]
        func selected(_ ids: [CGWindowID]) -> CGWindowID? {
            WindowChoice.select(windows, preferred: ids, displays: [display], describe: { $0 })?.id
        }
        XCTAssertEqual(selected([1, 2]), 1)
        XCTAssertEqual(selected([2]), 2)
        XCTAssertEqual(selected([99, 2]), 2)
        XCTAssertEqual(selected([99, 98]), 3)
        XCTAssertNil(WindowChoice.select(Array(windows.suffix(3)), preferred: [], displays: [display], describe: { $0 }))
    }

    func testInjectedWindowReturnsProportionalJPEGWithoutUpscaling() async throws {
        for (w, h, outW, outH) in [(2000, 1000, 1280, 640), (800, 1600, 640, 1280),
                                  (120, 75, 120, 75), (106, 216, 106, 216)] {
            let context = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let original = try XCTUnwrap(context.makeImage())
            let engine = CUAEngine(windowSource: { pid in
                XCTAssertEqual(pid, 42)
                return original
            }) { _ in false }
            let jpeg = try await engine.windowSnapshot(pid: 42)
            XCTAssertTrue(jpeg.starts(with: [0xff, 0xd8]))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
            let result = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(result.width, outW)
            XCTAssertEqual(result.height, outH)
        }
    }
}
