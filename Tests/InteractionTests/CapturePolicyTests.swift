import XCTest
@testable import Interaction
import UpdraftCore

/// Screen capture follows what the model can use: no standing stream, frame rate capped per provider,
/// no speculative sessions on providers that count or bill them.
final class CapturePolicyTests: XCTestCase {
    final class RecordingContext: ContextSource, @unchecked Sendable {
        private let lock = NSLock()
        private var _fps: [Int] = []
        var fps: [Int] { lock.withLock { _fps } }
        func snapshot(for source: WakeSource) async -> ContextPack { ContextPack(wakeSource: source) }
        func liveFrames() -> AsyncStream<EncodedFrame> { AsyncStream { _ in } }
        func setLiveFPS(_ fps: Int) async { lock.withLock { _fps.append(fps) } }
    }

    func testMeteredProviderIsNotConnectedSpeculatively() async {
        let p = FakeProvider(); p.speculative = false
        let ic = InteractionController(provider: p, hub: TaskHub())
        await ic.prewarm()
        XCTAssertFalse(p.log.contains { $0.hasPrefix("connect") })
        await ic.stop()
    }

    func testLiveFrameRateIsCappedByTheProvider() async throws {
        let p = FakeProvider(); p.maxFPS = 1
        let ctx = RecordingContext()
        let ic = InteractionController(provider: p, hub: TaskHub(), context: ctx)
        try await ic.wake(.hotkey)
        let capped = await eventually { !ctx.fps.isEmpty }
        XCTAssertTrue(capped)
        XCTAssertTrue(ctx.fps.allSatisfy { $0 <= 1 }, "Gemini-like providers keep 1 fps; got \(ctx.fps)")
        await ic.stop()
    }

    func testTurnFrameSkipsAnUnchangedScreenUsingTheShotsOwnSignature() async throws {
        let vision = FakeVision()
        vision.signature = [UInt8](repeating: 100, count: 1024)
        let ic = InteractionController(provider: FakeProvider(), hub: TaskHub(), vision: vision)
        try await ic.wake(.hotkey)
        let first = await ic.turnFrame()
        XCTAssertNotNil(first)
        first?.delivered()
        try await Task.sleep(nanoseconds: 50_000_000)
        let again = await ic.turnFrame()
        XCTAssertNil(again, "same screen as the one the model already has")
        vision.signature = [UInt8](repeating: 10, count: 1024)
        let changed = await ic.turnFrame()
        XCTAssertNotNil(changed)
        await ic.stop()
    }
}
