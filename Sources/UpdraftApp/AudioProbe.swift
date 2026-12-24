import AVFAudio
import AVFoundation
import Capture
import Foundation

/// Which audio graphs can start on this machine right now (voice processing on/off, with/without a player).
/// Runs inside the app process (which holds the microphone permission): `Updraft.app --args --audio-probe`.
/// Output goes to ~/Library/Logs/Updraft/audio-probe.log.
enum AudioProbe {
    static func run() {
        let log = AppLog(name: "audio-probe", truncate: true)
        func print(_ s: String) {
            log.write(s)
            FileHandle.standardError.write(Data((s + "\n").utf8))
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            print("未获麦克风授权，跳过静音探测")
            return
        }
        MicrophoneProbe.run(print)
        let devices = AVAudioEngine()
        let hw = devices.outputNode.outputFormat(forBus: 0), mic = devices.inputNode.outputFormat(forBus: 0)
        print("输出设备 \(hw.sampleRate) Hz × \(hw.channelCount)，麦克风 \(mic.sampleRate) Hz × \(mic.channelCount)")
        func attempt(vp: Bool, player: Bool, route: VoiceProcessingRoute? = nil) throws {
            let e = AVAudioEngine()
            let input = e.inputNode
            let label = "回声消除=\(vp) 播放=\(player) 接线=\(route?.rawValue ?? "baseline")"
            var tapped = false
            defer {
                if tapped { input.removeTap(onBus: 0) }
                e.stop()
            }
            do {
                var playerFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
                if let route {
                    playerFormat = try route.configure(e, input: input)
                } else if vp { try input.setVoiceProcessingEnabled(true) }
                if player {
                    let p = AVAudioPlayerNode()
                    e.attach(p)
                    e.connect(p, to: e.mainMixerNode, format: playerFormat)
                }
                let f = input.outputFormat(forBus: 0)
                guard f.sampleRate > 0, f.channelCount > 0, f.commonFormat == .pcmFormatFloat32 else {
                    throw AudioCaptureError.format
                }
                input.installTap(onBus: 0, bufferSize: 1024, format: f) { _, _ in }
                tapped = true
                try e.start()
                let o = e.outputNode.outputFormat(forBus: 0)
                guard !player || (o.sampleRate > 0 && o.channelCount > 0),
                      !vp || input.isVoiceProcessingEnabled else { throw AudioCaptureError.format }
                let playback = player ? "，播放器 \(playerFormat.sampleRate)/\(playerFormat.channelCount)" : ""
                print("\(label)：成功，输入 \(f.sampleRate)/\(f.channelCount)，输出 \(o.sampleRate)/\(o.channelCount)\(playback)")
            } catch {
                print("\(label)：失败 \(error)；输入 \(input.outputFormat(forBus: 0).sampleRate)，输出 \(e.outputNode.outputFormat(forBus: 0).sampleRate)")
                throw error
            }
        }
        for (vp, player) in [(false, false), (false, true), (true, false), (true, true)] {
            try? attempt(vp: vp, player: player)
        }
        do {
            try VoiceProcessingRoute.firstWorking { route in
                try attempt(vp: true, player: true, route: route)
            }
        } catch { print("VP 接线全部失败，采集将回退到普通输入") }
    }
}
