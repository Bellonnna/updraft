import AVFAudio
import CoreAudio
import Foundation

/// Diagnostics for `--audio-probe`: with a Bluetooth headset as default input, does recording from the Mac's
/// microphone work, and does it leave the headset alone (still in its high-quality profile, its mic idle)?
public enum MicrophoneProbe {
    public static func run(_ print: (String) -> Void) {
        guard let mic = MicrophoneChoice.preferredInput(), let headset = MicrophoneChoice.defaultInput() else {
            print("换麦克风探测：默认输入不是蓝牙耳机（\(MicrophoneChoice.describe())），跳过")
            return
        }
        func headsetState() -> String {
            let rate = MicrophoneChoice.sampleRate(of: headset.id).map { "\(Int($0))Hz" } ?? "?"
            return "耳机输入 \(rate) 运行=\(MicrophoneChoice.isRunning(headset.id))"
        }
        print("换麦克风探测：目标 \(mic.name)，\(headsetState())")
        for round in 1...2 {
            let count = Counter()
            let t0 = Date()
            do {
                let session = try SessionMicrophone(mic) { _ in count.bump() }
                try session.start(timeout: 1.2)
                let took = Int(Date().timeIntervalSince(t0) * 1000)
                Thread.sleep(forTimeInterval: 2)
                print("  第\(round)次：首包 \(took)ms，2s 收到 \(count.value) 包 @\(Int(session.sampleRate))Hz，"
                      + "Mac 麦克风运行=\(MicrophoneChoice.isRunning(mic.id))，\(headsetState())")
                session.stop()
            } catch {
                print("  第\(round)次：失败 \(error)")
            }
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }
}
