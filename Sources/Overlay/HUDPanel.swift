import AppKit

public enum HUDStatus: String, Sendable, CaseIterable {
    case standby = "待机·本地缓冲中"
    case listening = "在听"
    case thinking = "思考中"
    case speaking = "说话中"
    case acting = "操作中"
}

@MainActor
private final class DragSurface: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit is NSButton ? hit : self
    }

    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

@MainActor
private final class StopButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class HUDPanel: FloatingPanel {
    var stop: (() -> Void)?
    private let statusLabel = NSTextField(labelWithString: "")
    private let tasks = NSTextField(labelWithString: "")
    private let dot = NSView()

    init() {
        let rect = CGRect(x: 0, y: 0, width: 300, height: 44)
        super.init(rect: rect, interactive: true)
        let surface = DragSurface(frame: rect)
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 22
        surface.layer?.backgroundColor = NSColor(srgbRed: 0.04, green: 0.08, blue: 0.13, alpha: 0.96).cgColor
        surface.layer?.borderColor = NSColor.white.withAlphaComponent(0.2).cgColor
        surface.layer?.borderWidth = 1
        contentView = surface
        dot.frame = CGRect(x: 16, y: 18, width: 8, height: 8)
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        surface.addSubview(dot)
        statusLabel.frame = CGRect(x: 32, y: 12, width: 123, height: 20)
        statusLabel.font = .systemFont(ofSize: 14, weight: .medium)
        statusLabel.textColor = .white
        surface.addSubview(statusLabel)
        tasks.frame = CGRect(x: 154, y: 12, width: 70, height: 19)
        tasks.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        tasks.textColor = .init(white: 0.82, alpha: 1)
        surface.addSubview(tasks)
        let button = StopButton(frame: CGRect(x: 228, y: 7, width: 64, height: 30))
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 15
        button.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.22).cgColor
        button.attributedTitle = NSAttributedString(string: "停止", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor(srgbRed: 1, green: 0.61, blue: 0.6, alpha: 1)
        ])
        button.target = self
        button.action = #selector(stopClicked(_:))
        surface.addSubview(button)
        update(.standby, count: 0)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic panel") }

    func place(in visible: CGRect) {
        setFrameOrigin(CGPoint(x: (visible.midX - frame.width / 2).rounded(), y: visible.maxY - frame.height - 12))
    }

    func update(_ status: HUDStatus, count: Int) {
        statusLabel.stringValue = status.rawValue
        tasks.stringValue = "后台 \(max(0, count))"
        let color: NSColor = switch status {
        case .standby: .systemGray
        case .thinking: .systemOrange
        case .acting: .systemBlue
        case .listening, .speaking: .systemMint
        }
        dot.layer?.backgroundColor = color.cgColor
    }

    @objc private func stopClicked(_ sender: NSButton) { stop?() }
}
