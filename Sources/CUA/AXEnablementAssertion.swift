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

/// Owned exclusively by LiveAXBackend. A failing setter can still mutate Chrome.
final class AXEnablementAssertion {
    private static let knownWebApps: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev",
        "com.microsoft.edgemac.Canary", "com.brave.Browser", "com.brave.Browser.beta",
        "com.brave.Browser.nightly", "company.thebrowser.Browser", "org.chromium.Chromium",
        "com.todesktop.230313mzl4w4u92" // Cursor, even if the framework directory is inaccessible.
    ]

    let identity: AXProcessIdentity
    private let pid: pid_t
    private let writer: any AXAttributeWriter
    private enum Stage { case plain, manual, enhanced }
    private var stage = Stage.plain
    private static let manual = "AXManualAccessibility"
    private static let enhanced = "AXEnhancedUserInterface"
    private struct Original {
        let value: Bool?
        var accepted = false
    }
    private var originals: [String: Original] = [:]
    let webProcess: Bool
    private let flagWarmup: Duration
    private(set) var warmupDeadline: ContinuousClock.Instant?
    private(set) var waitingForForegroundPage = false
    var lastUse = ContinuousClock.now
    var timer: Task<Void, Never>?

    init(pid: pid_t, identity: AXProcessIdentity, writer: any AXAttributeWriter,
         warmup: Duration = .milliseconds(600)) {
        self.pid = pid
        self.identity = identity
        self.writer = writer
        flagWarmup = min(warmup, .milliseconds(250))
        let framework = identity.bundleURL?.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        let isElectron = framework.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        webProcess = isElectron || Self.knownWebApps.contains(identity.bundleID ?? "")
        if webProcess { warmupDeadline = .now + min(warmup, .milliseconds(600)) }
    }

    private func enable(_ name: String) {
        guard let original = originals[name], original.value != true else { return }
        do {
            try writer.write(name, value: true, pid: pid)
            originals[name]?.accepted = true
        } catch {
            // -25208 doesn't imply that the flag stayed unchanged. Keep the
            // original even on an unchanged read-back: the setter may be delayed.
            originals[name]?.accepted = (try? writer.read(name, pid: pid)) == true
        }
    }

    func finishWarmup(webAreaMissing: Bool, foregroundDeadline: ContinuousClock.Instant? = nil) {
        warmupDeadline = nil
        waitingForForegroundPage = false
        guard webProcess, webAreaMissing, writer.identity(pid: pid) == identity else { return }
        switch stage {
        case .plain:
            // Snapshot both flags before either write, in case enabling Manual
            // changes Enhanced too. Never write after a failed initial read.
            for name in [Self.manual, Self.enhanced] {
                do { originals[name] = Original(value: try writer.read(name, pid: pid)) }
                catch { continue }
            }
            stage = .manual
            enable(Self.manual)
        case .manual:
            // As in freefall's SecureFieldMask, prefer Manual. Enhanced can
            // change window movement and animation, so reserve it for last.
            stage = .enhanced
            if (try? writer.read(Self.enhanced, pid: pid)) != true {
                enable(Self.enhanced)
            }
            // Chromium can publish the web tree well after the flags take
            // effect. Share a single first-read deadline across concurrent readers.
            if let foregroundDeadline {
                waitingForForegroundPage = true
                warmupDeadline = foregroundDeadline
                return
            }
        case .enhanced:
            return
        }
        warmupDeadline = .now + flagWarmup
    }

    deinit {
        timer?.cancel()
        for name in [Self.manual, Self.enhanced] {
            guard let original = originals[name], writer.identity(pid: pid) == identity else { continue }
            let before = original.value ?? false
            if let now = try? writer.read(name, pid: pid) {
                guard now != before else { continue }
            } else if !original.accepted && original.value == nil {
                // Unsupported on both reads and no successful write.
                continue
            }
            // Setter-only implementations have no readable original. Undo
            // a successful enable by disabling, as in the previous behaviour.
            try? writer.write(name, value: before, pid: pid)
        }
    }
}
