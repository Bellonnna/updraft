import Foundation

// MARK: - Notice policy: when should task news reach the user?

public struct InteractionSnapshot: Sendable {
    public var mode: InteractionMode
    public var userSpeaking: Bool
    public var assistantSpeaking: Bool
    public var allowTaskWake: Bool
    /// The user talked with us a few minutes ago (likely still at the desk, waiting for the result).
    public var recentlyActive: Bool
    /// Where the user's attention is. nil = unknown (no presence monitor): behave as before.
    public var presence: Presence?
    public init(mode: InteractionMode, userSpeaking: Bool = false, assistantSpeaking: Bool = false, allowTaskWake: Bool = true,
                recentlyActive: Bool = false, presence: Presence? = nil) {
        self.mode = mode; self.userSpeaking = userSpeaking; self.assistantSpeaking = assistantSpeaking; self.allowTaskWake = allowTaskWake
        self.recentlyActive = recentlyActive; self.presence = presence
    }
}

public enum NoticeDecision: Equatable, Sendable {
    case hudOnly
    case speakWhenIdle
    case speakNow
    case wakeAndSpeak
    /// One-sentence system notification (visible over full-screen apps); clicking it wakes us to say the rest.
    case banner
    /// Same, without sound: the user is in a call.
    case silentBanner
    /// The user is away or the screen is locked: keep it and post one banner when they are back.
    case holdForReturn
}

public enum NoticePolicy {
    public static func priority(of event: HubEvent) -> NoticePriority {
        switch event {
        case .needsConfirmation: return .urgent
        case .progress: return .ambient
        case .taskChanged(let s):
            switch s.state {
            case .failed, .waitingConfirmation: return .urgent
            case .succeeded: return .normal
            default: return .ambient
            }
        }
    }

    public static func decide(_ priority: NoticePriority, _ ui: InteractionSnapshot) -> NoticeDecision {
        if priority == .ambient || ui.mode == .off { return .hudOnly }
        // Talking with us right now (even during a call: the user chose to): voice, as before.
        if ui.mode == .active { return voice(priority, ui) }
        switch ui.presence {
        case .inCall?: return .silentBanner
        case .away?, .locked?: return .holdForReturn
        case .busy?: return .banner
        case .engaged?, nil: return voice(priority, ui)
        }
    }

    private static func voice(_ priority: NoticePriority, _ ui: InteractionSnapshot) -> NoticeDecision {
        switch (priority, ui.mode) {
        case (.ambient, _): return .hudOnly
        case (_, .off): return .hudOnly
        case (.normal, .standby): return ui.allowTaskWake && ui.recentlyActive ? .wakeAndSpeak : .hudOnly
        case (.urgent, .standby): return ui.allowTaskWake ? .wakeAndSpeak : .hudOnly
        case (.normal, .active): return (ui.userSpeaking || ui.assistantSpeaking) ? .speakWhenIdle : .speakNow
        case (.urgent, .active): return ui.userSpeaking ? .speakWhenIdle : .speakNow
        }
    }
}

// MARK: - Safety gate: enforced in code, never left to the model

public struct ActionDescriptor: Sendable {
    public var kind: String          // e.g. "click", "type", "press_key", "shell"
    public var appBundleID: String?
    public var targetLabel: String?  // AX title / button text near the action
    public var text: String?         // typed text or key combo
    public init(kind: String, appBundleID: String? = nil, targetLabel: String? = nil, text: String? = nil) {
        self.kind = kind; self.appBundleID = appBundleID; self.targetLabel = targetLabel; self.text = text
    }
}

public enum SafetyVerdict: Equatable, Sendable {
    case allow
    case confirm(reason: String)
    case deny(reason: String)
}

public struct SafetyGate: Sendable {
    public var deniedApps: Set<String>
    public var consequentialWords: [String]

    public static let defaultConsequentialWords = [
        "send", "delete", "remove", "pay", "purchase", "buy", "checkout", "submit", "publish", "post",
        "transfer", "quit", "erase", "empty trash", "sign out", "log out", "uninstall", "confirm order",
        "发送", "删除", "移除", "支付", "付款", "购买", "下单", "提交", "发布", "转账", "退出", "清空", "卸载", "确认订单",
    ]

    /// Always blocked: password managers.
    public static let builtInDeniedApps: Set<String> = ["com.1password.1password", "com.apple.keychainaccess", "com.bitwarden.desktop"]
    /// The user's own list (Settings → 隐私): never captured, never read, never driven.
    public static let userDeniedKey = "deniedApps"
    public static var userDeniedApps: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: userDeniedKey) ?? [])
    }

    public init(deniedApps: Set<String> = SafetyGate.builtInDeniedApps.union(SafetyGate.userDeniedApps),
                consequentialWords: [String] = SafetyGate.defaultConsequentialWords) {
        self.deniedApps = deniedApps; self.consequentialWords = consequentialWords
    }

    public func check(_ a: ActionDescriptor) -> SafetyVerdict {
        if let app = a.appBundleID, deniedApps.contains(app) {
            return .deny(reason: "\(app) 在敏感应用名单中")
        }
        let label = (a.targetLabel ?? "").lowercased()
        if let w = consequentialWords.first(where: { !label.isEmpty && label.contains($0) }) {
            return .confirm(reason: "目标「\(a.targetLabel ?? "")」包含高风险操作“\(w)”")
        }
        if a.kind == "press_key", let combo = a.text?.lowercased() {
            let risky = ["cmd+q", "cmd+delete", "cmd+backspace", "cmd+shift+delete", "cmd+option+esc"]
            if risky.contains(combo) { return .confirm(reason: "快捷键 \(combo) 可能造成不可逆影响") }
            // Return in a chat composer usually means "send".
            if combo == "return" || combo == "enter", let app = a.appBundleID, Self.messagingApps.contains(app) {
                return .confirm(reason: "在聊天应用中按回车会发送消息")
            }
        }
        return .allow
    }

    public static let messagingApps: Set<String> = [
        "com.tencent.xinWeChat", "com.apple.MobileSMS", "com.tinyspeck.slackmacgap", "ru.keepcoder.Telegram",
        "com.microsoft.teams2", "com.apple.mail", "com.electron.lark", "com.alibaba.DingTalkMac", "com.hnc.Discord",
    ]
}
