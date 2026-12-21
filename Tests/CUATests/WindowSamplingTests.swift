import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit
import Synchronization
import XCTest
@testable import CUA

private func tile() -> CGImage? {
    CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32,
              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)?.makeImage()
}

final class WindowSamplingTests: XCTestCase {
    func testStripTransitionEvictsCachedFilterAndProducesNoProgressPair() async {
        final class Filter: Sendable {
            let geometry: WindowSnapshots.CaptureGeometry
            init(_ frame: CGRect) {
                geometry = .init(frame: frame, contentSize: frame.size, axSize: frame.size, displays: [])
            }
        }
        let full = CGRect(x: 30, y: 40, width: 960, height: 700)
        let strip = CGRect(x: -80, y: 490, width: 137, height: 159)
        let bounds = Mutex(full)
        let store = ProgressFilterCache<Filter>(current: { _, id, filter in
            let live = WebWindow(onScreen: true, bounds: bounds.withLock { $0 })
            return (try? filter.geometry.validate(windowID: id, live: live)) != nil
        })
        await store.insert(Filter(full), pid: 42, id: 72)
        let sampler = WindowSampler(settleDelay: .zero) { pid, id in
            guard await store.get(pid: pid, id: id) != nil else { return nil }
            bounds.withLock { $0 = strip }
            return tile()
        }
        let pair = await sampler.finish(sampler.start(pid: 42, window: 72), pid: 42, window: 72, settle: AXSettle())
        XCTAssertNil(pair)
        bounds.withLock { $0 = full }
        let stale = await store.get(pid: 42, id: 72)
        XCTAssertNil(stale)
    }

    func testWindowOwnerLatency() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["UPDRAFT_R27_OWNER_BENCH"] == "1" else { throw XCTSkip("Opt-in CGWindow timing") }
        let requested = env["UPDRAFT_R27_WINDOW"].flatMap(UInt32.init)
        let visible = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [NSDictionary]
        let id = requested ?? (visible?.first?[kCGWindowNumber] as? NSNumber)?.uint32Value ?? 1
        var samples = [Double]()
        var hits = 0
        for _ in 0..<100 {
            let start = ContinuousClock.now
            let owner = WindowSnapshots.ownerPID(id)
            samples.append(start.duration(to: .now).millisecondsDouble)
            if owner != nil { hits += 1 }
        }
        samples.sort()
        print(String(format: "r27 owner hits=%d/100 p50=%.4fms p95=%.4fms", hits, samples[49], samples[94]))
        guard hits == 100 else { throw XCTSkip("Unavailable or changing window, cannot measure valid hits") }
        XCTAssertLessThan(samples[94], 1)
    }

    func testProcessAndWindowScopedCacheAndLateFailure() async {
        final class Filter: Sendable {}
        let store = ProgressFilterCache<Filter>(ownerPID: { _ in 42 })
        let old = Filter(), fresh = Filter()
        await store.insert(old, pid: 42, id: 2)
        let same = await store.get(pid: 42, id: 2)
        let differentProcess = await store.get(pid: 43, id: 2)
        let differentWindow = await store.get(pid: 42, id: 3)
        XCTAssertTrue(same === old)
        XCTAssertNil(differentProcess)
        XCTAssertNil(differentWindow)
        await store.insert(fresh, pid: 42, id: 2)
        await store.invalidate(old)
        let replacement = await store.get(pid: 42, id: 2)
        XCTAssertTrue(replacement === fresh)
        await store.invalidate(fresh)
        let invalidated = await store.get(pid: 42, id: 2)
        XCTAssertNil(invalidated)
    }

    func testWindowGoneOrReassignedEvictsFilterBeforeUse() async {
        final class Filter: Sendable {}
        let owner = Mutex<pid_t?>(42)
        let store = ProgressFilterCache<Filter> { id in
            XCTAssertEqual(id, 72)
            return owner.withLock { $0 }
        }
        for invalid in [nil, pid_t(43)] {
            await store.insert(Filter(), pid: 42, id: 72)
            owner.withLock { $0 = invalid }
            let stale = await store.get(pid: 42, id: 72)
            XCTAssertNil(stale)
            owner.withLock { $0 = 42 }
            let evicted = await store.get(pid: 42, id: 72)
            XCTAssertNil(evicted)
        }
    }

    func testStalledSourceDoesNotBlockNextSample() async {
        // CheckedContinuation deliberately ignores cancellation, just like a slow SCK request.
        let parked = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let sampler = WindowSampler { _, id in
            if id == 1 {
                await withCheckedContinuation { continuation in parked.withLock { $0 = continuation } }
            }
            return tile()
        }
        let stalled = sampler.start(pid: 42, window: 1)
        defer { parked.withLock { $0?.resume(); $0 = nil } }
        let first = await stalled.value(until: .now + .milliseconds(20))
        XCTAssertNil(first)
        let second = await sampler.start(pid: 42, window: 2).value(until: .now + .milliseconds(100))
        XCTAssertNotNil(second)
    }

    func testSettleIgnoresEarlyNotificationAndWakesForLateOne() async {
        let probe = AXSettle()
        probe.arm() // dispatch phase
        probe.notify()
        let first = ContinuousClock.now
        probe.arm() // post-dispatch generation
        await probe.wait(for: .milliseconds(33))
        XCTAssertGreaterThanOrEqual(first.duration(to: .now), .milliseconds(33))

        let next = AXSettle()
        next.arm()
        let start = ContinuousClock.now
        let notification = Task {
            try? await Task.sleep(for: .milliseconds(3))
            next.notify()
        }
        await next.wait(for: .milliseconds(33))
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(30))
        await notification.value
    }

    func testSettleAndSlowCaptureShareOneDeadline() async {
        let sampler = WindowSampler { _, id in
            if id == 2 { try await Task.sleep(for: .seconds(1)) }
            return tile()
        }
        let settle = AXSettle()
        settle.arm()
        let start = ContinuousClock.now
        let pair = await sampler.finish(sampler.start(pid: 42, window: 1), pid: 42, window: 2, settle: settle)
        XCTAssertNil(pair)
        // Allow scheduler jitter, but not two consecutive capture/settle budgets.
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(60))
    }

    // No activation, event injection or disk output. Set UPDRAFT_R26_WINDOW to a
    // WindowServer number to measure a specific window instead of the first document.
    func testMeasureWindowCapture() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["UPDRAFT_R26_MEASURE"] == "1" else { throw XCTSkip("Set UPDRAFT_R26_MEASURE=1") }
        func stats(_ name: String, _ samples: [Double]) {
            let sorted = samples.sorted()
            guard !sorted.isEmpty else { return }
            func percentile(_ p: Double) -> Double { sorted[Int(ceil(Double(sorted.count) * p)) - 1] }
            print(String(format: "r26 %@ n=%d p50=%.3fms p95=%.3fms", name, sorted.count,
                         percentile(0.5), percentile(0.95)))
        }
        func measurePair(_ sampler: WindowSampler, pid: pid_t, id: CGWindowID, name: String) async {
            var samples: [Double] = []
            var completed = 0
            for _ in 0..<50 {
                let start = ContinuousClock.now
                let pending = sampler.start(pid: pid, window: id)
                let settle = AXSettle()
                settle.arm()
                if await sampler.finish(pending, pid: pid, window: id, settle: settle) != nil { completed += 1 }
                samples.append(start.duration(to: .now).millisecondsDouble)
            }
            stats("\(name) pairs=\(completed)/50", samples)
        }
        await measurePair(WindowSampler { _, _ in tile() }, pid: 1, id: 1, name: "synthetic no-AX")
        let display = CGMainDisplayID()
        let permitted = CGPreflightScreenCaptureAccess()
        guard permitted else { throw XCTSkip("r26 WindowServer display=\(display), capture access=\(permitted)") }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        let requested = env["UPDRAFT_R26_WINDOW"].flatMap(UInt32.init)
        if env["UPDRAFT_R26_WINDOW"] != nil && requested == nil { throw XCTSkip("r26 invalid window ID") }
        guard let window = content.windows.first(where: {
            $0.windowLayer == 0 && $0.owningApplication?.processID != getpid() &&
            (requested != nil || ($0.isOnScreen && $0.frame.height >= 200 && $0.frame.width >= 200)) &&
            (requested == nil || $0.windowID == requested)
        }), let pid = window.owningApplication?.processID else { throw XCTSkip("r26 no document window") }
        let id = window.windowID
        var cold = [Double](), warm = [Double]()
        for i in 0...50 {
            let start = ContinuousClock.now
            guard let image = try await WindowSnapshots.progressImage(pid: pid, windowID: id),
                  WindowSignature(image) != nil else { throw XCTSkip("r26 frame unavailable") }
            let ms = start.duration(to: .now).millisecondsDouble
            if i == 0 { cold.append(ms) } else { warm.append(ms) }
        }
        stats("SCK cold", cold)
        stats("SCK cached", warm)
        await measurePair(WindowSampler(source: WindowSnapshots.progressImage), pid: pid, id: id, name: "SCK no-AX")
    }
}
