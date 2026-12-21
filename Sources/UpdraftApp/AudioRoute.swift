import CoreAudio
import Foundation

/// Echo-cancellation setting. Measured on a MacBook Air (12-21): voice processing cuts the assistant's own voice by
/// 25–29 dB on the built-in speakers, and without it the assistant barges in on itself at volume 50. With headphones
/// there is no echo to cancel and Bluetooth headsets may drop to call quality, so `auto` turns it on for speakers only.
enum EchoMode: String, CaseIterable {
    case auto, on, off

    static let key = "echoCancellationMode"

    static var current: EchoMode {
        get {
            if let raw = UserDefaults.standard.string(forKey: key), let m = EchoMode(rawValue: raw) { return m }
            // Migrate the old on/off toggle: an explicit "on" stays on, everything else becomes auto.
            return UserDefaults.standard.bool(forKey: "echoCancellation") ? .on : .auto
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }

    var title: String {
        switch self {
        case .auto: "自动（外放时开启）"
        case .on: "始终开启"
        case .off: "关闭"
        }
    }

    /// Whether voice processing should be used for the current output route.
    var resolved: Bool {
        switch self {
        case .on: true
        case .off: false
        case .auto: AudioRoute.outputIsBuiltInSpeaker()
        }
    }
}

enum AudioRoute {
    /// True when the default output is the Mac's own speaker (not the headphone jack, AirPods, a display, …).
    static func outputIsBuiltInSpeaker() -> Bool {
        guard let device = defaultOutputDevice() else { return false }
        guard uint32(device, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal) == kAudioDeviceTransportTypeBuiltIn
        else { return false }
        // Built-in output exposes a data source: 'ispk' = internal speaker, 'hdpn' = headphones on the jack.
        guard let source = uint32(device, kAudioDevicePropertyDataSource, kAudioDevicePropertyScopeOutput) else { return true }
        return source == fourCC("ispk")
    }

    /// Short description for logs and the menu.
    static func outputDescription() -> String {
        guard let device = defaultOutputDevice() else { return "无输出设备" }
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        let ok = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &name) == noErr
        let label = ok ? (name?.takeRetainedValue() as String? ?? "输出设备") : "输出设备"
        return outputIsBuiltInSpeaker() ? "\(label)（外放）" : label
    }

    private static func defaultOutputDevice() -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr, id != 0
        else { return nil }
        return id
    }

    private static func uint32(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector,
                               _ scope: AudioObjectPropertyScope) -> UInt32? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &addr) else { return nil }
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
}
