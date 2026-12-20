import Foundation
import Realtime
import Speech
import UpdraftCore

/// updraft-demo cascade-smoke [model] — end-to-end check of the cascade voice path with no human:
/// system TTS speaks a request, that audio goes in as the "microphone", and we time each stage
/// (end of speech → transcript → first model text / tool call → first audio out).
/// Run through the app (`Updraft --exec updraft-demo cascade-smoke`) so speech-recognition TCC applies.
enum CascadeSmoke {
    static func run(_ args: [String]) async {
        let model = args.first ?? "gpt-6-luna"
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            _ = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
        }
        let stt = AppleSpeechToText()
        print("语音识别权限=\(SFSpeechRecognizer.authorizationStatus().rawValue)（3=已授权） 本机模型=\(stt.isOnDevice)")
        let voice = AppleTextToSpeech()
        print("朗读声音：\(voice.voiceName)  模型：\(model)")

        let tool = ToolSpec(name: "overlay_point", description: "在屏幕上用箭头指向一个控件，label 写控件名",
                            parametersJSON: #"{"type":"object","properties":{"label":{"type":"string"}},"required":["label"]}"#)
        let provider = CascadeProvider(brain: CodexSubscriptionBrain(config: .init(model: model)), stt: stt, tts: AppleTextToSpeech())
        let t0 = Date()
        do { try await provider.connect(RealtimeSessionConfig(instructions: "你是 Updraft，Mac 上的语音助手。", tools: [tool])) } catch {
            print("连接失败：\(error)"); return
        }
        print(String(format: "连接（启动 app-server + 开线程）%.0f ms", Date().timeIntervalSince(t0) * 1000))

        // The last default phrase is addressed to someone else: the assistant should stay silent.
        let utterances = args.count > 1 ? Array(args.dropFirst())
            : ["你好，你是谁？", "帮我在屏幕上指一下保存按钮", "老王，明天下午三点的会你记得带电脑啊"]
        for utterance in utterances {
            let speech = await render(utterance, with: voice)
            let marks = Marks()
            let listener = Task {
                for await e in provider.events {
                    switch e {
                    case .userTranscript(let t, true): marks.hit("识别完成「\(t)」")
                    case .assistantTranscript(_, false): marks.hit("模型首字")
                    case .toolCall(let id, let name, let args):
                        marks.hit("工具调用 \(name) \(args)")
                        await provider.sendToolResult(callID: id, outputJSON: #"{"ok":true,"shown":"已指出"}"#)
                    case .audioOut: marks.hit("开始出声")
                    case .assistantTranscript(let t, true): marks.hit("回答「\(t)」")
                    case .assistantTurnDone: marks.hit("本轮结束"); return
                    case .error(let e): marks.hit("错误 \(e)")
                    default: break
                    }
                }
            }
            // 300 ms room tone, the speech at real-time pace, then 1.5 s of silence.
            let silence = Data(count: 32 * 20)
            for _ in 0..<15 { provider.sendAudio(silence); try? await Task.sleep(nanoseconds: 20_000_000) }
            var i = 0
            while i < speech.count {
                provider.sendAudio(speech.subdata(in: i..<min(i + 640, speech.count)))
                i += 640
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            marks.start()
            for _ in 0..<75 { provider.sendAudio(silence); try? await Task.sleep(nanoseconds: 20_000_000) }
            _ = await withTaskGroup(of: Void.self) { g in
                g.addTask { await listener.value }
                g.addTask { try? await Task.sleep(nanoseconds: 30_000_000_000); listener.cancel() }
                await g.next(); g.cancelAll()
            }
            print("\n用户说：\(utterance)（以说完为 0 点）")
            marks.print()
        }
        await provider.close()
    }

    /// TTS → 16 kHz PCM16 (linear resample).
    static func render(_ text: String, with tts: AppleTextToSpeech) async -> Data {
        var samples: [Int16] = []
        var rate = 22050
        for await chunk in tts.synthesize(text) {
            rate = chunk.sampleRate
            chunk.pcm.withUnsafeBytes { samples.append(contentsOf: $0.bindMemory(to: Int16.self)) }
        }
        let ratio = Double(rate) / 16000
        let n = Int(Double(samples.count) / ratio)
        var out = Data(count: n * 2)
        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            for i in 0..<n {
                let x = Double(i) * ratio, j = Int(x), f = x - Double(j)
                let a = Double(samples[min(j, samples.count - 1)]), b = Double(samples[min(j + 1, samples.count - 1)])
                dst[i] = Int16(a + (b - a) * f)
            }
        }
        return out
    }
}

private final class Marks: @unchecked Sendable {
    private let lock = NSLock()
    private var zero: Date?
    private var items: [(String, Date)] = []
    private var seen: Set<String> = []
    func start() { lock.withLock { zero = Date() } }
    func hit(_ s: String) {
        let key = String(s.prefix(4))
        lock.withLock {
            guard !seen.contains(key) || s.hasPrefix("工具") || s.hasPrefix("错误") else { return }
            seen.insert(key); items.append((s, Date()))
        }
    }
    func print() {
        lock.withLock {
            for (s, d) in items {
                let ms = zero.map { d.timeIntervalSince($0) * 1000 } ?? .nan
                Swift.print(String(format: "  %+6.0f ms  %@", ms, s))
            }
        }
    }
}
