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

/// Single-shot GUI actions the realtime model may run directly. Every write goes through
/// SafetyGate + the input lease; anything needing confirmation is refused here and should be delegated.
final class CUAQuickActions: QuickActions, @unchecked Sendable {
    private let engine: CUAEngine
    let tools: [ToolSpec]

    init(leases: InputLeaseManager, gate: SafetyGate = SafetyGate()) {
        engine = CUAEngine(preflight: { d in
            guard case .allow = gate.check(d) else { return false }
            guard let lease = await leases.acquire(.quickPath) else { return false }
            await leases.release(lease)
            return true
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

    func perform(name: String, argumentsJSON: String) async -> String {
        let a = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] ?? [:]
        func out(_ text: String, _ error: Bool = false) -> String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: [error ? "error" : "result": text])) ?? Data(), as: UTF8.self)
        }
        guard AXIsProcessTrusted() else { return out("没有辅助功能权限，无法操作界面", true) }
        guard let app = a["app"] as? String else { return out("缺少 app", true) }
        do {
            switch name {
            case "quick_state":
                let s = try await engine.state(of: CUAToolSchema.app(app), maxElements: (a["max_elements"] as? NSNumber)?.intValue ?? 200)
                return out("version=\(s.stateVersion)\n" + engine.describe(s))
            case "quick_act":
                let steps = try CUAToolSchema.steps(a["steps"])
                let r = await engine.act(Array(steps.prefix(5)), in: CUAToolSchema.app(app))
                return out(CUAToolSchema.reportText(r, total: min(5, steps.count)), r.failedIndex != nil)
            default:
                return out("未知工具 \(name)", true)
            }
        } catch {
            return out("\(error)", true)
        }
    }
}
