import AppKit
import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import UpdraftCore

/// Raw macOS reads used by `PresenceMonitor`, separated behind a protocol so tests can inject fakes.
public protocol PresenceProbe: Sendable {
    func hidIdleSeconds() -> Double
    func screenLocked() -> Bool
    func frontmost() -> (pid: pid_t, bundleID: String?)?
    func windowBounds(pid: pid_t) -> [CGRect]
    func displayBounds() -> [CGRect]
    func processesCapturingInput() -> [pid_t]?
}

public struct LivePresenceProbe: PresenceProbe {
    public init() {}

    public func hidIdleSeconds() -> Double {
        let anyInput = CGEventType(rawValue: ~0)!
        let seconds = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInput)
        return seconds.isFinite && seconds >= 0 ? seconds : 0
    }

    public func screenLocked() -> Bool {
        SessionState.screenLocked
    }

    public func frontmost() -> (pid: pid_t, bundleID: String?)? {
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
}

public final class PresenceMonitor: Sendable {
    private let probe: any PresenceProbe
    private let ownPIDs: @Sendable () -> Set<pid_t>

    public init(probe: any PresenceProbe = LivePresenceProbe(),
                ownPIDs: @escaping @Sendable () -> Set<pid_t> = { [getpid()] }) {
        self.probe = probe
        self.ownPIDs = ownPIDs
    }

    public func sample() -> PresenceSignals {
        let idleSeconds = probe.hidIdleSeconds()
        let screenLocked = probe.screenLocked()
        let front = probe.frontmost()
        let frontIsFullscreen: Bool
        if let front {
            let windows = probe.windowBounds(pid: front.pid)
            let displays = windows.isEmpty ? [] : probe.displayBounds()
            frontIsFullscreen = Self.isFullscreen(window: windows, displays: displays)
        } else {
            frontIsFullscreen = false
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
            micInUseByOthers: micInUseByOthers
        )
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

    public func changes(every interval: Duration = .seconds(1)) -> AsyncStream<PresenceSignals> {
        AsyncStream { continuation in
            let task = Task { [self] in
                let first = sample()
                continuation.yield(first)
                var lastKey = CoarseKey(first)
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: interval)
                    } catch {
                        break
                    }
                    if Task.isCancelled { break }
                    let next = sample()
                    let key = CoarseKey(next)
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

    init(seconds: Double) {
        if seconds < 5 {
            self = .active
        } else if seconds < 60 {
            self = .brief
        } else if seconds < 300 {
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
    let idleBucket: IdleBucket

    init(_ signals: PresenceSignals) {
        self.screenLocked = signals.screenLocked
        self.frontBundleID = signals.frontBundleID
        self.frontIsFullscreen = signals.frontIsFullscreen
        self.micInUseByOthers = signals.micInUseByOthers
        self.idleBucket = IdleBucket(seconds: signals.idleSeconds)
    }
}
