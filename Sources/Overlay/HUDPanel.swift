import AppKit
import DesignSystem
import QuartzCore

public enum HUDStatus: String, Sendable, CaseIterable {
    case standby = "待机"
    case listening = "在听"
    case thinking = "思考中"
    case speaking = "说话中"
    case acting = "正在操作"

    var showsMeter: Bool { self == .listening || self == .speaking }
}

struct HUDState {
    var status: HUDStatus = .standby
    var hovering = false
    var collapsed: Bool { status == .standby && !hovering }

    func title(detail: String?) -> String {
        guard status == .acting, let app = detail?.trimmingCharacters(in: .whitespacesAndNewlines),
              !app.isEmpty else { return status.rawValue }
        return "\(status.rawValue) \(app)"
    }

    func size(contentWidth: CGFloat) -> CGSize {
        if collapsed { return CGSize(width: DS.HUD.collapsed, height: DS.HUD.collapsed) }
        let width = ceil((contentWidth + 2 * DS.Space.m) / DS.Space.xs) * DS.Space.xs
        return CGSize(width: min(DS.HUD.maxWidth, max(DS.HUD.minWidth, width)), height: DS.HUD.height)
    }

    static func frame(size: CGSize, anchor: CGPoint, in visibleArea: CGRect) -> CGRect {
        let x = min(max(visibleArea.minX, (anchor.x - size.width / 2).rounded()), visibleArea.maxX - size.width)
        let y = min(max(visibleArea.minY, (anchor.y - size.height).rounded()), visibleArea.maxY - size.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }
}

@MainActor
final class StopButton: HoverButton {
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
        contentTintColor = inside ? DS.Color.danger : DS.Color.textSecondary
    }
}

@MainActor
final class HUDView: MaterialCard {
    var stop: (() -> Void)?
    var onDrag: ((CGPoint, Bool) -> Void)?
    private var dragOffset: CGPoint?
    private var didDrag = false
    private var state = HUDState()
    private let indicator = HUDIndicator(frame: .zero)
    private let title = NSTextField(labelWithString: "")
    private let counter = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let tasks = NSStackView()
    let button = StopButton(frame: .zero)
    private weak var fadingTitle: NSTextField?
    private let stack = NSStackView()
    private var availableWidth: NSLayoutConstraint!
    var statusText: String { title.stringValue }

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
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.distribution = .fill
        stack.alignment = .centerY
        stack.spacing = DS.Space.s
        stack.detachesHiddenViews = true
        for item in [indicator, title, tasks, button] as [NSView] { stack.addArrangedSubview(item) }
        indicator.setContentHuggingPriority(.required, for: .horizontal)
        indicator.setContentCompressionResistancePriority(.required, for: .horizontal)
        content.addSubview(stack)
        availableWidth = stack.widthAnchor.constraint(equalTo: content.widthAnchor)
        // The window is briefly narrower than its contents while springing open.
        availableWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: DS.HUD.stopButton),
            button.heightAnchor.constraint(equalToConstant: DS.HUD.stopButton),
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
        var width = indicator.intrinsicContentSize.width + DS.Space.s + title.intrinsicContentSize.width
        if !tasks.isHidden {
            width += DS.Space.s + icon.intrinsicContentSize.width + DS.Space.xs + counter.intrinsicContentSize.width
        }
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
        availableWidth.constant = collapsed ? DS.HUD.dot - DS.HUD.collapsed : -2 * DS.Space.m
        radius = (collapsed ? DS.HUD.collapsed : DS.HUD.height) / 2
    }

    func setAudioLevel(_ level: Float) {
        indicator.level = level.isFinite ? CGFloat(min(1, max(0, level))) : 0
    }

    @objc private func stopClicked() { stop?() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit == button || hit.isDescendant(of: button) ? button : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { dragOffset = event.locationInWindow }

    override func mouseDragged(with event: NSEvent) {
        didDrag = true
        drag(finished: false)
    }

    override func mouseUp(with event: NSEvent) {
        if didDrag { drag(finished: true) }
        didDrag = false
        dragOffset = nil
    }

    private func drag(finished: Bool) {
        guard let dragOffset else { return }
        let mouse = NSEvent.mouseLocation
        onDrag?(CGPoint(x: mouse.x - dragOffset.x, y: mouse.y - dragOffset.y), finished)
    }
}

@MainActor
final class HUDPanel: FloatingPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    var stop: (() -> Void)?
    var onMove: (() -> Void)?
    private let hud = HUDView()
    private var anchor: CGPoint?
    private var visibleArea = CGRect.zero
    private let originKey = "hudOrigin"

    init() {
        super.init(rect: CGRect(origin: .zero, size: hud.cardSize), interactive: true)
        contentView = hud
        hasShadow = false
        hud.stop = { [weak self] in self?.stop?() }
        hud.onHover = { [weak self] inside in
            guard let self else { return }
            hud.hover(inside)
            resize()
        }
        hud.onDrag = { [weak self] origin, finished in
            guard let self else { return }
            let desired = CGPoint(x: origin.x + frame.width / 2, y: origin.y + frame.height)
            visibleArea = screenArea(for: NSEvent.mouseLocation) ?? visibleArea
            let corrected = HUDState.frame(size: frame.size, anchor: desired, in: visibleArea)
            setFrameOrigin(finished ? corrected.origin : origin)
            if finished {
                anchor = CGPoint(x: corrected.midX, y: corrected.maxY)
                saveOrigin()
            }
            onMove?()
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

    private func resize(animated: Bool = true) {
        guard let anchor else { return }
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
