import AppKit
import ApplicationServices
import Geometry

/// All positions, including rectangle origins, use global Quartz points.
public enum OverlayAnnotation: Sendable {
    case pointer(at: CGPoint, label: String? = nil)
    case circle(center: CGPoint, radius: CGFloat, label: String? = nil)
    case arrow(from: CGPoint, to: CGPoint, label: String? = nil)
    case highlight(rect: CGRect, label: String? = nil)
    case caption(text: String)
}

/// Euclidean distance to the nearest point on each box, including its boundary.
public func snap(point: CGPoint, candidates: [CGRect], maxDistance: CGFloat) -> CGRect? {
    guard point.x.isFinite, point.y.isFinite else { return nil }
    var best: CGRect?
    var distance = CGFloat.infinity
    var area = CGFloat.infinity
    for box in candidates where !box.isEmpty && !box.isInfinite &&
        box.minX.isFinite && box.minY.isFinite && box.maxX.isFinite && box.maxY.isFinite {
        let dx = max(0, box.minX - point.x, point.x - box.maxX)
        let dy = max(0, box.minY - point.y, point.y - box.maxY)
        let d = hypot(dx, dy)
        let size = box.width * box.height
        guard d == 0 || d <= maxDistance else { continue }
        if d < distance || (d == distance && size < area) {
            best = box
            distance = d
            area = size
        }
    }
    return best
}

struct EscapePair {
    private var previous: TimeInterval?

    mutating func register(at time: TimeInterval) -> Bool {
        if let previous, time > previous, time - previous <= 0.45 {
            self.previous = nil
            return true
        }
        previous = time
        return false
    }
}

@MainActor
private final class Windows {
    let hud = HUDPanel()
    var canvases: [CanvasPanel] = []
    var monitor: Any?

    func close() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for canvas in canvases { canvas.orderOut(nil) }
        hud.orderOut(nil)
    }
}

@MainActor
public final class OverlayController: NSObject {
    public var onStop: (() -> Void)?
    public var onEmergencyStop: (() -> Void)?

    private let windows = Windows()
    private var version: UInt64?
    private var glow = false
    private var pointerID: UUID?
    private var previousPoint: CGPoint?
    private var toastID: UUID?
    private var expiry: [UUID: Task<Void, Never>] = [:]
    private var escapes = EscapePair()

    public override init() {
        super.init()
        windows.hud.stop = { [weak self] in self?.onStop?() }
        rebuild()
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // Display wake does not always post a screen-parameter change; while asleep there are no active displays.
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screenChanged(_:)),
            name: NSWorkspace.screensDidWakeNotification, object: nil)
        if AXIsProcessTrusted() {
            windows.monitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard !event.isARepeat, event.keyCode == 53 else { return }
                let time = event.timestamp
                Task { @MainActor in
                    if let self, self.escapes.register(at: time) { self.onEmergencyStop?() }
                }
            }
        }
    }

    @objc private func screenChanged(_ notification: Notification) { rebuild() }

    private func rebuild() {
        guard let layout = try? DisplayLayout.current(), layout.layoutVersion != version else { return }
        // Discard annotations tied to the previous coordinate space.
        clear()
        for old in windows.canvases { old.orderOut(nil) }
        version = layout.layoutVersion
        windows.canvases = layout.displays.map { display in
            let canvas = CanvasPanel(display: display, layout: layout)
            canvas.setGlow(glow)
            return canvas
        }
        let primary = layout.quartzToAppKit(layout.primary.frame)
        let visible = NSScreen.screens.first { $0.frame == primary }?.visibleFrame ?? primary
        windows.hud.place(in: visible)
        windows.hud.orderFrontRegardless()
    }

    public func show(_ a: OverlayAnnotation, duration: TimeInterval = 6) {
        guard duration > 0 else { return }
        let id = UUID()
        let origin = previousPoint
        if case .pointer(let point, _) = a {
            if let pointerID { remove(pointerID) }
            pointerID = id
            previousPoint = point
        }
        for canvas in windows.canvases {
            canvas.draw(a, id: id, previous: origin)
        }
        expire(id, after: duration)
    }

    public func clear() {
        expiry.values.forEach { $0.cancel() }
        expiry.removeAll()
        pointerID = nil
        previousPoint = nil
        toastID = nil
        for canvas in windows.canvases { canvas.clearMarks() }
    }

    public func setActiveGlow(_ on: Bool) {
        guard glow != on else { return }
        glow = on
        for canvas in windows.canvases { canvas.setGlow(on) }
    }

    public func setHUD(_ status: HUDStatus, taskCount: Int = 0) {
        windows.hud.update(status, count: taskCount)
    }

    public func toast(_ text: String) {
        if let toastID { remove(toastID) }
        let id = UUID()
        toastID = id
        let hud = windows.hud.frame
        let center = CGPoint(x: hud.midX, y: hud.midY)
        if let canvas = windows.canvases.first(where: { $0.frame.contains(center) }) {
            canvas.toast(text, below: hud, id: id)
        }
        expire(id, after: 3)
    }

    private func expire(_ id: UUID, after seconds: TimeInterval) {
        guard seconds.isFinite else { return }
        expiry[id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.remove(id)
        }
    }

    private func remove(_ id: UUID) {
        expiry.removeValue(forKey: id)?.cancel()
        for canvas in windows.canvases { canvas.removeMark(id) }
        if pointerID == id { pointerID = nil }
        if toastID == id { toastID = nil }
    }

    public func close() {
        NotificationCenter.default.removeObserver(self)
        clear()
        windows.close()
    }

    deinit {
        for task in expiry.values { task.cancel() }
        let owned = windows
        Task { @MainActor in owned.close() }
    }
}
