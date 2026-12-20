import XCTest
import ImageIO
import CUA

@MainActor
final class WindowSnapshotTests: XCTestCase {
    func testInjectedWindowReturnsProportionalJPEGWithoutUpscaling() async throws {
        for (w, h, outW, outH) in [(2000, 1000, 1280, 640), (800, 1600, 640, 1280), (120, 75, 120, 75)] {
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
