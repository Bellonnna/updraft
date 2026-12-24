import AppKit
import DesignSystem
import QuartzCore

public enum OverlayGallery {
    private struct Sample {
        let key: String
        let size: CGSize
        let card: MaterialCard?
        let cursor: AgentCursor.Style?

        init(_ key: String, size: CGSize, card: MaterialCard? = nil, cursor: AgentCursor.Style? = nil) {
            self.key = key
            self.size = size
            self.card = card
            self.cursor = cursor
        }
    }

    @MainActor
    private static func drawing(in appearance: NSAppearance, _ body: () throws -> Void) throws {
        var result: Result<Void, Error> = .success(())
        appearance.performAsCurrentDrawingAppearance { result = Result { try body() } }
        try result.get()
    }

    @MainActor
    public static func render(to dir: URL) throws -> [URL] {
        _ = NSApplication.shared
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var urls = [URL]()
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            guard let appearance = NSAppearance(named: name) else { throw CocoaError(.featureUnsupported) }
            let prefix = name == .aqua ? "aqua" : "darkAqua"
            try drawing(in: appearance) {
                for sample in samples().joined() {
                    let canvas = GalleryCanvas(card: sample.card, cursor: sample.cursor, size: sample.size)
                    canvas.appearance = appearance
                    let url = dir.appendingPathComponent("\(prefix)-\(sample.key).png")
                    try canvas.png().write(to: url, options: .atomic)
                    urls.append(url)
                }
            }
        }
        return urls
    }

    @MainActor
    private static func samples() -> [[Sample]] {
        let huds = HUDStatus.allCases.map { status in
            let hud = HUDView()
            hud.update(status, count: status == .thinking ? 3 : 0, detail: "TextEdit")
            hud.setAudioLevel(status == .speaking ? 0.9 : 0.5)
            return Sample("hud-\(status)", size: hud.cardSize, card: hud)
        }
        let hovered = HUDView()
        hovered.update(.standby, count: 0)
        hovered.hover(true)   // the pointer over the dot: the pill with the keyboard button
        let composerEmpty = ComposerCard(speaks: false)
        let composerDraft = ComposerCard(speaks: true)
        composerDraft.attachment = "附带 终端 里选中的 186 字"
        composerDraft.text = "会议里不方便说话：帮我看一下这个报错是什么意思？\n第二行那个"
        let examples: [(ToastKind, String)] = [
            (.info, "已切换到本地待机"),
            (.success, "会议纪要已保存到备忘录"),
            (.warning, "屏幕录制权限已关闭，暂时无法查看当前窗口\n语音对话仍然可用\n可在系统设置的「隐私与安全性」中重新授权"),
            (.error, "连接已断开，请检查网络后重试")
        ]
        let toasts = examples.map { kind, text in
            let toast = ToastCard(text, kind: kind)
            return Sample("toast-\(kind.rawValue)", size: toast.cardSize, card: toast)
        }
        let approvals = [ApprovalRequest.Risk.normal, .high].map { risk in
            let high = risk == .high
            let card = ApprovalCard(ApprovalRequest(
                title: high ? "请求删除文件" : "请求打开文稿",
                detail: high ? "将永久删除以下文件，此操作无法撤销。" : "在文本编辑中打开文稿，检查排版。",
                source: "Codex", targets: high ? ["草稿.txt", "旧版摘要.txt"] : ["会议纪要.rtf"], risk: risk))
            if high { card.countdown(DS.Approval.countdown) }
            return Sample("approval-\(risk)", size: card.cardSize, card: card)
        }
        let always = ApprovalCard(ApprovalRequest(title: "请求确认", detail: "computer-use 请求确认：Allow ChatGPT to use Google Chrome?",
                                                  source: "后台任务", offersAlways: true))
        let boardSteps = BoardCard(title: "今日金价", text: """
            - 国内金价：**约 1,020 元/克**
            - 国际现货：约 4,350 美元/盎司
            - 来源：Google 搜索结果页，数据有延迟
            """)
        let boardCode = BoardCard(title: "清理构建目录", text: """
            1. 先退出 Xcode
            2. 在终端里运行：
            ```
            rm -rf ~/Library/Developer/Xcode/DerivedData
            ```
            3. 重新打开项目，`⌘B` 编译
            """)
        let caption = CaptionCard()
        caption.update("金价我写在右上角了，国内大概一千零二十块一克，国际现货在四千三百五十美元左右，数据有几分钟延迟。")
        let text = [
            Sample("approval-always", size: always.cardSize, card: always),
            Sample("board-list", size: boardSteps.cardSize, card: boardSteps),
            Sample("board-code", size: boardCode.cardSize, card: boardCode),
            Sample("caption", size: caption.cardSize, card: caption),
            Sample("hud-standby-hover", size: hovered.cardSize, card: hovered),
            Sample("composer-empty", size: composerEmpty.cardSize, card: composerEmpty),
            Sample("composer-draft", size: composerDraft.cardSize, card: composerDraft)
        ]
        let cursors = [AgentCursor.Style.dot, .press, .typing].map { style in
            let side = DS.Overlay.galleryCursor
            return Sample("cursor-\(style)", size: CGSize(width: side, height: side), cursor: style)
        }
        return [huds, toasts, approvals, text, cursors]
    }

    /// Preview only. No event monitors, approval queue, timers or live actions.
    @MainActor
    public static func present(on screen: NSScreen) -> [NSWindow] {
        let columns = samples()
        let frames = previewFrames(columns.map { $0.map(\.size) }, in: screen.visibleFrame)
        return zip(columns.joined(), frames).map { sample, rect in
            let panel = FloatingPanel(rect: rect, interactive: false)
            // Unlike the live overlay, the preview is meant to be captured.
            panel.sharingType = .readOnly
            let host = NSView(frame: CGRect(origin: .zero, size: rect.size))
            panel.contentView = host
            host.bounds = CGRect(origin: .zero, size: sample.size)
            if let card = sample.card {
                card.frame = host.bounds
                host.addSubview(card)
            } else if let cursor = sample.cursor {
                host.wantsLayer = true
                let center = CGPoint(x: host.bounds.midX, y: host.bounds.midY)
                if cursor == .press { host.layer?.addSublayer(CanvasPanel.pressRing(at: center)) }
                let dot = CanvasPanel.cursorLayer(style: cursor, scale: screen.backingScaleFactor)
                dot.position = center
                host.layer?.addSublayer(dot)
            }
            panel.orderFrontRegardless()
            if let card = sample.card { panel.showShadow(for: card, animated: false) }
            return panel
        }
    }

    static func previewFrames(_ columns: [[CGSize]], in area: CGRect) -> [CGRect] {
        let gap = DS.Space.xxxl
        let widths = columns.map { $0.map(\.width).max() ?? 0 }
        let heights = columns.map { column in column.reduce(-gap) { $0 + $1.height + gap } }
        let width = widths.reduce(-gap) { $0 + $1 + gap }
        guard width > 0, let height = heights.max(), height > 0 else { return [] }
        let scale = min(1, area.width / (width + 2 * gap), area.height / (height + 2 * gap))
        var x = area.midX - width * scale / 2
        var frames = [CGRect]()
        for (i, column) in columns.enumerated() {
            var top = area.midY + heights[i] * scale / 2
            for item in column {
                let left = x + (widths[i] - item.width) * scale / 2
                top -= item.height * scale
                frames.append(CGRect(x: left.rounded(), y: top.rounded(),
                                     width: ceil(item.width * scale), height: ceil(item.height * scale)))
                top -= gap * scale
            }
            x += (widths[i] + gap) * scale
        }
        return frames
    }
}

@MainActor
private final class GalleryWindow: NSWindow {
    override var backingScaleFactor: CGFloat { DS.Overlay.scale }
}

@MainActor
private final class GalleryCanvas: NSView {
    private let cursor: AgentCursor.Style?

    init(card: MaterialCard?, cursor: AgentCursor.Style?, size: CGSize) {
        self.cursor = cursor
        let margin = DS.Space.xxl
        super.init(frame: CGRect(x: 0, y: 0, width: ceil(size.width) + 2 * margin,
                                 height: ceil(size.height) + 2 * margin))
        if let card {
            card.frame = bounds.insetBy(dx: margin, dy: margin)
            addSubview(card)
        }
    }

    required init?(coder: NSCoder) { fatalError("Programmatic gallery") }

    override func draw(_ dirtyRect: NSRect) {
        DS.Color.gallery.setFill()
        bounds.fill()
        guard let cursor, let context = NSGraphicsContext.current?.cgContext else { return }
        let root = CALayer()
        root.frame = bounds
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        if cursor == .press { root.addSublayer(CanvasPanel.pressRing(at: center)) }
        let dot = CanvasPanel.cursorLayer(style: cursor, scale: DS.Overlay.scale)
        dot.position = center
        root.addSublayer(dot)
        root.render(in: context)
    }

    func png() throws -> Data {
        let scale = DS.Overlay.scale
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * scale),
            pixelsHigh: Int(bounds.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { throw CocoaError(.fileWriteUnknown) }
        rep.size = bounds.size
        // Give system controls a Retina backing scale even without a connected display.
        let host = GalleryWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: true)
        host.appearance = appearance
        host.contentView = self
        defer { host.contentView = nil }
        layoutSubtreeIfNeeded()
        func prepare(_ view: NSView) {
            view.layer?.contentsScale = scale
            view.needsDisplay = true
            view.subviews.forEach(prepare)
        }
        prepare(self)
        // Live panels have a WindowServer shadow. No window is ordered here.
        if let card = subviews.first as? MaterialCard, let layer = card.layer {
            layer.masksToBounds = false
            card.elevation.apply(to: layer)
            layer.shadowPath = CGPath(roundedRect: card.bounds, cornerWidth: card.radius,
                                      cornerHeight: card.radius, transform: nil)
        }
        cacheDisplay(in: bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        return data
    }
}
