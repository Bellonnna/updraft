import Foundation
import Synchronization

/// AsyncStream.finish() normally drains queued elements. Keep sensitive data in
/// resettable mailboxes instead, using AsyncStream only for wakeups.
final class MediaStream<Element: Sendable>: Sendable {
    private final class Mailbox: Sendable {
        private let values = Mutex<[Element]?>([])
        private let signals = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let capacity: Int

        init(capacity: Int) { self.capacity = capacity }

        func send(_ element: Element) {
            values.withLock {
                if $0?.count == capacity { $0?.removeFirst() }
                $0?.append(element)
            }
            signals.continuation.yield(())
        }

        func next() async -> Element? {
            var iterator = signals.stream.makeAsyncIterator()
            while !Task.isCancelled {
                if let item = values.withLock({ $0?.isEmpty == false ? $0?.removeFirst() : nil }) {
                    return item
                }
                guard await iterator.next() != nil else { break }
            }
            return nil
        }

        func clear() { values.withLock { $0?.removeAll() } }
        func finish() {
            values.withLock { $0 = nil }
            signals.continuation.finish()
        }
    }

    private final class Subscription: Sendable {
        let mailbox: Mailbox
        let remove: @Sendable () -> Void
        init(mailbox: Mailbox, remove: @escaping @Sendable () -> Void) {
            self.mailbox = mailbox
            self.remove = remove
        }
        deinit { remove() }
    }

    private let subscribers = Mutex<[UUID: Mailbox]>([:])
    private let capacity: Int
    init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    func stream() -> AsyncStream<Element> {
        let id = UUID()
        let box = Mailbox(capacity: capacity)
        subscribers.withLock { $0[id] = box }
        let subscription = Subscription(mailbox: box) { [weak self] in
            self?.subscribers.withLock { $0[id] = nil }
        }
        return AsyncStream(unfolding: { await subscription.mailbox.next() })
    }

    func yield(_ element: Element) {
        let boxes = subscribers.withLock { Array($0.values) }
        for box in boxes { box.send(element) }
    }

    func clear() {
        let boxes = subscribers.withLock { Array($0.values) }
        for box in boxes { box.clear() }
    }

    func finish() {
        let boxes = subscribers.withLock {
            defer { $0.removeAll() }
            return Array($0.values)
        }
        for box in boxes { box.finish() }
    }

    deinit { finish() }
}
