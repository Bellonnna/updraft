import AppKit
import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import IOKit.pwr_mgt
import UpdraftCore

/// Raw macOS reads used by `PresenceMonitor`, separated behind a protocol so tests can inject fakes.
public protocol PresenceProbe: Sendable {
    func hidIdleSeconds() -> Double
    func screenLocked() -> Bool
    func frontmost() -> (pid: pid_t, bundleID: String?)?
    func windowBounds(pid: pid_t) -> [CGRect]
    func displayBounds() -> [CGRect]
    func processesCapturingInput() -> [pid_t]?
    /// Processes holding a "keep the display awake" power assertion (video playback, presentations). nil if unknown.
    func displayAwakeHolders() -> [pid_t]?
    /// Executable path of a process (to attribute helper processes to their app bundle).
    func executablePath(pid: pid_t) -> String?
    /// Bundle path of an app process.
    func bundlePath(pid: pid_t) -> String?
}

public extension PresenceProbe {
    func displayAwakeHolders() -> [pid_t]? { nil }
    func executablePath(pid: pid_t) -> String? { nil }
    func bundlePath(pid: pid_t) -> String? { nil }
}

public struct LivePresenceProbe: PresenceProbe {
    private let frontPID: (@Sendable () -> pid_t?)?

    /// Processes without a main run loop (the MCP server) get a stale `NSWorkspace.frontmostApplication`;
    /// they pass a fresher lookup here.
    public init(frontPID: (@Sendable () -> pid_t?)? = nil) { self.frontPID = frontPID }

    /// Owner of the front-most ordinary on-screen window: the active app, even when its AX
    /// focus query fails (some apps return kAXErrorCannotComplete) and without a run loop.
    public static func frontWindowOwner(excluding own: pid_t = getpid()) -> pid_t? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in list {
            guard (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != own,
                  // Stage Manager strip thumbnails belong to WindowManager; agents and helpers aren't "the app".
                  NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular,
                  ((info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) > 0,
                  let b = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: b as CFDictionary),
                  rect.width >= 50, rect.height >= 50 else { continue }
            return pid
        }
        return nil
    }

    public func hidIdleSeconds() -> Double {
        let anyInput = CGEventType(rawValue: ~0)!
        let seconds = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInput)
        return seconds.isFinite && seconds >= 0 ? seconds : 0
    }

    public func screenLocked() -> Bool {
        SessionState.screenLocked
    }

    public func frontmost() -> (pid: pid_t, bundleID: String?)? {
        if let frontPID, let pid = frontPID() {
            return (pid: pid, bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
        }
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return (pid: app.processIdentifier, bundleID: app.bundleIdentifier)
    }

    public func windowBounds(pid: pid_t) -> [CGRect] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var rects: [CGRect] = []
        for info in infoList {
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }
            rects.append(rect)
        }
        return rects
    }

    public func displayBounds() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return []
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        var actual: UInt32 = 0
        guard CGGetActiveDisplayList(count, &displays, &actual) == .success else {
            return []
        }
        return displays.prefix(Int(actual)).map { CGDisplayBounds($0) }
    }

    public func processesCapturingInput() -> [pid_t]? {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        var listAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &listAddress, 0, nil, &dataSize) == noErr else {
            return nil
        }
        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.stride
        guard count > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(systemObject, &listAddress, 0, nil, &dataSize, &objects) == noErr else {
            return nil
        }
        let actualCount = Int(dataSize) / MemoryLayout<AudioObjectID>.stride

        var pidAddress = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var runningInputAddress = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var capturing: [pid_t] = []
        for objectID in objects.prefix(actualCount) {
            var isRunning: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(objectID, &runningInputAddress, 0, nil, &runningSize, &isRunning) == noErr,
                  isRunning != 0 else {
                continue
            }
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            if AudioObjectGetPropertyData(objectID, &pidAddress, 0, nil, &pidSize, &pid) == noErr, pid > 0 {
                capturing.append(pid)
            }
        }
        return capturing
    }

    public func displayAwakeHolders() -> [pid_t]? {
        var byProcess: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&byProcess) == kIOReturnSuccess,
              let dict = byProcess?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return nil }
        let displayTypes: Set<String> = ["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion"]
        return dict.compactMap { pid, assertions in
            assertions.contains { displayTypes.contains(($0["AssertType"] as? String) ?? "") } ? pid.int32Value : nil
        }
    }

    public func executablePath(pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        return n > 0 ? String(cString: buf) : nil
    }

    public func bundlePath(pid: pid_t) -> String? {
        NSRunningApplication(processIdentifier: pid)?.bundleURL?.path
    }
}

public final class PresenceMonitor: @unchecked Sendable {
    private let probe: any PresenceProbe
    private let ownPIDs: @Sendable () -> Set<pid_t>
    private let agentInput: AgentInputWindows?
    private let lock = NSLock()
    /// Last input we attribute to the user (not to our own posted events).
    private var lastUserInput: Date?
    /// Full-screen check is a window-list call: redo it only when the front app changes or every few seconds.
    private var fullscreenCache: (pid: pid_t, at: Date, value: Bool)?
    /// Display-awake check (power assertions): only once the user has been idle a while, at most every few seconds.
    private var displayAwakeCache: (pid: pid_t, at: Date, value: Bool)?

    private let fullscreenTTL: TimeInterval

    /// - Parameter fullscreenTTL: how long a full-screen answer is reused for the same front app.
    public init(probe: any PresenceProbe = LivePresenceProbe(),
                ownPIDs: @escaping @Sendable () -> Set<pid_t> = { [getpid()] },
                agentInput: AgentInputWindows? = nil, fullscreenTTL: TimeInterval = 5) {
        self.probe = probe
        self.ownPIDs = ownPIDs
        self.agentInput = agentInput
        self.fullscreenTTL = fullscreenTTL
    }

    public func sample(now: Date = Date()) -> PresenceSignals {
        let idleSeconds = userIdle(hid: probe.hidIdleSeconds(), now: now)
        let screenLocked = probe.screenLocked()
        let front = probe.frontmost()
        var frontIsFullscreen = false
        var keepsAwake = false
        if let front {
            frontIsFullscreen = cached(\.fullscreenCache, pid: front.pid, now: now, ttl: fullscreenTTL) {
                let windows = probe.windowBounds(pid: front.pid)
                return Self.isFullscreen(window: windows, displays: windows.isEmpty ? [] : probe.displayBounds())
            }
            if idleSeconds >= 60 {
                keepsAwake = cached(\.displayAwakeCache, pid: front.pid, now: now, ttl: 10) {
                    frontKeepsDisplayAwake(frontPID: front.pid)
                }
            }
        }
        let micInUseByOthers: Bool
        if let capturing = probe.processesCapturingInput(), !capturing.isEmpty {
            let own = ownPIDs()
            micInUseByOthers = capturing.contains { !own.contains($0) }
        } else {
            micInUseByOthers = false
        }
        return PresenceSignals(
            idleSeconds: idleSeconds,
            screenLocked: screenLocked,
            frontBundleID: front?.bundleID,
            frontIsFullscreen: frontIsFullscreen,
            micInUseByOthers: micInUseByOthers,
            frontKeepsDisplayAwake: keepsAwake
        )
    }

    /// Hardware idle time, except that input we posted ourselves (announced via `AgentInput`) doesn't count.
    private func userIdle(hid: Double, now: Date) -> Double {
        let lastInput = now.addingTimeInterval(-hid)
        return lock.withLock {
            if let agentInput, agentInput.covers(lastInput) {
                guard let user = lastUserInput else { return hid }   // no baseline yet: assume present
                return max(hid, now.timeIntervalSince(user))
            }
            lastUserInput = lastInput
            return hid
        }
    }

    private func cached(_ key: ReferenceWritableKeyPath<PresenceMonitor, (pid: pid_t, at: Date, value: Bool)?>,
                        pid: pid_t, now: Date, ttl: TimeInterval, compute: () -> Bool) -> Bool {
        if let c = lock.withLock({ self[keyPath: key] }), c.pid == pid, now.timeIntervalSince(c.at) < ttl { return c.value }
        let v = compute()
        lock.withLock { self[keyPath: key] = (pid, now, v) }
        return v
    }

    /// The front app (or one of its helper processes, e.g. a browser's GPU/utility process) keeps the display awake.
    /// Tools like `caffeinate` or Amphetamine are separate apps and don't count.
    private func frontKeepsDisplayAwake(frontPID: pid_t) -> Bool {
        guard let holders = probe.displayAwakeHolders(), !holders.isEmpty else { return false }
        if holders.contains(frontPID) { return true }
        guard let bundle = probe.bundlePath(pid: frontPID) else { return false }
        let prefix = bundle.hasSuffix("/") ? bundle : bundle + "/"
        return holders.contains { probe.executablePath(pid: $0)?.hasPrefix(prefix) == true }
    }

    /// True if any window rect covers any display rect within 2 pt on every edge.
    /// Tiny windows and menu-bar-height strips never count.
    public static func isFullscreen(window: [CGRect], displays: [CGRect]) -> Bool {
        guard !window.isEmpty, !displays.isEmpty else { return false }
        let tolerance: CGFloat = 2
        let minExtent: CGFloat = 100
        for rawDisplay in displays {
            guard !rawDisplay.isNull, !rawDisplay.isInfinite else { continue }
            let d = rawDisplay.standardized
            guard d.width >= minExtent, d.height >= minExtent else { continue }
            for rawWindow in window {
                guard !rawWindow.isNull, !rawWindow.isInfinite else { continue }
                let w = rawWindow.standardized
                guard w.width >= minExtent, w.height >= minExtent else { continue }
                if abs(w.minX - d.minX) <= tolerance &&
                   abs(w.minY - d.minY) <= tolerance &&
                   abs(w.maxX - d.maxX) <= tolerance &&
                   abs(w.maxY - d.maxY) <= tolerance {
                    return true
                }
            }
        }
        return false
    }

    /// - Parameter awayAfter: keep in sync with `Presence.Thresholds.awayAfter` so crossing it yields a sample.
    public func changes(every interval: Duration = .seconds(1), awayAfter: Double = 300) -> AsyncStream<PresenceSignals> {
        AsyncStream { continuation in
            let task = Task { [self] in
                let first = sample()
                continuation.yield(first)
                var lastKey = CoarseKey(first, awayAfter: awayAfter)
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: interval)
                    } catch {
                        break
                    }
                    if Task.isCancelled { break }
                    let next = sample()
                    let key = CoarseKey(next, awayAfter: awayAfter)
                    if key != lastKey {
                        lastKey = key
                        continuation.yield(next)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private enum IdleBucket: Equatable {
    case active // < 5 s
    case brief  // < 60 s
    case idle   // < 300 s
    case away   // >= 300 s

    init(seconds: Double, awayAfter: Double) {
        if seconds < 5 {
            self = .active
        } else if seconds < min(60, awayAfter) {
            self = .brief
        } else if seconds < awayAfter {
            self = .idle
        } else {
            self = .away
        }
    }
}

private struct CoarseKey: Equatable {
    let screenLocked: Bool
    let frontBundleID: String?
    let frontIsFullscreen: Bool
    let micInUseByOthers: Bool
    let keepsAwake: Bool
    let idleBucket: IdleBucket

    init(_ signals: PresenceSignals, awayAfter: Double) {
        self.screenLocked = signals.screenLocked
        self.frontBundleID = signals.frontBundleID
        self.frontIsFullscreen = signals.frontIsFullscreen
        self.micInUseByOthers = signals.micInUseByOthers
        self.keepsAwake = signals.frontKeepsDisplayAwake
        self.idleBucket = IdleBucket(seconds: signals.idleSeconds, awayAfter: awayAfter)
    }
}
