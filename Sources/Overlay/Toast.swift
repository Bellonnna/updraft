import AppKit
import DesignSystem

public enum ToastKind: String, CaseIterable, Sendable {
    case info, success, warning, error

    var symbol: String {
        switch self {
        case .info: "info.circle"
        case .success: "checkmark.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "xmark.circle"
        }
    }

    var color: NSColor {
        switch self {
        case .info: DS.Color.textSecondary
        case .success: DS.Color.success
        case .warning: DS.Color.warning
        case .error: DS.Color.danger
        }
    }
}

struct ToastClock {
    private(set) var remaining: TimeInterval
    private var started: TimeInterval?

    init(text: String, now: TimeInterval) {
        self.init(duration: DS.Toast.duration(for: text), now: now)
    }

    init(duration: TimeInterval, now: TimeInterval) {
        remaining = duration
        started = now
    }

    mutating func pause(at now: TimeInterval) {
        if let started { remaining = max(0, remaining - (now - started)) }
        started = nil
    }

    mutating func resume(at now: TimeInterval) -> TimeInterval? {
        guard started == nil else { return nil }
        started = now
        return remaining
    }
}

@MainActor
final class ToastCard: MaterialCard {
    let cardSize: CGSize
    /// Set for notices the user can click (e.g. "task done" → wake and hear it). Plain toasts ignore clicks.
    var onClick: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { onClick != nil }
    /// Clicks anywhere on a clickable card (label and icon included) land on the card itself.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard onClick != nil else { return super.hitTest(point) }
        return frame.contains(point) ? self : nil
    }
    override func mouseDown(with event: NSEvent) { if onClick == nil { super.mouseDown(with: event) } }
    override func mouseUp(with event: NSEvent) {
        if let onClick { onClick() } else { super.mouseUp(with: event) }
    }
    let label: NSTextField
    private(set) var icon: NSImageView?

    // Annotation labels use the same surface and text metrics without a status icon.
    init(_ text: String, kind: ToastKind? = nil) {
        label = NSTextField(wrappingLabelWithString: text)
        label.font = DS.Font.callout
        label.textColor = DS.Color.textPrimary
        label.maximumNumberOfLines = DS.Toast.maxLines
        label.lineBreakMode = .byTruncatingTail
        label.cell?.wraps = true
        label.cell?.truncatesLastVisibleLine = true
        let inset = DS.Space.m
        let iconWidth = kind == nil ? 0 : DS.Space.l + DS.Space.s
        let extra = inset * 2 + iconWidth
        let width = min(DS.Toast.maxWidth, max(extra + DS.Space.l, ceil(label.intrinsicContentSize.width) + extra))
        label.preferredMaxLayoutWidth = width - extra
        let line = ceil(NSLayoutManager().defaultLineHeight(for: DS.Font.callout))
        let height = min(line * CGFloat(DS.Toast.maxLines), ceil(label.intrinsicContentSize.height))
        cardSize = CGSize(width: width, height: max(DS.Space.l, height) + inset * 2)
        super.init(material: DS.Material.hud, radius: DS.Radius.toast)
        label.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset + iconWidth),
            label.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset),
            label.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            label.heightAnchor.constraint(lessThanOrEqualToConstant: line * CGFloat(DS.Toast.maxLines))
        ])
        if let kind {
            let icon = NSImageView()
            self.icon = icon
            icon.image = NSImage(systemSymbolName: kind.symbol, accessibilityDescription: kind.rawValue)
            icon.symbolConfiguration = .init(pointSize: DS.Space.l, weight: .regular)
            icon.contentTintColor = kind.color
            icon.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(icon)
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
                icon.centerYAnchor.constraint(equalTo: label.topAnchor, constant: line / 2),
                icon.widthAnchor.constraint(equalToConstant: DS.Space.l),
                icon.heightAnchor.constraint(equalToConstant: DS.Space.l)
            ])
        }
    }

    required init?(coder: NSCoder) { fatalError("Programmatic toast") }
}
