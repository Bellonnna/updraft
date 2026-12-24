import AppKit
import DesignSystem
import QuartzCore

/// What the user chose. `always` exists only when the requester offers to remember the answer itself
/// (Codex per-app approvals); Updraft never turns a one-time answer into a standing one on its own.
public enum ApprovalDecision: Sendable, Equatable { case deny, once, always }

public struct ApprovalRequest: Sendable {
    public enum Risk: Sendable { case normal, high }
    public let title: String
    public let detail: String
    public let source: String
    public let targets: [String]
    public let risk: Risk
    public let timeout: TimeInterval
    /// Show a third button, 始终允许, for requesters that can remember the approval themselves.
    public let offersAlways: Bool

    public init(title: String, detail: String, source: String, targets: [String] = [],
                risk: Risk = .normal, timeout: TimeInterval = DS.Approval.timeout, offersAlways: Bool = false) {
        self.offersAlways = offersAlways
        self.title = title
        self.detail = detail
        self.source = source
        self.targets = targets
        self.risk = risk
        self.timeout = timeout
    }
}

/// A release must belong to a physical press on this same button. Leaving
/// the button, losing the source or receiving a synthetic event cancels it.
struct ApprovalGate {
    enum Input { case accessibility, keyboard, mouse(pid: Int64?) }

    static func accepts(_ input: Input, ownPID: Int64) -> Bool {
        guard case .mouse(let pid?) = input else { return false }
        return pid == 0 && pid != ownPID
    }

    private(set) var began: TimeInterval?
    mutating func down(_ input: Input, inside: Bool, now: TimeInterval) {
        began = inside && Self.accepts(input, ownPID: Int64(getpid())) ? now : nil
    }

    mutating func cancel() { began = nil }

    mutating func up(_ input: Input, inside: Bool, now: TimeInterval, hold: Bool) -> Bool {
        defer { cancel() }
        guard inside, Self.accepts(input, ownPID: Int64(getpid())), let began else { return false }
        return now - began >= (hold ? DS.Approval.hold : .zero)
    }
}

@MainActor
final class ApprovalButton: HoverButton {
    private let hold: Bool
    private let primary: Bool
    private let ring = CAShapeLayer()
    private var gate = ApprovalGate()
    private var feedback: Task<Void, Never>?
    var clicked: (() -> Void)?

    /// `label` overrides the title for the secondary 始终允许 button (styled like 拒绝, held like 允许 when high).
    init(allow: Bool, high: Bool, label: String? = nil) {
        primary = allow && label == nil
        hold = allow && high
        super.init(frame: .zero)
        title = label ?? (allow ? "允许" : "拒绝")
        bezelStyle = .rounded
        font = DS.Font.headline
        setButtonType(.momentaryPushIn)
        keyEquivalent = ""
        focusRingType = .none
        // AppKit desaturates the bezel in a non-key panel, so both buttons draw their own fill:
        // same height, radius and baseline, differing only in color.
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = DS.Radius.control
        layer?.cornerCurve = .continuous
        let textColor = primary ? (high ? DS.Color.white : DS.Color.onInk) : DS.Color.textPrimary
        attributedTitle = NSAttributedString(string: title,
            attributes: [.font: DS.Font.headline, .foregroundColor: textColor])
        heightAnchor.constraint(equalToConstant: DS.Space.xxl).isActive = true
        updateHover(false)
        widthAnchor.constraint(equalToConstant: DS.Space.xxxl * 2 + DS.Space.s).isActive = true
        if hold {
            ring.strokeColor = (primary ? DS.Color.white : DS.Color.textPrimary).cgColor
            ring.fillColor = DS.Color.clear.cgColor
            ring.lineWidth = DS.Space.xxs
            ring.lineCap = .round
            ring.isHidden = true
            layer?.addSublayer(ring)
        }
    }

    required init?(coder: NSCoder) { fatalError("Programmatic button") }
    override var alignmentRectInsets: NSEdgeInsets { .init() }

    override func updateHover(_ inside: Bool) {
        if primary {
            let base = hold ? DS.Color.danger : DS.Color.ink
            setFill(inside ? DS.Color.hovered(base) : base, animated: window != nil)
        } else {
            setFill(inside ? DS.Color.secondaryFillHover : DS.Color.secondaryFill, animated: window != nil)
        }
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        alphaValue = flag ? 0.78 : 1
    }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool { false }
    override func performKeyEquivalent(with event: NSEvent) -> Bool { false }
    override func keyDown(with event: NSEvent) {}
    override func performClick(_ sender: Any?) {}

    private func input(_ event: NSEvent, _ type: CGEventType) -> ApprovalGate.Input {
        guard event.window === window, let cg = event.cgEvent, cg.type == type else { return .mouse(pid: nil) }
        return .mouse(pid: cg.getIntegerValueField(.eventSourceUnixProcessID))
    }

    private func inside(_ event: NSEvent) -> Bool {
        isEnabled && window?.isVisible == true && bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        reset()
        gate.down(input(event, .leftMouseDown), inside: inside(event), now: event.timestamp)
        guard gate.began != nil else { return }
        highlight(true)
        guard hold else { return }
        let r = DS.Space.m / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.frame = bounds
        ring.path = CGPath(ellipseIn: CGRect(x: DS.Space.s, y: bounds.midY - r,
                                              width: r * 2, height: r * 2), transform: nil)
        ring.isHidden = false
        CATransaction.commit()
        let animation = CABasicAnimation(keyPath: DS.Motion.reduced ? "opacity" : "strokeEnd")
        animation.fromValue = 0
        animation.toValue = 1
        animation.duration = DS.Approval.hold
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        ring.add(animation, forKey: "hold")
        // Give feedback while held, before the card can disappear on release.
        // Only mouseUp can resolve the request.
        feedback = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(DS.Approval.hold)) } catch { return }
            guard let self, gate.began != nil, window?.isVisible == true else { return }
            completeHold()
        }
    }

    private func completeHold() {
        feedback?.cancel()
        feedback = nil
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        guard !DS.Motion.reduced else { return }
        let spring = DS.Motion.spring(keyPath: "transform.scale", response: DS.Motion.snappy.response,
                                     damping: DS.Motion.snappy.damping)
        spring.fromValue = DS.Motion.appearScale
        spring.toValue = 1
        layer?.add(spring, forKey: "holdComplete")
    }

    override func mouseDragged(with event: NSEvent) {
        if !inside(event) || !ApprovalGate.accepts(input(event, .leftMouseDragged), ownPID: Int64(getpid())) {
            reset()
        }
    }

    override func mouseUp(with event: NSEvent) {
        let accepted = gate.up(input(event, .leftMouseUp), inside: inside(event), now: event.timestamp, hold: hold)
        if accepted, feedback != nil { completeHold() }
        reset()
        if accepted { clicked?() }
    }

    private func reset() {
        feedback?.cancel()
        feedback = nil
        gate.cancel()
        highlight(false)
        ring.removeAllAnimations()
        ring.isHidden = true
    }
}

@MainActor
final class ApprovalCard: MaterialCard {
    var answer: ((ApprovalDecision) -> Void)?
    var onResize: (() -> Void)?
    private let column = NSStackView()
    private let counter = NSTextField(labelWithString: "")
    private let expand = NSButton(title: "展开", target: nil, action: nil)
    private var preview: NSTextField?
    private var full: NSScrollView?
    private let inset = DS.Space.l
    override var entranceRows: [NSView] { column.arrangedSubviews.filter { !$0.isHidden } }
    var cardSize: CGSize {
        CGSize(width: DS.Approval.width, height: ceil(column.fittingSize.height) + inset * 2)
    }

    init(_ r: ApprovalRequest) {
        super.init(material: DS.Material.card, radius: DS.Radius.card)
        let width = DS.Approval.width - inset * 2
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = DS.Space.m
        column.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            column.topAnchor.constraint(equalTo: content.topAnchor, constant: inset),
            column.widthAnchor.constraint(equalToConstant: width)
        ])

        func row(_ views: [NSView]) -> NSStackView {
            let stack = NSStackView(views: views)
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = DS.Space.s
            column.addArrangedSubview(stack)
            stack.widthAnchor.constraint(equalToConstant: width).isActive = true
            return stack
        }
        func label(_ text: String, font: NSFont, width: CGFloat, lines: Int) -> NSTextField {
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = font
            field.textColor = DS.Color.textPrimary
            field.maximumNumberOfLines = lines
            field.cell?.truncatesLastVisibleLine = true
            field.preferredMaxLayoutWidth = width
            field.widthAnchor.constraint(equalToConstant: width).isActive = true
            return field
        }

        let high = r.risk == .high
        let symbol = high ? "exclamationmark.shield" : "person.crop.circle"
        let image = NSImageView()
        image.image = NSImage(systemSymbolName: symbol, accessibilityDescription: r.source)
        image.symbolConfiguration = .init(pointSize: DS.Font.title.pointSize, weight: .medium)
        image.contentTintColor = DS.Color.textSecondary
        image.widthAnchor.constraint(equalToConstant: DS.Space.xxl).isActive = true
        let title = r.title.hasPrefix(r.source) ? r.title : "\(r.source) · \(r.title)"
        let heading = label(title, font: DS.Font.title, width: width - DS.Space.xxl - DS.Space.s, lines: 2)
        _ = row([image, heading])

        let detail = label(r.detail, font: DS.Font.callout, width: width, lines: DS.Approval.maxLines)
        if !r.detail.isEmpty { column.addArrangedSubview(detail) }
        let targets = r.targets.joined(separator: " · ")
        let chipWidth = width - DS.Space.s * 2
        if !targets.isEmpty {
            let chip = label(targets, font: DS.Font.caption, width: chipWidth, lines: 2)
            chip.toolTip = r.targets.joined(separator: "\n")
            let tags = row([chip])
            tags.edgeInsets = NSEdgeInsets(top: DS.Space.xs, left: DS.Space.s, bottom: DS.Space.xs, right: DS.Space.s)
            tags.wantsLayer = true
            tags.layer?.backgroundColor = DS.Color.separator.cgColor
            tags.layer?.cornerRadius = DS.Radius.control
            tags.layer?.cornerCurve = .continuous
        }

        // Keep the buttons reachable even for a very long command or many targets.
        let manager = NSLayoutManager()
        func overflows(_ text: String, _ font: NSFont, _ width: CGFloat, _ lines: Int) -> Bool {
            let measured = (text as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
            return measured.height > manager.defaultLineHeight(for: font) * CGFloat(lines) || measured.width > width
        }
        if overflows(r.detail, DS.Font.callout, width, DS.Approval.maxLines)
            || overflows(targets, DS.Font.caption, chipWidth, 2)
            || overflows(title, DS.Font.title, heading.preferredMaxLayoutWidth, 2) {
            let limit = manager.defaultLineHeight(for: DS.Font.callout) * CGFloat(DS.Approval.maxLines)
            preview = detail
            let scroll = NSTextView.scrollableTextView()
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            let text = scroll.documentView as? NSTextView
            text?.isEditable = false
            text?.isSelectable = false
            text?.drawsBackground = false
            text?.font = DS.Font.callout
            text?.textColor = DS.Color.textPrimary
            text?.string = ([title, r.detail] + r.targets).filter { !$0.isEmpty }.joined(separator: "\n")
            scroll.widthAnchor.constraint(equalToConstant: width).isActive = true
            scroll.heightAnchor.constraint(equalToConstant: limit * 2).isActive = true
            scroll.isHidden = true
            column.addArrangedSubview(scroll)
            full = scroll
            expand.isBordered = false
            expand.font = DS.Font.caption
            expand.contentTintColor = DS.Color.textSecondary
            expand.target = self
            expand.action = #selector(toggleDetails)
            column.addArrangedSubview(expand)
        }

        let deny = ApprovalButton(allow: false, high: high)
        let allow = ApprovalButton(allow: true, high: high)
        deny.clicked = { [weak self] in self?.answer?(.deny) }
        allow.clicked = { [weak self] in self?.answer?(.once) }
        var buttons: [NSView] = [deny, allow]
        if r.offersAlways {
            let always = ApprovalButton(allow: true, high: high, label: "始终允许")
            always.clicked = { [weak self] in self?.answer?(.always) }
            buttons = [deny, always, allow]
            allow.title = "仅这次"
            allow.attributedTitle = NSAttributedString(string: "仅这次", attributes: [.font: DS.Font.headline,
                .foregroundColor: high ? DS.Color.white : DS.Color.onInk])
        }
        let hint = NSTextField(labelWithString: "按住 \(Int(DS.Approval.hold)) 秒允许")
        hint.font = DS.Font.caption
        hint.textColor = DS.Color.textSecondary
        hint.isHidden = !high
        counter.font = DS.Font.mono
        counter.textColor = DS.Color.textSecondary
        counter.isHidden = true
        if r.offersAlways { hint.stringValue = "按住允许" }   // three buttons need the row's width
        _ = row([hint, counter, NSView()] + buttons)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic approval") }

    @objc private func toggleDetails() {
        guard let full else { return }
        full.isHidden.toggle()
        preview?.isHidden = !full.isHidden
        expand.title = full.isHidden ? "展开" : "收起"
        onResize?()
    }

    func countdown(_ seconds: Int) {
        counter.stringValue = "\(seconds) s"
        counter.isHidden = seconds > DS.Approval.countdown
    }
}

@MainActor
final class ApprovalQueue {
    private struct Ticket: Sendable {
        let id: UUID
        let request: ApprovalRequest
        let deadline: ContinuousClock.Instant
        let reply: CheckedContinuation<ApprovalDecision, Never>
    }
    private var tickets: [Ticket] = []
    private var displayed: UUID?
    private var timer: Task<Void, Never>?
    private var card: ApprovalCard?
    private var closed = false
    var present: ((ApprovalCard?) -> Void)?
    var current: ApprovalRequest? { tickets.first?.request }
    var count: Int { tickets.count }

    func request(_ request: ApprovalRequest) async -> Bool { await decide(request) != .deny }

    func decide(_ request: ApprovalRequest) async -> ApprovalDecision {
        guard !closed, !Task.isCancelled, request.timeout.isFinite,
              request.timeout > 0, request.timeout < Double(Int64.max) else { return .deny }
        let id = UUID()
        let decision = await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                tickets.append(Ticket(id: id, request: request, deadline: .now + .seconds(request.timeout), reply: reply))
                refresh()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.remove(id, decision: .deny) }
        }
        return Task.isCancelled ? .deny : decision
    }

    private func remove(_ id: UUID, decision: ApprovalDecision) {
        guard let index = tickets.firstIndex(where: { $0.id == id }) else { return }
        let ticket = tickets.remove(at: index)
        // Only the card on screen, answered in time, counts; anything else is a refusal.
        let valid = index == 0 && displayed == id && .now < ticket.deadline
        ticket.reply.resume(returning: valid ? decision : .deny)
        refresh()
    }

    // Sleep until the next expiry or countdown boundary, including queued deadlines.
    private func refresh() {
        timer?.cancel()
        let now = ContinuousClock.now
        tickets.removeAll { ticket in
            guard ticket.deadline <= now else { return false }
            ticket.reply.resume(returning: .deny)
            return true
        }
        if displayed != tickets.first?.id {
            card?.answer = nil
            displayed = tickets.first?.id
            if let first = tickets.first, present != nil {
                let id = first.id
                card = ApprovalCard(first.request)
                card?.answer = { [weak self] decision in self?.remove(id, decision: decision) }
            } else {
                card = nil
            }
            present?(card)
        }
        guard let first = tickets.first, let expiry = tickets.map(\.deadline).min() else { return }
        let remaining = now.duration(to: first.deadline)
        var boundary = first.deadline - .seconds(DS.Approval.countdown)
        if remaining <= .seconds(DS.Approval.countdown) {
            let parts = remaining.components
            let seconds = Int(parts.seconds) + (parts.attoseconds > 0 ? 1 : 0)
            card?.countdown(seconds)
            boundary = first.deadline - .seconds(seconds - 1)
        }
        let wake = min(boundary, expiry)
        timer = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: wake, clock: .continuous) }
            catch { return }
            self?.refresh()
        }
    }

    func close() {
        closed = true
        timer?.cancel()
        for ticket in tickets { ticket.reply.resume(returning: .deny) }
        tickets.removeAll()
        displayed = nil
        card?.answer = nil
        card = nil
        present?(nil)
    }
}
