import AppKit
import Carbon.HIToolbox
import UpdraftCore
import Interaction
import Overlay
import DesignSystem
import Capture
import Executors
import Realtime
import Speech
import CUA
import Triggers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var overlay: OverlayController!
    private var cursorFollow: Task<Void, Never>?
    private var consentDesk: ConsentDesk?
    private var relayOverlay: OverlayController?
    private var adapter: OverlayAdapter!
    private var recorder: PreRollRecorder!
    private var echoOn = false
    /// Long-waiting tasks persist here (0600) and are re-armed on launch.
    private let hub = TaskHub(watcher: MacTriggerWatcher(), store: JSONWaitingTaskStore(url:
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Updraft/waiting-tasks.json")))
    private let leases = InputLeaseManager()
    private var controller: InteractionController?
    private var presenceTask: Task<Void, Never>?
    /// Default input/output device listener (headphones on/off).
    private var audioDevices: AnyObject?
    private let agentInputWindows = AgentInputWindows(listen: true)
    private var powerKeeper: PowerKeeper?
    private var hotkey: HotKey?
    private var composeHotkey: HotKey?
    private var toggleItem: NSMenuItem!
    private var statusLine: NSMenuItem!
    private var pauseItem: NSMenuItem!
    private var tasksMenu = NSMenu()
    private var replyMenu = NSMenu()
    static let replyStyleChanged = Notification.Name("dev.updraft.replyStyleChanged")
    private var modelLabel = "未连接模型"
    private var providerID: String?
    private var paused = false
    private var onboarding: OnboardingWindowController?
    private var active = false { didSet { refreshStatus() } }
    private var wakeListener: Task<Void, Never>?
    private var voiceListener: Task<Void, Never>?
    /// `--selftest`: scripted synthetic speech through the real controller, muted, logged to selftest.log.
    private let selftest = CommandLine.arguments.contains("--selftest")
    /// Boot steps and failures that otherwise only show as a toast (~/Library/Logs/Updraft/app.log).
    // Helper launches (CUA relay, --exec) must not wipe the running app's log.
    private let appLog = AppLog(name: "app", truncate: !CommandLine.arguments.contains { $0 == "--serve-cua" || $0 == "--exec" })
    /// Local context ledger; long-term notes persist next to waiting tasks (0600). The self-test uses a temp file.
    private let ledger = ContextLedger(notesURL: CommandLine.arguments.contains("--selftest")
        ? FileManager.default.temporaryDirectory.appendingPathComponent("updraft-selftest-notes.json")
        : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Updraft/notes.json"))
    private var warnedWakeWords = false

    func applicationDidFinishLaunching(_ note: Notification) {
        // Exec mode: run one of the tools bundled next to us, so it inherits Updraft's permissions
        // (TCC attributes a child to its responsible app). Only bundled tools, never arbitrary commands.
        // Status mode: write permission status (as seen by Updraft itself) to ~/Library/Logs/Updraft/permissions.txt.
        if CommandLine.arguments.contains("--status") {
            let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Updraft")
            try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            let text = Permissions.status().map { "\($0.granted ? "OK" : "MISSING") \($0.name)" }.joined(separator: "\n")
            try? (text + "\n").write(to: logs.appendingPathComponent("permissions.txt"), atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
            return
        }
        // Design review: render app windows offscreen to PNG (light + dark), then exit.
        if let i = CommandLine.arguments.firstIndex(of: "--render-ui") {
            let dir = CommandLine.arguments.dropFirst(i + 1).first.map { URL(fileURLWithPath: $0) }
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Updraft/ui")
            let files = RenderUI.run(dir: dir)
            AppLog(name: "render-ui", truncate: true).write("\(files.count) 张：\(dir.path)")
            NSApp.terminate(nil)
            return
        }
        // Design review: glass surfaces on a real screen over a system wallpaper, captured to PNG, then exit.
        if let i = CommandLine.arguments.firstIndex(of: "--glass-preview") {
            let dir = CommandLine.arguments.dropFirst(i + 1).first.map { URL(fileURLWithPath: $0) }
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Updraft/glass")
            Task { @MainActor in
                let files = await GlassPreview.run(dir: dir)
                AppLog(name: "glass-preview", truncate: false).write("\(files.count) 张：\(dir.path)")
                NSApp.terminate(nil)
            }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--exec") {
            runBundledTool(Array(CommandLine.arguments[(i + 1)...]))
            return
        }
        // Relay mode: serve the bundled CUA MCP on a private unix socket (see CUARelay).
        if let i = CommandLine.arguments.firstIndex(of: "--serve-cua") {
            let idle = CommandLine.arguments.dropFirst(i + 1).first.flatMap(Double.init) ?? 120
            startCUARelay(idleSeconds: idle)
            return
        }
        // Permission-only mode: request every TCC prompt, show status, then exit. Use via tools/make-app.sh --permissions.
        if CommandLine.arguments.contains("--permissions") {
            Task { @MainActor in
                await Permissions.requestAll()
                Permissions.showStatus()
                NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                    object: SettingsWindowController.shared.window, queue: .main) { _ in NSApp.terminate(nil) }
            }
            return
        }
        overlay = OverlayController()
        adapter = OverlayAdapter(controller: overlay)
        if CommandLine.arguments.contains("--consent-selftest") || CommandLine.arguments.contains("--keys-selftest") {
            Task { @MainActor in
                await ConsentSelfTest.run(overlay: overlay, leases: leases, keys: CommandLine.arguments.contains("--keys-selftest"))
                NSApp.terminate(nil)
            }
            return
        }
        // Echo cancellation: default `auto` = on for the built-in speakers, off for headphones (see EchoMode).
        echoOn = EchoMode.current.resolved
        recorder = PreRollRecorder(wakeWords: .init(), voiceProcessing: echoOn)
        audioDevices = MicrophoneChoice.observeDefaultDevices { [weak self] in self?.audioRouteChanged() }
        adapter.onStandby = { [weak self] in
            guard let self, ProcessInfo.processInfo.environment["UPDRAFT_NO_CAPTURE"] != "1" else { return }
            Task { try? await self.startStandby(); self.active = false }
        }
        buildMenu()
        SettingsWindowController.shared.model.onClearBuffer = { [weak self] in
            guard let self else { return }
            self.recorder.pause()
            if !self.paused { Task { try? await self.startStandby() } }
            self.overlay.toast("预录已清空")
        }

        SettingsWindowController.shared.model.onClearMemory = { [weak self] in
            guard let self else { return }
            Task {
                do {
                    let n = try await self.ledger.clearNotes()
                    self.overlay.toast(n == 0 ? "没有记住的事" : "已忘掉 \(n) 条记住的事")
                } catch {
                    self.overlay.toast("清空失败：\(error.localizedDescription)")
                }
            }
        }

        overlay.onStop = { [weak self] in self?.emergencyStop() }
        overlay.onEmergencyStop = { [weak self] in self?.emergencyStop() }
        overlay.onToggle = { [weak self] in self?.toggle() }
        overlay.onCompose = { [weak self] in self?.compose() }
        // Each realtime connection: update the menu's count, and warn when a daily limit is close.
        NotificationCenter.default.addObserver(forName: ConnectionUsage.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshStatus()
                if let id = self.providerID, let limit = ConnectionUsage.limit(id) {
                    let left = limit - ConnectionUsage.count(id)
                    if left <= 3 { self.overlay.toast(left > 0 ? "\(Self.label(id)) 今天还剩 \(left) 次连接" : "\(Self.label(id)) 今天的连接次数用完了", kind: .warning) }
                }
            }
        }
        overlay.setTextOnly(Self.storedReplyStyle == .text)

        hotkey = HotKey(keyCode: kVK_Space, modifiers: controlKey | optionKey, id: 1) { [weak self] in self?.hotkeyPressed() }
        if hotkey == nil { overlay.toast("⌃⌥Space 被其他应用占用了。可以从菜单栏唤醒", kind: .warning) }
        composeHotkey = HotKey(keyCode: kVK_Return, modifiers: controlKey | optionKey, id: 2) { [weak self] in self?.compose() }
        if composeHotkey == nil { appLog.write("⌃⌥Return 被其他应用占用了，打字提问只能从悬浮条或菜单打开") }

        if OnboardingWindowController.needed && !selftest {
            onboarding = OnboardingWindowController(settings: SettingsWindowController.shared.model)
            onboarding?.show()
        }
        Task { await self.boot() }
    }

    private func boot() async {
        // Executors: reuse the user's own CLI subscriptions.
        let workspace = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Updraft/workspace")
        try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        await hub.register(CodexAppServerExecutor(config: .init(cwd: workspace)))
        // Every ACP agent (dsh, Gemini CLI, OpenCode, Qwen Code, Cursor…) through one adapter, with Updraft's
        // computer-use MCP attached so they can operate apps too.
        let cua = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("updraft-cua-mcp")
        let mcp = FileManager.default.isExecutableFile(atPath: cua.path)
            ? [ACPExecutor.MCPServer(name: "updraft-cua", command: cua.path)] : []
        var acp = ACPCatalog.all
        if let line = UserDefaults.standard.string(forKey: "customACPCommand"), let custom = ACPCatalog.custom(commandLine: line) {
            acp.append(custom)
        }
        // Claude Code: the ACP adapter relays permission prompts to our approval card; plain `claude -p` can't ask.
        if AgentEnvironment.which(ACPCatalog.claudeCode.binaries) != nil {
            await hub.register(ACPExecutor(agent: ACPCatalog.claudeCode, config: .init(cwd: workspace, mcpServers: mcp)))
        } else {
            await hub.register(ClaudeCodeExecutor(config: .init(cwd: workspace)))
        }
        for agent in acp { await hub.register(ACPExecutor(agent: agent, config: .init(cwd: workspace, mcpServers: mcp))) }
        if let preferred = UserDefaults.standard.string(forKey: "defaultExecutor") { await hub.prefer(preferred) }
        do { try await hub.restoreWaiting() }
        catch { appLog.write("恢复等待任务失败：\(error)"); overlay.toast("上次等待中的任务没能恢复：\(error.localizedDescription)", kind: .error) }

        if ProcessInfo.processInfo.environment["UPDRAFT_NO_CAPTURE"] == "1" {
            overlay.toast("开发模式：没有启动聆听和预录")
        } else {
            if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                _ = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
            }
            do { try await startStandby(); reportAudio(); appLog.write("待机缓冲已启动，mode=\(recorder.mode) 屏幕=\(recorder.screenError.map { "不可用(\($0))" } ?? "正常") 唤醒词错误=\(String(describing: recorder.wakeWordError)) 麦克风=\(recorder.audioError.map { "不可用(\($0))" } ?? "正常") 回声消除=\(EchoMode.current.rawValue)→\(!echoOn ? "关" : recorder.voiceProcessingError.map { "失败(\($0))" } ?? "开") 输出=\(AudioRoute.outputDescription()) 录音=\(MicrophoneChoice.describe())") }
            catch { appLog.write("待机缓冲启动失败：\(error)"); overlay.toast("聆听没有启动：\(error.localizedDescription)。请在设置 → 权限里检查屏幕录制和麦克风", kind: .error) }
        }

        var selfTestLog: AppLog?
        var selfTestMic: SyntheticMic?
        var chosen: (any RealtimeProvider)? = makeProvider().map { LoggingProvider(base: $0, log: appLog, verbose: false) }
        if selftest {
            let log = AppLog(name: "selftest", truncate: true)
            let model = UserDefaults.standard.string(forKey: "subscriptionModel") ?? "gpt-6-luna"
            // `--provider <id> --selftest`: run the script against that provider instead of the cascade.
            let base: any RealtimeProvider = (Self.argValue("--provider") != nil ? makeProvider() : nil)
                ?? CascadeProvider(brain: CodexSubscriptionBrain(config: .init(model: model)),
                                   stt: AppleSpeechToText(), tts: AppleTextToSpeech())
            let logged = LoggingProvider(base: base, log: log)
            selfTestLog = log
            // `--selftest "句子1" "句子2"` replaces the default script.
            let custom = CommandLine.arguments.drop { $0 != "--selftest" }.dropFirst().filter { !$0.hasPrefix("-") && $0 != Self.argValue("--provider") }
            // `--typed`: the phrases are typed (sendTyped) instead of spoken; the mic carries room tone only.
            selfTestMic = SyntheticMic(phrases: typedSelfTest ? [] : !custom.isEmpty ? Array(custom) : [
                "你好，能听到我说话吗？",
                "看一下我屏幕上现在是什么",
                "帮我记住，我写代码的时候不喜欢被打扰",
                "好了，先这样，你去待机吧",
            ], log: log, turns: logged.turns)
            chosen = logged
        }
        guard let provider = chosen else {
            overlay.setHUD(.standby)
            overlay.toast("还没有可用的模型。登录 ChatGPT 桌面版，或在设置里填写模型 API", kind: .warning)
            return
        }
        let confirmUI = OverlayConfirmationUI(controller: overlay)
        // Sensitive quick_act steps park here until the user says 可以 or clicks 允许 (see ConsentDesk).
        let controllerSlot = Slot<InteractionController>()
        let deskSlot = Slot<ConsentDesk>()
        let quick = CUAQuickActions(leases: leases) { parked in
            await MainActor.run { deskSlot.get()?.park(parked) }
        }
        let desk = ConsentDesk(confirmUI: confirmUI, overlay: overlay, quick: quick, ledger: ledger,
                               log: { [appLog] in appLog.write($0) },
                               tell: { text in await controllerSlot.get()?.tell(text) })
        deskSlot.set(desk)
        consentDesk = desk
        cursorFollow = AgentCursorBridge.follow(quick.steps, overlay: overlay)
        let ic = InteractionController(provider: provider, hub: hub, overlay: adapter, hud: adapter,
                                       quick: quick,
                                       context: RecorderContext(recorder: recorder),
                                       audio: selfTestMic ?? SpeakerAndMic(recorder: recorder) { [overlay] in overlay.setAudioLevel($0) },
                                       confirmUI: confirmUI,
                                       ledger: ledger,
                                       vision: RecorderVision(recorder: recorder, includeH264: ((provider as? LoggingProvider)?.base ?? provider) is MossLiveProvider),
                                       grounder: makeGrounder(), settings: interactionSettings())
        controllerSlot.set(ic)
        await ic.setConsentListener { text in await MainActor.run { deskSlot.get()?.hear(text) } }
        let timingLog = selfTestLog ?? appLog
        await ic.setTurnTimingSink { timingLog.write($0.description) }
        // The model switched the reply style on request ("别出声"): keep it for next time and tick the menu.
        await ic.setOnReplyStyle { style in
            UserDefaults.standard.set(style.rawValue, forKey: "replyStyle")
            Task { @MainActor in NSApp.delegate.flatMap { $0 as? AppDelegate }?.refreshReplyMenu() }
        }
        // The effective style (typed sessions have their own): the HUD marks text-only.
        await ic.setOnStyle { style in
            Task { @MainActor in NSApp.delegate.flatMap { $0 as? AppDelegate }?.overlay.setTextOnly(style == .text) }
        }
        await ic.start()
        // Where the user's attention is: decides how finished work is reported (voice / quiet card / later).
        // Our own real-pointer input (CUA hover/drag) must not look like the user coming back.
        let monitor = PresenceMonitor(agentInput: agentInputWindows)
        let awayAfter = InteractionController.Settings().presenceThresholds.awayAfter
        presenceTask?.cancel()
        adapter.onNotice = { [appLog] in appLog.write("卡片：\($0)") }
        presenceTask = Task { [appLog] in
            var last: Presence?
            for await s in monitor.changes(awayAfter: awayAfter) {
                await ic.updatePresence(s)
                let now = await ic.presence
                if now != last { appLog.write("在场状态：\(now.map { "\($0)" } ?? "未知")"); last = now }
            }
        }
        // Clicking a notice wakes us the same way the hotkey does (recorder, listeners, menu state).
        await ic.setWakeRequester { [weak self] source in await self?.wake(source) }
        if powerKeeper == nil { powerKeeper = PowerKeeper(hub: hub) }
        appLog.write("模型：\(Self.label(provider.id))")
        modelLabel = Self.label(provider.id)
        providerID = provider.id
        refreshStatus()
        overlay.toast("Updraft 已就绪 · \(modelLabel)", kind: .success)
        controller = ic
        if let log = selfTestLog, let mic = selfTestMic {
            if typedSelfTest {
                let custom = CommandLine.arguments.drop { $0 != "--selftest" }.dropFirst()
                    .filter { !$0.hasPrefix("-") && $0 != Self.argValue("--provider") }
                await runTypedSelfTest(log: log, mic: mic, provider: provider as? LoggingProvider, phrases: Array(custom))
            } else {
                await runSelfTest(log: log, mic: mic)
            }
        }
    }

    /// The menu choice if it is usable, otherwise the first usable one. Without any key this is the
    /// ChatGPT subscription through the local Codex app-server.
    /// Vision model for locate_on_screen (targets the AX tree doesn't expose). Off with `defaults write … visualGrounding -bool NO`.
    /// Prefers the ChatGPT subscription (no key); otherwise a custom API whose model takes images.
    /// `--rotate-turns N` (testing): rotate the realtime session after N user turns instead of the default budget.
    private func interactionSettings() -> InteractionController.Settings {
        var s = InteractionController.Settings()
        let argv = CommandLine.arguments
        // Automated runs never chime on the user's speakers.
        if UserDefaults.standard.object(forKey: "noticeSound") as? Bool == false || argv.contains("--selftest") { s.noticeSound = false }
        if let raw = UserDefaults.standard.string(forKey: "replyStyle"), let style = ReplyStyle(rawValue: raw) { s.replyStyle = style }
        s.typedReplyStyle = Self.storedTypedReplyStyle
        if let custom = UserDefaults.standard.string(forKey: "customInstructions")?
            .trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty, !argv.contains("--selftest") {
            s.instructions += "\n\n# 用户自己的要求（优先于上面的风格建议，但不能越过安全和确认规则）\n" + String(custom.prefix(1500))
        }
        if let i = argv.firstIndex(of: "--rotate-turns"), i + 1 < argv.count, let n = Int(argv[i + 1]) {
            s.rotateAfterTurns = n
            s.rotateQuietGap = 1
        }
        return s
    }

    private func makeGrounder() -> (any ScreenGrounder)? {
        let d = UserDefaults.standard
        if d.object(forKey: "visualGrounding") as? Bool == false { return nil }
        if CodexAppServerExecutor.resolvePath() != nil {
            let model = d.string(forKey: "groundingModel") ?? d.string(forKey: "subscriptionModel") ?? "gpt-6-luna"
            return BrainGrounder(makeBrain: { CodexSubscriptionBrain(config: .init(model: model)) })
        }
        if d.bool(forKey: "llmImages"), let base = d.string(forKey: "llmBaseURL").flatMap(URL.init(string:)),
           let model = d.string(forKey: "llmModel"), !model.isEmpty {
            let key = Keychain.secret("llm-api", env: "UPDRAFT_LLM_KEY")
            return BrainGrounder(makeBrain: { OpenAICompatBrain(config: .init(baseURL: base, apiKey: key, model: model, supportsImages: true)) })
        }
        return nil
    }

    private func makeProvider() -> (any RealtimeProvider)? {
        let d = UserDefaults.standard
        // `--provider <id>` (testing) overrides the menu choice for this launch only.
        let preferred = Self.argValue("--provider") ?? d.string(forKey: "realtimeProvider")
        // Full-duplex first: Apple's on-device recognition and speech (the cascade) is the weakest experience.
        let fallback = ["gptlive", "gemini", "moss", "openai", "api", "subscription"]
        let order = (preferred.map { [$0] } ?? []) + fallback.filter { $0 != preferred }
        for id in order {
            switch id {
            case "moss":
                if let key = Keychain.secret("moss-live", env: "MOSS_API_KEY") { return MossLiveProvider(options: .init(apiKey: key)) }
            case "gemini":
                if let key = Keychain.secret("gemini", env: "GEMINI_API_KEY") {
                    var o = GeminiLiveProvider.Options(apiKey: key)
                    if let m = d.string(forKey: "geminiLiveModel"), !m.isEmpty { o.model = m }
                    if let t = d.string(forKey: "geminiThinking"), !t.isEmpty { o.thinkingLevel = t }
                    return GeminiLiveProvider(options: o)
                }
            case "gptlive":
                if let key = Keychain.secret("openai", env: "OPENAI_API_KEY") {
                    var o = GPTLiveProvider.Options(apiKey: key)
                    if let m = d.string(forKey: "gptLiveModel"), !m.isEmpty { o.model = m }
                    if let m = d.string(forKey: "gptLiveBackend"), !m.isEmpty { o.backendModel = m }
                    return GPTLiveProvider(options: o)
                }
            case "openai":
                // A dedicated gateway key (e.g. OpenRouter) wins; otherwise the OpenAI key.
                if let key = Keychain.secret("realtime", env: "REALTIME_API_KEY") ?? Keychain.secret("openai", env: "OPENAI_API_KEY") {
                    var o = OpenAIRealtimeProvider.Options(apiKey: key)
                    if let e = d.string(forKey: "realtimeEndpoint").flatMap(URL.init(string:)), e.scheme != nil { o.endpoint = e }
                    if let m = d.string(forKey: "realtimeModel"), !m.isEmpty { o.model = m }
                    return OpenAIRealtimeProvider(options: o)
                }
            case "api":
                if let base = d.string(forKey: "llmBaseURL").flatMap(URL.init(string:)), let model = d.string(forKey: "llmModel"), !model.isEmpty {
                    let brain = OpenAICompatBrain(config: .init(baseURL: base, apiKey: Keychain.secret("llm-api", env: "UPDRAFT_LLM_KEY"),
                                                                model: model, supportsImages: d.bool(forKey: "llmImages")))
                    return CascadeProvider(brain: brain, stt: AppleSpeechToText(), tts: AppleTextToSpeech())
                }
            case "subscription":
                if CodexAppServerExecutor.resolvePath() != nil {
                    let model = d.string(forKey: "subscriptionModel") ?? "gpt-6-luna"
                    let brain = CodexSubscriptionBrain(config: .init(model: model))
                    return CascadeProvider(brain: brain, stt: AppleSpeechToText(), tts: AppleTextToSpeech())
                }
            default: break
            }
        }
        return nil
    }

    static func argValue(_ flag: String) -> String? {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: flag), i + 1 < a.count else { return nil }
        return a[i + 1]
    }

    static func label(_ id: String) -> String {
        if id.contains("codex-subscription") { return "ChatGPT 订阅（\(id.split(separator: ":").last ?? "")）" }
        if id.contains("openai-compat") { return "自定义 API（\(id.split(separator: ":").last ?? "")）" }
        if id.hasPrefix("gpt-live") { return "GPT-Live" }
        if id.contains("moss") { return "MOSS-Live" }
        if id.hasPrefix("gemini-live") { return "Gemini Live" }
        if id.contains("openai") { return "OpenAI Realtime" }
        return id
    }

    private let typedSelfTest = CommandLine.arguments.contains("--typed")

    /// `--selftest --typed "问题" "~念出来的问题"`: each phrase goes through the real typed path (a leading "~"
    /// asks for voice + text). Checks that no microphone audio reaches the model and that text-only plays nothing.
    private func runTypedSelfTest(log: AppLog, mic: SyntheticMic, provider: LoggingProvider?, phrases: [String]) async {
        log.write("打字自检开始，\(phrases.count) 句")
        let script = phrases.isEmpty ? ["用一句话介绍你自己"] : phrases
        for raw in script {
            // "!standby": stand by between questions (what a real session does), so the next one wakes again.
            if raw == "!standby" {
                await controller?.goStandby()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                log.write("——— 已待机，下一句重新唤醒")
                continue
            }
            let voice = raw.hasPrefix("~")
            let text = voice ? String(raw.dropFirst()) : raw
            let before = provider?.turns.value ?? 0
            let played = mic.playedChunks.withLock { $0 }
            let started = Date()
            log.write("——— 打字（\(voice ? "说话＋文字" : "只显示文字")）：「\(text)」")
            await sendTyped(text, style: voice ? .captions : .text)
            while (provider?.turns.value ?? 0) == before, Date().timeIntervalSince(started) < 40 {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            let took = Int(Date().timeIntervalSince(started) * 1000)
            if (provider?.turns.value ?? 0) == before { log.write("（40 秒内没有回答完）") }
            try? await Task.sleep(nanoseconds: 1_500_000_000)   // a tool call may land right after the turn
            let chunks = mic.playedChunks.withLock { $0 } - played
            log.write("结果：\(took)ms 回答完，播放 \(chunks) 段，typing=\(await controller?.typing ?? false) 回答方式=\(await controller?.style.label ?? "?")")
        }
        log.write("麦克风上行：\(provider?.uplink.withLock { $0 } ?? -1) 字节（应为 0）")
        await controller?.goStandby()
        log.write("待机后 typing=\(await controller?.typing ?? false)")
        log.write("打字自检结束")
        await controller?.stop()
        NSApp.terminate(nil)
    }

    private func runSelfTest(log: AppLog, mic: SyntheticMic) async {
        log.write("自检开始")
        let started = Date()
        let mine = { [hub] (all: Bool) async in await hub.list(includeFinished: all).filter { $0.createdAt >= started } }
        await wake(.hotkey)
        log.write("唤醒后模式：\(String(describing: await controller?.mode))")
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        log.write("1.5 秒后：recorder.mode=\(recorder.mode) 最新帧=\(recorder.latestRaw().map { "\($0)".prefix(120) } ?? "无") 最近帧数=\(recorder.recentFrames().count)")
        let done = mic.done.stream
        _ = await withTaskGroup(of: Void.self) { g in
            g.addTask { for await _ in done { return } }
            g.addTask { try? await Task.sleep(nanoseconds: 180_000_000_000) }
            await g.next(); g.cancelAll()
        }
        // Delegated tasks finish asynchronously: wait for them (≤150 s), then give the notice time to be spoken.
        let waitUntil = Date().addingTimeInterval(150)
        var waited = false
        while Date() < waitUntil, !(await mine(false)).isEmpty {
            if !waited { log.write("等待后台任务：\(await mine(false).map { "\($0.id) \($0.executorID) \($0.state)" })"); waited = true }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        if waited {
            for t in await mine(true) { log.write("任务 \(t.id) \(t.executorID) \(t.state) 进展=\(t.lastProgress?.prefix(300) ?? "-")") }
            try? await Task.sleep(nanoseconds: 15_000_000_000)
        } else {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        log.write("自检结束：模式=\(String(describing: await controller?.mode))")
        log.write("笔记：\(await ledger.summary(maxChars: 300, includeTurns: false))")
        await controller?.stop()
        NSApp.terminate(nil)
    }

    /// Standby keeps the local pre-roll buffer and (if allowed) on-device wake words.
    /// Wake-hit streams end on pause/transition, so re-subscribe on every standby entry.
    private func startStandby() async throws {
        try await recorder.start(mode: .standby)
        if let err = recorder.wakeWordError, !warnedWakeWords {
            warnedWakeWords = true
            overlay.toast("唤醒词不可用：\(err.localizedDescription)。可以用 ⌃⌥Space 唤醒", kind: .warning)
        }
        // Speech heard in standby: connect speculatively (sends nothing) so a wake right after is instant.
        voiceListener?.cancel()
        let voice = recorder.voiceEvents()
        voiceListener = Task { [weak self] in
            for await e in voice where e == .speechStart {
                guard let c = self?.controller else { continue }
                await c.prewarm()
            }
        }
        wakeListener?.cancel()
        let hits = recorder.wakeHits()
        wakeListener = Task { [weak self] in
            for await _ in hits {
                guard let self, let c = self.controller, await c.mode != .active else { continue }
                // Separate task: wake() cancels this listener, which must not cancel the wake itself.
                Task { await self.wake(.wakeWord) }
                return
            }
        }
    }

    private func wake(_ source: WakeSource) async {
        guard let c = controller else { overlay.toast("还没有可用的模型。在设置里选一个", kind: .warning); return }
        wakeListener?.cancel()
        voiceListener?.cancel()
        do { try await recorder.start(mode: .active) } catch { appLog.write("录制切到 active 失败：\(error)") }
        appLog.write("唤醒(\(source))：recorder.mode=\(recorder.mode) 最新帧=\(recorder.latestRaw() != nil)")
        do { try await c.wake(source) }
        catch { appLog.write("唤醒失败：\(error)"); overlay.toast(ConnectionUsage.describe(error), kind: .error) }
        active = await c.mode == .active
    }

    // MARK: Actions

    /// ⌃⌥Space: wake, or end the conversation — but in a typed session it means "I can talk now".
    func hotkeyPressed() {
        Task {
            if let c = controller, await c.mode == .active, await c.typing {
                await wake(.hotkey)
                overlay.toast("改成语音了，直接说")
            } else {
                toggle()
            }
        }
    }

    /// Typing instead of talking. Opens the box under the HUD; sending wakes into a typed session (no microphone
    /// uplink) or adds a turn to the current one.
    @objc func compose() {
        guard controller != nil else { overlay.toast("还没有可用的模型。在设置里选一个", kind: .warning); return }
        if overlay.isComposing { overlay.hideComposer(); return }
        // Read the selection before the box takes the keyboard: "这段什么意思" needs no copy and paste.
        let selection = SelectedText.current()
        let label = selection.map { "附带 \($0.app) 里选中的 \($0.text.count)\($0.truncated ? "+" : "") 字" }
        overlay.showComposer(speaks: Self.storedTypedReplyStyle != .text, attachment: label) { [weak self] text, speaks, attached in
            let style: ReplyStyle = speaks ? .captions : .text
            UserDefaults.standard.set(style.rawValue, forKey: Self.typedReplyStyleKey)
            let message = Self.typedMessage(text, selection: attached ? selection : nil)
            Task { await self?.sendTyped(message, style: style) }
        }
    }

    private func sendTyped(_ text: String, style: ReplyStyle) async {
        guard let c = controller else { return }
        if await c.mode != .active {
            wakeListener?.cancel()
            voiceListener?.cancel()
            do { try await recorder.start(mode: .active) } catch { appLog.write("录制切到 active 失败：\(error)") }
            appLog.write("唤醒(typed)：recorder.mode=\(recorder.mode)")
        }
        appLog.write("打字输入：\(text.count) 字，回答=\(style.label)")
        do { try await c.sendTyped(text, replyStyle: style) }
        catch { appLog.write("打字唤醒失败：\(error)"); overlay.toast(ConnectionUsage.describe(error), kind: .error) }
        active = await c.mode == .active
    }

    /// The question, with the selected text quoted ahead of it when the user kept the attachment.
    static func typedMessage(_ question: String, selection: SelectedText.Selection?) -> String {
        guard let selection else { return question }
        let cut = selection.truncated ? "（太长，只附了前一部分）" : ""
        return "【用户在 \(selection.app) 里选中的文字\(cut)】\n\(selection.text)\n【问题】\(question)"
    }

    static let typedReplyStyleKey = "typedReplyStyle"
    static var storedTypedReplyStyle: ReplyStyle {
        UserDefaults.standard.string(forKey: typedReplyStyleKey).flatMap(ReplyStyle.init(rawValue:))
            ?? InteractionController.Settings().typedReplyStyle
    }

    /// Captions fade and boards time out: bring back the last few exchanges as a board.
    @objc func showHistory() {
        Task {
            let recent = await ledger.history(pageSize: 16).items
            overlay.showBoard(id: "history", title: "最近的对话", text: ContextLedger.historyBoard(recent), duration: 120)
        }
    }

    @objc func showActions() {
        Task {
            let recent = await ledger.recentActions(limit: 20)
            overlay.showBoard(id: "actions", title: "最近的操作", text: ContextLedger.actionsBoard(recent), duration: 120)
        }
    }

    @objc func toggle() {
        Task {
            guard let c = controller else { overlay.toast("还没有可用的模型。在设置里选一个", kind: .warning); return }
            if await c.mode == .active {
                await c.goStandby()   // adapter.onStandby re-arms the local buffer + wake words
            } else {
                await wake(.hotkey)
                return
            }
            active = await c.mode == .active
        }
    }

    func emergencyStop() {
        consentDesk?.cancelAll()
        Task {
            await leases.emergencyStop()
            let tasks = await hub.list().count
            await hub.cancelAll()
            let watches = await controller?.emergencyStop() ?? 0
            try? await startStandby()
            overlay.clear()
            overlay.clearBoards()
            appLog.write("停止：取消后台任务 \(tasks) 个，哨兵 \(watches) 个")
            var parts: [String] = []
            if tasks > 0 { parts.append("\(tasks) 个后台任务") }
            if watches > 0 { parts.append("\(watches) 个屏幕哨兵") }
            overlay.toast(parts.isEmpty
                ? "已停止。没有在跑的任务；网页自己在运行的内容（比如自动播放）需要你手动关掉"
                : "已停止\(parts.joined(separator: "、"))", kind: .success)
        }
    }

    /// Headphones connected or removed: decide echo cancellation and the microphone again, then reopen the mic.
    /// Without this a session that started on the speakers would keep echo cancellation (which forces the Bluetooth
    /// headset's own mic) after AirPods connect.
    func audioRouteChanged() {
        let echo = EchoMode.current.resolved
        echoOn = echo
        appLog.write("音频设备变化：输出=\(AudioRoute.outputDescription()) 录音=\(MicrophoneChoice.describe()) 回声消除=\(echo ? "开" : "关")")
        recorder.restartAudio(voiceProcessing: echo)
    }

    /// The recorder keeps running without a microphone (screen only) and retries; tell the user once.
    private func reportAudio() {
        guard let e = recorder.audioError else { return }
        appLog.write("麦克风不可用：\(e)（每 30 秒自动重试）")
        overlay.toast("麦克风没有响应。可以先用 ⌃⌥Space 唤醒，我每 30 秒会重试一次", kind: .warning)
    }

    /// 暂停聆听: stop and clear the local pre-roll and wake words; resume re-arms standby.
    @objc func togglePause() {
        paused.toggle()
        if paused {
            recorder.pause()
            overlay.toast("已暂停聆听，预录已清空")
        } else {
            Task { try? await startStandby(); overlay.toast("已恢复聆听") }
        }
        refreshStatus()
    }

    @objc func openSettings() { SettingsWindowController.shared.show() }

    static var storedReplyStyle: ReplyStyle {
        UserDefaults.standard.string(forKey: "replyStyle").flatMap(ReplyStyle.init(rawValue:)) ?? InteractionController.Settings().replyStyle
    }

    @objc func chooseReplyStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, ReplyStyle(rawValue: raw) != nil else { return }
        UserDefaults.standard.set(raw, forKey: "replyStyle")
        applyStoredReplyStyle()
    }

    /// The menu or the settings window changed the stored style: apply it to the running session.
    func applyStoredReplyStyle() {
        let style = Self.storedReplyStyle
        refreshReplyMenu()
        Task { await controller?.setReplyStyle(style) }
    }

    func refreshReplyMenu() {
        // The HUD's text-only mark follows the controller's effective style (onStyle): typed sessions differ.
        if controller == nil { overlay.setTextOnly(Self.storedReplyStyle == .text) }
        let current = Self.storedReplyStyle.rawValue
        for item in replyMenu.items { item.state = (item.representedObject as? String) == current ? .on : .off }
    }

    @objc func showAbout() {
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Updraft",
            .credits: NSAttributedString(string: "开源的 Mac 实时屏幕助手", attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor]),
        ])
    }

    static let bundledTools: Set<String> = ["updraft-demo", "updraft-cua-mcp"]

    /// Output goes to ~/Library/Logs/Updraft/exec-latest.log; the last line is "exit=<code>".
    private func runBundledTool(_ argv: [String]) {
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Updraft")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let logURL = logs.appendingPathComponent("exec-latest.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        guard let tool = argv.first, Self.bundledTools.contains(tool),
              let log = try? FileHandle(forWritingTo: logURL) else {
            try? "exit=64 (unknown tool; allowed: \(Self.bundledTools.sorted()))\n".write(to: logURL, atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
            return
        }
        let exe = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent(tool)
        let p = Process()
        p.executableURL = exe
        p.arguments = Array(argv.dropFirst())
        p.standardOutput = log
        p.standardError = log
        p.terminationHandler = { proc in
            log.write(Data("\nexit=\(proc.terminationStatus)\n".utf8))
            try? log.close()
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
        do { try p.run() } catch {
            log.write(Data("exit=65 (\(error))\n".utf8))
            NSApp.terminate(nil)
        }
    }

    private var cuaRelay: CUARelay?

    private func startCUARelay(idleSeconds: Double) {
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Updraft")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let logURL = logs.appendingPathComponent("serve-cua.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let handle = try? FileHandle(forWritingTo: logURL)
        let lock = NSLock()
        let log: (String) -> Void = { msg in
            lock.lock(); defer { lock.unlock() }
            handle?.write(Data("\(Date().formatted(date: .omitted, time: .standard)) \(msg)\n".utf8))
        }
        let exe = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("updraft-cua-mcp")
        // Canvas-only overlay: external agents using our CUA get the same agent cursor, without a HUD.
        let cursorOverlay = OverlayController(showHUD: false)
        relayOverlay = cursorOverlay
        let relay = CUARelay(exe: exe, idleSeconds: idleSeconds, log: log) { e in
            Task { @MainActor in AgentCursorBridge.draw(e, on: cursorOverlay) }
        }
        do {
            try relay.start { DispatchQueue.main.async { NSApp.terminate(nil) } }
            cuaRelay = relay
        } catch {
            log("failed: \(error)")
            NSApp.terminate(nil)
        }
    }

    @objc func showPermissions() {
        Task { @MainActor in
            await Permissions.requestAll()
            Permissions.showStatus()
        }
    }

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        toggleItem = NSMenuItem(title: "唤醒", action: #selector(toggle), keyEquivalent: " ")
        toggleItem.keyEquivalentModifierMask = [.control, .option]
        menu.addItem(toggleItem)
        let typeItem = NSMenuItem(title: "打字提问…", action: #selector(compose), keyEquivalent: "\r")
        typeItem.keyEquivalentModifierMask = [.control, .option]
        menu.addItem(typeItem)
        menu.addItem(NSMenuItem(title: "最近的对话", action: #selector(showHistory), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "最近的操作", action: #selector(showActions), keyEquivalent: ""))
        menu.addItem(.separator())
        let tasks = NSMenuItem(title: "后台任务", action: nil, keyEquivalent: "")
        tasks.submenu = tasksMenu
        menu.addItem(tasks)
        pauseItem = NSMenuItem(title: "暂停聆听", action: #selector(togglePause), keyEquivalent: "")
        menu.addItem(pauseItem)
        let reply = NSMenuItem(title: "回答方式", action: nil, keyEquivalent: "")
        for style in ReplyStyle.allCases {
            let item = NSMenuItem(title: style.label, action: #selector(chooseReplyStyle(_:)), keyEquivalent: "")
            item.representedObject = style.rawValue
            item.target = self
            replyMenu.addItem(item)
        }
        reply.submenu = replyMenu
        menu.addItem(reply)
        refreshReplyMenu()
        NotificationCenter.default.addObserver(forName: Self.replyStyleChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyStoredReplyStyle() }
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "关于 Updraft", action: #selector(showAbout), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出 Updraft", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for item in menu.items where item.action != nil && item.action != #selector(NSApplication.terminate(_:)) { item.target = self }
        statusItem.menu = menu
        refreshStatus()
    }

    /// Menu bar icon, status line and toggle title follow the session state (spec §3.6).
    private func refreshStatus() {
        guard statusItem != nil else { return }
        // The app icon itself in one colour (template, so it follows the menu bar's light/dark); faded when paused.
        statusItem.button?.image = UpdraftGlyph.image(size: 16, style: paused ? .paused : active ? .active : .standby)
        statusItem.button?.title = ""
        let state = paused ? "已暂停聆听" : active ? "对话中" : "待机中"
        let usage = providerID.flatMap(ConnectionUsage.summary).map { " · \($0)" } ?? ""
        statusLine.title = "\(state) · \(modelLabel)\(usage)"
        toggleItem.title = active ? "结束对话" : "唤醒"
        pauseItem.state = paused ? .on : .off
    }
}

extension AppDelegate: NSMenuDelegate {
    /// Rebuild the 后台任务 submenu each time the menu opens (cheap: ≤ 8 rows).
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu !== tasksMenu else { return }
        let hub = hub
        Task { @MainActor in
            let tasks = await hub.list(includeFinished: true).suffix(8)
            tasksMenu.removeAllItems()
            if tasks.isEmpty {
                let none = NSMenuItem(title: "没有后台任务", action: nil, keyEquivalent: "")
                none.isEnabled = false
                tasksMenu.addItem(none)
            }
            for t in tasks.reversed() {
                let item = NSMenuItem(title: String(t.spec.goal.prefix(40)), action: nil, keyEquivalent: "")
                item.subtitle = InteractionController.describe(t.state)
                item.isEnabled = false
                tasksMenu.addItem(item)
            }
        }
    }
}

if CommandLine.arguments.contains("--echo-test") {
    Task { await EchoTest.run(); exit(0) }
    RunLoop.main.run(until: Date().addingTimeInterval(60))
    exit(2)
}

if CommandLine.arguments.contains("--audio-probe") {
    // Off the main thread so a CoreAudio stall cannot wedge anything else; bounded at 30 s.
    Thread.detachNewThread { AudioProbe.run(); exit(0) }
    Thread.sleep(forTimeInterval: 30)
    AppLog(name: "audio-probe", truncate: false).write("超时：30 秒内没有完成（CoreAudio 卡住）")
    exit(2)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
