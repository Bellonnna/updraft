import Foundation
import UpdraftCore

/// Holds the turn-frame source and the frame fetched for the current utterance.
/// The fetch starts when the user stops talking, so it overlaps end-of-turn detection / transcription
/// and normally adds no latency; a slow fetch is dropped after `deadline` rather than delaying the reply.
final class TurnFramePrefetch: @unchecked Sendable {
    private let lock = NSLock()
    private var source: TurnFrameSource?
    private var pending: Task<TurnFrame?, Never>?
    let deadline: Duration

    init(deadline: Duration = .milliseconds(300)) { self.deadline = deadline }

    var isEnabled: Bool { lock.withLock { source != nil } }

    func setSource(_ s: TurnFrameSource?) { lock.withLock { source = s; pending?.cancel(); pending = nil } }

    /// Start fetching for the utterance that just ended. Repeated calls before `take()` keep the first fetch.
    func start() {
        lock.withLock {
            guard let source, pending == nil else { return }
            pending = Task { await source() }
        }
    }

    /// The frame for this turn (starting a fetch now if none is running), or nil after the deadline.
    func take() async -> TurnFrame? {
        start()
        guard let task = lock.withLock({ () -> Task<TurnFrame?, Never>? in defer { pending = nil }; return pending }) else { return nil }
        // Race the fetch against the deadline without a task group: a group would wait for the slow child.
        let deadline = self.deadline
        let once = ResumeOnce<TurnFrame?>()
        return await withCheckedContinuation { cont in
            once.set(cont)
            Task { once.resume(await task.value) }
            Task { try? await Task.sleep(for: deadline); if once.resume(nil) { task.cancel() } }
        }
    }

    /// Drop a fetch for an utterance that won't become a turn (e.g. cancelled or empty).
    func discard() { lock.withLock { pending?.cancel(); pending = nil } }
}

/// Resumes a continuation exactly once; later calls are ignored. `set` must run before any `resume`
/// (take() sets it inside withCheckedContinuation before starting the racing tasks).
final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Never>?

    func set(_ c: CheckedContinuation<T, Never>) { lock.withLock { cont = c } }

    /// Returns whether this call was the one that resumed.
    @discardableResult
    func resume(_ value: T) -> Bool {
        guard let c = lock.withLock({ () -> CheckedContinuation<T, Never>? in defer { cont = nil }; return cont }) else { return false }
        c.resume(returning: value)
        return true
    }
}
