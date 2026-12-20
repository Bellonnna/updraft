import AppKit

/// Display sleep affects video only. The timeline monitor still pauses the
/// whole session on system sleep, session changes and screen lock.
@MainActor
final class ScreenRecoveryMonitor {
    private let workspace: NotificationCenter?
    private let displays: NotificationCenter
    private let interval: Duration
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var timer: Task<Void, Never>?
    private var retry: (@MainActor () -> Void)?

    init(workspace: NotificationCenter? = nil, displays: NotificationCenter = .default,
         interval: Duration = .seconds(30)) {
        self.workspace = workspace
        self.displays = displays
        self.interval = interval
    }

    func start(sleep: @escaping @MainActor () -> Void, retry: @escaping @MainActor () -> Void) {
        stop()
        self.retry = retry
        func listen(_ center: NotificationCenter, _ name: Notification.Name, _ body: @escaping @MainActor () -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { body() }
            }
            observers.append((center, token))
        }
        let center = workspace ?? NSWorkspace.shared.notificationCenter
        listen(center, NSWorkspace.screensDidSleepNotification, sleep)
        listen(center, NSWorkspace.screensDidWakeNotification, retry)
        listen(displays, NSApplication.didChangeScreenParametersNotification, retry)
    }

    /// Only run a timer when degraded. A failed attempt schedules the next one.
    func scheduleRetry() {
        cancelRetry()
        guard let retry else { return }
        timer = Task { [interval] in
            do { try await Task.sleep(for: interval) } catch { return }
            retry()
        }
    }

    func cancelRetry() {
        timer?.cancel()
        timer = nil
    }

    func stop() {
        cancelRetry()
        retry = nil
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
    }
}
