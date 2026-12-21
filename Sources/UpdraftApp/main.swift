import AppKit
import Carbon.HIToolbox
import UpdraftCore
import Interaction
import Overlay
import Capture
import Executors
import Realtime
import Speech
import Triggers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var overlay: OverlayController!
    private var cursorFollow: Task<Void, Never>?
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
    private var hotkey: HotKey?
    private var toggleItem: NSMenuItem!
    private var wakeListener: Task<Void, Never>?
    private var voiceListener: Task<Void, Never>?
    /// `--selftest`: scripted synthetic speech through the real controller, muted, logged to selftest.log.
    private let selftest = CommandLine.arguments.contains("--selftest")
    /// Boot steps and failures that otherwise only show as a toast (~/Library/Logs/Updraft/app.log).
    private let appLog = AppLog(name: "app", truncate: true)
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
                NSApp.terminate(nil)
            }
            return
        }
        overlay = OverlayController()
        adapter = OverlayAdapter(controller: overlay)
        // Echo cancellation: default `auto` = on for the built-in speakers, off for headphones (see EchoMode).
        echoOn = EchoMode.current.resolved
        recorder = PreRollRecorder(wakeWords: .init(), voiceProcessing: echoOn)
        adapter.onStandby = { [weak self] in
            guard let self, ProcessInfo.processInfo.environment["UPDRAFT_NO_CAPTURE"] != "1" else { return }
            Task { try? await self.startStandby(); self.toggleItem.title = "唤醒  ⌃⌥Space" }
        }
        buildMenu()

        overlay.onStop = { [weak self] in self?.emergencyStop() }
        overlay.onEmergencyStop = { [weak self] in self?.emergencyStop() }

        hotkey = HotKey(keyCode: kVK_Space, modifiers: controlKey | optionKey, id: 1) { [weak self] in self?.toggle() }
        if hotkey == nil { overlay.toast("⌃⌥空格 热键注册失败，请用菜单栏唤醒") }

        Task { await self.boot() }
    }

    private func boot() async {
        // Executors: reuse the user's own CLI subscriptions.
        let workspace = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Updraft/workspace")
        try? FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        await hub.register(CodexAppServerExecutor(config: .init(cwd: workspace)))
        await hub.register(ClaudeCodeExecutor(config: .init(cwd: workspace)))
        do { try await hub.restoreWaiting() }
        catch { appLog.write("恢复等待任务失败：\(error)"); overlay.toast("等待中的任务恢复失败：\(error.localizedDescription)") }

        if ProcessInfo.processInfo.environment["UPDRAFT_NO_CAPTURE"] == "1" {
            overlay.toast("开发模式：未启动本地采集")
        } else {
            if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                _ = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
            }
            do { try await startStandby(); reportAudio(); appLog.write("待机缓冲已启动，mode=\(recorder.mode) 屏幕=\(recorder.screenError.map { "不可用(\($0))" } ?? "正常") 唤醒词错误=\(String(describing: recorder.wakeWordError)) 麦克风=\(recorder.audioError.map { "不可用(\($0))" } ?? "正常") 回声消除=\(EchoMode.current.rawValue)→\(!echoOn ? "关" : recorder.voiceProcessingError.map { "失败(\($0))" } ?? "开") 输出=\(AudioRoute.outputDescription())") }
            catch { appLog.write("待机缓冲启动失败：\(error)"); overlay.toast("本地缓冲未启动：\(error.localizedDescription)（检查录屏/麦克风权限）") }
        }

        var selfTestLog: AppLog?
        var selfTestMic: SyntheticMic?
        var chosen: (any RealtimeProvider)? = makeProvider().map { LoggingProvider(base: $0, log: appLog, verbose: false) }
        if selftest {
            let log = AppLog(name: "selftest", truncate: true)
            let model = UserDefaults.standard.string(forKey: "subscriptionModel") ?? "gpt-6-luna"
            let base = CascadeProvider(brain: CodexSubscriptionBrain(config: .init(model: model)),
                                       stt: AppleSpeechToText(), tts: AppleTextToSpeech())
            let logged = LoggingProvider(base: base, log: log)
            selfTestLog = log
            // `--selftest "句子1" "句子2"` replaces the default script.
            let custom = CommandLine.arguments.drop { $0 != "--selftest" }.dropFirst().filter { !$0.hasPrefix("-") }
            selfTestMic = SyntheticMic(phrases: !custom.isEmpty ? Array(custom) : [
                "你好，能听到我说话吗？",
                "看一下我屏幕上现在是什么",
                "帮我记住，我写代码的时候不喜欢被打扰",
                "好了，先这样，你去待机吧",
            ], log: log, turns: logged.turns)
            chosen = logged
        }
        guard let provider = chosen else {
            overlay.setHUD(.standby)
            overlay.toast("没有可用的模型：安装并登录 ChatGPT 桌面版（Codex），或在菜单栏设置模型 API")
            return
        }
        let quick = CUAQuickActions(leases: leases)
        cursorFollow = AgentCursorBridge.follow(quick.steps, overlay: overlay)
        let ic = InteractionController(provider: provider, hub: hub, overlay: adapter, hud: adapter,
                                       quick: quick,
                                       context: RecorderContext(recorder: recorder),
                                       audio: selfTestMic ?? SpeakerAndMic(recorder: recorder),
                                       confirmUI: AlertConfirmationUI(),
                                       ledger: ledger,
                                       vision: RecorderVision(recorder: recorder, includeH264: ((provider as? LoggingProvider)?.base ?? provider) is MossLiveProvider))
        await ic.start()
        appLog.write("模型：\(Self.label(provider.id))")
        overlay.toast("Updraft 已就绪：\(Self.label(provider.id))")
        controller = ic
        if let log = selfTestLog, let mic = selfTestMic { await runSelfTest(log: log, mic: mic) }
    }

    /// Provider ids, in menu order.
    static let providerChoices: [(id: String, name: String)] = [
        ("subscription", "ChatGPT 订阅（无需 Key，本机识别+朗读）"),
        ("api", "自定义模型 API（OpenAI 兼容）"),
        ("moss", "MOSS-Live（全双工）"),
        ("openai", "OpenAI Realtime"),
    ]

    /// The menu choice if it is usable, otherwise the first usable one. Without any key this is the
    /// ChatGPT subscription through the local Codex app-server.
    private func makeProvider() -> (any RealtimeProvider)? {
        let d = UserDefaults.standard
        let preferred = d.string(forKey: "realtimeProvider")
        let fallback = ["moss", "openai", "api", "subscription"]
        let order = (preferred.map { [$0] } ?? []) + fallback.filter { $0 != preferred }
        for id in order {
            switch id {
            case "moss":
                if let key = Keychain.secret("moss-live", env: "MOSS_API_KEY") { return MossLiveProvider(options: .init(apiKey: key)) }
            case "openai":
                if let key = Keychain.secret("openai", env: "OPENAI_API_KEY") { return OpenAIRealtimeProvider(options: .init(apiKey: key)) }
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

    static func label(_ id: String) -> String {
        if id.contains("codex-subscription") { return "ChatGPT 订阅（\(id.split(separator: ":").last ?? "")）" }
        if id.contains("openai-compat") { return "自定义 API（\(id.split(separator: ":").last ?? "")）" }
        if id.contains("moss") { return "MOSS-Live" }
        if id.contains("openai") { return "OpenAI Realtime" }
        return id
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

    @objc func setCustomAPI() {
        let d = UserDefaults.standard
        let alert = NSAlert()
        alert.messageText = "自定义模型 API（OpenAI 兼容）"
        alert.informativeText = "例：https://api.deepseek.com/v1 + deepseek-chat；本地 Ollama：http://localhost:11434/v1。Key 存在钥匙串。"
        let stack = NSStackView(frame: NSRect(x: 0, y: 0, width: 340, height: 120))
        stack.orientation = .vertical
        let base = NSTextField(string: d.string(forKey: "llmBaseURL") ?? "")
        base.placeholderString = "Base URL"
        let model = NSTextField(string: d.string(forKey: "llmModel") ?? "")
        model.placeholderString = "模型名"
        let key = NSSecureTextField(string: "")
        key.placeholderString = "API Key（留空表示不改）"
        let images = NSButton(checkboxWithTitle: "模型支持图片", target: nil, action: nil)
        images.state = d.bool(forKey: "llmImages") ? .on : .off
        for v in [base, model, key, images] { stack.addArrangedSubview(v); v.widthAnchor.constraint(equalToConstant: 340).isActive = true }
        alert.accessoryView = stack
        alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        d.set(base.stringValue.trimmingCharacters(in: .whitespaces), forKey: "llmBaseURL")
        d.set(model.stringValue.trimmingCharacters(in: .whitespaces), forKey: "llmModel")
        d.set(images.state == .on, forKey: "llmImages")
        if !key.stringValue.isEmpty { Keychain.set("llm-api", key.stringValue) }
        overlay.toast("已保存，重启 Updraft 生效")
    }

    /// Standby keeps the local pre-roll buffer and (if allowed) on-device wake words.
    /// Wake-hit streams end on pause/transition, so re-subscribe on every standby entry.
    private func startStandby() async throws {
        try await recorder.start(mode: .standby)
        if let err = recorder.wakeWordError, !warnedWakeWords {
            warnedWakeWords = true
            overlay.toast("语音唤醒未开启：\(err.localizedDescription)  仍可用 ⌃⌥Space")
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
        guard let c = controller else { overlay.toast("还没有可用的实时模型"); return }
        wakeListener?.cancel()
        voiceListener?.cancel()
        do { try await recorder.start(mode: .active) } catch { appLog.write("录制切到 active 失败：\(error)") }
        appLog.write("唤醒(\(source))：recorder.mode=\(recorder.mode) 最新帧=\(recorder.latestRaw() != nil)")
        do { try await c.wake(source) }
        catch { appLog.write("唤醒失败：\(error)"); overlay.toast("连接实时模型失败：\(error)") }
        toggleItem.title = (await c.mode == .active) ? "进入待机  ⌃⌥Space" : "唤醒  ⌃⌥Space"
    }

    // MARK: Actions

    @objc func toggle() {
        Task {
            guard let c = controller else { overlay.toast("还没有可用的实时模型"); return }
            if await c.mode == .active {
                await c.goStandby()   // adapter.onStandby re-arms the local buffer + wake words
            } else {
                await wake(.hotkey)
                return
            }
            toggleItem.title = (await c.mode == .active) ? "进入待机  ⌃⌥Space" : "唤醒  ⌃⌥Space"
        }
    }

    func emergencyStop() {
        Task {
            await leases.emergencyStop()
            await hub.cancelAll()
            await controller?.goStandby()
            try? await startStandby()
            overlay.clear()
            overlay.toast("已全部停止")
        }
    }

    /// The recorder keeps running without a microphone (screen only) and retries; tell the user once.
    private func reportAudio() {
        guard let e = recorder.audioError else { return }
        appLog.write("麦克风不可用：\(e)（每 30 秒自动重试）")
        overlay.toast("麦克风暂时没有响应：语音唤醒不可用，可以用 ⌃⌥Space 唤醒。会每 30 秒自动重试；一直不行就在终端运行 sudo killall coreaudiod")
    }

    @objc func pickEchoMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = EchoMode(rawValue: raw) else { return }
        EchoMode.current = mode
        sender.menu?.items.forEach { $0.state = ($0.representedObject as? String) == raw ? .on : .off }
        if mode.resolved != echoOn { overlay.toast("回声消除：\(mode.title)。重启 Updraft 后生效") }
    }

    @objc func pauseBuffer() {
        recorder.pause()
        overlay.toast("已暂停并清空本地缓冲")
    }

    @objc func showTasks() {
        Task {
            let ts = await hub.list(includeFinished: true).suffix(5)
            overlay.toast(ts.isEmpty ? "没有后台任务" : ts.map { "\($0.spec.goal)：\(InteractionController.describe($0.state))" }.joined(separator: "\n"))
        }
    }

    @objc func setMossKey() { askKey(service: "moss-live", title: "MOSS-Live API Key") }
    @objc func setOpenAIKey() { askKey(service: "openai", title: "OpenAI API Key（Realtime）") }

    @objc func chooseProvider(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        UserDefaults.standard.set(id, forKey: "realtimeProvider")
        for item in sender.menu?.items ?? [] { item.state = (item.representedObject as? String) == id ? .on : .off }
        overlay.toast("已切换实时模型，重启 Updraft 生效")
    }

    private func askKey(service: String, title: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "保存在本机钥匙串（服务名 Updraft）。"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty {
            Keychain.set(service, field.stringValue)
            overlay.toast("已保存，重启 Updraft 生效")
        }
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
        statusItem.button?.title = "🪂"
        let menu = NSMenu()
        toggleItem = NSMenuItem(title: "唤醒  ⌃⌥Space", action: #selector(toggle), keyEquivalent: "")
        menu.addItem(toggleItem)
        menu.addItem(NSMenuItem(title: "后台任务", action: #selector(showTasks), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "暂停并清空本地缓冲", action: #selector(pauseBuffer), keyEquivalent: ""))
        menu.addItem(.separator())
        let pick = NSMenu()
        let current = UserDefaults.standard.string(forKey: "realtimeProvider") ?? "subscription"
        for (id, name) in Self.providerChoices {
            let item = NSMenuItem(title: name, action: #selector(chooseProvider(_:)), keyEquivalent: "")
            item.representedObject = id
            item.target = self
            item.state = id == current ? .on : .off
            pick.addItem(item)
        }
        let pickItem = NSMenuItem(title: "实时模型", action: nil, keyEquivalent: "")
        pickItem.submenu = pick
        menu.addItem(pickItem)
        menu.addItem(NSMenuItem(title: "设置自定义模型 API…", action: #selector(setCustomAPI), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "设置 MOSS-Live Key…", action: #selector(setMossKey), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "设置 OpenAI Key…", action: #selector(setOpenAIKey), keyEquivalent: ""))
        let echoMenu = NSMenu()
        for mode in EchoMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(pickEchoMode(_:)), keyEquivalent: "")
            item.representedObject = mode.rawValue
            item.target = self
            item.state = mode == EchoMode.current ? .on : .off
            echoMenu.addItem(item)
        }
        let echo = NSMenuItem(title: "回声消除", action: nil, keyEquivalent: "")
        echo.submenu = echoMenu
        menu.addItem(echo)
        menu.addItem(NSMenuItem(title: "权限…", action: #selector(showPermissions), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "退出 Updraft", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for item in menu.items where item.action != nil && item.action != #selector(NSApplication.terminate(_:)) { item.target = self }
        statusItem.menu = menu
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
