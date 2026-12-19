import Foundation
import Synchronization

/// Single producer, concurrent snapshots. The producer never waits for a reader.
/// A slot atomically pairs one sample with its position so an overrun cannot
/// splice two unrelated stretches of audio into a snapshot.
public final class PCMRing: @unchecked Sendable {
    public static let sampleRate = 16_000
    public let capacity: Int
    private let slots: UnsafeMutablePointer<Atomic<UInt64>>
    private let end = Atomic<UInt64>(0)
    private let writing = Atomic(false)
    private let epoch = Atomic<UInt64>(0)
    private let reset = Mutex(())

    public init(seconds: Double = 10) {
        precondition(seconds.isFinite && seconds > 0)
        capacity = max(1, Int(seconds * Double(Self.sampleRate)))
        slots = .allocate(capacity: capacity)
        for i in 0..<capacity { slots.advanced(by: i).initialize(to: Atomic(0)) }
    }

    deinit {
        slots.deinitialize(count: capacity)
        slots.deallocate()
    }

    /// Drops the block during a reset. No allocations, locks, or retries.
    public func write(_ samples: UnsafeBufferPointer<Int16>) {
        let token = epoch.load(ordering: .acquiring)
        guard token & 1 == 0, !writing.exchange(true, ordering: .acquiring) else { return }
        defer { writing.store(false, ordering: .releasing) }
        guard epoch.load(ordering: .acquiring) == token else { return }
        var cursor = end.load(ordering: .relaxed)
        for i in max(0, samples.count - capacity)..<samples.count {
            let slot = Int(cursor % UInt64(capacity))
            cursor &+= 1
            let word = (cursor << 16) | UInt64(UInt16(bitPattern: samples[i]))
            slots[slot].store(word, ordering: .relaxed)
            end.store(cursor, ordering: .releasing)
        }
    }

    public func snapshot(lastSeconds: Double = 10) -> Data {
        guard lastSeconds > 0 else { return Data() }
        let limit = Int(min(Double(capacity), lastSeconds * Double(Self.sampleRate)))
        let token = epoch.load(ordering: .acquiring)
        guard token & 1 == 0 else { return Data() }
        // Retry only on the reader. If continually overrun, discard the torn copy.
        for _ in 0..<4 {
            let stop = end.load(ordering: .acquiring)
            let count = min(UInt64(limit), stop)
            let start = stop - count
            var data = Data(count: Int(count) * 2)
            let valid = data.withUnsafeMutableBytes { raw -> Bool in
                let output = raw.bindMemory(to: Int16.self)
                for i in 0..<Int(count) {
                    let cursor = start + UInt64(i)
                    let word = slots[Int(cursor % UInt64(capacity))].load(ordering: .relaxed)
                    guard word & ~UInt64(0xffff) == (cursor &+ 1) << 16 else { return false }
                    output[i] = Int16(truncatingIfNeeded: word).littleEndian
                }
                return true
            }
            guard epoch.load(ordering: .acquiring) == token else { return Data() }
            if valid { return data }
        }
        return Data()
    }

    /// Called by the control thread. Wait only for an in-flight producer, never a snapshot.
    public func wipe() {
        reset.withLock { _ in
            epoch.wrappingAdd(1, ordering: .acquiringAndReleasing)
            while writing.exchange(true, ordering: .acquiring) { sched_yield() }
            for i in 0..<capacity { slots[i].store(0, ordering: .relaxed) }
            end.store(0, ordering: .releasing)
            writing.store(false, ordering: .releasing)
            epoch.wrappingAdd(1, ordering: .releasing)
        }
    }
}
