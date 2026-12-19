import Foundation
import Security
import Carbon.HIToolbox

/// Tiny Keychain wrapper (generic passwords under service "Updraft").
enum Keychain {
    static let service = "Updraft"

    static func get(_ account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    @discardableResult
    static func set(_ account: String, _ value: String) -> Bool {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var add = base; add[kSecValueData as String] = Data(value.utf8)
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    /// Keychain first, then environment (e.g. MOSS_API_KEY) for development.
    static func secret(_ account: String, env: String) -> String? {
        if let k = get(account), !k.isEmpty { return k }
        if let e = ProcessInfo.processInfo.environment[env], !e.isEmpty { return e }
        return nil
    }
}

/// Global hotkey via Carbon (no Accessibility permission needed).
@MainActor
final class HotKey {
    nonisolated(unsafe) private static var handlers: [UInt32: () -> Void] = [:]
    nonisolated(unsafe) private static var installed = false
    nonisolated(unsafe) private var ref: EventHotKeyRef?

    init?(keyCode: Int, modifiers: Int, id: UInt32, action: @escaping () -> Void) {
        Self.installHandlerOnce()
        let hkID = EventHotKeyID(signature: OSType(0x5550_4446), id: id) // 'UPDF'
        guard RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), hkID, GetApplicationEventTarget(), 0, &ref) == noErr else {
            return nil
        }
        Self.handlers[id] = action
    }

    private static func installHandlerOnce() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            DispatchQueue.main.async { HotKey.handlers[id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }

    deinit { if let ref { UnregisterEventHotKey(ref) } }
}
