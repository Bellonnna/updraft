import AppKit
import ApplicationServices
import Geometry
import QuartzCore
import DesignSystem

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
        if let previous, time > previous, time - previous <= DS.Motion.escapeInterval {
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
    let approvals = ApprovalQueue()
    var approvalPanel: CardPanel?
    var noticePanel: CardPanel?
    var toastPanel: CardPanel?
    var captionPanel: PassivePanel?
    var composerPanel: ComposerPanel?
    init(showHUD: Bool) { hud = showHUD ? HUDPanel() : nil }
    var canvases: [CanvasPanel] = []
    var monitor: Any?

    func close() {
        approvals.close()
        approvalPanel?.dismiss(animated: false)
        noticePanel?.dismiss(animated: false)
        toastPanel?.dismiss(animated: false)
        captionPanel?.dismiss(animated: false)
        composerPanel?.dismiss(animated: false)
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for canvas in canvases { canvas.orderOut(nil) }
        hud?.stopMotion()
        hud?.orderOut(nil)
    }
}

@MainActor
public final class OverlayController: NSObject {
    public var onStop: (() -> Void)?
    public var onEmergencyStop: (() -> Void)?
    /// A click on the HUD pill (not a drag): wake, or end the conversation.
    public var onToggle: (() -> Void)?
    /// The HUD's keyboard button: the app opens the composer (`showComposer`).
    public var onCompose: (() -> Void)?

    private let windows: Windows
    private var agent = AgentCursor()
    private var agentID: UUID?
    private var agentStep: UInt64?
    private var ripples: Set<UUID> = []
    private var version: UInt64?
    private var glow = false
    private var pointerID: UUID?
    private var previousPoint: CGPoint?
    private var currentToast: ToastCard?
    /// A notice the user hasn't acted on yet. Separate from `currentToast`, so passing toasts never replace it.
    private var currentNotice: ToastCard?
    private var approval: ApprovalCard?
    private var toastClock: ToastClock?
    private var toastTask: Task<Void, Never>?
    private var expiry: [UUID: Task<Void, Never>] = [:]
    private var escapes = EscapePair()
    @MainActor private final class Board {
        let id: String
        let card: BoardCard
        let panel = CardPanel()
        var anchor: CGPoint?
        var clock: ToastClock
        var timer: Task<Void, Never>?
        init(id: String, card: BoardCard, anchor: CGPoint?, clock: ToastClock) {
            self.id = id; self.card = card; self.anchor = anchor; self.clock = clock
        }
    }
    /// Oldest first.
    private var boards: [Board] = []
    private var caption: CaptionCard?
    /// Kept while closed, so a draft survives Esc or a click elsewhere.
    private var composer: ComposerCard?
    private var composerOpen = false
    private var captionHide: Task<Void, Never>?

    public override convenience init() { self.init(showHUD: true) }

    public init(showHUD: Bool) {
        windows = Windows(showHUD: showHUD)
        super.init()
        windows.hud?.stop = { [weak self] in self?.onStop?() }
        windows.hud?.onClick = { [weak self] in self?.onToggle?() }
        windows.hud?.onCompose = { [weak self] in self?.onCompose?() }
        windows.hud?.onMove = { [weak self] in self?.placeCards() }
        windows.approvals.present = { [weak self] card in
            guard let self else { return }
            approval = card
            card?.onResize = { [weak self] in self?.placeCards() }
            if card == nil { windows.approvalPanel?.dismiss(animated: true) }
            placeCards()
        }
        rebuild()
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // Display wake does not always post a screen-parameter change; while asleep there are no active displays.
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screenChanged(_:)),
            name: NSWorkspace.screensDidWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(accessibilityChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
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
    @objc private func accessibilityChanged() {
        for canvas in windows.canvases { canvas.setGlow(glow) }
    }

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
        defer { placeCards(); placeBoards(); placeCaption() }
        guard let hud = windows.hud else { return }
        let primary = layout.quartzToAppKit(layout.primary.frame)
        let visible = NSScreen.screens.first { $0.frame == primary }?.visibleFrame ?? primary
        hud.place(in: visible)
        hud.showHUD()
    }

    public func show(_ a: OverlayAnnotation, duration: TimeInterval = DS.Motion.annotation) {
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
                   screens: windows.canvases.map(\.quartzFrame), now: now, reduced: DS.Motion.reduced)
        guard let target = agent.target else {
            for ripple in ripples { remove(ripple) }
            return
        }
        // A fast next step may replace the cursor before the press animation lands.
        if agent.style == .press {
            let ripple = UUID()
            ripples.insert(ripple)
            for canvas in windows.canvases { canvas.pressRipple(ripple, at: target, landing: agent.landing) }
            expire(ripple, after: agent.landing - now + DS.Motion.slow)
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
        dismissToast(animated: false)
        clearCaption()
        for canvas in windows.canvases { canvas.clearMarks() }
    }

    // MARK: Text board

    public var boardIDs: [String] { boards.map(\.id) }

    /// Write on screen. The same `id` updates that board in place; `anchor` (Quartz) puts it under a point,
    /// otherwise boards stack at the top right of the screen. Hovering pauses the timer.
    public func showBoard(id: String, title: String?, text: String, anchor: CGPoint? = nil,
                          duration: TimeInterval = DS.Board.duration) {
        let seconds = min(DS.Board.maxDuration, max(DS.Board.minDuration, duration.isFinite ? duration : DS.Board.duration))
        let clock = ToastClock(duration: seconds, now: CACurrentMediaTime())
        if let board = boards.first(where: { $0.id == id }) {
            board.card.update(title: title, text: text)
            board.anchor = anchor
            board.clock = clock
            schedule(board)
        } else {
            let board = Board(id: id, card: BoardCard(title: title, text: text), anchor: anchor, clock: clock)
            board.card.onClose = { [weak self] in self?.removeBoard(id) }
            board.card.onHover = { [weak self, weak board] inside in
                guard let self, let board else { return }
                if inside {
                    board.timer?.cancel()
                    board.clock.pause(at: CACurrentMediaTime())
                } else if board.clock.resume(at: CACurrentMediaTime()) != nil {
                    schedule(board)
                }
            }
            boards.append(board)
            while boards.count > DS.Board.maxBoards { removeBoard(boards[0].id) }
            schedule(board)
        }
        placeBoards()
    }

    public func removeBoard(_ id: String) {
        guard let index = boards.firstIndex(where: { $0.id == id }) else { return }
        let board = boards.remove(at: index)
        board.timer?.cancel()
        board.card.onHover = nil
        board.panel.dismiss(animated: true)
        placeBoards()
    }

    public func clearBoards() {
        for board in boards { board.timer?.cancel(); board.card.onHover = nil; board.panel.dismiss(animated: false) }
        boards.removeAll()
    }

    private func schedule(_ board: Board) {
        board.timer?.cancel()
        let seconds = board.clock.remaining
        board.timer = Task { [weak self, id = board.id] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.removeBoard(id)
        }
    }

    private func placeBoards() {
        guard !boards.isEmpty else { return }
        let layout = try? DisplayLayout.current()
        let home = (windows.hud?.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        let margin = DS.Board.margin
        // Stack free boards down the right edge; `present` puts each one below the previous.
        var stack = CGRect(x: home.maxX - margin - DS.Board.width, y: home.maxY - margin + DS.Space.s,
                           width: DS.Board.width, height: 0)
        for board in boards {
            let size = board.card.cardSize
            if let anchor = board.anchor, let layout {
                let p = layout.quartzToAppKit(anchor)
                let screen = NSScreen.screens.first { $0.frame.contains(p) }?.visibleFrame ?? home
                let below = CGRect(x: p.x - 1, y: p.y - DS.Space.xl, width: 2, height: 0)
                board.panel.present(board.card, size: size, below: below, within: screen.insetBy(dx: margin, dy: margin))
            } else {
                board.panel.present(board.card, size: size, below: stack, within: home.insetBy(dx: margin, dy: margin))
                stack = board.panel.frame
            }
        }
    }

    // MARK: Captions

    /// Show what the assistant is saying. `final` keeps it a moment longer, then fades it.
    public func showCaption(_ text: String, final: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { if final { clearCaption() }; return }
        captionHide?.cancel()
        let card = caption ?? CaptionCard()
        caption = card
        card.update(trimmed)
        placeCaption()
        guard final else { return }
        let linger = DS.Caption.linger(for: trimmed)
        captionHide = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(linger)) } catch { return }
            self?.clearCaption()
        }
    }

    public func clearCaption() {
        captionHide?.cancel()
        captionHide = nil
        guard caption != nil else { return }
        caption = nil
        windows.captionPanel?.dismiss(animated: true)
    }

    private func placeCaption() {
        guard let caption else { return }
        let screen = (windows.hud?.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        let size = caption.cardSize
        let panel = windows.captionPanel ?? PassivePanel()
        windows.captionPanel = panel
        let anchor = CGRect(x: screen.midX - 1, y: screen.minY + DS.Caption.bottomInset + size.height + DS.Space.s,
                            width: 2, height: 0)
        panel.present(caption, size: size, below: anchor, within: screen)
    }

    public func setActiveGlow(_ on: Bool) {
        guard glow != on else { return }
        glow = on
        for canvas in windows.canvases { canvas.setGlow(on) }
    }

    public func setHUD(_ status: HUDStatus, taskCount: Int = 0, detail: String? = nil) {
        windows.hud?.update(status, count: taskCount, detail: detail)
        placeCards()
    }

    public func setAudioLevel(_ level: Float) { windows.hud?.setAudioLevel(level) }

    /// Let screenshots and screen recordings include the overlays (default), or hide them (screen sharing in a meeting).
    public static var visibleInScreenshots: Bool {
        get { FloatingPanel.capturable }
        set { FloatingPanel.capturable = newValue }
    }

    /// Shows a small captions mark in the pill while the assistant answers in text only.
    public func setTextOnly(_ on: Bool) { windows.hud?.isTextOnly = on }

    public func requestApproval(_ r: ApprovalRequest) async -> Bool {
        await windows.approvals.request(r)
    }

    public func requestDecision(_ r: ApprovalRequest) async -> ApprovalDecision {
        await windows.approvals.decide(r)
    }

    /// A notice that stays until clicked or dismissed: news the user may only see later, e.g. a delegated task
    /// finishing while they work in a full-screen app. Has its own slot (toasts never replace it); a newer notice
    /// replaces an older one. Clicking dismisses it and runs `onClick`.
    public func notice(_ text: String, kind: ToastKind = .info, onClick: @escaping @MainActor () -> Void) {
        currentNotice?.onClick = nil
        let card = ToastCard(text, kind: kind)
        card.onClick = { [weak self] in
            self?.dismissNotice()
            onClick()
        }
        currentNotice = card
        placeCards()
    }

    public func dismissNotice() {
        currentNotice?.onClick = nil
        currentNotice = nil
        windows.noticePanel?.dismiss(animated: true)
        placeCards()
    }

    public func toast(_ text: String, kind: ToastKind = .info) { toast(text, kind: kind, duration: nil) }

    private func toast(_ text: String, kind: ToastKind, duration: TimeInterval?) {
        currentToast?.onHover = nil
        let card = ToastCard(text, kind: kind)
        currentToast = card
        var clock = ToastClock(text: text, now: CACurrentMediaTime())
        if let duration { clock = ToastClock(duration: duration, now: CACurrentMediaTime()) }
        toastClock = clock
        scheduleToast(after: clock.remaining)
        card.onHover = { [weak self, weak card] inside in
            guard let self, let card, currentToast === card else { return }
            if inside {
                toastTask?.cancel()
                toastClock?.pause(at: CACurrentMediaTime())
            } else if let delay = toastClock?.resume(at: CACurrentMediaTime()) {
                scheduleToast(after: delay)
            }
        }
        placeCards()
    }

    private func scheduleToast(after seconds: TimeInterval) {
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.dismissToast(animated: true)
        }
    }

    private func dismissToast(animated: Bool) {
        toastTask?.cancel()
        currentToast?.onHover = nil
        currentToast = nil
        toastClock = nil
        windows.toastPanel?.dismiss(animated: animated)
    }

    // MARK: Composer

    /// Also true for a moment after the box closed because focus left it: a click on the HUD's keyboard button
    /// first takes focus (closing the box), then toggles — it must close, not reopen.
    public var isComposing: Bool {
        composerOpen || composerResignedAt.map { CACurrentMediaTime() - $0 < 0.4 } == true
    }
    private var composerResignedAt: CFTimeInterval?

    /// Open the typing box under the HUD and give it the keyboard. `speaks` sets the reply switch (the stored
    /// choice; the draft is kept across openings). `onSubmit(text, speaks)` runs after the box has closed.
    /// `attachment`: a line describing context that goes with the question (selected text); the user can drop it.
    /// `onSubmit(text, speaks, attached)`.
    public func showComposer(speaks: Bool, attachment: String? = nil, onSubmit: @escaping (String, Bool, Bool) -> Void) {
        let card = composer ?? ComposerCard(speaks: speaks)
        card.speaks = speaks
        card.attachment = attachment
        composer = card
        card.onSubmit = { [weak self] text, speaks, attached in
            self?.hideComposer()
            onSubmit(text, speaks, attached)
        }
        card.onCancel = { [weak self] in self?.hideComposer() }
        card.onResize = { [weak self] in self?.placeCards() }
        let panel = windows.composerPanel ?? ComposerPanel()
        windows.composerPanel = panel
        panel.onResignKey = { [weak self] in
            guard let self, composerOpen else { return }
            composerResignedAt = CACurrentMediaTime()
            hideComposer()
        }
        composerResignedAt = nil
        composerOpen = true
        placeCards()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(card.editor)
    }

    public func hideComposer() {
        guard composerOpen else { return }
        composerOpen = false
        windows.composerPanel?.dismiss(animated: true)
        placeCards()
    }

    private func placeCards() {
        guard approval != nil || currentNotice != nil || currentToast != nil || composerOpen,
              let screen = (windows.hud?.screen ?? NSScreen.screens.first)?.visibleFrame else { return }
        var anchor = windows.hud?.frame ?? CGRect(x: screen.midX, y: screen.maxY, width: 0, height: 0)
        if composerOpen, let composer, let panel = windows.composerPanel {
            panel.present(composer, size: composer.cardSize, below: anchor, within: screen)
            anchor = panel.frame
        }
        if let approval {
            let panel = windows.approvalPanel ?? CardPanel()
            windows.approvalPanel = panel
            panel.present(approval, size: approval.cardSize, below: anchor, within: screen)
            anchor = panel.frame
        }
        if let currentNotice {
            let panel = windows.noticePanel ?? CardPanel()
            windows.noticePanel = panel
            panel.present(currentNotice, size: currentNotice.cardSize, below: anchor, within: screen)
            anchor = panel.frame
        }
        if let currentToast {
            let panel = windows.toastPanel ?? CardPanel()
            windows.toastPanel = panel
            panel.present(currentToast, size: currentToast.cardSize, below: anchor, within: screen)
        }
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
    }

    public func close() {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        clear()
        clearBoards()
        windows.close()
    }

    deinit {
        toastTask?.cancel()
        for task in expiry.values { task.cancel() }
        let owned = windows
        Task { @MainActor in owned.close() }
    }
}
