import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import CUA

@Suite struct ScreenshotCacheTests {
    final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1000)
    }

    @Test func returnsByIdOrNewestAndOnlyForTheSameApp() async throws {
        let cache = ScreenshotCache<String>()
        cache.store(id: 1, keys: ["calc", "42"], windowFrame: nil, frames: [:]) { "one" }
        cache.store(id: 2, keys: ["calc", "42"], windowFrame: nil, frames: [3: CGRect(x: 1, y: 2, width: 3, height: 4)]) { "two" }
        cache.store(id: 9, keys: ["notes"], windowFrame: nil, frames: [:]) { "notes" }
        #expect(try await cache.shot(app: "calc", id: 1).shot == "one")
        let newest = try await cache.shot(app: "42", id: nil)
        #expect(newest.id == 2 && newest.shot == "two" && newest.frames[3]?.width == 3)
        // Another app's id is not reachable through this app.
        await #expect(throws: (any Error).self) { try await cache.shot(app: "calc", id: 9) }
        await #expect(throws: (any Error).self) { try await cache.shot(app: "mail", id: nil) }
    }

    @Test func boundedByCountAndAgeAndEvictionCancelsCapture() async throws {
        let clock = Clock()
        let cache = ScreenshotCache<Int>(limit: 2, maxAge: 60, now: { clock.now })
        let started = AsyncStream<Void>.makeStream()
        cache.store(id: 1, keys: ["a"], windowFrame: nil, frames: [:]) {
            started.continuation.yield()
            try await Task.sleep(for: .seconds(30))
            return 1
        }
        for await _ in started.stream { break }
        cache.store(id: 2, keys: ["a"], windowFrame: nil, frames: [:]) { 2 }
        cache.store(id: 3, keys: ["a"], windowFrame: nil, frames: [:]) { 3 }
        #expect(cache.count == 2)
        await #expect(throws: (any Error).self) { try await cache.shot(app: "a", id: 1) }
        clock.now += 61
        await #expect(throws: (any Error).self) { try await cache.shot(app: "a", id: nil) }
        #expect(cache.count == 0)
    }

    @Test func captureErrorsReachTheCaller() async {
        struct Thumb: Error {}
        let cache = ScreenshotCache<Int>()
        cache.store(id: 5, keys: ["a"], windowFrame: nil, frames: [:]) { throw Thumb() }
        await #expect(throws: Thumb.self) { try await cache.shot(app: "a", id: 5) }
        cache.clear()
        #expect(cache.count == 0)
    }

    @Test func cropMapsScreenPointsToRetinaPixels() throws {
        // 200×100 pt window at (1000, 500), captured at 2×.
        let ctx = CGContext(data: nil, width: 400, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(dest))
        let window = CGRect(x: 1000, y: 500, width: 200, height: 100)
        let part = try JPEGCrop.crop(out as Data, windowFrame: window, region: CGRect(x: 1010, y: 520, width: 50, height: 30))
        let image = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(part as CFData, nil)!, 0, nil)!
        #expect(image.width == 100 && image.height == 60)
        // Clipped to the window; fully outside fails.
        let edge = try JPEGCrop.crop(out as Data, windowFrame: window, region: CGRect(x: 1180, y: 590, width: 50, height: 50))
        let clipped = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(edge as CFData, nil)!, 0, nil)!
        #expect(clipped.width == 40 && clipped.height == 20)
        #expect(throws: (any Error).self) {
            try JPEGCrop.crop(out as Data, windowFrame: window, region: CGRect(x: 0, y: 0, width: 10, height: 10))
        }
    }
}
