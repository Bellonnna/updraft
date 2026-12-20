import AppKit
import ApplicationServices
import UpdraftCore

@MainActor
public protocol TimelineMonitoring: AnyObject, Sendable {
    func start(excluding: Set<String>, event: @escaping @MainActor (TimelineEvent) -> Void,
               pause: @escaping @MainActor () -> Void)
    func stop()
}

@MainActor
public protocol WorkspaceReading: AnyObject {
    func frontmost() -> (pid: pid_t, bundleID: String?)?
    func title(pid: pid_t) -> String?
    func clipboardTypes() -> [String]
    func observe(change: @escaping @MainActor () -> Void, pause: @escaping @MainActor () -> Void)
    func stop()
}

@MainActor
public final class TimelineMonitor: TimelineMonitoring {
    private let workspace: any WorkspaceReading
    private var timer: Task<Void, Never>?
    private var sink: ((TimelineEvent) -> Void)?
    private var excluded = Set<String>()
    private var lastPID: pid_t?
    private var lastTitle: String?
    private var lastTypes: [String]?

    public init(workspace: any WorkspaceReading = SystemWorkspace()) { self.workspace = workspace }

    public func start(excluding: Set<String>, event: @escaping @MainActor (TimelineEvent) -> Void,
                      pause: @escaping @MainActor () -> Void) {
        stop()
        excluded = excluding
        sink = event
        workspace.observe(change: { [weak self] in self?.sample() }, pause: pause)
        sample()
        timer = Task { [weak self] in
            while let _ = self {
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
                self?.sample()
            }
        }
    }

    func sample() {
        guard let sink else { return }
        let now = Date()
        if let app = workspace.frontmost() {
            if lastPID != app.pid {
                lastPID = app.pid
                lastTitle = nil
                sink(.init(kind: .appActivated, at: now, app: app.bundleID, detail: app.bundleID ?? "未知应用"))
            }
            // Do not even request the title of a denied or unidentified application.
            let allowed = app.bundleID.map { !excluded.contains($0) } ?? false
            let title = allowed ? workspace.title(pid: app.pid) : "[已隐藏]"
            if let title, title != lastTitle {
                lastTitle = title
                sink(.init(kind: .windowTitle, at: now, app: app.bundleID, detail: title))
            }
        }
        let types = workspace.clipboardTypes().sorted()
        if types != lastTypes {
            lastTypes = types
            if !types.isEmpty { sink(.init(kind: .clipboardKind, at: now, detail: types.joined(separator: ","))) }
        }
    }

    public func stop() {
        timer?.cancel()
        timer = nil
        workspace.stop()
        sink = nil
        lastPID = nil
        lastTitle = nil
        lastTypes = nil
    }
}

@MainActor
public final class SystemWorkspace: WorkspaceReading {
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    public init() {}

    public func frontmost() -> (pid: pid_t, bundleID: String?)? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return (app.processIdentifier, app.bundleIdentifier)
    }

    public func title(pid: pid_t) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var window: CFTypeRef?, result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        let element = window as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.05)
        guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &result) == .success
        else { return nil }
        return result as? String
    }

    public func clipboardTypes() -> [String] {
        NSPasteboard.general.types?.map(\.rawValue) ?? []
    }

    public func observe(change: @escaping @MainActor () -> Void, pause: @escaping @MainActor () -> Void) {
        stop()
        func listen(_ center: NotificationCenter, _ name: Notification.Name, _ body: @escaping @MainActor () -> Void) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { body() }
            }
            observers.append((center, token))
        }
        let center = NSWorkspace.shared.notificationCenter
        listen(center, NSWorkspace.didActivateApplicationNotification, change)
        listen(center, NSWorkspace.willSleepNotification, pause)
        // Display sleep alone is handled by ScreenRecoveryMonitor. Keep listening locally.
        listen(center, NSWorkspace.sessionDidResignActiveNotification, pause)
        listen(DistributedNotificationCenter.default(), .init("com.apple.screenIsLocked"), pause)
    }

    public func stop() {
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
    }
}
