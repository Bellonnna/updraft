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
    /// Fired whenever the controller enters standby (manual, idle timeout or the model's go_standby).
    var onStandby: (@MainActor () -> Void)?

    init(controller: OverlayController) { self.controller = controller }

    func show(_ a: Annotation) async {
        switch a {
        case .point(let x, let y, let label): controller.show(.pointer(at: CGPoint(x: x, y: y), label: label))
        case .circle(let x, let y, let r, let label): controller.show(.circle(center: CGPoint(x: x, y: y), radius: r, label: label))
        case .arrow(let fx, let fy, let tx, let ty, let label):
            controller.show(.arrow(from: CGPoint(x: fx, y: fy), to: CGPoint(x: tx, y: ty), label: label))
        case .caption(let text): controller.show(.caption(text: text))
        }
    }

    func clear() async { controller.clear() }

    func setState(_ s: HUDState) async {
        switch s {
        case .off, .standby: status = .standby
        case .listening: status = .listening
        case .thinking: status = .thinking
        case .speaking: status = .speaking
        case .acting: status = .acting
        }
        controller.setActiveGlow(s != .off && s != .standby)
        controller.setHUD(status, taskCount: taskCount)
        if s == .standby { onStandby?() }
    }

    func toast(_ text: String) async { controller.toast(String(text.prefix(120))) }

    func showTasks(_ tasks: [TaskSnapshot]) async {
        taskCount = tasks.count
        controller.setHUD(status, taskCount: taskCount)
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

/// Mic comes from the recorder's shared AudioCapture; playback through AVAudioEngine.
final class SpeakerAndMic: AudioIO, @unchecked Sendable {
    private let recorder: PreRollRecorder
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let lock = NSLock()
    private var format: AVAudioFormat?

    @MainActor init(recorder: PreRollRecorder) { self.recorder = recorder }

    func micStream() -> AsyncStream<Data> {
        AsyncStream { cont in
            let t = Task { @MainActor [recorder] in
                for await chunk in recorder.micStream() { cont.yield(chunk) }
                cont.finish()
            }
            cont.onTermination = { _ in t.cancel() }
        }
    }

    func play(_ pcm: Data, sampleRate: Int) {
        lock.withLock {
            if format?.sampleRate != Double(sampleRate) {
                engine.stop()
                if format != nil { engine.disconnectNodeOutput(player) } else { engine.attach(player) }
                let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false)!
                engine.connect(player, to: engine.mainMixerNode, format: f)
                format = f
                try? engine.start()
                player.play()
            }
            guard let f = format else { return }
            let n = pcm.count / 2
            guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(n)) else { return }
            buf.frameLength = AVAudioFrameCount(n)
            pcm.withUnsafeBytes { raw in
                let src = raw.bindMemory(to: Int16.self)
                let dst = buf.floatChannelData![0]
                for i in 0..<n { dst[i] = Float(Int16(littleEndian: src[i])) / 32768 }
            }
            if !engine.isRunning { try? engine.start(); player.play() }
            player.scheduleBuffer(buf)
        }
    }

    func flushPlayback() {
        lock.withLock {
            player.stop()
            if engine.isRunning { player.play() }
        }
    }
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

    init(leases: InputLeaseManager, gate: SafetyGate = SafetyGate()) {
        self.leases = leases
        self.gate = gate
        let box = self.box
        engine = CUAEngine(preflight: { d in
            guard case .allow = gate.check(d), let lease = box.get() else { return false }
            return await leases.isValid(lease)
        })
        func schema(_ name: String) -> String {
            let t = CUAToolSchema.tools.first { ($0["name"] as? String) == name }?["inputSchema"] ?? [:]
            return String(decoding: (try? JSONSerialization.data(withJSONObject: t)) ?? Data("{}".utf8), as: UTF8.self)
        }
        tools = [
            ToolSpec(name: "quick_state", description: "读取某个应用前台窗口的可交互元素（带 index 和 version）。用于快速定位要点击或指向的元素。",
                     parametersJSON: schema("get_app_state")),
            ToolSpec(name: "quick_act", description: "在一个应用里立即执行 1–5 步简单操作并本地校验（press/set_value 优先）。发送、删除、付款等需要确认的操作不要用这个，改用 delegate_task。",
                     parametersJSON: schema("act")),
        ]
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

    func perform(name: String, argumentsJSON: String) async -> String {
        let a = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] ?? [:]
        func out(_ text: String, _ error: Bool = false) -> String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: [error ? "error" : "result": text])) ?? Data(), as: UTF8.self)
        }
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
                defer { box.set(nil); Task { await leases.release(lease) } }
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

/// The only path that can approve a consequential step: a real click on a local system dialog.
@MainActor
final class AlertConfirmationUI: ConfirmationUI {
    func requestApproval(taskID: TaskID, prompt: String) async -> Bool {
        let alert = NSAlert()
        alert.messageText = "Updraft 需要你的确认"
        alert.informativeText = "后台任务 \(taskID)：\(prompt)"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "允许")
        alert.addButton(withTitle: "拒绝")
        alert.window.level = .floating
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}
