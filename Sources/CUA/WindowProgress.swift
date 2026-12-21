import CoreGraphics
import Foundation
import Synchronization

struct WindowSignature: Sendable {
    static let side = 32
    private let pixels: [UInt8]

    init?(_ image: CGImage) {
        let n = Self.side
        var bytes = [UInt8](repeating: 0, count: n * n)
        guard bytes.withUnsafeMutableBytes({ raw -> Bool in
            guard let canvas = CGContext(data: raw.baseAddress, width: n, height: n, bitsPerComponent: 8,
                                         bytesPerRow: n, space: CGColorSpaceCreateDeviceGray(),
                                         bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            canvas.interpolationQuality = .medium
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }) else { return nil }
        pixels = bytes
    }

    /// Ignore small luminance variations from resampling. Even a small changed
    /// region matters for a canvas embedded in a much larger browser window.
    func changedRatio(to other: Self) -> Double {
        let count = zip(pixels, other.pixels).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) >= 8 ? 1 : 0) }
        return Double(count) / Double(pixels.count)
    }
}

// Budget (measured on M-series, cached filter): capture p50 12 ms / p95 17 ms, so settle one 60 Hz frame (16 ms)
// and leave ~23 ms for the after-capture inside the 39 ms deadline. A coalesced sleep would eat that slack.
// One-shot only, cancelled immediately on delivery or task cancellation.
private func deadlineTimer(at deadline: ContinuousClock.Instant,
                           fire: @escaping @Sendable () -> Void) -> DispatchSourceTimer {
    let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .global(qos: .userInitiated))
    timer.setEventHandler(handler: fire)
    let remaining = max(0, ContinuousClock.now.duration(to: deadline).millisecondsDouble)
    timer.schedule(deadline: .now() + remaining / 1000, leeway: .nanoseconds(0))
    timer.activate()
    return timer
}

final class WindowSampler: Sendable {
    typealias Source = @Sendable (pid_t, CGWindowID) async throws -> CGImage?
    private let source: Source
    private let settleDelay: Duration

    init(settleDelay: Duration = .milliseconds(16), source: @escaping Source) {
        self.settleDelay = settleDelay
        self.source = source
    }

    // Each request owns its channel. A late SCK callback cannot occupy the next
    // request's slot, nor deliver a stale image to it. Don't join a cancelled
    // SCK task: that would make our deadline depend on the WindowServer.
    final class Pending: Sendable {
        private let frames: AsyncStream<WindowSignature>
        private let sink: AsyncStream<WindowSignature>.Continuation
        private let capture: Task<Void, Never>

        init(source: @escaping Source, pid: pid_t, window: CGWindowID) {
            let (stream, sink) = AsyncStream<WindowSignature>.makeStream(bufferingPolicy: .bufferingNewest(1))
            frames = stream
            self.sink = sink
            capture = Task.detached(priority: .userInitiated) {
                defer { sink.finish() }
                guard !Task.isCancelled, let image = try? await source(pid, window), !Task.isCancelled,
                      let signature = WindowSignature(image) else { return }
                sink.yield(signature)
            }
        }

        deinit { capture.cancel() }

        func value(until deadline: ContinuousClock.Instant) async -> WindowSignature? {
            defer { capture.cancel() }
            guard !Task.isCancelled, .now < deadline else { return nil }
            let timer = deadlineTimer(at: deadline) { [sink] in sink.finish() }
            defer { timer.cancel() }
            var iterator = frames.makeAsyncIterator()
            return await iterator.next()
        }
    }

    func start(pid: pid_t, window: CGWindowID) -> Pending {
        Pending(source: source, pid: pid, window: window)
    }

    func finish(_ baseline: Pending, pid: pid_t, window: CGWindowID, settle: AXSettle) async
        -> (WindowSignature, WindowSignature)? {
        // One deadline for collection, settling and capture. Reserve a millisecond
        // for cancellation and returning to the actor. Dispatch/verification overlap
        // the baseline and any elapsed post-dispatch time counts toward settling.
        let deadline = ContinuousClock.now + .milliseconds(39)
        guard let before = await baseline.value(until: deadline) else { return nil }
        await settle.wait(for: settleDelay)
        guard !Task.isCancelled, .now < deadline,
              let after = await start(pid: pid, window: window).value(until: deadline) else { return nil }
        return (before, after)
    }
}

/// Step-local: a notification from an earlier step must not settle the last one.
final class AXSettle: Sendable {
    // A notification posted during dispatch can race the post-dispatch arm.
    // Giving each generation its own channel also isolates delayed timer callbacks.
    private struct Generation: Sendable {
        let start = ContinuousClock.now
        let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }
    private let current = Mutex<Generation?>(nil)

    func arm() {
        let previous = current.withLock { state in
            let old = state
            state = Generation()
            return old
        }
        previous?.signal.continuation.finish()
    }
    func notify() {
        current.withLock { $0?.signal.continuation }?.yield(())
    }
    func wait(for delay: Duration = .milliseconds(16)) async {
        guard let generation = current.withLock({ $0 }) else { return }
        let signal = generation.signal
        let end = generation.start + delay
        guard ContinuousClock.now < end else { return }
        let timer = deadlineTimer(at: end) { [signal] in signal.continuation.finish() }
        defer { timer.cancel() }
        var iterator = signal.stream.makeAsyncIterator()
        _ = await iterator.next()
    }
}

extension CUAAction {
    var countsForProgress: Bool {
        switch self {
        case .click, .typeText, .typeTextAt, .press, .pressKey, .pressKeyAt: true
        case .axAction(_, let name): name == "AXPress"
        default: false
        }
    }
}

final class AXEvidence: Sendable {
    private let state = Mutex((armed: false, changed: false))
    func arm() { state.withLock { $0.armed = true } }
    func notify() { state.withLock { if $0.armed { $0.changed = true } } }
    var changed: Bool { state.withLock { $0.changed } }

    /// A positive probe is evidence only if the condition wasn't already true.
    /// No extra AX reads. A truncated outline can't establish absence.
    func verified(_ expectation: Expectation, from state: AppState) {
        guard !changed else { return }
        let rows = state.elements
        let effect: Bool
        switch expectation {
        case .none: return
        case .exists(let s): effect = !state.truncated && !rows.contains(where: s.matches)
        case .gone(let s): effect = rows.contains(where: s.matches)
        case .focused(let s): effect = !state.truncated && !rows.contains { $0.focused && s.matches($0) }
        case .windowTitleContains(let text):
            effect = state.windowTitle?.localizedCaseInsensitiveContains(text) == false
        case .valueEquals(let s, let value):
            effect = !state.truncated && !rows.contains { s.matches($0) && $0.value == String(value.prefix(160)) }
        case .selectedTextEquals(let s, let value):
            effect = !state.truncated && !rows.contains {
                s.matches($0) && TextSelection.equals($0.selectedText ?? "", String(value.prefix(60)))
            }
        }
        if effect { notify() }
    }
}

// Inspired by DeskDive's ProgressGuard. Missing frames are unknown, not proof of a missed click.
struct ProgressGuard {
    private var streaks = [pid_t: Int]()

    mutating func record(pid: pid_t, before: WindowSignature, after: WindowSignature,
                         axChanged: Bool, count: Bool, report: inout ActReport) {
        let ratio = before.changedRatio(to: after)
        report.changedRatio = ratio
        report.screenChanged = ratio > 0
        guard count else { return }
        guard ratio == 0, !axChanged else { streaks[pid] = nil; return }
        streaks[pid, default: 0] += 1
        if streaks[pid, default: 0] >= 3 {
            report.warning = "连续 3 次操作画面都没有变化，可能没点中或应用没响应"
        }
    }
}
