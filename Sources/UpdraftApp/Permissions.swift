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
        let symbol: String
    }

    static func status() -> [Item] {
        [
            Item(name: "辅助功能", granted: AXIsProcessTrusted(), pane: "Privacy_Accessibility",
                 note: "读取界面并替你点击、输入", symbol: "accessibility"),
            Item(name: "屏幕录制", granted: CGPreflightScreenCaptureAccess(), pane: "Privacy_ScreenCapture",
                 note: "在你需要时看屏幕，以及唤醒前几秒的预录", symbol: "rectangle.dashed.badge.record"),
            Item(name: "麦克风", granted: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                 pane: "Privacy_Microphone", note: "听你说话", symbol: "mic"),
            Item(name: "语音识别", granted: SFSpeechRecognizer.authorizationStatus() == .authorized,
                 pane: "Privacy_SpeechRecognition", note: "在本机识别你说的话和唤醒词", symbol: "text.bubble"),
        ]
    }

    /// Ask the system once if still undetermined, otherwise deep-link to the pane.
    static func open(_ item: Item) {
        Task { @MainActor in
            switch item.pane {
            case "Privacy_Microphone" where AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined:
                _ = await AVCaptureDevice.requestAccess(for: .audio); return
            case "Privacy_SpeechRecognition" where SFSpeechRecognizer.authorizationStatus() == .notDetermined:
                _ = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }; return
            default: break
            }
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(item.pane)") {
                NSWorkspace.shared.open(url)
            }
        }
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

    /// Permission status lives in Settings → 权限 (no modal alerts).
    static func showStatus() { SettingsWindowController.shared.show(.permissions) }
}
