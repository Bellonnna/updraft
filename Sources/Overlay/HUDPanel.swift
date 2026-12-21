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
private final class HUDIndicator: NSView {
    var status: HUDStatus = .standby {
        didSet {
            guard oldValue != status else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }
    var level: CGFloat = 0 {
        didSet { if level != oldValue && status.showsMeter { needsDisplay = true } }
    }
    override var intrinsicContentSize: NSSize {
        let width = status.showsMeter ? 3 * DS.HUD.barWidth + 2 * DS.Space.xxs : DS.HUD.dot
        return NSSize(width: width, height: DS.HUD.barHeight)
    }
    override func draw(_ dirtyRect: NSRect) {
        let color: NSColor = switch status {
        case .standby: DS.Color.Status.standby
        case .thinking: DS.Color.Status.thinking
        case .acting: DS.Color.Status.acting
        case .listening: DS.Color.Status.listening
        case .speaking: DS.Color.Status.speaking
        }
        color.setFill()
        if status.showsMeter {
            let width = DS.HUD.barWidth
            for (i, scale) in [CGFloat(0.55), 1, 0.75].enumerated() {
                let height = DS.Space.xs + (DS.HUD.barHeight - DS.Space.xs) * level * scale
                let rect = CGRect(x: CGFloat(i) * (width + DS.Space.xxs), y: bounds.midY - height / 2,
                                  width: width, height: height)
                NSBezierPath(roundedRect: rect, xRadius: width / 2, yRadius: width / 2).fill()
            }
        } else {
            let radius = DS.HUD.dot / 2
            NSBezierPath(ovalIn: CGRect(x: bounds.midX - radius, y: bounds.midY - radius,
                                       width: DS.HUD.dot, height: DS.HUD.dot)).fill()
        }
    }
}

@MainActor
private final class StopButton: NSButton {
    // Remove the bezel's optical insets so the 24 pt constraint describes the circle.
    override var alignmentRectInsets: NSEdgeInsets { .init() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = DS.Color.stopBackground.cgColor
        }
    }
}

@MainActor
final class HUDView: MaterialCard {
    var stop: (() -> Void)?
    var onDrag: ((CGPoint, Bool) -> Void)?
    private var dragOffset: CGPoint?
    private var didDrag = false
    private var state = HUDState()
    private let indicator = HUDIndicator()
    private let title = NSTextField(labelWithString: "")
    private let counter = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let tasks = NSStackView()
    private let button = StopButton(frame: .zero)
    private let stack = NSStackView()
    private var availableWidth: NSLayoutConstraint!
    var statusText: String { title.stringValue }

    init() {
        super.init(material: DS.Material.hud, radius: DS.HUD.collapsed / 2)
        title.font = DS.Font.headline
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
        button.contentTintColor = DS.Color.danger
        button.wantsLayer = true
        button.layer?.cornerCurve = .circular
        button.layer?.cornerRadius = DS.HUD.stopButton / 2
        button.layer?.backgroundColor = DS.Color.stopBackground.cgColor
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
        addSubview(stack)
        availableWidth = stack.widthAnchor.constraint(equalTo: widthAnchor)
        // The window is briefly narrower than its contents while springing open.
        availableWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: DS.HUD.stopButton),
            button.heightAnchor.constraint(equalToConstant: DS.HUD.stopButton),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            availableWidth
        ])
        update(.standby, count: 0)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic HUD") }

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
        title.stringValue = state.title(detail: detail)
        counter.stringValue = String(max(0, count))
        setAccessibilityLabel(title.stringValue)
        refresh()
    }

    func hover(_ inside: Bool) {
        state.hovering = inside
        refresh()
    }

    private func refresh() {
        let collapsed = state.collapsed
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
        hasShadow = true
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
            let spring = DS.Motion.spring(keyPath: "frame")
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
