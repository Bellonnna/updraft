import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Speech

/// One place to check and request every TCC permission Updraft needs.
/// Must run inside the Updraft.app bundle (launched via LaunchServices) so grants belong to Updraft,
/// not to the terminal or agent that started it.
@MainActor
enum Permissions {
    struct Item {
        let name: String
        let granted: Bool
        let pane: String   // System Settings anchor
        let note: String
    }

    static func status() -> [Item] {
        [
            Item(name: "辅助功能", granted: AXIsProcessTrusted(), pane: "Privacy_Accessibility",
                 note: "读取界面结构、点击和输入（CUA）"),
            Item(name: "屏幕与系统录音", granted: CGPreflightScreenCaptureAccess(), pane: "Privacy_ScreenCapture",
                 note: "按需看屏幕、本地预录缓冲；授予后需重启 Updraft"),
            Item(name: "麦克风", granted: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                 pane: "Privacy_Microphone", note: "听你说话"),
            Item(name: "语音识别", granted: SFSpeechRecognizer.authorizationStatus() == .authorized,
                 pane: "Privacy_SpeechRecognition", note: "本地唤醒词（可选，不授予也能用 ⌃⌥Space）"),
        ]
    }

    /// Trigger each system prompt that is still undetermined, one after another.
    static func requestAll() async {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            _ = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
        }
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()      // shows the system prompt once, then deep-links to Settings
        }
        if !AXIsProcessTrusted() {
            let key = "AXTrustedCheckOptionPrompt"   // value of kAXTrustedCheckOptionPrompt (global var is not concurrency-safe)
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }
    }

    /// Status dialog with a button that opens the first missing pane. Loops until all granted or the user is done.
    static func showStatus() {
        while true {
            let items = status()
            let missing = items.filter { !$0.granted }
            let alert = NSAlert()
            alert.messageText = missing.isEmpty ? "Updraft 权限已全部就绪" : "Updraft 还缺 \(missing.count) 项权限"
            alert.informativeText = items.map { "\($0.granted ? "✅" : "⬜️") \($0.name) — \($0.note)" }
                .joined(separator: "\n")
                + (missing.isEmpty ? "" : "\n\n在系统设置里把 Updraft 打开即可。屏幕录制授予后需要重启 Updraft。")
            if let first = missing.first {
                alert.addButton(withTitle: "打开「\(first.name)」设置")
                alert.addButton(withTitle: "重新检查")
                alert.addButton(withTitle: "稍后")
            } else {
                alert.addButton(withTitle: "好")
            }
            NSApp.activate(ignoringOtherApps: true)
            let r = alert.runModal()
            guard let first = missing.first else { return }
            switch r {
            case .alertFirstButtonReturn:
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(first.pane)") {
                    NSWorkspace.shared.open(url)
                }
                return
            case .alertSecondButtonReturn:
                continue
            default:
                return
            }
        }
    }
}
