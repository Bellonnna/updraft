import Foundation
import Capture
import Realtime

/// `Updraft.app --args --echo-test`: plays one phrase through the shared engine with voice processing off, then on,
/// recording the mic meanwhile. Reports how much of the assistant's own voice reaches the mic (dB) and whether the
/// cascade's barge-in threshold would fire. Output: ~/Library/Logs/Updraft/echo-test.log.
enum EchoTest {
    static func run() async {
        let log = AppLog(name: "echo-test", truncate: true)
        let phrase = "这是一段回声测试，助手说话的声音不应该被当成用户插话。"
        var pcm = Data(), rate = 22050
        let tts = AppleTextToSpeech()
        for await chunk in tts.synthesize(phrase) { pcm.append(chunk.pcm); rate = chunk.sampleRate }
        withExtendedLifetime(tts) {}
        let seconds = Double(pcm.count / 2) / Double(rate)
        log.write(String(format: "测试语音 %.1f 秒", seconds))
        var results: [(Bool, Double, Double, Double)] = []
        for vp in [false, true] {
            let cap = AudioCapture(voiceProcessing: vp)
            let rec = Recorder()
            do { try cap.start(active: true, onAudio: { rec.add($0) }) } catch {
                log.write("回声消除=\(vp)：启动失败 \(error)"); continue
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)          // settle + room noise
            let noiseRMS = rec.rms(lastSeconds: 1.0)
            rec.reset()
            cap.play(pcm, sampleRate: rate)
            try? await Task.sleep(nanoseconds: UInt64((seconds + 0.6) * 1e9))
            let echoRMS = rec.rms(lastSeconds: seconds)
            let peak = rec.peakFrameRMS()
            cap.stop()
            log.write(String(format: "回声消除=%@%@：底噪 RMS %.0f，播放时 RMS %.0f（峰值帧 %.0f），比底噪高 %.1f dB",
                             vp ? "开" : "关", vp ? (cap.voiceProcessingError.map { "（失败：\($0)）" } ?? "") : "",
                             noiseRMS, echoRMS, peak, 20 * log10(max(echoRMS, 1) / max(noiseRMS, 1))))
            results.append((vp, noiseRMS, echoRMS, peak))
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if results.count == 2 {
            let off = results[0], on = results[1]
            log.write(String(format: "回声消除把助手自己的声音压低了 %.1f dB", 20 * log10(max(off.2, 1) / max(on.2, 1))))
            // Cascade barge-in: frame RMS above max(minSpeechRMS, 2.5×noise)×1.8 for 160 ms.
            for r in results {
                let threshold = max(EnergyVAD().minSpeechRMS, r.1 * 2.5) * EnergyVAD().bargeInFactor
                log.write(String(format: "回声消除=%@：峰值帧 %.0f，插话阈值约 %.0f → %@", r.0 ? "开" : "关", r.3, threshold,
                                 r.3 > threshold ? "可能被自己打断" : "不会误触发"))
            }
        }
        log.write("结束")
    }

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [Int16] = []
        func add(_ d: Data) { d.withUnsafeBytes { raw in lock.withLock { samples.append(contentsOf: raw.bindMemory(to: Int16.self)) } } }
        func reset() { lock.withLock { samples.removeAll() } }
        func rms(lastSeconds: Double) -> Double {
            lock.withLock {
                let n = min(samples.count, Int(lastSeconds * 16000))
                guard n > 0 else { return 0 }
                let s = samples.suffix(n).reduce(0.0) { $0 + Double($1) * Double($1) }
                return (s / Double(n)).squareRoot()
            }
        }
        /// Loudest 20 ms frame.
        func peakFrameRMS() -> Double {
            lock.withLock {
                stride(from: 0, to: max(0, samples.count - 320), by: 320).map { i in
                    (samples[i..<i + 320].reduce(0.0) { $0 + Double($1) * Double($1) } / 320).squareRoot()
                }.max() ?? 0
            }
        }
    }
}
