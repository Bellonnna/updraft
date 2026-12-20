import CoreVideo
import Geometry
import Synchronization
import XCTest
@testable import Capture

@MainActor
final class RegionWatchTests: XCTestCase {
    private let rect = CGRect(x: -64, y: 10, width: 32, height: 32)

    private func frame(_ level: UInt8, outside: UInt8 = 0, at time: Double, version: UInt64 = 1) throws -> RawFrame {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(buffer)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(pixels, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels))
        for y in 0..<64 {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(pixels)).assumingMemoryBound(to: UInt8.self)
            for x in 0..<64 {
                let value = (x < 32 && y < 32) ? level : outside
                for channel in 0..<3 { row[4 * x + channel] = value }
                row[4 * x + 3] = 255
            }
        }
        let meta = try FrameMeta(pixelSize: CGSize(width: 64, height: 64),
                                 quartzRegion: CGRect(x: -64, y: 10, width: 64, height: 64),
                                 displayID: 3, layoutVersion: version)
        return RawFrame(buffer: pixels, meta: meta, capturedAt: Date(timeIntervalSince1970: time))
    }

    private func changes(_ frames: [RawFrame], initial: RawFrame? = nil) async -> [RegionChange] {
        let input = AsyncStream<RawFrame>.makeStream()
        let events = RegionWatch.stream(rect: rect, threshold: 0.08, minInterval: .milliseconds(500),
                                        frames: input.stream, initial: initial.map { [3: $0] } ?? [:])
        for frame in frames { input.continuation.yield(frame) }
        input.continuation.finish()
        var result = [RegionChange]()
        for await event in events { result.append(event) }
        return result
    }

    func testOutsideRegionAndSmallChangesDoNotTrigger() async throws {
        let events = try await changes([frame(0, at: 0), frame(0, outside: 255, at: 1),
                                        frame(1, at: 2), frame(255, at: 3, version: 2)])
        XCTAssertTrue(events.isEmpty)
    }

    func testChangeComparedToInitialAndThrottledByCaptureTime() async throws {
        let events = try await changes([frame(255, at: 1), frame(0, at: 1.25), frame(255, at: 1.5)],
                                       initial: frame(0, at: 0))
        XCTAssertEqual(events.map(\.at.timeIntervalSince1970), [1, 1.5])
        for event in events {
            XCTAssertEqual(event.rect, rect)
            XCTAssertEqual(event.score, 1, accuracy: 0.02)
        }
    }

    func testCancellingSubscriberStopsRawStream() async throws {
        let stopped = Mutex(false)
        let input = AsyncStream<RawFrame>.makeStream()
        input.continuation.onTermination = { _ in stopped.withLock { $0 = true } }
        let events = RegionWatch.stream(rect: rect, threshold: 0.08, minInterval: .zero, frames: input.stream)
        let consumer = Task {
            for await _ in events {}
        }
        await Task.yield()
        consumer.cancel()
        await consumer.value
        let end = ContinuousClock.now + .seconds(1)
        while !stopped.withLock({ $0 }), ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(stopped.withLock { $0 })
    }
}
