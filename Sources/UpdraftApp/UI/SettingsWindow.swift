import AppKit
import AVFoundation
import DesignSystem
import Executors
import ServiceManagement
import SwiftUI

/// Settings window: native toolbar tabs (like System Settings panes of the past / Xcode settings), each tab a
/// grouped SwiftUI Form. Spec: docs/DESIGN-SYSTEM.md §3.7. Changes save immediately.
@MainActor
final class SettingsWindowController: NSWindowController {
    static let shared = SettingsWindowController()

    enum Tab: Int, CaseIterable {
        case general, model, voice, permissions
        var title: String { ["通用", "模型", "语音", "权限"][rawValue] }
        var symbol: String { ["gearshape", "cpu", "waveform", "lock.shield"][rawValue] }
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
            case .voice: VoicePane()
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
    var connection: ConnectionState = .idle

    // Voice
    var echoMode: EchoMode { didSet { EchoMode.current = echoMode; markRestart() } }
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

    // Permissions
    private(set) var permissions: [Permissions.Item] = []

    /// Some choices only apply on the next launch; the panes show a "立即重启" row when this is set.
    private(set) var needsRestart = false
    /// Installed by the app delegate so the settings never import the controller.
    var onClearBuffer: (() -> Void)?

    enum ConnectionState: Equatable { case idle, testing, ok(String), failed(String) }

    init() {
        provider = d.string(forKey: "realtimeProvider") ?? "subscription"
        baseURL = d.string(forKey: "llmBaseURL") ?? ""
        modelName = d.string(forKey: "llmModel") ?? ""
        supportsImages = d.bool(forKey: "llmImages")
        subscriptionModel = d.string(forKey: "subscriptionModel") ?? "gpt-6-luna"
        echoMode = EchoMode.current
        voiceID = d.string(forKey: "voiceIdentifier") ?? ""
        launchAtLogin = SMAppService.mainApp.status == .enabled
        refresh()
    }

    func refresh() {
        permissions = Permissions.status()
        outputRoute = AudioRoute.outputDescription()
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
    }

    var providerChoices: [ProviderChoice] {
        let codex = CodexAppServerExecutor.resolvePath() != nil
        let apiReady = URL(string: baseURL)?.scheme != nil && !modelName.isEmpty
        let moss = Keychain.secret("moss-live", env: "MOSS_API_KEY") != nil
        let openai = Keychain.secret("openai", env: "OPENAI_API_KEY") != nil
        return [
            .init(id: "subscription", title: "ChatGPT 订阅", subtitle: "用 ChatGPT 桌面版的登录，不需要 Key。本机识别和朗读",
                  symbol: "person.crop.circle.badge.checkmark", ready: codex, status: codex ? "可用" : "未安装 ChatGPT 桌面版"),
            .init(id: "api", title: "兼容 OpenAI 的 API", subtitle: "DeepSeek、Ollama 等任何兼容接口。本机识别和朗读",
                  symbol: "network", ready: apiReady, status: apiReady ? "已配置" : "需要地址和模型名"),
            .init(id: "moss", title: "MOSS-Live", subtitle: "全双工实时语音，可以边听边说",
                  symbol: "waveform.circle", ready: moss, status: moss ? "已配置" : "需要 Key"),
            .init(id: "openai", title: "OpenAI Realtime", subtitle: "OpenAI 实时语音接口",
                  symbol: "bolt.horizontal.circle", ready: openai, status: openai ? "已配置" : "需要 Key"),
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
        Text(text).font(.dsCaption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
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
                LabeledContent("唤醒词") { Text("updraft、小伞、伞兵").foregroundStyle(.secondary) }
                LabeledContent("紧急停止") {
                    HStack(spacing: DS.Space.xs) { KeyCap("esc"); Text("连按两次").font(.dsCaption).foregroundStyle(.secondary) }
                }
            }
            Section {
                LabeledContent("工作区") {
                    Button("在访达中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([Self.workspace])
                    }
                }
                LabeledContent("执行器") { Text("Codex（ChatGPT 订阅）、Claude Code").foregroundStyle(.secondary) }
            } header: {
                Text("后台任务")
            }
            Section {
                LabeledContent {
                    Button("清空") { model.onClearBuffer?() }
                } label: {
                    Text("预录")
                    Text("待机时只在内存里保留最近几秒的声音和画面，用来理解你唤醒前说的话。不会写到磁盘")
                }
            } header: {
                Text("隐私")
            }
            RestartFooter()
        }
    }

    static var workspace: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Updraft/workspace") }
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

private struct ModelPane: View {
    @Environment(SettingsModel.self) private var model
    @State private var apiKey = ""
    @State private var mossKey = ""
    @State private var openAIKey = ""

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                ForEach(model.providerChoices) { choice in
                    ProviderRow(choice: choice, selected: model.provider == choice.id) { model.provider = choice.id }
                }
            } header: {
                Text("实时模型")
            } footer: {
                FooterNote("选中的模型不可用时，会自动改用下一个可用的")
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
            default:
                Section("OpenAI Realtime") { KeyField(title: "API Key", account: "openai", text: $openAIKey) }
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
