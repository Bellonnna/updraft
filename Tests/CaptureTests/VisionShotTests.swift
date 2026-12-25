import CoreVideo
import Geometry
import ImageIO
import Synchronization
import VideoToolbox
import UpdraftCore
import XCTest
@testable import Capture

final class TestDisplays: DisplayCaptureSource {
    let pointer = Mutex(CGPoint(x: 20, y: 30))
    let snapshots = Mutex([UInt32: RawFrame]())
    let requests = Mutex([[UInt32]]())
    let fence = DisplayFrameFence()
    let left = CGRect(x: -640, y: -80, width: 640, height: 360)
    let main = CGRect(x: 0, y: 0, width: 640, height: 400)
    let below = CGRect(x: 0, y: 400, width: 200, height: 400)
    /// Changing it is a real geometry change (a display switched resolution).
    let mainScale = Mutex<CGFloat>(2)

    func capture(_ displays: [DisplayInfo], excluding: Set<String>) async throws -> [UInt32: RawFrame] {
        XCTAssertEqual(excluding, ["private"])
        let ids = displays.map(\.displayID)
        requests.withLock { $0.append(ids) }
        return snapshots.withLock { $0.filter { ids.contains($0.key) } }
    }

    func layout() throws -> DisplayLayout {
        try DisplayLayout(primaryID: 1, screens: [(1, main, mainScale.withLock { $0 }), (2, left, 1), (3, below, 1)],
                          pointer: pointer.withLock { $0 }, fence: fence)
    }

    func frames() throws -> [UInt32: RawFrame] {
        var frames: [UInt32: RawFrame] = [:]
        for d in try layout().displays {
            let size = ScreenPolicy.size(for: d)
            let w = Int(size.width), h = Int(size.height)
            var pixel: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &pixel), kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixel)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(buffer, []), kCVReturnSuccess)
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
            for y in 0..<h {
                // Opaque red upper half, blue lower half.
                let line = base.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer))
                line.assumingMemoryBound(to: UInt32.self).update(repeating: y < h / 2 ? 0xffff0000 : 0xff0000ff, count: w)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let meta = try FrameMeta(pixelSize: size, quartzRegion: d.frame, displayID: d.displayID,
                                     layoutVersion: d.layoutVersion)
            frames[d.displayID] = RawFrame(buffer: buffer, meta: meta, capturedAt: .now)
        }
        return frames
    }
}

private struct FakeWindowSource: WindowCaptureSource {
    let candidates: [CaptureWindow]
    var preferred: [CGWindowID] = []
    var axSizes: [CGWindowID: CGSize] = [:]
    func axSize(pid: Int32, windowID: CGWindowID) -> CGSize? { axSizes[windowID] }
    func preferredWindowIDs(pid: Int32) -> [CGWindowID] { preferred }
    func windows(pid: Int32) async throws -> [CaptureWindow] { candidates }
}

@MainActor
final class VisionShotTests: XCTestCase {
    private let displays = TestDisplays()
    private let screen = RecorderScreen()

    private func windowRecorder(_ windows: [CaptureWindow], preferred: [CGWindowID] = [],
                                axSizes: [CGWindowID: CGSize] = [:]) async throws -> PreRollRecorder {
        let source = FakeWindowSource(candidates: windows, preferred: preferred, axSizes: axSizes)
        let recorder = PreRollRecorder(excluding: ["private"], audio: RecorderAudio(), screen: screen,
                                       monitor: RecorderTimeline(), windowSource: source, displaySource: displays,
                                       layout: { [displays] in try displays.layout() })
        try await recorder.start(mode: .standby)
        return recorder
    }

    func testThumbnailUsesSelectedWindowPointSizesAndKeepsNativePixels() async throws {
        let pid: Int32 = 1_000_000
        let sc = CGSize(width: 53, height: 108)
        let ax = CGSize(width: 627, height: 877)
        let windows = (1...5).map { n in
            CaptureWindow(pid: pid, bundleID: "editor", layer: 0, frame: CGRect(origin: .zero, size: sc),
                          isOnScreen: true, windowID: CGWindowID(n)) { _ in
                let ctx = try XCTUnwrap(CGContext(data: nil, width: 106, height: 216, bitsPerComponent: 8,
                                                   bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                   bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                return try XCTUnwrap(ctx.makeImage())
            }
        }
        let sizes: [CGWindowID: CGSize] = [1: ax, 2: sc, 4: CGSize(width: 106, height: 216),
                                           5: CGSize(width: 107, height: 108)]
        let recorder = try await windowRecorder(windows, preferred: [1], axSizes: sizes)
        defer { recorder.pause() }
        for id: CGWindowID in 1...5 {
            let shot = try await recorder.shot(.window(pid: pid, windowID: id))
            XCTAssertEqual(shot.gray.count, 32 * 32)
            XCTAssertEqual(shot.axSize, sizes[id])
            XCTAssertEqual(shot.scSize, sc)
            XCTAssertEqual(shot.pixelSize, CGSize(width: 106, height: 216))
            _ = try decoded(shot)
            if id == 1 || id == 5 {
                XCTAssertTrue(shot.isThumbnail)
                XCTAssertTrue(shot.note?.contains("缩略图") == true)
                XCTAssertThrowsError(try shot.toGlobal(.zero)) { XCTAssertEqual($0 as? VisionError, .outsideImage) }
            } else {
                XCTAssertFalse(shot.isThumbnail)
                XCTAssertNil(shot.note)
                XCTAssertEqual(try shot.toGlobal(.zero), .zero)
            }
        }
    }

    func testWindowAXPriorityAndMetadataWithStageManagerAndMenuBars() async throws {
        let pid: Int32 = 1_000_000
        func candidate(_ id: CGWindowID, _ title: String?, _ w: CGFloat, _ h: CGFloat) -> CaptureWindow {
            CaptureWindow(pid: pid, bundleID: "editor", layer: 0,
                          frame: CGRect(x: 0, y: 0, width: w, height: h), isOnScreen: false,
                          windowID: id, title: title) { _ in
                let ctx = try XCTUnwrap(CGContext(data: nil, width: 800, height: 500, bitsPerComponent: 8,
                                                   bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                   bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                return try XCTUnwrap(ctx.makeImage())
            }
        }
        let windows = [candidate(1, "未命名", 48, 30), candidate(2, "Main", 100, 80),
                       candidate(3, "bg-codex.rtf", 150, 100), candidate(4, nil, 640, 80),
                       candidate(5, "Menu", 1280, 20), candidate(6, nil, 50, 900)]
        let cases: [([CGWindowID], CGWindowID)] = [([1, 2], 1), ([2], 2), ([91, 2], 2), ([91, 92], 3)]
        for (preferred, expected) in cases {
            let recorder = try await windowRecorder(windows, preferred: preferred)
            let shot = try await recorder.shot(.window(pid: pid))
            XCTAssertEqual(shot.windowID, expected)
            XCTAssertEqual(shot.windowTitle, windows[Int(expected) - 1].title)
            XCTAssertEqual(shot.pixelSize, CGSize(width: 800, height: 500))
            XCTAssertThrowsError(try shot.toGlobal(.zero))
            let pinned = try await recorder.shot(.window(pid: pid, windowID: 1))
            XCTAssertEqual(pinned.windowID, 1)
            await recorder.stop()
        }
    }

    func testWindowChoosesLargestLayerZeroAndMapsUnclippedFrame() async throws {
        let rect = CGRect(x: -720, y: -30, width: 500, height: 250)
        let pid: Int32 = 1_000_000
        let window = CaptureWindow(pid: pid, bundleID: "editor", layer: 0, frame: rect, isOnScreen: true) { limit in
            XCTAssertEqual(limit, 320)
            let context = try XCTUnwrap(CGContext(data: nil, width: 1000, height: 500, bitsPerComponent: 8,
                                                   bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            return try XCTUnwrap(context.makeImage())
        }
        let unexpected: @Sendable (Int) throws -> CGImage = { _ in throw VisionError.invalidRequest }
        let recorder = try await windowRecorder([
            .init(pid: pid + 1, bundleID: "other", layer: 0, frame: displays.main, isOnScreen: true, capture: unexpected),
            .init(pid: pid, bundleID: "editor", layer: 1, frame: displays.main, isOnScreen: true, capture: unexpected),
            .init(pid: pid, bundleID: "editor", layer: 0, frame: displays.below, isOnScreen: true, capture: unexpected),
            window
        ])
        XCTAssertNil(recorder.latestRaw())
        let shot = try await recorder.shot(.window(pid: pid), maxLongEdge: 320)
        _ = try decoded(shot)
        XCTAssertEqual(shot.pixelSize, CGSize(width: 320, height: 160))
        XCTAssertEqual(shot.regions.first?.quartzRegion, rect)
        XCTAssertEqual(shot.regions.first?.displayID, 2)
        XCTAssertEqual(try shot.toGlobal(CGPoint(x: 160, y: 80)), CGPoint(x: -470, y: 95))
        await recorder.stop()
    }

    func testOffscreenWindowReturnsImageWithoutClickCoordinates() async throws {
        let window = CaptureWindow(pid: 1_000_000, bundleID: "editor", layer: 0,
                                   frame: displays.main, isOnScreen: false) { _ in
            let context = try XCTUnwrap(CGContext(data: nil, width: 800, height: 500, bitsPerComponent: 8,
                                                   bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            return try XCTUnwrap(context.makeImage())
        }
        let recorder = try await windowRecorder([window])
        let shot = try await recorder.shot(.window(pid: 1_000_000))
        _ = try decoded(shot)
        XCTAssertThrowsError(try shot.toGlobal(.zero)) { XCTAssertEqual($0 as? VisionError, .outsideImage) }
        await recorder.stop()
    }

    func testExcludedWindowRejectedBeforePixelAccess() async throws {
        let recorder = try await windowRecorder([
            CaptureWindow(pid: 1_000_000, bundleID: "private", layer: 0,
                          frame: displays.main, isOnScreen: true) { _ in throw VisionError.invalidRequest }
        ])
        do {
            _ = try await recorder.shot(.window(pid: 1_000_000))
            XCTFail("Captured an excluded app")
        } catch VisionError.missingFrame {}
        await recorder.stop()
    }

    private func start() async throws -> PreRollRecorder {
        let frames = try displays.frames()
        displays.snapshots.withLock { $0 = frames }
        let recorder = PreRollRecorder(excluding: ["private"], audio: RecorderAudio(), screen: screen,
                                       monitor: RecorderTimeline(), displaySource: displays,
                                       layout: { [displays] in try displays.layout() })
        try await recorder.start(mode: .standby)
        return recorder
    }

    func testDisplayWithoutStreamCapturesOnlyRequestedDisplayAndSamplesRenderedPixels() async throws {
        let recorder = try await start()
        let shot = try await recorder.shot(.display(containing: CGPoint(x: -60, y: 0)))
        XCTAssertEqual(displays.requests.withLock { $0 }, [[2]])
        XCTAssertTrue(screen.state.withLock { $0.starts.isEmpty })
        let raw = try XCTUnwrap(displays.snapshots.withLock { $0[2] })
        XCTAssertEqual(shot.gray, GraySample.make(raw, rect: displays.left))
        XCTAssertEqual(shot.gray.count, 32 * 32)
        XCTAssertNotEqual(shot.gray.first, shot.gray.last)
        await recorder.stop()
    }

    func testCompositeReusesFreshTileAndFillsExpiredAndMissingTiles() async throws {
        let layout = try displays.layout()
        let frames = try displays.frames()
        displays.snapshots.withLock { $0 = frames }
        let main = try XCTUnwrap(frames[1])
        let left = try XCTUnwrap(frames[2])
        let renderer = VisionRenderer()
        let streamFrames: [UInt32: RawFrame] = [
            1: RawFrame(buffer: main.buffer, meta: main.meta, capturedAt: .now),
            2: RawFrame(buffer: left.buffer, meta: left.meta, capturedAt: Date(timeIntervalSinceNow: -1))
        ]
        let shot = try await renderer.render(.composite, maxLongEdge: 640, quality: 0.7,
                                              layout: layout, frames: streamFrames,
                                              currentLayout: { [displays] in try displays.layout() },
                                              windowSource: FakeWindowSource(candidates: []),
                                              excluding: ["private"], displaySource: displays)
        XCTAssertEqual(displays.requests.withLock { $0 }, [[2, 3]])
        XCTAssertEqual(shot.regions.map(\.displayID), [1, 2, 3])
        XCTAssertEqual(shot.gray.count, 32 * 32)
    }

    private func decoded(_ shot: VisionShot) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(shot.jpeg as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(CGSize(width: image.width, height: image.height), shot.pixelSize)
        return image
    }

    func testStandbyCornerClipsAndUsesTopLeftPixels() async throws {
        let recorder = try await start()
        let shot = try await recorder.shot(.aroundPoint(.zero))
        XCTAssertEqual(displays.requests.withLock { $0 }, [[1]])
        XCTAssertEqual(Set(shot.gray).count, 1)
        XCTAssertEqual(shot.regions.first?.quartzRegion, CGRect(x: 0, y: 0, width: 320, height: 200))
        XCTAssertEqual(shot.pixelSize, CGSize(width: 640, height: 400))
        XCTAssertEqual(try shot.toGlobal(CGPoint(x: 60, y: 20)), CGPoint(x: 30, y: 10))
        let image = try decoded(shot)
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let pixel = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
        XCTAssertGreaterThan(pixel[0], 225)
        XCTAssertLessThan(pixel[2], 30)
        XCTAssertEqual(recorder.mode, .standby)
        try await recorder.start(mode: .active)
        let edge = try await recorder.shot(.rect(CGRect(x: -48, y: 250, width: 40, height: 40), padding: 12))
        XCTAssertEqual(displays.requests.withLock { $0 }, [[1], [2]])
        XCTAssertEqual(edge.regions.first?.quartzRegion, CGRect(x: -60, y: 238, width: 60, height: 42))
        await recorder.stop()
        do {
            _ = try await recorder.shot(.composite)
            XCTFail("Stopped recorder exposed a frame")
        } catch VisionError.missingFrame {}
    }

    func testCompositeMappingPaddingAndFence() async throws {
        displays.pointer.withLock { $0 = CGPoint(x: -50, y: 0) }
        let recorder = try await start()
        let shot = try await recorder.shot(.composite, maxLongEdge: 480)
        _ = try decoded(shot)
        XCTAssertEqual(shot.regions.map(\.displayID), [2, 1, 3])
        XCTAssertEqual(shot.regions.map(\.imageRect), [
            CGRect(x: 0, y: 0, width: 480, height: 270),
            CGRect(x: 480, y: 0, width: 288, height: 180),
            CGRect(x: 480, y: 180, width: 90, height: 180)
        ])
        for tile in shot.regions {
            let point = try shot.toGlobal(CGPoint(x: tile.imageRect.midX, y: tile.imageRect.midY))
            XCTAssertEqual(point.x, tile.quartzRegion.midX, accuracy: 0.001)
            XCTAssertEqual(point.y, tile.quartzRegion.midY, accuracy: 0.001)
        }
        XCTAssertThrowsError(try shot.toGlobal(CGPoint(x: 700, y: 300))) {
            XCTAssertEqual($0 as? VisionError, .outsideImage)
        }
        // The user moving the mouse to another display doesn't move any pixel: coordinates stay valid
        // (this used to fail every overlay on a two-display Mac while the user kept working).
        let before = try shot.toGlobal(.zero)
        displays.pointer.withLock { $0 = CGPoint(x: 100, y: 50) }
        XCTAssertEqual(try shot.toGlobal(.zero), before)
        displays.pointer.withLock { $0 = CGPoint(x: -50, y: 0) }
        XCTAssertEqual(try shot.toGlobal(.zero), before)
        // A real geometry change does invalidate them.
        displays.mainScale.withLock { $0 = 1 }
        XCTAssertThrowsError(try shot.toGlobal(.zero)) { XCTAssertEqual($0 as? VisionError, .staleDisplay) }
        displays.mainScale.withLock { $0 = 2 }
        let current = try await recorder.shot(.display())
        XCTAssertEqual(current.regions.first?.displayID, 2)
        let explicit = try await recorder.shot(.display(containing: .zero))
        XCTAssertEqual(explicit.regions.first?.displayID, 1)
        await recorder.stop()
    }

    func testMissingAndInvalidRequestsFailClosed() async throws {
        let recorder = try await start()
        displays.snapshots.withLock { $0[2] = nil }
        do {
            _ = try await recorder.shot(.composite)
            XCTFail("Missing display silently dropped")
        } catch VisionError.missingFrame {}
        do {
            _ = try await recorder.shot(.rect(.zero))
            XCTFail("Empty crop")
        } catch VisionError.invalidRequest {}
        do {
            _ = try await recorder.shot(.display(containing: CGPoint(x: 5000, y: 100)))
            XCTFail("Outside all displays")
        } catch VisionError.outsideImage {}
        await recorder.stop()
    }

    func testRepeatedOnDemandShotsKeepGeometry() async throws {
        let recorder = try await start()
        for request in [VisionRequest.aroundPoint(.zero), .display(), .composite] {
            let first = try await recorder.shot(request)
            let start = ContinuousClock.now
            for _ in 0..<10 {
                let next = try await recorder.shot(request)
                XCTAssertEqual(next.regions, first.regions)
            }
            print("VisionShot \(first.pixelSize) mean \(start.duration(to: .now) / 10)")
        }
        await recorder.stop()
    }

    func testOnDemandEncodedFrameAndIDRValidation() async throws {
        let recorder = try await start()
        let shot = try await recorder.shot(.display(), maxLongEdge: 640)
        let jpeg = try shot.encodedFrame(includeH264: false)
        XCTAssertNil(jpeg.h264AnnexB)
        XCTAssertEqual(jpeg.jpeg, shot.jpeg)
        XCTAssertEqual(jpeg.pointsPerPixel, 1)
        XCTAssertEqual(jpeg.pixelWidth, 640)
        XCTAssertEqual(jpeg.pixelHeight, 400)
        let mock = try shot.encodedFrame(includeH264: true) { buffer in
            XCTAssertEqual(CVPixelBufferGetWidth(buffer), 640)
            XCTAssertEqual(CVPixelBufferGetHeight(buffer), 400)
            func packet(_ nal: UInt8) throws -> H264Packet {
                try H264Packet(avcc: Data([0, 0, 0, 2, nal, 9]), lengthBytes: 4,
                               parameterSets: [Data([0x67, 1]), Data([0x68, 2])],
                               timestamp: .zero, isKeyFrame: true, requireIDR: true)
            }
            XCTAssertThrowsError(try packet(0x41))
            return try packet(0x65).annexB
        }
        XCTAssertEqual(mock.h264AnnexB, Data([0, 0, 0, 1, 0x67, 1, 0, 0, 0, 1, 0x68, 2, 0, 0, 0, 1, 0x65, 9]))
        await recorder.stop()
    }

    func testVideoToolboxStillContainsSPSPPSAndIDR() async throws {
        let recorder = try await start()
        let shot = try await recorder.shot(.display(), maxLongEdge: 640)
        await recorder.stop()
        let frame: EncodedFrame
        do {
            frame = try shot.encodedFrame(includeH264: true)
        } catch H264EncoderError.videoToolbox(kVTCouldNotFindVideoEncoderErr) {
            throw XCTSkip("No VideoToolbox H.264 encoder in this environment")
        }
        let bytes = try XCTUnwrap(frame.h264AnnexB)
        var types = [UInt8]()
        var offset = 0
        while let start = bytes.range(of: Data([0, 0, 0, 1]), in: offset..<bytes.count) {
            offset = start.upperBound
            types.append(bytes[offset] & 0x1f)
        }
        XCTAssertEqual(Array(types.prefix(2)), [7, 8])
        XCTAssertTrue(types.contains(5))
        XCTAssertFalse(types.contains(1))
    }
}
