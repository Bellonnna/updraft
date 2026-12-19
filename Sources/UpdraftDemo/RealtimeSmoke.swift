import Executors
import Foundation

/// Protocol-level smoke test. The demo target links Executors directly.
enum RealtimeSmoke {
    static func run() async {
        guard let path = CodexAppServerExecutor.resolvePath() else {
            print("找不到 codex 可执行文件")
            return
        }
        do {
            let transport = try ProcessLineTransport(executable: URL(fileURLWithPath: path), arguments: ["app-server"])
            let rpc = JSONRPCLineClient(transport: transport)
            let events = Task {
                for await message in rpc.inbound {
                    switch message {
                    case .notification(let method, let params):
                        if method.hasPrefix("thread/realtime/") || method.hasPrefix("turn/") || method.hasPrefix("item/") {
                            print(method, params.encodedLine())
                        }
                    case .request(let id, let method, _):
                        let result: JSONValue = method == "item/permissions/requestApproval"
                            ? ["permissions": [:], "scope": "turn"]
                            : CodexAppServerExecutor.answer(method: method, approved: false)
                        try? rpc.respond(to: id, result: result)
                    }
                }
            }
            defer { events.cancel(); rpc.close() }

            _ = try await rpc.request("initialize", [
                "clientInfo": ["name": "updraft", "title": "Updraft", "version": "0.1.0"],
                "capabilities": ["experimentalApi": true]
            ])
            try rpc.notify("initialized")
            let created = try await rpc.request("thread/start", [
                "sandbox": "read-only", "approvalPolicy": "on-request"
            ])
            guard let id = created["thread"]?["id"]?.string else { throw ExecutorError("缺少 thread.id") }
            _ = try await rpc.request("thread/realtime/start", [
                "threadId": .string(id), "outputModality": "text"
            ])
            do {
                _ = try await rpc.request("thread/realtime/appendText", [
                    "threadId": .string(id), "role": "user", "text": "请只回复：收到"
                ], timeout: 15)
                try await Task.sleep(for: .seconds(15))
            } catch {
                print("rt-smoke 发送或等待失败：\(error)")
            }
            _ = try await rpc.request("thread/realtime/stop", ["threadId": .string(id)], timeout: 2)
        } catch {
            print("rt-smoke 失败：\(error)")
        }
    }
}
