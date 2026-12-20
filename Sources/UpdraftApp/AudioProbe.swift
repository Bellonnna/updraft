import AVFAudio
import Foundation

/// Which audio graphs can start on this machine right now (voice processing on/off, with/without a player).
/// Runs inside the app process (which holds the microphone permission): `Updraft.app --args --audio-probe`.
/// Output goes to ~/Library/Logs/Updraft/audio-probe.log.
enum AudioProbe {
    static func run() {
        let log = AppLog(name: "audio-probe", truncate: true)
        func print(_ s: String) { log.write(s) }
        let devices = AVAudioEngine()
        let hw = devices.outputNode.outputFormat(forBus: 0), mic = devices.inputNode.outputFormat(forBus: 0)
        print("输出设备 \(hw.sampleRate) Hz × \(hw.channelCount)，麦克风 \(mic.sampleRate) Hz × \(mic.channelCount)")
        for (vp, player) in [(false, false), (false, true), (true, false), (true, true)] {
            let e = AVAudioEngine()
            let input = e.inputNode
            do {
                if vp { try input.setVoiceProcessingEnabled(true) }
                if player {
                    let p = AVAudioPlayerNode()
                    e.attach(p)
                    e.connect(p, to: e.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!)
                }
                let f = input.outputFormat(forBus: 0)
                input.installTap(onBus: 0, bufferSize: 1024, format: f) { _, _ in }
                try e.start()
                let o = e.outputNode.outputFormat(forBus: 0)
                print("回声消除=\(vp) 播放=\(player)：成功，输入 \(f.sampleRate)/\(f.channelCount)，输出 \(o.sampleRate)/\(o.channelCount)")
                e.stop()
            } catch {
                print("回声消除=\(vp) 播放=\(player)：失败 \(error)；输入 \(input.outputFormat(forBus: 0).sampleRate)，输出 \(e.outputNode.outputFormat(forBus: 0).sampleRate)")
            }
            input.removeTap(onBus: 0)
        }
    }
}
