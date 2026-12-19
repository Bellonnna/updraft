import Foundation
import Synchronization

/// Append in capture order. A backwards wall-clock jump starts a new history.
private struct History<Value: Sendable>: Sendable {
    var entries: [(at: Date, value: Value)] = []
    let duration: TimeInterval
    let limit: Int

    mutating func prune(at now: Date) {
        let cutoff = now.addingTimeInterval(-duration)
        let count = entries.prefix { $0.at < cutoff }.count
        entries.removeFirst(count)
    }

    mutating func append(_ value: Value, at date: Date) {
        if let last = entries.last, date < last.at { entries.removeAll() }
        prune(at: date)
        if entries.count >= limit { entries.removeFirst() }
        entries.append((date, value))
    }
}

/// Frame is generic to keep storage independent of codecs and display geometry.
public final class FrameRing<Frame: Sendable>: Sendable {
    private struct State: Sendable {
        var recent: History<Frame>
        var keys: [(at: Date, frame: Frame)] = []
        var reference: [UInt8] = []
    }
    private let state: Mutex<State>
    private let threshold: Double

    /// Mean absolute change relative to the last keyframe, normalized to [0, 1].
    public init(seconds: Double = 10, threshold: Double = 0.06, maxFrames: Int = 600) {
        precondition(seconds > 0 && maxFrames > 0 && (0...1).contains(threshold))
        state = Mutex(State(recent: History(duration: seconds, limit: maxFrames)))
        self.threshold = threshold
    }

    @discardableResult
    public func append(_ frame: Frame, at date: Date, gray: [UInt8]) -> Bool {
        guard gray.count == 32 * 32 else { return false }
        return state.withLock { s in
            if let previous = s.keys.last, date < previous.at {
                s.keys.removeAll()
                s.reference.removeAll()
            }
            s.recent.append(frame, at: date)
            if !s.reference.isEmpty {
                var sum = 0
                for i in gray.indices { sum += abs(Int(gray[i]) - Int(s.reference[i])) }
                guard Double(sum) > threshold * 255 * Double(gray.count) else { return false }
            }
            s.reference = gray
            if s.keys.count == 8 { s.keys.removeFirst() }
            s.keys.append((date, frame))
            return true
        }
    }

    public func snapshot(at date: Date = Date()) -> [Frame] {
        state.withLock { s in
            s.recent.prune(at: date)
            return s.recent.entries.compactMap { $0.at <= date ? $0.value : nil }
        }
    }

    public func keyframes() -> [Frame] {
        state.withLock { $0.keys.map(\.frame) }
    }

    /// Latest frame followed by older changes, without repeating the wake frame.
    public func context(at date: Date = Date()) -> [Frame] {
        state.withLock { s in
            s.recent.prune(at: date)
            let latest = s.recent.entries.last { $0.at <= date }
            var result = latest.map { [$0.value] } ?? []
            for key in s.keys.reversed() where key.at <= date && key.at != latest?.at {
                result.append(key.frame)
            }
            return result
        }
    }

    public func wipe() {
        state.withLock {
            $0.recent.entries.removeAll()
            $0.keys.removeAll()
            $0.reference.removeAll()
        }
    }
}

public final class TimelineRing<Event: Sendable>: Sendable {
    private let history: Mutex<History<Event>>

    public init(seconds: Double = 60, maxEvents: Int = 4096) {
        precondition(seconds > 0 && maxEvents > 0)
        history = Mutex(History(duration: seconds, limit: maxEvents))
    }

    public func append(_ event: Event, at date: Date) {
        history.withLock { h in
            // AX title lookups may complete after a newer event from the VAD queue.
            if let latest = h.entries.last?.at, date < latest {
                guard latest.timeIntervalSince(date) <= h.duration else { return }
                let index = h.entries.firstIndex { $0.at > date } ?? h.entries.count
                h.entries.insert((date, event), at: index)
                if h.entries.count > h.limit { h.entries.removeFirst() }
            } else {
                h.append(event, at: date)
            }
        }
    }

    public func snapshot(at date: Date = Date()) -> [Event] {
        history.withLock { h in
            h.prune(at: date)
            return h.entries.compactMap { $0.at <= date ? $0.value : nil }
        }
    }

    public func wipe() { history.withLock { $0.entries.removeAll() } }
}
