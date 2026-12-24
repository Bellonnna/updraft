import Foundation
import Security
import Carbon.HIToolbox

/// Tiny Keychain wrapper (generic passwords under service "Updraft").
///
/// Reads and writes go through /usr/bin/security first. Updraft is signed with a local self-signed identity (no Team
/// ID), so the Keychain tells builds apart by their code hash: every rebuild lost the "Always Allow" and asked for the
/// login password again. /usr/bin/security is the same binary across rebuilds, so items it can read stay silent.
/// The Security framework stays as the fallback (items only this app may read).
enum Keychain {
    static let service = "Updraft"
    static let tool = "/usr/bin/security"

    static func get(_ account: String) -> String? {
        if let v = viaTool(["find-generic-password", "-s", service, "-a", account, "-w"]), !v.isEmpty { return v }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    @discardableResult
    static func set(_ account: String, _ value: String) -> Bool {
        // Interactive mode reads the command from stdin, so the secret never shows up in a process list.
        func quoted(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let command = "add-generic-password -U -s \(quoted(service)) -a \(quoted(account)) -w \(quoted(value))\n"
        if viaTool(["-i"], stdin: command) != nil, get(account) == value { return true }
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var add = base; add[kSecValueData as String] = Data(value.utf8)
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    /// Runs /usr/bin/security; its stdout (trimmed) on success, nil on failure. Bounded at 5 s: if the tool ever
    /// asks for access, a dialog nobody answers must not hang the caller.
    private static func viaTool(_ args: [String], stdin: String? = nil) -> String? {
        guard FileManager.default.isExecutableFile(atPath: tool) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe(), input = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = stdin == nil ? FileHandle.nullDevice : input
        do { try p.run() } catch { return nil }
        if let stdin {
            input.fileHandleForWriting.write(Data(stdin.utf8))
            try? input.fileHandleForWriting.close()
        }
        let deadline = Date().addingTimeInterval(5)
        while p.isRunning, Date() < deadline { usleep(10_000) }
        if p.isRunning { p.terminate(); return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        guard p.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .newlines)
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

