import AppKit
import AVFoundation
import Capture
import Overlay
import DesignSystem
import Executors
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers
import UpdraftCore

/// Settings window: native toolbar tabs (like System Settings panes of the past / Xcode settings), each tab a
/// grouped SwiftUI Form. Spec: docs/DESIGN-SYSTEM.md §3.7. Changes save immediately.
@MainActor
final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()

    enum Tab: Int, CaseIterable {
        case general, model, executors, voice, privacy, permissions
        var title: String { ["通用", "模型", "执行器", "语音", "隐私与记忆", "权限"][rawValue] }
        var symbol: String { ["gearshape", "cpu", "hammer", "waveform", "hand.raised", "lock.shield"][rawValue] }
    }

    let model = SettingsModel()

    private init() {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        tabs.transitionOptions = [.crossfade, .allowUserInteraction]
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        super.init(window: window)
        for tab in Tab.allCases {
            let host = NSHostingController(rootView: SettingsPane(tab: tab).environment(model))
            host.sizingOptions = [.preferredContentSize]
            let item = NSTabViewItem(viewController: host)
            item.label = tab.title
            item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
            tabs.addTabViewItem(item)
        }
        window.title = Tab.general.title
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("Programmatic window") }

    func show(_ tab: Tab? = nil) {
        if let tab, let tabs = window?.contentViewController as? NSTabViewController { tabs.selectedTabViewItemIndex = tab.rawValue }
        model.refresh()
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

struct SettingsPane: View {
    let tab: SettingsWindowController.Tab
    var body: some View {
        Group {
            switch tab {
            case .general: GeneralPane()
            case .model: ModelPane()
            case .executors: ExecutorPane()
            case .voice: VoicePane()
            case .privacy: PrivacyPane()
            case .permissions: PermissionsPane()
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsLayout.width)
        .fixedSize(horizontal: false, vertical: true)
    }
}

enum SettingsLayout {
    static let width: CGFloat = 560
    static let fieldWidth: CGFloat = 280
}

// MARK: - Model

@MainActor @Observable
final class SettingsModel {
    private let d = UserDefaults.standard

    // Model
    var provider: String { didSet { d.set(provider, forKey: "realtimeProvider"); markRestart() } }
    var baseURL: String { didSet { d.set(baseURL.trimmingCharacters(in: .whitespaces), forKey: "llmBaseURL"); markRestart() } }
    var modelName: String { didSet { d.set(modelName.trimmingCharacters(in: .whitespaces), forKey: "llmModel"); markRestart() } }
    var supportsImages: Bool { didSet { d.set(supportsImages, forKey: "llmImages"); markRestart() } }
    var subscriptionModel: String { didSet { d.set(subscriptionModel, forKey: "subscriptionModel"); markRestart() } }
    var gptLiveModel: String { didSet { d.set(gptLiveModel.trimmingCharacters(in: .whitespaces), forKey: "gptLiveModel"); markRestart() } }
    var gptLiveBackend: String { didSet { d.set(gptLiveBackend.trimmingCharacters(in: .whitespaces), forKey: "gptLiveBackend"); markRestart() } }
    /// OpenAI Realtime gateway (api.openai.com by default; OpenRouter's realtime endpoint works too).
    var realtimeEndpoint: String { didSet { d.set(realtimeEndpoint.trimmingCharacters(in: .whitespaces), forKey: "realtimeEndpoint"); markRestart() } }
    var realtimeModel: String { didSet { d.set(realtimeModel.trimmingCharacters(in: .whitespaces), forKey: "realtimeModel"); markRestart() } }
    var connection: ConnectionState = .idle

    // Executors
    /// "" = automatic (first available, in the order of `executorChoices`).
    var defaultExecutor: String { didSet { d.set(defaultExecutor, forKey: "defaultExecutor"); markRestart() } }
    var customACPCommand: String { didSet { d.set(customACPCommand.trimmingCharacters(in: .whitespaces), forKey: "customACPCommand"); markRestart() } }
    /// Filled off the main thread: finding CLIs reads the login shell's PATH once.
    private(set) var executorChoices: [ExecutorChoice] = []

    // Voice
    var echoMode: EchoMode { didSet { EchoMode.current = echoMode; markRestart() } }
    /// Bluetooth headset: record with the Mac's mic so the headset keeps full-quality playback.
    var avoidBluetoothMic: Bool { didSet { MicrophoneChoice.avoidsBluetooth = avoidBluetoothMic; markRestart() } }
    var voiceID: String { didSet { d.set(voiceID, forKey: "voiceIdentifier"); markRestart() } }
    private(set) var outputRoute = ""

    // General
    var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do { launchAtLogin ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
            catch { loginError = error.localizedDescription; launchAtLogin = SMAppService.mainApp.status == .enabled }
        }
    }
    var loginError: String?
    /// Soft chime when a delegated task's result card appears (never during calls).
    var noticeSound: Bool { didSet { d.set(noticeSound, forKey: "noticeSound"); markRestart() } }
    /// Applies at once: the overlay windows switch their sharing type.
    var overlayInScreenshots: Bool { didSet { OverlayController.visibleInScreenshots = overlayInScreenshots } }
    /// voice / captions / text. Applies at once (the app listens for the notification).
    var replyStyle: String {
        didSet {
            d.set(replyStyle, forKey: "replyStyle")
            NotificationCenter.default.post(name: Notification.Name("dev.updraft.replyStyleChanged"), object: nil)
        }
    }

    /// text / captions: how typed questions are answered (the typing box's switch writes the same key).
    var typedReplyStyle: String { didSet { d.set(typedReplyStyle, forKey: "typedReplyStyle") } }

    /// Bundle ids Updraft never captures, reads or drives (on top of the built-in password managers).
    var deniedApps: [String] { didSet { d.set(deniedApps, forKey: SafetyGate.userDeniedKey); markRestart() } }
    /// Appended to the assistant's instructions on the next launch.
    var customInstructions: String {
        didSet { d.set(String(customInstructions.prefix(Self.maxInstructions)), forKey: "customInstructions"); markRestart() }
    }
    static let maxInstructions = 1500
    /// Installed by the app delegate: forgets the notes the assistant kept across sessions.
    var onClearMemory: (() -> Void)?

    // Permissions
    private(set) var permissions: [Permissions.Item] = []

    /// Some choices only apply on the next launch; the panes show a "立即重启" row when this is set.
    private(set) var needsRestart = false
    /// Installed by the app delegate so the settings never import the controller.
    var onClearBuffer: (() -> Void)?

    enum ConnectionState: Equatable { case idle, testing, ok(String), failed(String) }

    init() {
        provider = d.string(forKey: "realtimeProvider") ?? ""
        baseURL = d.string(forKey: "llmBaseURL") ?? ""
        modelName = d.string(forKey: "llmModel") ?? ""
        supportsImages = d.bool(forKey: "llmImages")
        gptLiveModel = d.string(forKey: "gptLiveModel") ?? ""
        gptLiveBackend = d.string(forKey: "gptLiveBackend") ?? ""
        realtimeEndpoint = d.string(forKey: "realtimeEndpoint") ?? ""
        realtimeModel = d.string(forKey: "realtimeModel") ?? ""
        defaultExecutor = d.string(forKey: "defaultExecutor") ?? ""
        customACPCommand = d.string(forKey: "customACPCommand") ?? ""
        subscriptionModel = d.string(forKey: "subscriptionModel") ?? "gpt-6-luna"
        echoMode = EchoMode.current
        avoidBluetoothMic = MicrophoneChoice.avoidsBluetooth
        voiceID = d.string(forKey: "voiceIdentifier") ?? ""
        launchAtLogin = SMAppService.mainApp.status == .enabled
        noticeSound = d.object(forKey: "noticeSound") as? Bool ?? true
        replyStyle = d.string(forKey: "replyStyle") ?? "captions"
        typedReplyStyle = d.string(forKey: "typedReplyStyle") ?? "text"
        overlayInScreenshots = d.object(forKey: "overlayInScreenshots") as? Bool ?? true
        deniedApps = d.stringArray(forKey: SafetyGate.userDeniedKey) ?? []
        customInstructions = d.string(forKey: "customInstructions") ?? ""
        // Nothing chosen yet: show what the app will actually use (first ready, full duplex first).
        if provider.isEmpty { provider = providerChoices.first(where: \.ready)?.id ?? "subscription" }
        refresh()
    }

    func refresh() {
        permissions = Permissions.status()
        outputRoute = AudioRoute.outputDescription()
        Task.detached { [weak self] in
            let found = Self.detectExecutors()
            await MainActor.run { self?.executorChoices = found }
        }
    }

    /// Synchronous detection, for offscreen renders that cannot wait for the async refresh.
    func detectExecutorsNow() { executorChoices = Self.detectExecutors() }

    struct ExecutorChoice: Identifiable, Equatable, Sendable {
        let id: String, name: String, account: String, installed: Bool, install: String
    }

    /// Claude Code runs through its ACP adapter when installed (approvals reach our card); otherwise through
    /// `claude -p`, which can't ask, so the row says how to get approvals.
    nonisolated static func claudeCodeChoice() -> ExecutorChoice {
        let viaACP = AgentEnvironment.which(ACPCatalog.claudeCode.binaries) != nil
        let cli = ClaudeCodeExecutor.resolvePath() != nil
        let account = viaACP || !cli ? "Claude 订阅或 Anthropic API Key"
            : "Claude 订阅；装 claude-agent-acp 后才能弹出确认"
        return .init(id: "claude-code", name: "Claude Code", account: account, installed: viaACP || cli,
                     install: viaACP || cli ? ACPCatalog.claudeCode.install : "npm i -g @anthropic-ai/claude-code @agentclientprotocol/claude-agent-acp")
    }

    /// Codex has a dedicated adapter; Claude Code prefers its ACP adapter; everything else speaks ACP.
    nonisolated static func detectExecutors() -> [ExecutorChoice] {
        var out: [ExecutorChoice] = [
            .init(id: "codex", name: "Codex", account: "ChatGPT 订阅；能操作界面",
                  installed: CodexAppServerExecutor.resolvePath() != nil, install: "安装 ChatGPT 桌面版，或 npm i -g @openai/codex"),
            claudeCodeChoice(),
        ]
        out += ACPCatalog.all.map {
            .init(id: $0.id, name: $0.name, account: $0.account, installed: AgentEnvironment.which($0.binaries) != nil, install: $0.install)
        }
        return out
    }

    private func markRestart() { needsRestart = true }

    func restart() {
        let path = Bundle.main.bundleURL.path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Wait for this instance to exit, then reopen the bundle.
        p.arguments = ["-c", "while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done; open \"\(path)\""]
        try? p.run()
        NSApp.terminate(nil)
    }

    // Provider availability, shown on each choice.
    struct ProviderChoice: Identifiable {
        let id: String, title: String, subtitle: String, symbol: String, ready: Bool, status: String
        /// Full duplex: the model hears and speaks itself (interruptible, natural voice). Otherwise a cascade through
        /// Apple's on-device recognition and speech, which is noticeably weaker.
        var duplex: Bool { ["gptlive", "gemini", "moss", "openai"].contains(id) }
    }

    var providerChoices: [ProviderChoice] {
        let codex = CodexAppServerExecutor.resolvePath() != nil
        let apiReady = URL(string: baseURL)?.scheme != nil && !modelName.isEmpty
        let moss = Keychain.secret("moss-live", env: "MOSS_API_KEY") != nil
        let gemini = Keychain.secret("gemini", env: "GEMINI_API_KEY") != nil
        let openai = Keychain.secret("openai", env: "OPENAI_API_KEY") != nil
        let realtime = openai || Keychain.secret("realtime", env: "REALTIME_API_KEY") != nil
        return [
            .init(id: "gptlive", title: "GPT-Live", subtitle: "OpenAI 全双工语音，后台模型替它看屏幕和动手",
                  symbol: "waveform.badge.mic", ready: openai, status: openai ? "已配置" : "需要 OpenAI Key"),
            .init(id: "gemini", title: "Gemini Live", subtitle: "Google 全双工语音，自己看屏幕（每秒 1 帧）",
                  symbol: "sparkles", ready: gemini, status: gemini ? "已配置" : "需要 Gemini Key"),
            .init(id: "moss", title: "MOSS-Live", subtitle: "全双工语音，自带看屏幕，价格最低",
                  symbol: "waveform.circle", ready: moss, status: moss ? "已配置" : "需要 Key"),
            .init(id: "openai", title: "OpenAI Realtime", subtitle: "gpt-realtime，也可以走 OpenRouter",
                  symbol: "bolt.horizontal.circle", ready: realtime, status: realtime ? "已配置" : "需要 Key"),
            .init(id: "subscription", title: "ChatGPT 订阅", subtitle: "不用 Key，免费；本机识别和朗读，音质一般",
                  symbol: "person.crop.circle.badge.checkmark", ready: codex, status: codex ? "可用" : "未安装 ChatGPT 桌面版"),
            .init(id: "api", title: "兼容 OpenAI 的 API", subtitle: "DeepSeek、Ollama 等；本机识别和朗读",
                  symbol: "network", ready: apiReady, status: apiReady ? "已配置" : "需要地址和模型名"),
        ]
    }

    func hasKey(_ account: String) -> Bool { Keychain.get(account).map { !$0.isEmpty } ?? false }
    func saveKey(_ account: String, _ value: String) {
        guard !value.isEmpty else { return }
        Keychain.set(account, value)
        markRestart()
    }

    /// GET {base}/models with the saved key: cheap, works on OpenAI-compatible servers and Ollama.
    func testConnection() async {
        guard let base = URL(string: baseURL.trimmingCharacters(in: .whitespaces)), base.scheme != nil else {
            connection = .failed("地址无效"); return
        }
        connection = .testing
        var req = URLRequest(url: base.appendingPathComponent("models"), timeoutInterval: 8)
        if let key = Keychain.secret("llm-api", env: "UPDRAFT_LLM_KEY") { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(code) else { connection = .failed("服务器返回 \(code)"); return }
            let ids = ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [[String: Any]])?
                .compactMap { $0["id"] as? String } ?? []
            let found = modelName.isEmpty || ids.isEmpty || ids.contains(modelName)
            connection = found ? .ok("连接正常") : .failed("连上了，但没有找到模型 \(modelName)")
        } catch {
            connection = .failed(error.localizedDescription)
        }
    }

    /// Installed Chinese voices, best quality first.
    var voices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("zh") }
            .sorted { ($0.quality.rawValue, $0.name) > ($1.quality.rawValue, $1.name) }
    }

    private let preview = AVSpeechSynthesizer()
    func previewVoice() {
        preview.stopSpeaking(at: .immediate)
        let u = AVSpeechUtterance(string: "你好，我是 Updraft。")
        u.voice = voiceID.isEmpty ? voices.first : AVSpeechSynthesisVoice(identifier: voiceID)
        preview.speak(u)
    }
}

// MARK: - Shared rows

/// "重启后生效" footer used by every pane that has deferred settings.
/// Section footer text, leading-aligned (grouped forms otherwise trail-align footers).
struct FooterNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.dsCaption).foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct RestartFooter: View {
    @Environment(SettingsModel.self) private var model
    var body: some View {
        if model.needsRestart {
            HStack(spacing: DS.Space.s) {
                Image(systemName: "arrow.clockwise.circle").foregroundStyle(.secondary)
                Text("部分改动在重启 Updraft 后生效").font(.dsCallout).foregroundStyle(.secondary)
                Spacer()
                Button("立即重启") { model.restart() }
            }
        }
    }
}

struct StatusBadge: View {
    let text: String
    let ok: Bool
    var body: some View {
        // Spec 2.4: color only on the glyph; the text stays secondary.
        HStack(spacing: DS.Space.xs) {
            Image(systemName: ok ? "checkmark.circle" : "exclamationmark.circle")
                .foregroundStyle(ok ? Color.dsSuccess : Color.secondary)
            Text(text).foregroundStyle(.secondary)
        }
        .font(.dsCaption)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Panes

private struct GeneralPane: View {
    @Environment(SettingsModel.self) private var model
    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("登录时打开 Updraft", isOn: $model.launchAtLogin)
                if let e = model.loginError { Text(e).font(.dsCaption).foregroundStyle(Color.dsDanger) }
                LabeledContent("唤醒") {
                    HStack(spacing: DS.Space.xs) {
                        KeyCap("⌃"); KeyCap("⌥"); KeyCap("Space")
                    }
                }
                LabeledContent("打字提问") {
                    HStack(spacing: DS.Space.xs) {
                        KeyCap("⌃"); KeyCap("⌥"); KeyCap("↩")
                    }
                }
                LabeledContent("唤醒词") { Text("updraft、小伞、伞兵").foregroundStyle(.secondary) }
                LabeledContent("紧急停止") {
                    HStack(spacing: DS.Space.xs) { KeyCap("esc"); Text("连按两次").font(.dsCaption).foregroundStyle(.secondary) }
                }
            }
            Section {
                Picker("回答方式", selection: $model.replyStyle) {
                    Text("只说话").tag("voice")
                    Text("说话＋字幕").tag("captions")
                    Text("只显示文字").tag("text")
                }
                Text("字幕显示在屏幕底部。「只显示文字」时助手不出声，适合开会或在公共场合；也可以直接跟它说「别出声」。")
                    .font(.dsCaption).foregroundStyle(.secondary)
                Picker("打字提问时", selection: $model.typedReplyStyle) {
                    Text("只显示文字").tag("text")
                    Text("说话＋文字").tag("captions")
                }
                Text("不方便说话时按 ⌃⌥↩ 或点悬浮条上的键盘打字。打字期间不会把麦克风发给模型；想改回说话，按 ⌃⌥Space。")
                    .font(.dsCaption).foregroundStyle(.secondary)
                Toggle("截图和录屏时显示浮层", isOn: $model.overlayInScreenshots)
                Text("关掉后，状态球、标注、卡片和字幕不会出现在截图、录屏和屏幕共享里。Updraft 自己看屏幕时始终看不到它们。")
                    .font(.dsCaption).foregroundStyle(.secondary)
            } header: {
                Text("回答")
            }
            Section {
                Toggle("完成时轻声提示", isOn: $model.noticeSound)
                Text("你在忙别的时，后台任务的结果会以一张卡片出现，点一下就听完整结果；离开时先攒着，回来再给你看。通话中不出声。")
                    .font(.dsCaption).foregroundStyle(.secondary)
                LabeledContent("工作区") {
                    Button("在访达中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([Self.workspace])
                    }
                }
            } header: {
                Text("后台任务")
            }
            RestartFooter()
        }
    }

    static var workspace: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Updraft/workspace") }
}

/// What Updraft knows about you, and what it must never see.
private struct PrivacyPane: View {
    @Environment(SettingsModel.self) private var model
    @State private var confirmingClear = false
    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                TextEditor(text: $model.customInstructions)
                    .font(.dsBody)
                    .frame(minHeight: 64, maxHeight: 120)
                    .scrollContentBackground(.hidden)
                    .accessibilityLabel("自定义指令")
                Text("比如「叫我小林」「回答尽量短」「我主要用 Figma 和飞书」。重启后生效，最多 \(String(SettingsModel.maxInstructions)) 字。")
                    .font(.dsCaption).foregroundStyle(.secondary)
                LabeledContent {
                    Button("清空") { confirmingClear = true }
                        .confirmationDialog("忘掉所有记住的事？", isPresented: $confirmingClear) {
                            Button("全部忘掉", role: .destructive) { model.onClearMemory?() }
                        } message: {
                            Text("这一步不能撤销。")
                        }
                } label: {
                    Text("记住的事")
                    Text("你让它记住的偏好和事项，跨会话保存在本机。清空后无法恢复")
                }
            } header: {
                Text("关于你")
            }
            Section {
                LabeledContent {
                    Button("清空") { model.onClearBuffer?() }
                } label: {
                    Text("预录")
                    Text("待机时只在内存里保留最近几秒的声音和画面，用来理解你唤醒前说的话。不会写到磁盘")
                }
            } header: {
                Text("待机预录")
            }
            DeniedAppsSection()
            RestartFooter()
        }
    }
}

/// Apps Updraft must not see or touch: never in its screen frames, never read, never clicked.
private struct DeniedAppsSection: View {
    @Environment(SettingsModel.self) private var model
    var body: some View {
        Section {
            ForEach(model.deniedApps, id: \.self) { id in
                LabeledContent {
                    Button("移除") { model.deniedApps.removeAll { $0 == id } }
                } label: {
                    Label { Text(Self.name(of: id)) } icon: { AppIcon(bundleID: id) }
                }
            }
            LabeledContent {
                Menu("添加") {
                    ForEach(Self.candidates(excluding: Set(model.deniedApps)), id: \.id) { app in
                        Button(app.name) { model.deniedApps.append(app.id) }
                    }
                    Divider()
                    Button("从应用程序文件夹选择…") { pick() }
                }
                .fixedSize()
            } label: {
                Text(model.deniedApps.isEmpty ? "还没有添加" : "添加更多")
                Text("密码管理器（1Password、钥匙串访问、Bitwarden）始终排除")
            }
        } header: {
            Text("不让 Updraft 看和操作的应用")
        } footer: {
            FooterNote("这些应用的窗口不会进入 Updraft 看到的画面和预录，它也不会读取或点击里面的内容。重启后生效。")
        }
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let id = Bundle(url: url)?.bundleIdentifier, !model.deniedApps.contains(id),
               !SafetyGate.builtInDeniedApps.contains(id) { model.deniedApps.append(id) }
        }
    }

    static func name(of bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    /// Regular running apps, minus Updraft, the built-ins and what is already listed.
    static func candidates(excluding listed: Set<String>) -> [(id: String, name: String)] {
        let own = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier, id != own,
                  !listed.contains(id), !SafetyGate.builtInDeniedApps.contains(id), seen.insert(id).inserted else { return nil }
            return (id, app.localizedName ?? id)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

private struct AppIcon: View {
    let bundleID: String
    var body: some View {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 16, height: 16)
        } else {
            Image(systemName: "app.dashed")
        }
    }
}

struct KeyCap: View {
    let key: String
    init(_ key: String) { self.key = key }
    var body: some View {
        Text(key)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .padding(.horizontal, DS.Space.xs + DS.Space.xxs)
            .padding(.vertical, DS.Space.xxs)
            .background(RoundedRectangle(cornerRadius: DS.Space.xs, style: .continuous).fill(.quaternary))
            .overlay(RoundedRectangle(cornerRadius: DS.Space.xs, style: .continuous).strokeBorder(.separator))
    }
}

private struct ExecutorPane: View {
    @Environment(SettingsModel.self) private var model
    @State private var showMore = false

    var body: some View {
        @Bindable var model = model
        let installed = model.executorChoices.filter(\.installed)
        let missing = model.executorChoices.filter { !$0.installed }
        Form {
            Section {
                Picker("默认执行器", selection: $model.defaultExecutor) {
                    Text("自动（第一个可用的）").tag("")
                    ForEach(installed) { Text($0.name).tag($0.id) }
                }
            } footer: {
                FooterNote("对话模型把耗时的任务交给执行器，自己继续陪你聊。执行器用它自己的账号和额度，和对话模型互不影响")
            }
            Section("已安装") {
                if model.executorChoices.isEmpty {
                    ProgressView().controlSize(.small)
                } else if installed.isEmpty {
                    Text("还没有检测到执行器").foregroundStyle(.secondary)
                }
                ForEach(installed) { ExecutorRow(choice: $0) }
            }
            if !missing.isEmpty {
                Section {
                    DisclosureGroup("还支持 \(missing.count) 种，装好后自动出现", isExpanded: $showMore) {
                        ForEach(missing) { ExecutorRow(choice: $0) }
                    }
                }
            }
            Section {
                TextField("ACP 命令", text: $model.customACPCommand, prompt: Text("npx some-agent-acp"))
            } header: {
                Text("自定义")
            } footer: {
                FooterNote("任何支持 Agent Client Protocol（ACP）的工具都能接入：填它启动 ACP 服务的命令")
            }
            Section {
                Text("执行器沿用你在它自己那里的设置，比如你已经允许 Codex 访问的文件夹。超出范围的操作会弹出确认卡片，只有你点了才会执行。Claude Code 需要另装 claude-agent-acp（npm i -g @agentclientprotocol/claude-agent-acp）才能弹出确认，没装时超出它已允许范围的操作会被跳过")
                    .font(.dsCallout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("权限")
            }
            RestartFooter()
        }
    }
}

struct ExecutorRow: View {
    let choice: SettingsModel.ExecutorChoice
    var body: some View {
        HStack(alignment: .center, spacing: DS.Space.m) {
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text(choice.name).font(.dsHeadline)
                Text(choice.installed ? choice.account : choice.install)
                    .font(choice.installed ? .dsCaption : .system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer(minLength: DS.Space.s)
            if choice.installed { StatusBadge(text: "可用", ok: true) }
        }
        .padding(.vertical, DS.Space.xxs)
    }
}

private struct ModelPane: View {
    @Environment(SettingsModel.self) private var model
    @State private var apiKey = ""
    @State private var mossKey = ""
    @State private var geminiKey = ""
    @State private var openAIKey = ""
    @State private var realtimeKey = ""

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                ForEach(model.providerChoices.filter(\.duplex)) { choice in
                    ProviderRow(choice: choice, selected: model.provider == choice.id) { model.provider = choice.id }
                }
            } header: {
                Text("全双工（推荐）")
            } footer: {
                FooterNote("模型自己听和说：可以随时打断，声音自然，能听出语气")
            }
            Section {
                ForEach(model.providerChoices.filter { !$0.duplex }) { choice in
                    ProviderRow(choice: choice, selected: model.provider == choice.id) { model.provider = choice.id }
                }
            } header: {
                Text("轮流对话")
            } footer: {
                FooterNote("用苹果本机识别和朗读：要等你说完才回答，声音偏机械。选中的模型不可用时，会自动改用下一个可用的")
            }
            switch model.provider {
            case "subscription":
                Section("ChatGPT 订阅") {
                    TextField("对话模型", text: $model.subscriptionModel, prompt: Text("gpt-6-luna"))
                }
            case "api":
                Section("兼容 OpenAI 的 API") {
                    TextField("地址", text: $model.baseURL, prompt: Text("https://api.deepseek.com/v1"))
                    TextField("模型", text: $model.modelName, prompt: Text("deepseek-chat"))
                    KeyField(title: "API Key", account: "llm-api", text: $apiKey)
                    Toggle("模型能看图片", isOn: $model.supportsImages)
                    LabeledContent {
                        HStack(spacing: DS.Space.s) {
                            ConnectionLabel(state: model.connection)
                            Button("测试连接") { Task { await model.testConnection() } }
                                .disabled(model.connection == .testing)
                        }
                    } label: { EmptyView() }
                }
            case "moss":
                Section("MOSS-Live") { KeyField(title: "API Key", account: "moss-live", text: $mossKey) }
            case "gemini":
                Section {
                    KeyField(title: "Gemini API Key", account: "gemini", text: $geminiKey)
                } header: {
                    Text("Gemini Live")
                } footer: {
                    FooterNote("模型 gemini-live-1；屏幕以每秒 1 帧发给模型。免费额度每天约 20 个会话")
                }
            case "gptlive":
                Section {
                    KeyField(title: "OpenAI Key", account: "openai", text: $openAIKey)
                    TextField("语音模型", text: $model.gptLiveModel, prompt: Text("gpt-live-1.2"))
                    TextField("后台模型", text: $model.gptLiveBackend, prompt: Text("gpt-6-luna"))
                } header: {
                    Text("GPT-Live")
                } footer: {
                    FooterNote("语音按分钟计费（约 $0.05/分钟，待机不计）；看屏幕和操作由后台模型完成，按 token 另计")
                }
            default:
                Section {
                    KeyField(title: "API Key", account: "realtime", text: $realtimeKey)
                    TextField("地址", text: $model.realtimeEndpoint, prompt: Text("wss://api.openai.com/v1/realtime"))
                    TextField("模型", text: $model.realtimeModel, prompt: Text("gpt-realtime"))
                } header: {
                    Text("OpenAI Realtime")
                } footer: {
                    FooterNote("走 OpenRouter：地址填 wss://openrouter.ai/api/alpha/realtime，模型填 openai/gpt-realtime-2.1，Key 用 OpenRouter 的。留空 Key 时使用上面的 OpenAI Key")
                }
            }
            RestartFooter()
        }
    }
}

struct ProviderRow: View {
    let choice: SettingsModel.ProviderChoice
    let selected: Bool
    let pick: () -> Void
    var body: some View {
        Button(action: pick) {
            HStack(alignment: .center, spacing: DS.Space.m) {
                Image(systemName: choice.symbol)
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .frame(width: DS.Space.xxl + DS.Space.xs)
                VStack(alignment: .leading, spacing: DS.Space.xxs) {
                    Text(choice.title).font(.dsHeadline)
                    Text(choice.subtitle).font(.dsCaption).foregroundStyle(.secondary)
                }
                Spacer(minLength: DS.Space.s)
                StatusBadge(text: choice.status, ok: choice.ready)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(selected ? Color.dsInk : Color.secondary.opacity(0.5))
                    .contentTransition(.symbolEffect(.replace))
            }
            .contentShape(Rectangle())
            .padding(.vertical, DS.Space.xxs)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct KeyField: View {
    @Environment(SettingsModel.self) private var model
    let title: String
    let account: String
    @Binding var text: String
    var body: some View {
        LabeledContent(title) {
            HStack(spacing: DS.Space.s) {
                SecureField("", text: $text, prompt: Text(model.hasKey(account) ? "已保存在钥匙串" : "粘贴 Key"))
                    .frame(width: SettingsLayout.fieldWidth)
                    .onSubmit { save() }
                Button("保存") { save() }.disabled(text.isEmpty)
            }
        }
    }
    private func save() { model.saveKey(account, text); text = "" }
}

private struct ConnectionLabel: View {
    let state: SettingsModel.ConnectionState
    var body: some View {
        switch state {
        case .idle: EmptyView()
        case .testing: ProgressView().controlSize(.small)
        case .ok(let s): StatusBadge(text: s, ok: true)
        case .failed(let s):
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.xs) {
                Image(systemName: "xmark.circle").foregroundStyle(Color.dsDanger)
                Text(s).foregroundStyle(.secondary).lineLimit(2)
            }
            .font(.dsCaption)
        }
    }
}

private struct VoicePane: View {
    @Environment(SettingsModel.self) private var model
    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                LabeledContent("朗读声音") {
                    HStack(spacing: DS.Space.s) {
                        Picker("朗读声音", selection: $model.voiceID) {
                            Text("自动（最佳中文声音）").tag("")
                            ForEach(model.voices, id: \.identifier) { v in
                                Text(Self.label(v)).tag(v.identifier)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Button("试听") { model.previewVoice() }
                    }
                }
                LabeledContent("识别") { Text("Apple 本机识别（中文）").foregroundStyle(.secondary) }
            } header: {
                Text("声音")
            }
            Section {
                Picker("回声消除", selection: $model.echoMode) {
                    ForEach(EchoMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                LabeledContent("当前输出") {
                    Text("\(model.outputRoute) · \(model.echoMode.resolved ? "回声消除开启" : "回声消除关闭")")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("外放")
            } footer: {
                FooterNote("外放时，回声消除能把 Updraft 自己的声音压低约 25 dB，避免它被自己打断。戴耳机时不需要")
            }
            Section {
                Toggle("戴蓝牙耳机时用 Mac 的麦克风", isOn: $model.avoidBluetoothMic)
            } header: {
                Text("耳机")
            } footer: {
                FooterNote("一旦打开蓝牙耳机的麦克风，耳机会切到通话模式，所有声音都会变差。打开这一项后，Updraft 改用 Mac 自带的（或 USB）麦克风收音，耳机只用来听，音质不受影响。连上或拔掉耳机时会自动重新选择")
            }
            RestartFooter()
        }
    }

    static func label(_ v: AVSpeechSynthesisVoice) -> String {
        let q = switch v.quality { case .premium: "（高级）"; case .enhanced: "（增强）"; default: "" }
        return "\(v.name)\(q)"
    }
}

private struct PermissionsPane: View {
    @Environment(SettingsModel.self) private var model
    var body: some View {
        Form {
            Section {
                ForEach(model.permissions, id: \.name) { item in
                    PermissionRow(item: item)
                }
            } footer: {
                FooterNote("授权后回到这里会自动刷新。屏幕录制需要重启 Updraft 才生效")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refresh() }
    }
}

struct PermissionRow: View {
    let item: Permissions.Item
    var body: some View {
        HStack(spacing: DS.Space.m) {
            Image(systemName: item.symbol)
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
                .frame(width: DS.Space.xxl)
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text(item.name).font(.dsHeadline)
                Text(item.note).font(.dsCaption).foregroundStyle(.secondary)
            }
            Spacer(minLength: DS.Space.s)
            if item.granted {
                StatusBadge(text: "已允许", ok: true)
            } else {
                Button("打开设置") { Permissions.open(item) }
            }
        }
        .padding(.vertical, DS.Space.xxs)
    }
}
