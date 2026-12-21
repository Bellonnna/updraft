import Foundation
import CoreGraphics
import ApplicationServices
import AppKit
import CUA
import UpdraftCore

/// Minimal MCP (2025-06-18) stdio server exposing Updraft's CUA engine to any agent harness.
final class MCPServer: @unchecked Sendable {
    private let out = FileHandle.standardOutput
    private let writeLock = NSLock()
    private let lock = NSLock()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<String, Never>] = [:]
    private var clientSupportsElicitation = false
    private let gate = SafetyGate()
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
    func shutdown() async { await engine.close() }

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
        startCursorEvents()
        for await line in Self.stdinLines() {
            guard let msg = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
            if msg["method"] is String {
                if msg["id"] == nil { continue } // notifications need no reply
                Task { await self.handleLine(line) }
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
        let line: String = await withCheckedContinuation { c in
            lock.withLock { pending[id] = c }
            write(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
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
            let (text, isError) = await call(name, args)
            var content: [[String: Any]] = [["type": "text", "text": text]]
            if !isError, let shot = await screenshotIfAsked(name, args) {
                var label = "截图窗口：\(shot.windowTitle ?? "（无标题）")" + (shot.windowID.map { " #\($0)" } ?? "")
                if shot.isThumbnail {
                    label += "\n注意：这个窗口在台前调度侧栏里，系统只渲染了缩略图，画面看不清；请以上面的元素树为准（元素树是完整的），不要根据图片推断坐标。"
                }
                content.append(["type": "text", "text": label])
                content.append(["type": "image", "mimeType": "image/jpeg", "data": shot.jpeg.base64EncodedString()])
            }
            reply(id, result: ["content": content, "isError": isError])
        default:
            replyError(id, -32601, "method not found: \(method)")
        }
    }

    func call(_ name: String, _ a: [String: Any]) async -> (String, Bool) {
        guard AXIsProcessTrusted() else {
            return ("updraft-cua-mcp 没有辅助功能权限：请在 系统设置 → 隐私与安全性 → 辅助功能 中允许启动它的程序。", true)
        }
        if name != "list_apps", SessionState.screenLocked { return (SessionState.lockedMessage, true) }
        do {
            switch name {
            case "list_apps":
                let apps = engine.listApps().map { "\($0.pid)\t\($0.bundleID ?? "-")\t\($0.name)" }
                return (apps.joined(separator: "\n"), false)
            case "get_app_state":
                guard let app = a["app"] as? String else { return ("缺少 app", true) }
                if let why = deniedReason(CUAToolSchema.app(app)) { return (why, true) }
                let max = (a["max_elements"] as? NSNumber)?.intValue ?? 300
                let s = try await engine.state(of: CUAToolSchema.app(app), maxElements: max)
                if let b = s.bundleID, gate.deniedApps.contains(b) { return ("\(b) 在敏感应用名单中", true) }
                return ("version=\(s.stateVersion) readMs=\(Int(s.readMs))\n" + engine.describe(s), false)
            case "act":
                guard let app = a["app"] as? String else { return ("缺少 app", true) }
                if let why = deniedReason(CUAToolSchema.app(app)) { return (why, true) }
                let steps = try CUAToolSchema.steps(a["steps"])
                let r = await engine.act(steps, in: CUAToolSchema.app(app))
                var text = CUAToolSchema.reportText(r, total: steps.count)
                if CUAToolSchema.returnState(a),
                   let s = try? await engine.state(of: CUAToolSchema.app(app), maxElements: 200) {
                    text += "\n\n当前状态 version=\(s.stateVersion)\n" + engine.describe(s)
                }
                return (text, r.failedIndex != nil)
            default:
                return ("未知工具 \(name)", true)
            }
        } catch {
            return ("\(error)", true)
        }
    }

    /// Per-window capture for `get_app_state(screenshot:true)`: works under Stage Manager and for background windows.
    func screenshotIfAsked(_ name: String, _ a: [String: Any]) async -> WindowSnapshot? {
        guard name == "get_app_state", (a["screenshot"] as? Bool) == true, let app = a["app"] as? String,
              let pid = engine.listApps().first(where: { summary in
                  switch CUAToolSchema.app(app) {
                  case .pid(let p): summary.pid == p
                  case .bundleID(let b): summary.bundleID == b
                  case .name(let n): summary.name.caseInsensitiveCompare(n) == .orderedSame
                  }
              })?.pid else { return nil }
        // Same window the AX state above was read from (the engine remembers its window number).
        return try? await engine.windowSnapshotWithMetadata(pid: pid)
    }

    // MARK: Safety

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
        while Date() < deadline {
            if Self.secondsSinceUserInput() >= idle { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    static func secondsSinceUserInput() -> Double {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel, .leftMouseDragged]
        return types.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? .infinity
    }

    /// Bundle id of the app that currently has keyboard focus (asked via AX, which stays fresh without a run loop).
    static func focusedBundleID() -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString,
                                            &value) == .success, let v = value,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(v as! AXUIElement, &pid) == .success else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    func preflight(_ d: ActionDescriptor) async -> Bool {
        // Events go to the target pid (postToPid / AX), never to whatever is frontmost, and never move the
        // real cursor. So user activity only conflicts when the target app is the one the user is in.
        let targetIsFront = d.appBundleID == nil || d.appBundleID == Self.focusedBundleID()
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
