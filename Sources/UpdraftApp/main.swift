import AppKit
import Carbon.HIToolbox
import UpdraftCore
import Interaction
import Overlay
import Capture
import Executors
import Realtime

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var overlay: OverlayController!
    private var adapter: OverlayAdapter!
    private var recorder: PreRollRecorder!
    private let hub = TaskHub()
    private let leases = InputLeaseManager()
    private var controller: InteractionController?
    private var hotkey: HotKey?
    private var toggleItem: NSMenuItem!

    func applicationDidFinishLaunching(_ note: Notification) {
        overlay = OverlayController()
        adapter = OverlayAdapter(controller: overlay)
        recorder = PreRollRecorder()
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

        if ProcessInfo.processInfo.environment["UPDRAFT_NO_CAPTURE"] == "1" {
            overlay.toast("开发模式：未启动本地采集")
        } else {
            do { try await recorder.start(mode: .standby) }
            catch { overlay.toast("本地缓冲未启动：\(error.localizedDescription)（检查录屏/麦克风权限）") }
        }

        guard let provider = makeProvider() else {
            overlay.setHUD(.standby)
            overlay.toast("未配置实时模型：菜单栏 → 设置 MOSS-Live 或 OpenAI Key")
            return
        }
        let ic = InteractionController(provider: provider, hub: hub, overlay: adapter, hud: adapter,
                                       quick: CUAQuickActions(leases: leases),
                                       context: RecorderContext(recorder: recorder),
                                       audio: SpeakerAndMic(recorder: recorder),
                                       confirmUI: AlertConfirmationUI())
        await ic.start()
        controller = ic
    }

    /// Preferred provider first (menu choice), then whichever has a key.
    private func makeProvider() -> (any RealtimeProvider)? {
        let preferred = UserDefaults.standard.string(forKey: "realtimeProvider") ?? "moss"
        for id in preferred == "openai" ? ["openai", "moss"] : ["moss", "openai"] {
            if id == "moss", let key = Keychain.secret("moss-live", env: "MOSS_API_KEY") {
                return MossLiveProvider(options: .init(apiKey: key))
            }
            if id == "openai", let key = Keychain.secret("openai", env: "OPENAI_API_KEY") {
                return OpenAIRealtimeProvider(options: .init(apiKey: key))
            }
        }
        return nil
    }

    // MARK: Actions

    @objc func toggle() {
        Task {
            guard let c = controller else { overlay.toast("还没有可用的实时模型"); return }
            if await c.mode == .active {
                await c.goStandby()
                try? await recorder.start(mode: .standby)
            } else {
                try? await recorder.start(mode: .active)
                do { try await c.wake(.hotkey) }
                catch { overlay.toast("连接实时模型失败：\(error)") }
            }
            toggleItem.title = (await c.mode == .active) ? "进入待机  ⌃⌥Space" : "唤醒  ⌃⌥Space"
        }
    }

    func emergencyStop() {
        Task {
            await leases.emergencyStop()
            await hub.cancelAll()
            await controller?.goStandby()
            try? await recorder.start(mode: .standby)
            overlay.clear()
            overlay.toast("已全部停止")
        }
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
        let current = UserDefaults.standard.string(forKey: "realtimeProvider") ?? "moss"
        for (id, name) in [("moss", "MOSS-Live（全双工）"), ("openai", "OpenAI Realtime")] {
            let item = NSMenuItem(title: name, action: #selector(chooseProvider(_:)), keyEquivalent: "")
            item.representedObject = id
            item.target = self
            item.state = id == current ? .on : .off
            pick.addItem(item)
        }
        let pickItem = NSMenuItem(title: "实时模型", action: nil, keyEquivalent: "")
        pickItem.submenu = pick
        menu.addItem(pickItem)
        menu.addItem(NSMenuItem(title: "设置 MOSS-Live Key…", action: #selector(setMossKey), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "设置 OpenAI Key…", action: #selector(setOpenAIKey), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "退出 Updraft", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for item in menu.items where item.action != nil && item.action != #selector(NSApplication.terminate(_:)) { item.target = self }
        statusItem.menu = menu
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
