import AppKit
import DesignSystem

public enum ToastKind: String, CaseIterable, Sendable {
    case info, success, warning, error

    var symbol: String {
        switch self {
        case .info: "info.circle"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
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
        remaining = DS.Toast.duration(for: text)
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

    // Annotation labels use the same surface and text metrics without a status icon.
    init(_ text: String, kind: ToastKind? = nil) {
        let label = NSTextField(wrappingLabelWithString: text)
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
        super.init(material: DS.Material.hud)
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = DS.Space.s
        row.alignment = .centerY
        if let kind {
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: kind.symbol, accessibilityDescription: kind.rawValue)
            icon.symbolConfiguration = .init(pointSize: DS.Space.l, weight: .medium)
            icon.contentTintColor = kind.color
            row.addArrangedSubview(icon)
            NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: DS.Space.l),
                                         icon.heightAnchor.constraint(equalToConstant: DS.Space.l)])
        }
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(label)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.heightAnchor.constraint(lessThanOrEqualToConstant: line * CGFloat(DS.Toast.maxLines))
        ])
    }

    required init?(coder: NSCoder) { fatalError("Programmatic toast") }
}
