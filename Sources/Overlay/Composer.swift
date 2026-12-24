import AppKit
import DesignSystem

/// Type instead of talking (a meeting, a library, a sleeping room). Return sends, ⇧Return breaks the line,
/// Esc closes; the draft survives closing. The switch says whether the answer is also spoken.
@MainActor
final class ComposerCard: MaterialCard, NSTextViewDelegate {
    var onSubmit: ((String, Bool) -> Void)?
    var onCancel: (() -> Void)?
    var onResize: (() -> Void)?
    private(set) var cardSize: CGSize = .zero
    let editor = ComposerTextView()
    private let scroll = NSScrollView()
    private let placeholder = NSTextField(labelWithString: "打字问 Updraft…")
    let speakSwitch = NSButton()
    private let hint = NSTextField(labelWithString: "↩ 发送　⇧↩ 换行　esc 关闭")
    private let inset = DS.Space.m
    private var editorHeight: NSLayoutConstraint?
    override var entranceRows: [NSView] { [scroll, speakSwitch] }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Whether the answer is spoken as well as shown.
    var speaks = false { didSet { refreshSwitch() } }
    var text: String {
        get { editor.string }
        set { editor.string = newValue; textDidChange(Notification(name: NSText.didChangeNotification)) }
    }

    init(speaks: Bool) {
        self.speaks = speaks
        super.init(material: DS.Material.card, radius: DS.Radius.card)
        editor.font = DS.Font.subtitle
        editor.textColor = DS.Color.textPrimary
        editor.insertionPointColor = DS.Color.textPrimary
        editor.drawsBackground = false
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.textContainerInset = .zero
        editor.textContainer?.lineFragmentPadding = 0
        editor.textContainer?.widthTracksTextView = true
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.delegate = self
        editor.setAccessibilityLabel("打字提问")
        editor.onSubmit = { [weak self] in self?.submit() }
        editor.onCancel = { [weak self] in self?.onCancel?() }
        scroll.documentView = editor
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        placeholder.font = DS.Font.subtitle
        placeholder.textColor = DS.Color.textSecondary
        placeholder.setAccessibilityElement(false)
        hint.font = DS.Font.caption
        hint.textColor = DS.Color.textSecondary
        speakSwitch.isBordered = false
        speakSwitch.imagePosition = .imageLeading
        speakSwitch.font = DS.Font.caption
        speakSwitch.contentTintColor = DS.Color.textSecondary
        speakSwitch.target = self
        speakSwitch.action = #selector(toggleSpeaks)
        for view in [scroll, placeholder, speakSwitch, hint] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        let height = scroll.heightAnchor.constraint(equalToConstant: lineHeight)
        editorHeight = height
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset + DS.Space.xs),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset),
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: inset),
            height,
            placeholder.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            placeholder.topAnchor.constraint(equalTo: scroll.topAnchor),
            speakSwitch.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            speakSwitch.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: DS.Space.s),
            hint.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset),
            hint.centerYAnchor.constraint(equalTo: speakSwitch.centerYAnchor),
        ])
        refreshSwitch()
        layoutEditor()
    }

    required init?(coder: NSCoder) { fatalError("Programmatic card") }

    private var lineHeight: CGFloat { ceil(NSLayoutManager().defaultLineHeight(for: DS.Font.subtitle)) }

    func textDidChange(_ notification: Notification) {
        if editor.string.count > DS.Composer.maxCharacters { editor.string = String(editor.string.prefix(DS.Composer.maxCharacters)) }
        placeholder.isHidden = !editor.string.isEmpty
        layoutEditor()
    }

    /// Grow with the text (1…maxLines lines), then scroll.
    private func layoutEditor() {
        let width = DS.Composer.width - 2 * inset - DS.Space.xs
        var used = lineHeight
        if let manager = editor.layoutManager, let container = editor.textContainer {
            container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
            manager.ensureLayout(for: container)
            used = max(lineHeight, ceil(manager.usedRect(for: container).height))
        }
        let shown = min(used, lineHeight * CGFloat(DS.Composer.maxLines))
        editorHeight?.constant = shown
        editor.frame.size = NSSize(width: width, height: max(shown, used))
        let footer = max(speakSwitch.intrinsicContentSize.height, hint.intrinsicContentSize.height)
        let size = CGSize(width: DS.Composer.width, height: ceil(inset + shown + DS.Space.s + footer + inset))
        guard size != cardSize else { return }
        cardSize = size
        onResize?()
    }

    private func refreshSwitch() {
        let symbol = speaks ? "speaker.wave.2" : "speaker.slash"
        let label = speaks ? "说话＋文字" : "只显示文字"
        speakSwitch.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: DS.Font.caption.pointSize, weight: .medium))
        speakSwitch.title = " " + label
        speakSwitch.toolTip = speaks ? "回答会念出来，同时显示文字。点按改成只显示文字" : "回答只显示在屏幕上，不出声。点按改成也念出来"
        speakSwitch.setAccessibilityLabel("回答方式：\(label)")
    }

    @objc private func toggleSpeaks() { speaks.toggle() }

    func submit() {
        let message = editor.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        editor.string = ""
        textDidChange(Notification(name: NSText.didChangeNotification))
        onSubmit?(message, speaks)
    }
}

/// Return sends; ⇧Return / ⌥Return insert a line break. An input method's marked text keeps Return for itself.
@MainActor
final class ComposerTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onCancel: (() -> Void)?

    static func breaksLine(_ flags: NSEvent.ModifierFlags) -> Bool {
        !flags.intersection([.shift, .option]).isEmpty
    }

    override func insertNewline(_ sender: Any?) {
        if Self.breaksLine(NSApp.currentEvent?.modifierFlags ?? []) { insertNewlineIgnoringFieldEditor(sender) }
        else { onSubmit?() }
    }

    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// Unlike the other cards this one takes the keyboard, without activating Updraft: the app the user was in
/// stays frontmost and gets the keyboard back when the box closes.
@MainActor
final class ComposerPanel: CardPanel, NSWindowDelegate {
    override var canBecomeKey: Bool { true }
    /// Clicking elsewhere closes the box (the draft stays).
    var onResignKey: (() -> Void)?

    override init() {
        super.init()
        becomesKeyOnlyIfNeeded = false
        delegate = self
    }
    required init?(coder: NSCoder) { fatalError("Programmatic panel") }

    func windowDidResignKey(_ notification: Notification) { onResignKey?() }
}
