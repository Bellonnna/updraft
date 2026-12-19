import ApplicationServices
import Foundation

// The observer's source is installed only on the main run loop. No AX reads
// here: a notification is a hint to recheck the current postcondition.
private func signalChange(
    _: AXObserver, _: AXUIElement, _: CFString, context: UnsafeMutableRawPointer?
) {
    guard let context else { return }
    Unmanaged<AXSubscription>.fromOpaque(context).takeUnretainedValue().notify()
}

@MainActor
private final class AXSubscription {
    nonisolated let notify: @Sendable () -> Void
    let observer: AXObserver

    init(observer: AXObserver, notify: @escaping @Sendable () -> Void) {
        self.observer = observer
        self.notify = notify
    }

    func start(pid: pid_t, elements: [AXUIElement]) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        let context = Unmanaged.passUnretained(self).toOpaque()
        let notifications = [
            kAXFocusedWindowChangedNotification, kAXWindowCreatedNotification,
            kAXFocusedUIElementChangedNotification, kAXValueChangedNotification,
            kAXSelectedTextChangedNotification, kAXTitleChangedNotification,
            kAXUIElementDestroyedNotification, kAXLayoutChangedNotification
        ]
        // Application-level notifications cover descendants. Limit retries
        // to explicitly unsupported registrations, never a stalled process.
        subscription: for name in notifications {
            let result = AXObserverAddNotification(observer, app, name as CFString, context)
            if result == .cannotComplete || result == .invalidUIElement { break }
            guard result == .notificationUnsupported else { continue }
            for element in elements where !CFEqual(element, app) {
                if AXObserverAddNotification(observer, element, name as CFString, context) == .cannotComplete {
                    break subscription
                }
            }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    func stop() {
        // Detach before releasing the refcon. Releasing the AXObserver also
        // removes its notification registrations.
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
}

@MainActor
final class AXObservation {
    private var subscription: AXSubscription?

    init(pid: pid_t, elements: [AXUIElement], notify: @escaping @Sendable () -> Void) {
        var observer: AXObserver?
        guard AXObserverCreate(pid, signalChange, &observer) == .success, let observer else { return }
        let subscription = AXSubscription(observer: observer, notify: notify)
        self.subscription = subscription
        subscription.start(pid: pid, elements: elements)
    }

    func stop() {
        subscription?.stop()
        subscription = nil
    }

    deinit {
        // A cancelled caller may drop the handle on a non-main executor.
        // Keep the refcon alive until the main run loop detaches the source.
        if let subscription {
            Task { @MainActor in subscription.stop() }
        }
    }
}
