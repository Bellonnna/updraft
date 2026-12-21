import AppKit
import DesignSystem
import QuartzCore

public enum OverlayGallery {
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
                @MainActor func save(_ key: String, size: CGSize, card: MaterialCard? = nil,
                          cursor: AgentCursor.Style? = nil) throws {
                    let canvas = GalleryCanvas(card: card, cursor: cursor, size: size)
                    canvas.appearance = appearance
                    let url = dir.appendingPathComponent("\(prefix)-\(key).png")
                    try canvas.png().write(to: url, options: .atomic)
                    urls.append(url)
                }
                for status in HUDStatus.allCases {
                    let hud = HUDView()
                    hud.update(status, count: status == .thinking ? 3 : 0, detail: "TextEdit")
                    hud.setAudioLevel(status == .speaking ? 0.9 : 0.5)
                    try save("hud-\(status)", size: hud.cardSize, card: hud)
                }
                let examples: [(ToastKind, String)] = [
                    (.info, "已切换到本地待机"),
                    (.success, "会议纪要已保存到备忘录"),
                    (.warning, "屏幕录制权限已关闭，暂时无法查看当前窗口\n语音对话仍然可用\n可在系统设置的「隐私与安全性」中重新授权"),
                    (.error, "连接已断开，请检查网络后重试")
                ]
                for (kind, text) in examples {
                    let toast = ToastCard(text, kind: kind)
                    try save("toast-\(kind.rawValue)", size: toast.cardSize, card: toast)
                }
                for risk in [ApprovalRequest.Risk.normal, .high] {
                    let high = risk == .high
                    let card = ApprovalCard(ApprovalRequest(
                        title: high ? "请求删除文件" : "请求打开文稿",
                        detail: high ? "将永久删除以下文件，此操作无法撤销。" : "在文本编辑中打开文稿，检查排版。",
                        source: "Codex", targets: high ? ["草稿.txt", "旧版摘要.txt"] : ["会议纪要.rtf"], risk: risk))
                    if high { card.countdown(DS.Approval.countdown) }
                    try save("approval-\(risk)", size: card.cardSize, card: card)
                }
                for style in [AgentCursor.Style.dot, .press, .typing] {
                    let side = DS.Overlay.galleryCursor
                    try save("cursor-\(style)", size: CGSize(width: side, height: side), cursor: style)
                }
            }
        }
        return urls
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
            card.flattened = true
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
            let shadow = card is ApprovalCard ? DS.Shadow.lift : DS.Shadow.float
            shadow.apply(to: layer)
            layer.shadowPath = CGPath(roundedRect: card.bounds, cornerWidth: card.radius,
                                      cornerHeight: card.radius, transform: nil)
        }
        cacheDisplay(in: bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        return data
    }
}
