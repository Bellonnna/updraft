import AppKit
import AVFoundation
import Foundation
import UpdraftCore
import Interaction
import Overlay
import Capture
import CUA

// MARK: - Overlay + HUD

@MainActor
final class OverlayAdapter: OverlaySink, HUDSink {
    let controller: OverlayController
    private var taskCount = 0
    private var status: HUDStatus = .standby
    private var activity: String?
    /// The oldest running background task, shown when the pill is opened in standby.
    private var background: String?
    private var detail: String? { status == .acting ? activity : status == .standby ? background : nil }
    /// Fired whenever the controller enters standby (manual, idle timeout or the model's go_standby).
    var onStandby: (@MainActor () -> Void)?
    /// Every sticky notice card shown (results, "while you were away"); the app logs them.
    var onNotice: (@MainActor (String) -> Void)?

    init(controller: OverlayController) { self.controller = controller }

    func show(_ a: Annotation) async {
        switch a {
        case .point(let x, let y, let label): controller.show(.pointer(at: CGPoint(x: x, y: y), label: label))
        case .circle(let x, let y, let r, let label): controller.show(.circle(center: CGPoint(x: x, y: y), radius: r, label: label))
        case .arrow(let fx, let fy, let tx, let ty, let label):
            controller.show(.arrow(from: CGPoint(x: fx, y: fy), to: CGPoint(x: tx, y: ty), label: label))
        case .box(let x, let y, let w, let h, let label):
            controller.show(.highlight(rect: CGRect(x: x, y: y, width: w, height: h), label: label))
        case .caption(let text): controller.show(.caption(text: text))
        }
    }

    func clear() async { controller.clear() }

    func board(id: String, title: String?, text: String, anchor: (x: Double, y: Double)?, seconds: Double) async {
        controller.showBoard(id: id, title: title, text: text, anchor: anchor.map { CGPoint(x: $0.x, y: $0.y) },
                             duration: seconds)
    }

    func removeBoards(id: String?) async {
        if let id { controller.removeBoard(id) } else { controller.clearBoards() }
    }

    func caption(_ text: String, final: Bool) async { controller.showCaption(text, final: final) }

    func setState(_ s: HUDState) async {
        switch s {
        case .off, .standby: status = .standby
        case .listening: status = .listening
        case .thinking: status = .thinking
        case .speaking: status = .speaking
        case .acting: status = .acting
        case .typing: status = .typing
        }
        controller.setActiveGlow(s != .off && s != .standby)
        controller.setHUD(status, taskCount: taskCount, detail: detail)
        if s == .standby { onStandby?() }
    }

    func toast(_ text: String) async { controller.toast(String(text.prefix(120)), kind: Self.kind(of: text)) }

    func notice(_ text: String, sound: Bool, onClick: @escaping @Sendable () -> Void) async {
        controller.notice(String(text.prefix(120)), kind: Self.kind(of: text)) { onClick() }
        onNotice?(text)
        if sound, let chime = NSSound(named: "Tink") { chime.volume = 0.35; chime.play() }
    }

    func clearNotice() async { controller.dismissNotice() }

    /// Interaction only passes text; infer the visual kind from it so errors and completions read at a glance.
    nonisolated static func kind(of text: String) -> ToastKind {
        if ["出错", "失败", "连不上", "没能", "不可用"].contains(where: text.contains) { return .error }
        if ["超时", "已拒绝", "被拒绝"].contains(where: text.contains) { return .warning }
        if text.hasPrefix("完成") || text.contains("已完成") { return .success }
        return .info
    }

    func showTasks(_ tasks: [TaskSnapshot]) async {
        taskCount = tasks.count
        background = tasks.first.map { t in
            let goal = t.spec.goal.trimmingCharacters(in: .whitespacesAndNewlines)
            return "后台：" + (goal.count > 16 ? String(goal.prefix(16)) + "…" : goal)
        }
        controller.setHUD(status, taskCount: taskCount, detail: detail)
    }

    func setActivity(_ text: String?) async {
        activity = text
        controller.setHUD(status, taskCount: taskCount, detail: detail)
    }
}

// MARK: - Pre-roll context + live media

@MainActor
final class RecorderContext: ContextSource {
    let recorder: PreRollRecorder
    init(recorder: PreRollRecorder) { self.recorder = recorder }

    func snapshot(for source: WakeSource) async -> ContextPack {
        await recorder.contextPack(wakeSource: source)
    }

    func setLiveFPS(_ fps: Int) async { await recorder.setLiveFPS(fps) }

    nonisolated func liveFrames() -> AsyncStream<EncodedFrame> {
        AsyncStream { cont in
            let t = Task { @MainActor in
                for await f in self.recorder.liveFrames() { cont.yield(f.frame) }
                cont.finish()
            }
            cont.onTermination = { _ in t.cancel() }
        }
    }
}

/// Mic and speaker share the recorder's one audio engine, with system voice processing (echo cancellation):
/// the assistant's own voice is removed from the mic signal, so it does not barge in on itself.
final class SpeakerAndMic: AudioIO, @unchecked Sendable {
    private let recorder: PreRollRecorder
    private let playback: any AudioPlayback

    /// Input level (0...1) for the HUD meter, at most every 50 ms.
    private let onLevel: (@MainActor (Float) -> Void)?

    @MainActor init(recorder: PreRollRecorder, onLevel: (@MainActor (Float) -> Void)? = nil) {
        self.recorder = recorder
        playback = recorder.playback
        self.onLevel = onLevel
    }

    /// 16 kHz Int16 mono chunk → 0...1 on a -50...-10 dBFS scale.
    static func level(_ pcm: Data) -> Float {
        let n = pcm.count / 2
        guard n > 0 else { return 0 }
        var sum: Double = 0
        pcm.withUnsafeBytes { raw in
            for v in raw.bindMemory(to: Int16.self) { let x = Double(v) / 32768; sum += x * x }
        }
        let db = 10 * log10(max(sum / Double(n), 1e-10))
        return Float(min(1, max(0, (db + 50) / 40)))
    }

    func micStream() -> AsyncStream<Data> {
        AsyncStream { cont in
            let t = Task { @MainActor [recorder, onLevel] in
                var last = ContinuousClock.now
                for await chunk in recorder.micStream() {
                    cont.yield(chunk)
                    if let onLevel, last.duration(to: .now) >= .milliseconds(50) {
                        last = .now
                        onLevel(Self.level(chunk))
                    }
                }
                cont.finish()
            }
            cont.onTermination = { _ in t.cancel() }
        }
    }

    func play(_ pcm: Data, sampleRate: Int) { playback.play(pcm, sampleRate: sampleRate) }

    func flushPlayback() { playback.flush() }
}

// MARK: - CUA quick path

/// Holds the lease for the duration of one quick action batch.
final class LeaseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lease: Lease?
    func set(_ l: Lease?) { lock.withLock { lease = l } }
    func get() -> Lease? { lock.withLock { lease } }
}

/// Single-shot GUI actions the realtime model may run directly. Every write goes through SafetyGate and
/// requires the quick-path lease to still be valid (user input revokes it); confirm-level actions are refused.
/// Reads of denylisted apps are refused too, so their AX text never reaches the model.
final class CUAQuickActions: QuickActions, @unchecked Sendable {
    private let engine: CUAEngine
    private let leases: InputLeaseManager
    private let gate: SafetyGate
    private let box = LeaseBox()
    let tools: [ToolSpec]

    /// `confirm(step, reason)`: a sensitive step (send, delete, pay…) runs only if the user clicks 允许 on the overlay.
    init(leases: InputLeaseManager, gate: SafetyGate = SafetyGate(),
         confirm: (@Sendable (ActionDescriptor, String) async -> Bool)? = nil) {
        self.leases = leases
        self.gate = gate
        let box = self.box
        // Between drag segments too: user input mid-drag revokes the lease, and the engine releases the button.
        let pointerValid: @Sendable () async -> Bool = {
            guard let lease = box.get() else { return false }
            return await leases.isValid(lease)
        }
        engine = CUAEngine(options: CUAOptions(pointerLeaseValid: pointerValid), preflight: { d in
            switch gate.check(d) {
            case .deny: return false
            case .allow: break
            case .confirm(let reason):
                // Never the model's call: only a physical click on the local card approves (Skydive pauses a few
                // seconds before sending; here an irreversible step waits for the user).
                guard let confirm, await confirm(d, reason) else { return false }
                if let lease = box.get(), await leases.isValid(lease) { return true }
                guard let fresh = await leases.acquireAfterGrace(.quickPath) else { return false }
                box.set(fresh)
                return true
            }
            guard let lease = box.get() else { return false }
            return await leases.isValid(lease)
        })
        func schema(_ name: String) -> String {
            var t = CUAToolSchema.tools.first { ($0["name"] as? String) == name }?["inputSchema"] as? [String: Any] ?? [:]
            // Voice path attaches images via look_screen(app:), not inside the quick_state text result.
            if var props = t["properties"] as? [String: Any] { props["screenshot"] = nil; t["properties"] = props }
            return String(decoding: (try? JSONSerialization.data(withJSONObject: t)) ?? Data("{}".utf8), as: UTF8.self)
        }
        tools = [
            ToolSpec(name: "quick_state", description: "读取某个应用前台窗口的可交互元素（带 index 和 version）。用于快速定位要点击或指向的元素。要看这个应用的画面用 look_screen 并传 app。",
                     parametersJSON: schema("get_app_state")),
            ToolSpec(name: "quick_act", description: "在一个应用里立即执行 1–5 步操作并本地校验（press/set_value 优先），可以连续调用完成十步以内的简单任务。点发送、删除、付款这类按钮（或在聊天应用里按回车）时，屏幕上会弹出确认卡片，用户亲手点「允许」才会执行：先告诉用户去点，用户拒绝就停下。",
                     parametersJSON: schema("act")),
            ToolSpec(name: "quick_open", description: "打开一个应用，或在浏览器里打开网址/直接搜索。比点 Dock 或在地址栏打字快得多：要打开网页、搜索东西时先用这个。返回打开后那个应用的元素列表，接着用 quick_act 操作。",
                     parametersJSON: #"{"type":"object","properties":{"app":{"type":"string","description":"应用名或 bundle id，如 Google Chrome、Safari、备忘录；只给 app 就是打开这个应用"},"url":{"type":"string","description":"http/https 网址"},"search":{"type":"string","description":"要搜索的内容，会用 engine 打开搜索结果页"},"engine":{"type":"string","enum":["google","bing","baidu"]}}}"#),
        ]
    }

    private func open(_ a: [String: Any], _ out: (String, Bool) -> String) async -> String {
        let (url, invalid) = OpenTarget.url(a)
        if let invalid { return out(invalid, true) }
        let appName = (a["app"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard url != nil || appName != nil else { return out("给 app、url 或 search 其中一个", true) }
        var appURL: URL?
        if let appName {
            if let why = deniedReason(CUAToolSchema.app(appName)) { return out(why, true) }
            appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: appName)
                ?? NSWorkspace.shared.runningApplications.first { $0.localizedName?.caseInsensitiveCompare(appName) == .orderedSame }?.bundleURL
                ?? ["/Applications", "/System/Applications", "/Applications/Utilities"].lazy
                    .map { URL(fileURLWithPath: "\($0)/\(appName).app") }
                    .first { FileManager.default.fileExists(atPath: $0.path) }
            guard appURL != nil else { return out("找不到应用「\(appName)」", true) }
        } else if let url {
            appURL = NSWorkspace.shared.urlForApplication(toOpen: url)
        }
        guard let appURL else { return out("没有能打开这个网址的应用", true) }
        let bundleID = Bundle(url: appURL)?.bundleIdentifier
        if let bundleID, gate.deniedApps.contains(bundleID) { return out("\(bundleID) 在敏感应用名单中，不打开", true) }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true   // the user asked for it: bring it up like a click on the Dock would
        do {
            if let url { _ = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config) }
            else { _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config) }
        } catch {
            return out("打开失败：\(error.localizedDescription)", true)
        }
        let what = url.map { "已打开 \($0.absoluteString)" } ?? "已打开 \(appURL.deletingPathExtension().lastPathComponent)"
        guard AXIsProcessTrusted(), let bundleID else { return out(what, false) }
        // Let the window (and the page's first paint) appear, then hand back its elements: saves a quick_state round trip.
        try? await Task.sleep(for: .milliseconds(url == nil ? 700 : 1200))
        guard let s = try? await engine.state(of: .bundleID(bundleID), maxElements: 150) else { return out(what, false) }
        return out("\(what)（app=\(bundleID)）\nversion=\(s.stateVersion)\n" + engine.describe(s), false)
    }

    func deniedReason(_ target: AppTarget) -> String? {
        let apps = engine.listApps()
        let match: AppSummary?
        switch target {
        case .bundleID(let b): match = apps.first { $0.bundleID == b } ?? AppSummary(pid: 0, bundleID: b, name: b)
        case .pid(let p): match = apps.first { $0.pid == p }
        case .name(let n): match = apps.first { $0.name.caseInsensitiveCompare(n) == .orderedSame }
        }
        if let b = match?.bundleID, gate.deniedApps.contains(b) { return "\(b) 在敏感应用名单中，不读取也不操作" }
        return nil
    }

    func release() async { await engine.close() }

    /// Step events for the agent cursor (non-blocking).
    var steps: AsyncStream<CUAStepEvent> { engine.steps }

    func perform(name: String, argumentsJSON: String) async -> String {
        let a = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] ?? [:]
        func out(_ text: String, _ error: Bool = false) -> String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: [error ? "error" : "result": text])) ?? Data(), as: UTF8.self)
        }
        if SessionState.screenLocked { return out(SessionState.lockedMessage, true) }
        if name == "quick_open" { return await open(a, out) }
        guard AXIsProcessTrusted() else { return out("没有辅助功能权限，无法操作界面", true) }
        guard let app = a["app"] as? String else { return out("缺少 app", true) }
        let target = CUAToolSchema.app(app)
        if let why = deniedReason(target) { return out(why, true) }
        do {
            switch name {
            case "quick_state":
                let s = try await engine.state(of: target, maxElements: (a["max_elements"] as? NSNumber)?.intValue ?? 200)
                if let b = s.bundleID, gate.deniedApps.contains(b) { return out("\(b) 在敏感应用名单中", true) }
                return out("version=\(s.stateVersion)\n" + engine.describe(s))
            case "quick_act":
                let steps = try CUAToolSchema.steps(a["steps"])
                guard let lease = await leases.acquire(.quickPath) else {
                    return out("用户正在使用鼠标键盘（或输入被占用），已让出控制权，稍后再试", true)
                }
                box.set(lease)
                defer {
                    // An approved sensitive step may have swapped in a fresh lease: release whichever is current.
                    let held = box.get() ?? lease
                    box.set(nil)
                    Task { await leases.release(held) }
                }
                let r = await engine.act(Array(steps.prefix(5)), in: target)
                var text = CUAToolSchema.reportText(r, total: min(5, steps.count))
                if CUAToolSchema.returnState(a), let s = try? await engine.state(of: target, maxElements: 200) {
                    text += "\n\n当前状态 version=\(s.stateVersion)\n" + engine.describe(s)
                }
                return out(text, r.failedIndex != nil)
            default:
                return out("未知工具 \(name)", true)
            }
        } catch {
            return out("\(error)", true)
        }
    }
}

// MARK: - Trusted approval

/// The only path that can approve a consequential step: a physical click on the overlay's approval card.
/// The card ignores synthetic, accessibility and keyboard presses, so the model (or anything it drives) cannot approve.
@MainActor
final class OverlayConfirmationUI: ConfirmationUI {
    private let controller: OverlayController
    init(controller: OverlayController) { self.controller = controller }

    func requestApproval(taskID: TaskID, prompt: String) async -> Bool {
        await controller.requestApproval(ApprovalRequest(
            title: "请求确认", detail: prompt, source: "后台任务",
            risk: Self.risk(of: prompt)))
    }

    func requestDecision(taskID: TaskID, prompt: String, allowAlways: Bool) async -> ConfirmDecision {
        let d = await controller.requestDecision(ApprovalRequest(
            title: "请求确认", detail: prompt, source: "后台任务",
            risk: Self.risk(of: prompt), offersAlways: allowAlways))
        switch d {
        case .deny: return .deny
        case .once: return .once
        case .always: return allowAlways ? .always : .once
        }
    }

    /// A sensitive step the realtime model wants to take in an app (quick_act): what, where, why it asks.
    func confirmStep(_ step: ActionDescriptor, reason: String) async -> Bool {
        let app = step.appBundleID.flatMap { id in
            NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.localizedName ?? id
        } ?? "前台应用"
        let what: String
        if let label = step.targetLabel, !label.isEmpty { what = "点「\(label)」" }
        else if step.kind == "press_key", let key = step.text { what = "按 \(key)" }
        else { what = step.kind }
        let detail = "要在 \(app) 里\(what)。\(reason)。"
        return await controller.requestApproval(ApprovalRequest(
            title: "确认这一步", detail: detail, source: "实时操作",
            targets: [step.targetLabel].compactMap { $0 }, risk: Self.risk(of: detail)))
    }

    /// Irreversible or outward-facing steps need press-and-hold.
    nonisolated static func risk(of prompt: String) -> ApprovalRequest.Risk {
        let words = ["删除", "付款", "支付", "转账", "购买", "下单", "发送", "提交", "发布", "格式化", "清空", "卸载"]
        return words.contains(where: prompt.contains) ? .high : .normal
    }
}

// MARK: - Vision (look_screen / watch_screen)

/// Answers the model's look/watch requests from the recorder's in-memory frames.
/// Quartz global points throughout (top-left origin), same as AX and CGEvent.
final class RecorderVision: VisionSource, @unchecked Sendable {
    private let recorder: PreRollRecorder
    private let includeH264: Bool
    private let lock = NSLock()
    private var shots: [String: VisionShot] = [:]
    private var order: [String] = []
    private var counter = 0

    @MainActor init(recorder: PreRollRecorder, includeH264: Bool) {
        self.recorder = recorder
        self.includeH264 = includeH264
    }

    static func mouse() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    func windowOwner(atX x: Double, y: Double) async -> WindowOwner? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        for w in list {   // front to back
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != me,
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: b as CFDictionary),
                  rect.contains(CGPoint(x: x, y: y)) else { continue }
            let app = NSRunningApplication(processIdentifier: pid)
            return WindowOwner(name: app?.localizedName ?? (w[kCGWindowOwnerName as String] as? String ?? "?"),
                               bundleID: app?.bundleIdentifier)
        }
        return nil
    }

    func screenSignature() async -> [UInt8]? {
        let recorder = self.recorder
        return await MainActor.run { recorder.recentFrames().last?.gray }
    }

    /// Frame of the focused window, via AX.
    static func focusedWindowRect() -> CGRect? {
        var app: CFTypeRef?, win: CFTypeRef?, pos: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString, &app) == .success,
              let app, CFGetTypeID(app) == AXUIElementGetTypeID(),
              AXUIElementCopyAttributeValue(app as! AXUIElement, kAXFocusedWindowAttribute as CFString, &win) == .success,
              let win, CFGetTypeID(win) == AXUIElementGetTypeID(),
              AXUIElementCopyAttributeValue(win as! AXUIElement, kAXPositionAttribute as CFString, &pos) == .success,
              AXUIElementCopyAttributeValue(win as! AXUIElement, kAXSizeAttribute as CFString, &size) == .success
        else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pos as! AXValue, .cgPoint, &p)
        AXValueGetValue(size as! AXValue, .cgSize, &s)
        return s.width > 0 && s.height > 0 ? CGRect(origin: p, size: s) : nil
    }

    static func displayBounds(containing p: CGPoint) -> CGRect {
        var id = CGMainDisplayID(), count: UInt32 = 0
        CGGetDisplaysWithPoint(p, 1, &id, &count)
        return CGDisplayBounds(id)
    }

    static func request(for target: LookTarget) -> (VisionRequest, String) {
        let m = mouse()
        switch target {
        case .pointer: return (.aroundPoint(m), "鼠标附近 640×400 点")
        case .focus:
            if let r = focusedWindowRect() { return (.rect(r), "当前窗口") }
            return (.aroundPoint(m), "鼠标附近（没找到当前窗口）")
        case .screen: return (.display(containing: m), "鼠标所在的整块屏幕")
        case .all: return (.composite, "所有屏幕拼图")
        }
    }

    static func region(for target: LookTarget) -> CGRect {
        let m = mouse()
        switch target {
        case .pointer: return CGRect(x: m.x - 320, y: m.y - 200, width: 640, height: 400)
        case .focus: return focusedWindowRect() ?? CGRect(x: m.x - 320, y: m.y - 200, width: 640, height: 400)
        case .screen, .all: return displayBounds(containing: m)
        }
    }

    func look(_ target: LookTarget) async throws -> LookShot {
        let (req, what) = Self.request(for: target)
        return try await keep(try await recorder.shot(req), what: what)
    }

    func lookApp(_ app: String) async throws -> LookShot {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        guard let target = apps.first(where: { $0.bundleIdentifier == app })
            ?? apps.first(where: { $0.localizedName?.caseInsensitiveCompare(app) == .orderedSame })
            ?? apps.first(where: { $0.localizedName?.localizedCaseInsensitiveContains(app) == true })
        else { throw CUAError.failure("找不到正在运行的应用：\(app)") }
        if let b = target.bundleIdentifier, SafetyGate().deniedApps.contains(b) {
            throw CUAError.failure("\(b) 在敏感应用名单中，不截图")
        }
        let shot = try await recorder.shot(.window(pid: target.processIdentifier))
        let note = shot.note.map { "（\($0)；需要细节可用 quick_state 读这个应用的元素树）" } ?? ""
        return try keep(shot, what: "\(target.localizedName ?? app) 的窗口\(note)")
    }

    private func keep(_ shot: VisionShot, what: String) throws -> LookShot {
        let frame = try shot.encodedFrame(includeH264: includeH264)
        let id = lock.withLock { () -> String in
            counter += 1
            let id = "s\(counter)"
            shots[id] = shot; order.append(id)
            while order.count > 8 { shots.removeValue(forKey: order.removeFirst()) }
            return id
        }
        return LookShot(id: id, frame: frame, note: "\(what)，\(Int(shot.pixelSize.width))×\(Int(shot.pixelSize.height)) 像素",
                        signature: shot.gray)
    }

    func toGlobal(shotID: String, x: Double, y: Double) async throws -> (x: Double, y: Double) {
        guard let shot = lock.withLock({ shots[shotID] }) else { throw VisionError.staleDisplay }
        let p = try shot.toGlobal(CGPoint(x: x, y: y))
        return (p.x, p.y)
    }

    func watch(_ target: LookTarget, threshold: Double) -> AsyncStream<Void> {
        let rect = Self.region(for: target)
        let recorder = self.recorder
        return AsyncStream { cont in
            let t = Task { @MainActor in
                for await _ in recorder.watchRegion(rect, threshold: threshold) { cont.yield(()) }
                cont.finish()
            }
            cont.onTermination = { _ in t.cancel() }
        }
    }
}
