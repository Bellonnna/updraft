import AppKit
import ApplicationServices
import Geometry
import QuartzCore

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
    let hud: HUDPanel?
    init(showHUD: Bool) { hud = showHUD ? HUDPanel() : nil }
    var canvases: [CanvasPanel] = []
    var monitor: Any?

    func close() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for canvas in canvases { canvas.orderOut(nil) }
        hud?.orderOut(nil)
    }
}

@MainActor
public final class OverlayController: NSObject {
    public var onStop: (() -> Void)?
    public var onEmergencyStop: (() -> Void)?

    private let windows: Windows
    private var agent = AgentCursor()
    private var agentID: UUID?
    private var agentStep: UInt64?
    private var ripples: Set<UUID> = []
    private var version: UInt64?
    private var glow = false
    private var pointerID: UUID?
    private var previousPoint: CGPoint?
    private var toastID: UUID?
    private var expiry: [UUID: Task<Void, Never>] = [:]
    private var escapes = EscapePair()

    public override convenience init() { self.init(showHUD: true) }

    public init(showHUD: Bool) {
        windows = Windows(showHUD: showHUD)
        super.init()
        windows.hud?.stop = { [weak self] in self?.onStop?() }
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
        guard let hud = windows.hud else { return }
        let primary = layout.quartzToAppKit(layout.primary.frame)
        let visible = NSScreen.screens.first { $0.frame == primary }?.visibleFrame ?? primary
        hud.place(in: visible)
        hud.orderFrontRegardless()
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

    /// Pass the step's point, rect, kind.rawValue and isVisible. No CUA dependency
    /// is needed in a canvas-only relay process.
    public func moveAgentCursor(to point: CGPoint? = nil, rect: CGRect? = nil, kind: String,
                                isVisible: Bool = true, stepID: UInt64? = nil) {
        agentStep = stepID
        let now = CACurrentMediaTime()
        var origin = agent.target
        let previous = agentID
        if let previous {
            origin = windows.canvases.lazy.compactMap { $0.agentPosition(previous) }.first ?? origin
        }
        // Mount the replacement before retiring the old layer so a fast batch
        // does not repeatedly hide and re-order the same panel.
        defer { if let previous { remove(previous) } }
        agent.move(to: point, rect: rect, kind: kind, visible: isVisible,
                   screens: windows.canvases.map(\.quartzFrame), now: now)
        guard let target = agent.target else {
            for ripple in ripples { remove(ripple) }
            return
        }
        // A fast next step may replace the cursor before the press animation lands.
        if agent.style == .press {
            let ripple = UUID()
            ripples.insert(ripple)
            for canvas in windows.canvases { canvas.pressRipple(ripple, at: target, landing: agent.landing) }
            expire(ripple, after: agent.landing - now + 0.34)
        }
        let id = UUID()
        agentID = id
        for canvas in windows.canvases {
            canvas.drawAgent(id, at: target, from: origin, style: agent.style, now: now)
        }
        fadeAgent(id, failed: false)
    }

    public func agentCursorDone(ok: Bool, stepID: UInt64? = nil) {
        guard stepID == agentStep, let point = agent.target else { return }
        // A long verification can outlive the idle fade. Show its failure at the target.
        if agentID == nil {
            guard !ok else { return }
            moveAgentCursor(to: point, kind: "failure", stepID: stepID)
        }
        guard let agentID else { return }
        agent.done(now: CACurrentMediaTime())
        fadeAgent(agentID, failed: !ok)
    }

    private func fadeAgent(_ id: UUID, failed: Bool) {
        for canvas in windows.canvases {
            canvas.fadeAgent(id, at: agent.fadeAt, flashAt: failed ? max(agent.landing, CACurrentMediaTime()) : nil)
        }
        expiry[id]?.cancel()
        expire(id, after: AgentCursor.idle + AgentCursor.fade)
    }

    public func clear() {
        expiry.values.forEach { $0.cancel() }
        expiry.removeAll()
        pointerID = nil
        previousPoint = nil
        agent = AgentCursor()
        agentID = nil
        agentStep = nil
        ripples.removeAll()
        toastID = nil
        for canvas in windows.canvases { canvas.clearMarks() }
    }

    public func setActiveGlow(_ on: Bool) {
        guard glow != on else { return }
        glow = on
        for canvas in windows.canvases { canvas.setGlow(on) }
    }

    public func setHUD(_ status: HUDStatus, taskCount: Int = 0) {
        windows.hud?.update(status, count: taskCount)
    }

    public func toast(_ text: String) {
        guard let hud = windows.hud?.frame else { return }
        if let toastID { remove(toastID) }
        let id = UUID()
        toastID = id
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
        if agentID == id { agentID = nil }
        ripples.remove(id)
        if toastID == id { toastID = nil }
    }

    public func close() {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        clear()
        windows.close()
    }

    deinit {
        for task in expiry.values { task.cancel() }
        let owned = windows
        Task { @MainActor in owned.close() }
    }
}
