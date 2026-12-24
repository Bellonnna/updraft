import AVFAudio
import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

/// Records from one specific microphone with AVCaptureSession, leaving the system's default input untouched.
/// AVAudioEngine can't do this reliably: its input node first binds to the default input, so with a Bluetooth headset
/// as default the headset flips to the hands-free profile, and the resulting configuration change reverts any device
/// set on the node (measured with --audio-probe: the switch survives only some of the time).
final class SessionMicrophone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "updraft.audio.session-mic", qos: .userInteractive)
    private let receive: @Sendable (AVAudioPCMBuffer) -> Void
    private let format: AVAudioFormat
    private let first = DispatchSemaphore(value: 0)
    private var delivered = false

    /// Throws if the device is gone or can't be added to a session.
    init(_ device: MicrophoneChoice.Device, receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        guard let uid = MicrophoneChoice.uid(of: device.id), let capture = AVCaptureDevice(uniqueID: uid)
        else { throw MicrophoneChoice.SwitchFailed(detail: "找不到设备 \(device.name)") }
        let rate = MicrophoneChoice.sampleRate(of: device.id) ?? 48_000
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)
        else { throw AudioCaptureError.format }
        self.format = format
        self.receive = receive
        super.init()
        let input = try AVCaptureDeviceInput(device: capture)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: true,
            AVLinearPCMIsBigEndianKey: false,
        ]
        output.setSampleBufferDelegate(self, queue: queue)
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output)
        else { throw MicrophoneChoice.SwitchFailed(detail: "无法打开 \(device.name)") }
        session.addInput(input)
        session.addOutput(output)
        session.commitConfiguration()
    }

    var sampleRate: Double { format.sampleRate }

    /// Starts and waits for the first buffer, so a silent failure falls back instead of recording nothing.
    func start(timeout: TimeInterval) throws {
        session.startRunning()
        guard first.wait(timeout: .now() + timeout) == .success else {
            stop()
            throw MicrophoneChoice.SwitchFailed(detail: "\(Int(timeout * 1000))ms 内没有收到声音")
        }
    }

    func stop() {
        if session.isRunning { session.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        pcm.frameLength = AVAudioFrameCount(frames)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames),
                                                           into: pcm.mutableAudioBufferList) == noErr else { return }
        if !delivered { delivered = true; first.signal() }
        receive(pcm)
    }
}
