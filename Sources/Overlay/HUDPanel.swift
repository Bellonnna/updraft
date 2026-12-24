import AppKit
import DesignSystem
import QuartzCore

public enum HUDStatus: String, Sendable, CaseIterable {
    case standby = "待机"
    case listening = "在听"
    case thinking = "思考中"
    case speaking = "说话中"
    case acting = "正在操作"
    case typing = "等你输入"

    var showsMeter: Bool { self == .listening || self == .speaking }
}

struct HUDState {
    var status: HUDStatus = .standby
    var hovering = false
    var collapsed: Bool { status == .standby && !hovering }

    /// `detail`: what the assistant is doing right now (acting), or what the background is doing (standby).
    func title(detail: String?) -> String {
        guard status == .acting || status == .standby,
              let text = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return status.rawValue }
        return text
    }

    /// A press that moved less than this is a click (wake / stand by), not a drag.
    static let clickSlop: CGFloat = 3
    static func isClick(from start: CGPoint, to end: CGPoint) -> Bool {
        hypot(end.x - start.x, end.y - start.y) <= clickSlop
    }

    func size(contentWidth: CGFloat) -> CGSize {
        if collapsed { return CGSize(width: DS.HUD.collapsed, height: DS.HUD.collapsed) }
        let width = ceil((contentWidth + 2 * DS.Space.m) / DS.Space.xs) * DS.Space.xs
        return CGSize(width: min(DS.HUD.maxWidth, max(DS.HUD.minWidth, width)), height: DS.HUD.height)
    }

    /// Enter/exit events are unreliable while the window springs between the dot and the pill: the tracking
    /// area is rebuilt mid-animation and reports an exit with the pointer still on the HUD, which collapsed it,
    /// which re-entered it… (the hover flicker). Hover ends only when the pointer is outside the settled frame.
    static func pointerStillOver(_ mouse: CGPoint, settled frame: CGRect) -> Bool {
        frame.insetBy(dx: -1, dy: -1).contains(mouse)
    }

    static func frame(size: CGSize, anchor: CGPoint, in visibleArea: CGRect) -> CGRect {
        let x = min(max(visibleArea.minX, (anchor.x - size.width / 2).rounded()), visibleArea.maxX - size.width)
        let y = min(max(visibleArea.minY, (anchor.y - size.height).rounded()), visibleArea.maxY - size.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }
}

@MainActor
final class StopButton: HoverButton {
    /// Red for stop; the keyboard button uses the primary text colour.
    var hoverTint: NSColor = DS.Color.danger
    // Remove the bezel's optical insets so the 24 pt constraint describes the circle.
    override var alignmentRectInsets: NSEdgeInsets { .init() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateHover(_ inside: Bool) {
        let animated = window?.isVisible == true
        setFill(inside ? DS.Color.secondaryFillHover : DS.Color.secondaryFill, animated: animated)
        if animated {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = DS.Motion.hover
            layer?.add(fade, forKey: "stopTint")
        }
        contentTintColor = inside ? hoverTint : DS.Color.textSecondary
    }
}

@MainActor
final class HUDView: MaterialCard {
    var stop: (() -> Void)?
    /// Screen-space movement since the press, and whether the drag just ended.
    var onDrag: ((CGVector, Bool) -> Void)?
    var onDragBegan: (() -> Void)?
    var onClick: (() -> Void)?
    var onCompose: (() -> Void)?
    private var dragOffset: CGPoint?
    private var pressStart: CGPoint?
    private let glyph = NSImageView()
    private let textOnly = NSImageView()
    var isTextOnly = false { didSet { if oldValue != isTextOnly { refresh() } } }
    private var didDrag = false
    private var state = HUDState()
    private let indicator = HUDIndicator(frame: .zero)
    private let title = NSTextField(labelWithString: "")
    private let counter = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let tasks = NSStackView()
    let button = StopButton(frame: .zero)
    let keyboard = StopButton(frame: .zero)
    private weak var fadingTitle: NSTextField?
    private let stack = NSStackView()
    private var availableWidth: NSLayoutConstraint!
    var statusText: String { title.stringValue }
    var isHovering: Bool { state.hovering }

    init() {
        super.init(material: DS.Material.hud, radius: DS.HUD.collapsed / 2)
        title.font = DS.Font.headline
        title.wantsLayer = true
        title.textColor = DS.Color.textPrimary
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        counter.font = DS.Font.caption
        counter.textColor = DS.Color.textSecondary
        icon.image = NSImage(systemSymbolName: "square.stack", accessibilityDescription: "后台任务")?
            .withSymbolConfiguration(.init(pointSize: DS.Font.caption.pointSize, weight: .medium))
        icon.contentTintColor = DS.Color.textSecondary
        tasks.orientation = .horizontal
        tasks.alignment = .centerY
        tasks.spacing = DS.Space.xs
        tasks.addArrangedSubview(icon)
        tasks.addArrangedSubview(counter)
        glyph.image = UpdraftGlyph.appIcon(size: DS.HUD.glyph)   // the real app icon, in colour
        glyph.setAccessibilityElement(false)
        textOnly.image = NSImage(systemSymbolName: "captions.bubble", accessibilityDescription: "只显示文字")?
            .withSymbolConfiguration(.init(pointSize: DS.Font.caption.pointSize, weight: .medium))
        textOnly.contentTintColor = DS.Color.textSecondary
        textOnly.toolTip = "只显示文字，不出声"
        button.title = ""
        button.isBordered = false
        button.setAccessibilityLabel("停止")
        button.toolTip = "停止"
        button.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "停止")?
            .withSymbolConfiguration(.init(pointSize: DS.Font.callout.pointSize, weight: .medium))
        button.imagePosition = .imageOnly
        button.wantsLayer = true
        button.layer?.cornerCurve = .circular
        button.layer?.cornerRadius = DS.HUD.stopButton / 2
        button.updateHover(false)
        button.target = self
        button.action = #selector(stopClicked)
        keyboard.title = ""
        keyboard.isBordered = false
        keyboard.hoverTint = DS.Color.textPrimary
        keyboard.setAccessibilityLabel("打字提问")
        keyboard.toolTip = "打字提问（⌃⌥↩）"
        keyboard.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "打字提问")?
            .withSymbolConfiguration(.init(pointSize: DS.Font.callout.pointSize, weight: .medium))
        keyboard.imagePosition = .imageOnly
        keyboard.wantsLayer = true
        keyboard.layer?.cornerCurve = .circular
        keyboard.layer?.cornerRadius = DS.HUD.stopButton / 2
        keyboard.updateHover(false)
        keyboard.target = self
        keyboard.action = #selector(composeClicked)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.distribution = .fill
        stack.alignment = .centerY
        stack.spacing = DS.Space.s
        stack.detachesHiddenViews = true
        for item in [glyph, indicator, title, textOnly, tasks, keyboard, button] as [NSView] { stack.addArrangedSubview(item) }
        for view in [glyph, textOnly] {
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        indicator.setContentHuggingPriority(.required, for: .horizontal)
        indicator.setContentCompressionResistancePriority(.required, for: .horizontal)
        content.addSubview(stack)
        availableWidth = stack.widthAnchor.constraint(equalTo: content.widthAnchor)
        // The window is briefly narrower than its contents while springing open.
        availableWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            glyph.widthAnchor.constraint(equalToConstant: DS.HUD.glyph),
            glyph.heightAnchor.constraint(equalToConstant: DS.HUD.glyph),
            button.widthAnchor.constraint(equalToConstant: DS.HUD.stopButton),
            button.heightAnchor.constraint(equalToConstant: DS.HUD.stopButton),
            keyboard.widthAnchor.constraint(equalToConstant: DS.HUD.stopButton),
            keyboard.heightAnchor.constraint(equalToConstant: DS.HUD.stopButton),
            stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            availableWidth
        ])
        update(.standby, count: 0)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic HUD") }

    override func appear() {
        indicator.refreshMotion()
        super.appear()
    }

    func stopMotion() { indicator.stop() }

    var cardSize: CGSize {
        var width = DS.HUD.glyph + DS.Space.s + title.intrinsicContentSize.width
        if !indicator.isHidden { width += indicator.intrinsicContentSize.width + DS.Space.s }
        if !textOnly.isHidden { width += DS.Space.s + textOnly.intrinsicContentSize.width }
        if !tasks.isHidden {
            width += DS.Space.s + icon.intrinsicContentSize.width + DS.Space.xs + counter.intrinsicContentSize.width
        }
        if !keyboard.isHidden { width += DS.Space.s + DS.HUD.stopButton }
        if !button.isHidden { width += DS.Space.s + DS.HUD.stopButton }
        return state.size(contentWidth: width)
    }

    func update(_ status: HUDStatus, count: Int, detail: String? = nil) {
        state.status = status
        indicator.status = status
        updateTitle(state.title(detail: detail))
        counter.stringValue = String(max(0, count))
        setAccessibilityLabel(title.stringValue)
        refresh()
    }

    private func updateTitle(_ text: String) {
        guard text != title.stringValue else { return }
        defer { title.stringValue = text }
        fadingTitle?.removeFromSuperview()
        guard window?.isVisible == true, !state.collapsed else { return }
        func animate(_ label: NSTextField, entering: Bool) {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = entering ? 0 : 1
            fade.toValue = entering ? 1 : 0
            let group = CAAnimationGroup()
            group.animations = [fade]
            if !DS.Motion.reduced {
                let shift = CABasicAnimation(keyPath: "transform.translation.y")
                let up = label.superview?.isFlipped == true ? -DS.Motion.labelTravel : DS.Motion.labelTravel
                shift.fromValue = entering ? -up : 0
                shift.toValue = entering ? 0 : up
                group.animations?.append(shift)
            }
            group.duration = DS.Motion.standard
            group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            group.fillMode = .forwards
            group.isRemovedOnCompletion = entering
            label.layer?.add(group, forKey: "status")
        }
        if !title.isHidden {
            let old = NSTextField(labelWithString: title.stringValue)
            old.font = title.font
            old.textColor = title.textColor
            old.lineBreakMode = title.lineBreakMode
            old.wantsLayer = true
            old.setAccessibilityElement(false)
            old.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(old)
            NSLayoutConstraint.activate([
                old.leadingAnchor.constraint(equalTo: title.leadingAnchor),
                old.centerYAnchor.constraint(equalTo: title.centerYAnchor),
                old.widthAnchor.constraint(equalToConstant: title.frame.width)
            ])
            fadingTitle = old
            animate(old, entering: false)
            Task { @MainActor [weak old] in
                try? await Task.sleep(for: .seconds(DS.Motion.standard))
                old?.removeFromSuperview()
            }
        }
        animate(title, entering: true)
    }

    func hover(_ inside: Bool) {
        state.hovering = inside
        refresh()
    }

    private func refresh() {
        let collapsed = state.collapsed
        if collapsed { fadingTitle?.removeFromSuperview() }
        title.isHidden = collapsed
        tasks.isHidden = collapsed || counter.stringValue == "0"
        button.isHidden = state.status == .standby
        keyboard.isHidden = collapsed
        // The mark is always there; the dot/meter only says something while a session is live.
        indicator.isHidden = state.status == .standby
        textOnly.isHidden = collapsed || !isTextOnly
        toolTip = state.status == .standby ? "点按唤醒" : "点按结束对话"
        availableWidth.constant = collapsed ? DS.HUD.glyph - DS.HUD.collapsed : -2 * DS.Space.m
        radius = (collapsed ? DS.HUD.collapsed : DS.HUD.height) / 2
    }

    func setAudioLevel(_ level: Float) {
        indicator.level = level.isFinite ? CGFloat(min(1, max(0, level))) : 0
    }

    @objc private func stopClicked() { stop?() }
    @objc private func composeClicked() { onCompose?() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        for control in [button, keyboard] where hit == control || hit.isDescendant(of: control) { return control }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        dragOffset = event.locationInWindow
        pressStart = NSEvent.mouseLocation
    }

    override func mouseDragged(with event: NSEvent) {
        if !didDrag, let pressStart, HUDState.isClick(from: pressStart, to: NSEvent.mouseLocation) { return }
        if !didDrag { onDragBegan?() }
        didDrag = true
        drag(finished: false)
    }

    override func mouseUp(with event: NSEvent) {
        if didDrag { drag(finished: true) } else if pressStart != nil { onClick?() }
        didDrag = false
        dragOffset = nil
        pressStart = nil
    }

    private func drag(finished: Bool) {
        guard let pressStart else { return }
        let mouse = NSEvent.mouseLocation
        onDrag?(CGVector(dx: mouse.x - pressStart.x, dy: mouse.y - pressStart.y), finished)
    }
}

@MainActor
final class HUDPanel: FloatingPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    var stop: (() -> Void)?
    var onCompose: (() -> Void)?
    var onClick: (() -> Void)?
    var onMove: (() -> Void)?
    var isTextOnly: Bool {
        get { hud.isTextOnly }
        set { hud.isTextOnly = newValue; resize() }
    }
    private let hud = HUDView()
    private var anchor: CGPoint?
    private var visibleArea = CGRect.zero
    /// While dragging, the pill follows the pointer 1:1: no hover collapse, no resize animation, no snapping.
    private var dragStart: CGPoint?
    private var dragging: Bool { dragStart != nil }
    private let originKey = "hudOrigin"

    init() {
        super.init(rect: CGRect(origin: .zero, size: hud.cardSize), interactive: true)
        contentView = hud
        hasShadow = false
        hud.stop = { [weak self] in self?.stop?() }
        hud.onClick = { [weak self] in self?.onClick?() }
        hud.onCompose = { [weak self] in self?.onCompose?() }
        hud.onHover = { [weak self] inside in self?.hoverChanged(inside) }
        hud.onDragBegan = { [weak self] in
            guard let self else { return }
            hoverWatch?.cancel()
            // Stop any spring in flight: it would keep pulling the window back to where it was.
            NSAnimationContext.runAnimationGroup { $0.duration = 0; self.animator().setFrame(self.frame, display: false) }
            animations = [:]
            dragStart = frame.origin
        }
        hud.onDrag = { [weak self] delta, finished in
            guard let self, let start = dragStart else { return }
            let origin = CGPoint(x: (start.x + delta.dx).rounded(), y: (start.y + delta.dy).rounded())
            setFrameOrigin(origin)
            anchor = CGPoint(x: frame.midX, y: frame.maxY)
            guard finished else { return }
            dragStart = nil
            visibleArea = screenArea(for: NSEvent.mouseLocation) ?? visibleArea
            let corrected = HUDState.frame(size: frame.size, anchor: anchor!, in: visibleArea)
            anchor = CGPoint(x: corrected.midX, y: corrected.maxY)
            saveOrigin()
            if corrected != frame { resize() }   // a short snap back inside the screen, only if it went past the edge
            onMove?()
            watchHover()
        }
    }

    required init?(coder: NSCoder) { fatalError("Programmatic panel") }

    func showHUD() {
        let firstAppearance = !isVisible
        orderFrontRegardless()
        if firstAppearance {
            showShadow(for: hud)
            hud.appear()
        }
    }

    func stopMotion() {
        removeShadow()
        hud.stopMotion()
    }

    private func screenArea(for point: CGPoint) -> CGRect? {
        NSScreen.screens.first(where: { $0.frame.contains(point) })?.visibleFrame
    }

    // Store the collapsed origin so an expanded HUD restores at the same center.
    private func saveOrigin() {
        guard let anchor else { return }
        let origin = CGPoint(x: anchor.x - DS.HUD.collapsed / 2, y: anchor.y - DS.HUD.collapsed)
        UserDefaults.standard.set(NSStringFromPoint(origin), forKey: originKey)
    }

    func place(in primary: CGRect) {
        visibleArea = primary
        if let stored = UserDefaults.standard.string(forKey: originKey) {
            let origin = NSPointFromString(stored)
            let point = CGPoint(x: origin.x + DS.HUD.collapsed / 2, y: origin.y + DS.HUD.collapsed)
            visibleArea = screenArea(for: point) ?? primary
            let corrected = HUDState.frame(size: hud.cardSize, anchor: point, in: visibleArea)
            anchor = CGPoint(x: corrected.midX, y: corrected.maxY)
            saveOrigin()
        } else {
            anchor = CGPoint(x: primary.midX, y: primary.maxY - DS.HUD.topInset)
        }
        resize(animated: false)
    }

    func update(_ status: HUDStatus, count: Int, detail: String? = nil) {
        let old = hud.statusText
        hud.update(status, count: count, detail: detail)
        resize()
        if hud.statusText != old {
            NSAccessibility.post(element: hud, notification: .announcementRequested,
                                 userInfo: [.announcement: hud.statusText,
                                            .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    func setAudioLevel(_ level: Float) { hud.setAudioLevel(level) }

    private var hoverWatch: Task<Void, Never>?

    private func hoverChanged(_ inside: Bool) {
        guard inside, !dragging else { return }   // exits are checked against the real pointer position below
        guard !hud.isHovering else { return }
        hud.hover(true)
        resize()
        watchHover()
    }

    /// Poll while hovered (cheap, and only then): collapse once the pointer is really off the settled pill.
    private func watchHover() {
        hoverWatch?.cancel()
        guard hud.isHovering else { return }
        hoverWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(120))
                guard let self, let anchor = self.anchor else { return }
                if self.dragging { continue }
                let settled = HUDState.frame(size: self.hud.cardSize, anchor: anchor, in: self.visibleArea)
                if HUDState.pointerStillOver(NSEvent.mouseLocation, settled: settled) { continue }
                self.hud.hover(false)
                self.resize()
                return
            }
        }
    }

    private func resize(animated: Bool = true) {
        guard let anchor else { return }
        if dragging {
            // Content changed mid-drag (status, task count): keep the centre under the pointer, no spring.
            let size = hud.cardSize
            setFrame(CGRect(x: (anchor.x - size.width / 2).rounded(), y: anchor.y - size.height,
                            width: size.width, height: size.height), display: true)
            return
        }
        let target = HUDState.frame(size: hud.cardSize, anchor: anchor, in: visibleArea)
        guard target != frame else { return }
        if !animated || !isVisible {
            setFrame(target, display: true)
        } else if DS.Motion.reduced {
            setFrame(target, display: true)
            let fade = CATransition()
            fade.type = .fade
            fade.duration = DS.Motion.standard
            hud.layer?.add(fade, forKey: "hudResize")
        } else {
            let spring = DS.Motion.spring(keyPath: "frame", response: DS.Motion.snappy.response,
                                         damping: DS.Motion.snappy.damping)
            animations = ["frame": spring]
            NSAnimationContext.runAnimationGroup { context in
                context.duration = spring.duration
                animator().setFrame(target, display: true)
            } completionHandler: { [weak self] in
                Task { @MainActor in self?.onMove?() }
            }
        }
        onMove?()
    }
}
