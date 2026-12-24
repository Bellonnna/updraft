import AVFAudio
import CoreAudio
import Foundation
import Synchronization

/// Which microphone to record from. Opening a Bluetooth headset's microphone switches the headset from A2DP to the
/// hands-free profile: every app's audio drops to call quality for as long as the mic stays open — and Updraft keeps
/// it open in standby. So when the default input is a Bluetooth headset, record from the Mac's own microphone
/// (or a USB one) and keep the headset for playback only.
public enum MicrophoneChoice {
    /// On by default. Off: always use the system's default input.
    public static let key = "avoidBluetoothMic"
    public static var avoidsBluetooth: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    struct Device: Equatable {
        let id: AudioDeviceID
        let name: String
        let transport: UInt32
        let inputs: Int
        var bluetooth: Bool {
            transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
        }
    }

    /// Pure policy (tested): nil keeps the default input.
    static func pick(default current: Device?, among devices: [Device], avoidBluetooth: Bool) -> Device? {
        guard avoidBluetooth, let current, current.bluetooth else { return nil }
        let candidates = devices.filter { $0.inputs > 0 && !$0.bluetooth && $0.id != current.id }
        return candidates.first { $0.transport == kAudioDeviceTransportTypeBuiltIn }
            ?? candidates.first { $0.transport == kAudioDeviceTransportTypeUSB }
    }

    /// The device to force on the capture engine, if not the default.
    static func preferredInput() -> Device? {
        pick(default: defaultInput(), among: allDevices(), avoidBluetooth: avoidsBluetooth)
    }

    struct SwitchFailed: Error, CustomStringConvertible {
        let detail: String
        var description: String { detail }
    }

    private static let failure = Mutex<String?>(nil)
    /// The last switch attempt's error (nil once one succeeds), for `describe()`.
    static func noteFailure(_ error: String?) { failure.withLock { $0 = error } }

    /// For logs: which mic is used and why.
    public static func describe() -> String {
        let current = defaultInput()
        if let chosen = preferredInput() {
            if let error = failure.withLock({ $0 }) {
                return "\(current?.name ?? "系统默认")（换到 \(chosen.name) 失败，退回默认：\(error)）"
            }
            return "\(chosen.name)（避开蓝牙耳机 \(current?.name ?? "") 的麦克风）"
        }
        return current?.name ?? "系统默认"
    }

    /// CoreAudio's device UID, which is also AVCaptureDevice's `uniqueID` for audio devices.
    static func uid(of id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &uid) == noErr else { return nil }
        return uid?.takeRetainedValue() as String?
    }

    static func isRunning(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var running = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &running) == noErr && running != 0
    }

    static func sampleRate(of id: AudioDeviceID) -> Double? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &rate) == noErr, rate > 0 else { return nil }
        return rate
    }

    // MARK: CoreAudio

    static func defaultInput() -> Device? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr, id != 0
        else { return nil }
        return device(id)
    }

    static func allDevices() -> [Device] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap(device)
    }

    private static func device(_ id: AudioDeviceID) -> Device? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let label = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr
            ? (name?.takeRetainedValue() as String? ?? "") : ""
        var transport = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        addr.mSelector = kAudioDevicePropertyTransportType
        _ = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &transport)
        return Device(id: id, name: label, transport: transport, inputs: inputChannels(id))
    }

    private static func inputChannels(_ id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                              mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    // MARK: Changes

    /// Calls `onChange` (on the main queue, debounced) when the default input or output device changes:
    /// headphones connected or removed, a call app switching devices. Returns a token; drop it to stop listening.
    public static func observeDefaultDevices(_ onChange: @escaping @MainActor () -> Void) -> AnyObject {
        DeviceObserver(onChange)
    }

    private final class DeviceObserver: @unchecked Sendable {
        private var pending: DispatchWorkItem?
        private let block: AudioObjectPropertyListenerBlock
        private let selectors = [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice]

        init(_ onChange: @escaping @MainActor () -> Void) {
            var fire: (() -> Void)!
            block = { _, _ in fire() }
            fire = { [weak self] in
                guard let self else { return }
                self.pending?.cancel()
                let work = DispatchWorkItem { MainActor.assumeIsolated { onChange() } }
                self.pending = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
            }
            for selector in selectors {
                var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                      mElement: kAudioObjectPropertyElementMain)
                AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, block)
            }
        }

        deinit {
            for selector in selectors {
                var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                      mElement: kAudioObjectPropertyElementMain)
                AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, block)
            }
        }
    }
}
