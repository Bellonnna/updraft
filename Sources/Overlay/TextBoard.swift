import AppKit
import DesignSystem

/// The light markup the model writes on the text board: `- ` bullets, `1. ` numbers, `# ` headings,
/// ``` fenced code, `inline code` and **bold**. Anything else is plain text.
enum BoardText {
    /// What the copy button puts on the clipboard: the text without fences or markers.
    static func plain(_ text: String) -> String {
        var out: [String] = []
        for line in text.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { continue }
            out.append(line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: ""))
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func attributed(_ text: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var code = false
        let lines = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        for (index, raw) in lines.enumerated() {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") { code.toggle(); continue }
            let style = NSMutableParagraphStyle()
            style.paragraphSpacing = DS.Space.xs
            style.lineBreakMode = .byWordWrapping
            var line = NSMutableAttributedString()
            if code {
                style.firstLineHeadIndent = DS.Space.s
                style.headIndent = DS.Space.s
                style.paragraphSpacing = 0
                line = NSMutableAttributedString(string: raw, attributes: [.font: DS.Font.code, .foregroundColor: DS.Color.textPrimary])
            } else if trimmed.hasPrefix("# ") || trimmed.hasPrefix("## ") {
                let body = trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
                line = inline(body, font: DS.Font.headline)
            } else if let marker = ["- ", "* ", "• "].first(where: trimmed.hasPrefix) {
                let indent = DS.Space.m
                style.headIndent = indent
                style.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
                line = NSMutableAttributedString(string: "•\t", attributes: [.font: DS.Font.body, .foregroundColor: DS.Color.textSecondary])
                line.append(inline(String(trimmed.dropFirst(marker.count)), font: DS.Font.body))
            } else if let dot = trimmed.firstIndex(of: "."), trimmed[..<dot].allSatisfy(\.isNumber), !trimmed[..<dot].isEmpty,
                      trimmed[trimmed.index(after: dot)...].hasPrefix(" ") {
                let indent = DS.Space.l + DS.Space.xs
                style.headIndent = indent
                style.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
                line = NSMutableAttributedString(string: "\(trimmed[...dot])\t",
                                                 attributes: [.font: DS.Font.mono, .foregroundColor: DS.Color.textSecondary])
                line.append(inline(trimmed[trimmed.index(dot, offsetBy: 2)...].trimmingCharacters(in: .whitespaces), font: DS.Font.body))
            } else {
                line = inline(raw, font: DS.Font.body)
            }
            if index < lines.count - 1 { line.append(NSAttributedString(string: "\n")) }
            line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
            result.append(line)
        }
        return result
    }

    /// `code` and **bold** spans inside one line.
    static func inline(_ text: String, font: NSFont) -> NSMutableAttributedString {
        let out = NSMutableAttributedString()
        var rest = Substring(text)
        var code = false, bold = false
        while !rest.isEmpty {
            let tick = rest.firstIndex(of: "`")
            let star = rest.range(of: "**")?.lowerBound
            let next = [tick, star].compactMap { $0 }.min()
            let chunk = next.map { rest[..<$0] } ?? rest
            if !chunk.isEmpty {
                let f = code ? DS.Font.code : (bold ? DS.Font.headline : font)
                out.append(NSAttributedString(string: String(chunk), attributes: [.font: f, .foregroundColor: DS.Color.textPrimary]))
            }
            guard let next else { break }
            if next == tick { code.toggle(); rest = rest[rest.index(after: next)...] }
            else { if !code { bold.toggle() }; rest = rest[rest.index(next, offsetBy: 2)...] }
        }
        return out
    }

    /// The end of `text` that fits in `lines` lines; a cut start gets an ellipsis.
    static func tail(_ text: String, font: NSFont, width: CGFloat, lines: Int) -> String {
        let limit = ceil(NSLayoutManager().defaultLineHeight(for: font)) * CGFloat(lines) + 1
        func fits(_ s: String) -> Bool {
            (s as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]).height <= limit
        }
        if fits(text) { return text }
        let chars = Array(text)
        var lo = 0, hi = chars.count   // number of trailing characters kept
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if fits("…" + String(chars.suffix(mid))) { lo = mid } else { hi = mid - 1 }
        }
        return "…" + String(chars.suffix(lo))
    }
}

/// A card the assistant writes on: title, then short lines, bullets or code. Copy and close live in its header.
@MainActor
final class BoardCard: MaterialCard {
    private(set) var cardSize: CGSize = .zero
    private(set) var plain = ""
    var onClose: (() -> Void)?
    private let heading = NSTextField(labelWithString: "")
    private let body = NSTextField(wrappingLabelWithString: "")
    private let copy = NSButton()
    private let close = NSButton()
    private let inset = DS.Space.l
    private var bodyHeight: NSLayoutConstraint?
    override var entranceRows: [NSView] { [heading, body] }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(title: String?, text: String) {
        super.init(material: DS.Material.card, radius: DS.Radius.card)
        let width = DS.Board.width - inset * 2
        heading.font = DS.Font.headline
        heading.textColor = DS.Color.textPrimary
        heading.lineBreakMode = .byTruncatingTail
        body.maximumNumberOfLines = DS.Board.maxLines
        body.cell?.truncatesLastVisibleLine = true
        body.preferredMaxLayoutWidth = width
        for (button, symbol, label) in [(copy, "doc.on.doc", "拷贝"), (close, "xmark", "关闭")] {
            button.isBordered = false
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
                .withSymbolConfiguration(.init(pointSize: DS.Font.callout.pointSize, weight: .medium))
            button.contentTintColor = DS.Color.textSecondary
            button.toolTip = label
            button.setAccessibilityLabel(label)
            button.target = self
        }
        copy.action = #selector(copyText)
        close.action = #selector(closeCard)
        for view in [heading, body, copy, close] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        let height = body.heightAnchor.constraint(equalToConstant: 0)
        bodyHeight = height
        NSLayoutConstraint.activate([
            close.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -DS.Space.m),
            close.topAnchor.constraint(equalTo: content.topAnchor, constant: DS.Space.m),
            close.widthAnchor.constraint(equalToConstant: DS.Board.button),
            close.heightAnchor.constraint(equalToConstant: DS.Board.button),
            copy.trailingAnchor.constraint(equalTo: close.leadingAnchor, constant: -DS.Space.xs),
            copy.centerYAnchor.constraint(equalTo: close.centerYAnchor),
            copy.widthAnchor.constraint(equalToConstant: DS.Board.button),
            copy.heightAnchor.constraint(equalToConstant: DS.Board.button),
            heading.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            heading.trailingAnchor.constraint(lessThanOrEqualTo: copy.leadingAnchor, constant: -DS.Space.s),
            heading.centerYAnchor.constraint(equalTo: close.centerYAnchor),
            body.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            body.widthAnchor.constraint(equalToConstant: width),
            body.topAnchor.constraint(equalTo: close.bottomAnchor, constant: DS.Space.s),
            height
        ])
        update(title: title, text: text)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic board") }

    /// Replace the content in place (no entrance animation), so a board can grow line by line.
    func update(title: String?, text: String) {
        let clipped = String(text.prefix(DS.Board.maxCharacters))
        plain = BoardText.plain(clipped)
        heading.stringValue = title?.isEmpty == false ? title! : "Updraft"
        let attributed = BoardText.attributed(clipped)
        body.attributedStringValue = attributed
        let width = DS.Board.width - inset * 2
        let measured = attributed.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                               options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        let cap = ceil(NSLayoutManager().defaultLineHeight(for: DS.Font.body)) * CGFloat(DS.Board.maxLines)
        let h = ceil(min(measured, cap)) + DS.Space.xxs
        bodyHeight?.constant = h
        cardSize = CGSize(width: DS.Board.width, height: DS.Space.m + DS.Board.button + DS.Space.s + h + inset)
        copy.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "拷贝")?
            .withSymbolConfiguration(.init(pointSize: DS.Font.callout.pointSize, weight: .medium))
    }

    @objc private func copyText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(plain, forType: .string)
        copy.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "已拷贝")?
            .withSymbolConfiguration(.init(pointSize: DS.Font.callout.pointSize, weight: .medium))
    }

    @objc private func closeCard() { onClose?() }
}

/// One or two lines of what the assistant is saying, at the bottom of the screen. Never takes clicks.
@MainActor
final class CaptionCard: MaterialCard {
    private(set) var cardSize: CGSize = .zero
    private let label = NSTextField(wrappingLabelWithString: "")
    private let inset = DS.Space.m

    init() {
        super.init(material: DS.Material.hud, radius: DS.Radius.toast)
        label.font = DS.Font.subtitle
        label.textColor = DS.Color.textPrimary
        label.alignment = .center
        label.maximumNumberOfLines = DS.Caption.lines
        label.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: DS.Space.l),
            label.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -DS.Space.l),
            label.centerYAnchor.constraint(equalTo: content.centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("Programmatic caption") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(_ text: String) {
        let room = DS.Caption.maxWidth - DS.Space.l * 2
        let shown = BoardText.tail(text, font: DS.Font.subtitle, width: room, lines: DS.Caption.lines)
        label.stringValue = shown
        let size = (shown as NSString).boundingRect(with: CGSize(width: room, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: DS.Font.subtitle]).size
        label.preferredMaxLayoutWidth = ceil(size.width) + 1
        cardSize = CGSize(width: max(DS.HUD.minWidth, ceil(size.width) + 1 + DS.Space.l * 2),
                          height: ceil(size.height) + inset * 2)
    }
}

/// A card panel that never takes the mouse (captions sit over whatever the user is clicking).
@MainActor
final class PassivePanel: CardPanel {
    override func present(_ card: MaterialCard, size: CGSize, below anchor: CGRect, within screen: CGRect) {
        super.present(card, size: size, below: anchor, within: screen)
        ignoresMouseEvents = true
    }
}
