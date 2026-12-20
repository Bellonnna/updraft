import AppKit
import ApplicationServices

/// Use the actual running application's identity, not an untrusted bundle ID
/// supplied by a caller. A PID can be recycled before the idle timer fires.
public struct AXProcessIdentity: Sendable, Equatable {
    public let bundleID: String?
    public let bundleURL: URL?
    public let launchedAt: Date?

    public init(bundleID: String?, bundleURL: URL?, launchedAt: Date?) {
        self.bundleID = bundleID
        self.bundleURL = bundleURL
        self.launchedAt = launchedAt
    }
}

public protocol AXAttributeWriter: Sendable {
    func identity(pid: pid_t) -> AXProcessIdentity?
    /// nil indicates a write-only or absent flag. Transport failures must throw.
    func read(_ attribute: String, pid: pid_t) throws -> Bool?
    func write(_ attribute: String, value: Bool, pid: pid_t) throws
}

struct SystemAXAttributeWriter: AXAttributeWriter {
    func identity(pid: pid_t) -> AXProcessIdentity? {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return nil }
        return AXProcessIdentity(bundleID: app.bundleIdentifier, bundleURL: app.bundleURL, launchedAt: app.launchDate)
    }

    func read(_ attribute: String, pid: pid_t) throws -> Bool? {
        var result: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                                                  attribute as CFString, &result)
        if status == .attributeUnsupported || status == .noValue { return nil }
        guard status == .success, let value = result as? Bool else {
            throw CUAError.failure("读取 \(attribute) 失败 \(status.rawValue)")
        }
        return value
    }

    func write(_ attribute: String, value: Bool, pid: pid_t) throws {
        let status = AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), attribute as CFString,
                                                 value ? kCFBooleanTrue : kCFBooleanFalse)
        guard status == .success else { throw CUAError.failure("设置 \(attribute) 失败 \(status.rawValue)") }
    }
}

/// Owned exclusively by LiveAXBackend. Drop the assertion to undo successful writes.
final class AXEnablementAssertion {
    private static let browsers: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev",
        "com.microsoft.edgemac.Canary", "com.brave.Browser", "com.brave.Browser.beta",
        "com.brave.Browser.nightly", "company.thebrowser.Browser", "org.chromium.Chromium"
    ]

    let identity: AXProcessIdentity
    private let pid: pid_t
    private let writer: any AXAttributeWriter
    private var changed: [(String, Bool)] = []
    var warmupDeadline: ContinuousClock.Instant?
    var lastUse = ContinuousClock.now
    var timer: Task<Void, Never>?

    init(pid: pid_t, identity: AXProcessIdentity, writer: any AXAttributeWriter) {
        self.pid = pid
        self.identity = identity
        self.writer = writer
        let framework = identity.bundleURL?.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        let isBrowser = Self.browsers.contains(identity.bundleID ?? "")
        let isElectron = framework.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        guard isBrowser || isElectron else { return }
        // Electron honours AXManualAccessibility. AXEnhancedUserInterface is only for Chromium
        // browsers: in Electron apps it is known to break window animation/positioning.
        let attributes = isBrowser ? ["AXManualAccessibility", "AXEnhancedUserInterface"] : ["AXManualAccessibility"]

        // Read all before any write: enabling one can affect the other.
        var originals: [(String, Bool)] = []
        for name in attributes {
            do {
                // Some Electron builds only implement the setter. Disable it again on release.
                let original = try writer.read(name, pid: pid) ?? false
                originals.append((name, original))
            } catch { continue }
        }
        for (name, original) in originals where !original {
            do {
                try writer.write(name, value: true, pid: pid)
                changed.append((name, original))
            } catch { continue }
        }
        if !changed.isEmpty { warmupDeadline = .now + .milliseconds(600) }
    }

    deinit {
        timer?.cancel()
        guard !changed.isEmpty, writer.identity(pid: pid) == identity else { return }
        for (name, original) in changed.reversed() {
            try? writer.write(name, value: original, pid: pid)
        }
    }
}
