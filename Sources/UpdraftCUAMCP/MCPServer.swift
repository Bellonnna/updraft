import Foundation
import CoreGraphics
import ApplicationServices
import AppKit
import CUA
import UpdraftCore
import Triggers

/// Minimal MCP (2025-06-18) stdio server exposing Updraft's CUA engine to any agent harness.
final class MCPServer: @unchecked Sendable {
    private let out = FileHandle.standardOutput
    private let writeLock = NSLock()
    private let lock = NSLock()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<String, Never>] = [:]
    private var running: [String: Task<Void, Never>] = [:]
    private var stopping = false
    private var clientSupportsElicitation = false
    private let gate = SafetyGate()
    /// Last state version this client was shown, per app spelling (as given, bundle id, pid).
    private var lastVersions: [String: UInt64] = [:]
    private func remember(_ app: String, _ s: AppState) {
        lock.withLock { for k in [app, s.bundleID, String(s.pid)].compactMap({ $0 }) { lastVersions[k] = s.stateVersion } }
    }
    private func lastVersion(_ app: String) -> UInt64? { lock.withLock { lastVersions[app] } }
    /// Every read also captures the window into memory; the image goes to the model only on request.
    private let shots = ScreenshotCache<WindowSnapshot>()
    private let cacheShots = ProcessInfo.processInfo.environment["UPDRAFT_CUA_SCREENSHOT_CACHE"] != "0"
    struct Image { let jpeg: Data; let label: String }

    /// Start the background capture and return the line that tells the model it can ask for it.
    private func cacheShot(_ app: String, _ s: AppState) -> String {
        guard cacheShots, s.windowNumber != nil, !s.isWindowThumbnail else { return "" }
        let keys = Set([app, s.bundleID, String(s.pid)].compactMap { $0 })
        let frames = Dictionary(s.elements.map { ($0.index, $0.frame) }, uniquingKeysWith: { a, _ in a })
        let engine = engine, pid = s.pid, window = s.windowNumber
        shots.store(id: s.stateVersion, keys: keys, windowFrame: s.windowFrame, frames: frames) {
            try await engine.windowSnapshotWithMetadata(pid: pid, windowID: window)
        }
        return "\n画面截图已缓存在内存 screenshot_id=\(s.stateVersion)，元素树看不出时用 get_screenshot 补要（可只要某个 index 或区域）。"
    }
    // Keep an idle baseline across separate act calls (including hover → screenshot → drag).
    private let monitor = PresenceMonitor(probe: LivePresenceProbe(frontPID: { MCPServer.focusedPID() }),
                                          ownPIDs: { MCPServer.updraftPIDs() },
                                          agentInput: CUAPointerInput.windows)

    /// Updraft itself keeps the microphone open in standby (wake word, pre-roll). That is not
    /// the user being on a call, so its processes don't count as "someone else is using the mic".
    static func updraftPIDs() -> Set<pid_t> {
        let ids = Set([Bundle.main.bundleIdentifier, "dev.updraft.app"].compactMap { $0 })
        var pids: Set<pid_t> = [getpid(), getppid()]
        for id in ids { for app in NSRunningApplication.runningApplications(withBundleIdentifier: id) { pids.insert(app.processIdentifier) } }
        return pids
    }
    /// Refuse to act if the user touched mouse/keyboard this recently (user always wins).
    var userGraceSeconds: Double = 1.5
    // Between drag segments: a real mouse/keyboard event in the last 250 ms means the user took over;
    // the engine then releases the button and stops.
    private lazy var engine = CUAEngine(options: CUAOptions(pointerLeaseValid: { Self.secondsSinceUserInput() >= 0.25 }),
                                        preflight: { [weak self] d in await self?.preflight(d) ?? false })

    func write(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else { return }
        writeLock.withLock {
            out.write(d)
            out.write(Data([0x0A]))
        }
    }

    func log(_ s: String) { FileHandle.standardError.write(Data("[updraft-cua-mcp] \(s)\n".utf8)) }

    // MARK: Loop

    /// Release everything the engine holds (AX enablement in other apps, cached state).
    func shutdown() async {
        let requests = lock.withLock {
            stopping = true
            return Array(running.values)
        }
        for task in requests { task.cancel() }
        // Allow canceled drags to release and borrowed screens to restore before exit.
        for task in requests { await task.value }
        shots.clear()
        await engine.close()
    }

    /// Relay asks (UPDRAFT_CURSOR_EVENTS=1) for step events on stderr so it can draw the agent cursor.
    func startCursorEvents() {
        guard ProcessInfo.processInfo.environment["UPDRAFT_CURSOR_EVENTS"] == "1" else { return }
        let steps = engine.steps
        Task.detached {
            let enc = JSONEncoder()
            for await e in steps {
                guard let d = try? enc.encode(e) else { continue }
                FileHandle.standardError.write(Data("UPDRAFT_CURSOR ".utf8) + d + Data([0x0A]))
            }
        }
    }

    func run() async {
        func requestKey(_ value: Any?) -> String? {
            if let s = value as? String { return "s:" + s }
            return (value as? NSNumber)?.stringValue
        }
        _ = engine // initialize before servicing requests concurrently
        startCursorEvents()
        for await line in Self.stdinLines() {
            guard let msg = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
            if let method = msg["method"] as? String {
                if method == "notifications/cancelled",
                   let key = requestKey((msg["params"] as? [String: Any])?["requestId"]) {
                    let task = lock.withLock { running[key] }
                    task?.cancel()
                    continue
                }
                guard let key = requestKey(msg["id"]) else { continue }
                lock.withLock {
                    guard !stopping, running[key] == nil else { return }
                    running[key] = Task {
                        await self.handleLine(line)
                        self.lock.withLock { self.running[key] = nil }
                    }
                }
            } else if let id = (msg["id"] as? NSNumber)?.intValue {
                let c = lock.withLock { pending.removeValue(forKey: id) }
                c?.resume(returning: line)
            }
        }
    }

    private func handleLine(_ line: String) async {
        guard let msg = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let method = msg["method"] as? String, let id = msg["id"] else { return }
        await handle(id: id, method: method, params: msg["params"] as? [String: Any] ?? [:])
    }

    static func stdinLines() -> AsyncStream<String> {
        AsyncStream { cont in
            Thread.detachNewThread {
                while let l = readLine(strippingNewline: true) { if !l.isEmpty { cont.yield(l) } }
                cont.finish()
            }
        }
    }

    private func reply(_ id: Any, result: [String: Any]) { write(["jsonrpc": "2.0", "id": id, "result": result]) }
    private func replyError(_ id: Any, _ code: Int, _ msg: String) {
        write(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": msg]])
    }

    private func request(_ method: String, _ params: [String: Any]) async -> [String: Any] {
        let id: Int = lock.withLock { defer { nextID += 1 }; return nextID }
        let line: String = await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                let registered = lock.withLock {
                    guard !Task.isCancelled else { return false }
                    pending[id] = c
                    return true
                }
                guard registered else { c.resume(returning: ""); return }
                write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            }
        } onCancel: {
            let continuation = self.lock.withLock { self.pending.removeValue(forKey: id) }
            continuation?.resume(returning: "")
        }
        return (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
    }

    // MARK: Requests

    func handle(id: Any, method: String, params: [String: Any]) async {
        switch method {
        case "initialize":
            let caps = params["capabilities"] as? [String: Any] ?? [:]
            clientSupportsElicitation = caps["elicitation"] != nil
            reply(id, result: [
                "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "updraft-cua", "version": "0.1.0"],
                "instructions": "Updraft 的电脑操作引擎。先 get_app_state 看元素，再用 act 一次提交多步并写 expect。",
            ])
        case "ping":
            reply(id, result: [:])
        case "tools/list":
            reply(id, result: ["tools": CUAToolSchema.tools])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            let (text, isError, shot) = await call(name, args)
            var content: [[String: Any]] = [["type": "text", "text": text]]
            if let shot {
                content.append(["type": "text", "text": shot.label])
                content.append(["type": "image", "mimeType": "image/jpeg", "data": shot.jpeg.base64EncodedString()])
            }
            reply(id, result: ["content": content, "isError": isError])
        default:
            replyError(id, -32601, "method not found: \(method)")
        }
    }

    static func image(_ shot: WindowSnapshot, jpeg: Data? = nil, note: String = "") -> Image {
        Image(jpeg: jpeg ?? shot.jpeg,
              label: "截图窗口：\(shot.windowTitle ?? "（无标题）")" + (shot.windowID.map { " #\($0)" } ?? "") + note)
    }

    func call(_ name: String, _ a: [String: Any]) async -> (String, Bool, Image?) {
        guard AXIsProcessTrusted() else {
            return ("updraft-cua-mcp 没有辅助功能权限：请在 系统设置 → 隐私与安全性 → 辅助功能 中允许启动它的程序。", true, nil)
        }
        if name != "list_apps", SessionState.screenLocked {
            shots.clear()
            return (SessionState.lockedMessage, true, nil)
        }
        do {
            switch name {
            case "list_apps":
                let apps = engine.listApps().map { "\($0.pid)\t\($0.bundleID ?? "-")\t\($0.name)" }
                return (apps.joined(separator: "\n"), false, nil)
            case "get_app_state":
                guard let app = a["app"] as? String else { return ("缺少 app", true, nil) }
                if let why = deniedReason(CUAToolSchema.app(app)) { return (why, true, nil) }
                let max = (a["max_elements"] as? NSNumber)?.intValue ?? 300
                let s = try await engine.state(of: CUAToolSchema.app(app), maxElements: max)
                if let b = s.bundleID, gate.deniedApps.contains(b) { return ("\(b) 在敏感应用名单中", true, nil) }
                remember(app, s)
                let text = "version=\(s.stateVersion) readMs=\(Int(s.readMs))\n" + engine.describe(s)
                guard a["screenshot"] as? Bool == true else { return (text + cacheShot(app, s), false, nil) }
                do {
                    // Pin to the AX read even if another request has since selected a different window.
                    let shot = try await engine.windowSnapshotWithMetadata(pid: s.pid, windowID: s.windowNumber)
                    return (text, false, Self.image(shot))
                } catch {
                    return (text + "\n截图失败：\(error)", true, nil)
                }
            case "act":
                guard let app = a["app"] as? String else { return ("缺少 app", true, nil) }
                if let why = deniedReason(CUAToolSchema.app(app)) { return (why, true, nil) }
                let steps = try CUAToolSchema.steps(CUAToolSchema.fillVersion(a["steps"], version: lastVersion(app)))
                let r = await engine.act(steps, in: CUAToolSchema.app(app), gate: screenBorrow())
                var text = CUAToolSchema.reportText(r, total: steps.count)
                let decision = r.timings.last?.decision
                if decision != "waitForUser", decision != "pause",
                   !Task.isCancelled, !SessionState.screenLocked, CUAToolSchema.returnState(a),
                   let s = try? await engine.state(of: CUAToolSchema.app(app), maxElements: 200) {
                    remember(app, s)
                    text += "\n\n当前状态 version=\(s.stateVersion)\n" + engine.describe(s) + cacheShot(app, s)
                }
                return (text, r.failedIndex != nil, nil)
            case "get_screenshot":
                guard let app = a["app"] as? String else { return ("缺少 app", true, nil) }
                if let why = deniedReason(CUAToolSchema.app(app)) { return (why, true, nil) }
                let id = CUAToolSchema.integer(a["screenshot_id"] ?? a["version"]).flatMap { $0 >= 0 ? UInt64($0) : nil }
                let hit = try await shots.shot(app: app, id: id)
                var region: CGRect?
                if let i = CUAToolSchema.integer(a["index"] ?? a["element_index"]) {
                    guard let f = hit.frames[Int(i)], !f.isEmpty else {
                        return ("screenshot_id=\(hit.id) 的状态里没有 index \(i)", true, nil)
                    }
                    region = f.insetBy(dx: -8, dy: -8)
                } else if let r = a["region"] as? [String: Any] {
                    let v = ["x", "y", "width", "height"].map { (r[$0] as? NSNumber)?.doubleValue }
                    guard let x = v[0], let y = v[1], let w = v[2], let h = v[3], w > 0, h > 0 else {
                        return ("region 需要 x/y/width/height", true, nil)
                    }
                    region = CGRect(x: x, y: y, width: w, height: h)
                }
                let note = " screenshot_id=\(hit.id)" + (id == nil ? "（最新）" : "")
                guard let region else { return ("", false, Self.image(hit.shot, note: note)) }
                guard let frame = hit.windowFrame else { return ("该截图没有窗口坐标，无法裁剪", true, nil) }
                let jpeg = try JPEGCrop.crop(hit.shot.jpeg, windowFrame: frame, region: region)
                let area = " 区域 \(Int(region.minX)),\(Int(region.minY)) \(Int(region.width))×\(Int(region.height))"
                return ("", false, Self.image(hit.shot, jpeg: jpeg, note: note + area))
            default:
                return ("未知工具 \(name)", true, nil)
            }
        } catch {
            return ("\(error)", true, nil)
        }
    }

    // MARK: Safety

    private func screenBorrow() -> ScreenBorrow {
        ScreenBorrow(presence: { [monitor] in
            var signals = monitor.sample()
            // The presence sampler ignores whole agent windows. A real user
            // action during one still wins, including between two act steps.
            signals.idleSeconds = min(signals.idleSeconds, Self.secondsSinceUserInput())
            return Presence.classify(signals, conversationActive: false, lastConversation: nil)
        }, frontmost: { Self.focusedPID() }, cursor: {
            CGEvent(source: nil)?.location
        }, activate: { pid in
            NSRunningApplication(processIdentifier: pid)?.activate(options: []) == true
        }, warp: { point in
            if CGWarpMouseCursorPosition(point) == .success { CUAPointerInput.didWarp(to: point) }
        }, announce: { start, end in
            CUAPointerInput.windows.add(start...end)
            AgentInput.announce(start: start, end: end)
        }, userTookOver: { start in
            Self.secondsSinceUserInput() < Date().timeIntervalSince(start)
        })
    }

    func deniedReason(_ target: AppTarget) -> String? {
        let apps = engine.listApps()
        let bundle: String?
        switch target {
        case .bundleID(let b): bundle = b
        case .pid(let p): bundle = apps.first { $0.pid == p }?.bundleID
        case .name(let n): bundle = apps.first { $0.name.caseInsensitiveCompare(n) == .orderedSame }?.bundleID
        }
        if let b = bundle, gate.deniedApps.contains(b) { return "\(b) 在敏感应用名单中，不读取也不操作" }
        return nil
    }

    /// After a human approves via a click, wait until they stop touching the mouse/keyboard before acting.
    func waitForUserIdle(idle: Double = 0.8, timeout: Double = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !Task.isCancelled, Date() < deadline {
            if Self.secondsSinceUserInput() >= idle { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    static func secondsSinceUserInput() -> Double {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .flagsChanged,
                                    .scrollWheel, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let location = CGEvent(source: nil)?.location
        return types.compactMap { type -> Double? in
            let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type)
            let point = type == .mouseMoved || type == .leftMouseDragged ? location : nil
            if CUAPointerInput.owns(type, at: Date().addingTimeInterval(-idle), location: point) { return nil }
            return idle
        }.min() ?? .infinity
    }

    /// AX stays fresh without a run loop.
    static func focusedPID() -> pid_t? {
        // Some apps fail the system-wide focus query (WeChat: -25204). Without a run loop
        // NSWorkspace can be stale, so it is the last resort.
        axFocusedPID() ?? LivePresenceProbe.frontWindowOwner()
            ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    private static func axFocusedPID() -> pid_t? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString,
                                            &value) == .success, let v = value,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(v as! AXUIElement, &pid) == .success else { return nil }
        return pid
    }

    func preflight(_ d: ActionDescriptor) async -> Bool {
        // PID-routed background actions do not compete for the user's cursor.
        let focusedBundle = Self.focusedPID().flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
        let targetIsFront = d.appBundleID == nil || d.appBundleID == focusedBundle
        if targetIsFront, Self.secondsSinceUserInput() < userGraceSeconds {
            log("refused \(d.kind): user is using the computer")
            return false
        }
        switch gate.check(d) {
        case .allow:
            return true
        case .deny(let reason):
            log("denied \(d.kind): \(reason)")
            return false
        case .confirm(let reason):
            guard clientSupportsElicitation else {
                log("needs confirmation but client has no elicitation: \(reason)")
                return false
            }
            let r = await request("elicitation/create", [
                "message": "Updraft 将执行：\(d.kind) \(d.targetLabel ?? "")\(d.text.map { "「\($0)」" } ?? "")。\(reason)。是否允许？",
                "requestedSchema": ["type": "object", "properties": [String: Any]()],
            ])
            guard ((r["result"] as? [String: Any])?["action"] as? String) == "accept" else { return false }
            // The approval click is itself user input; proceed only once the user has let go.
            guard await waitForUserIdle() else { log("approved but user kept using the computer; refused"); return false }
            return true
        }
    }
}
