import Foundation

/// Newline-delimited JSON transport (stdio of a child process, or an in-memory fake in tests).
public protocol LineTransport: Sendable {
    func send(_ line: String) throws
    /// Incoming lines; finishes when the peer goes away.
    var incoming: AsyncStream<String> { get }
    func close()
}

/// Spawns a child process and speaks JSONL over its stdin/stdout.
public final class ProcessLineTransport: LineTransport, @unchecked Sendable {
    private let process = Process()
    private let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
    private var buffer = Data()
    private let lock = NSLock()
    public let incoming: AsyncStream<String>
    private let cont: AsyncStream<String>.Continuation

    public init(executable: URL, arguments: [String], cwd: URL? = nil, environment: [String: String]? = nil) throws {
        (incoming, cont) = AsyncStream.makeStream(of: String.self)
        process.executableURL = executable
        process.arguments = arguments
        if let cwd { process.currentDirectoryURL = cwd }
        if let environment { process.environment = environment }
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        let cont = self.cont
        stdout.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard let self else { return }
            if chunk.isEmpty { cont.finish(); h.readabilityHandler = nil; return }
            let lines: [String] = self.lock.withLock {
                self.buffer.append(chunk)
                var out: [String] = []
                while let nl = self.buffer.firstIndex(of: 0x0A) {
                    let lineData = self.buffer[self.buffer.startIndex..<nl]
                    self.buffer.removeSubrange(self.buffer.startIndex...nl)
                    if !lineData.isEmpty { out.append(String(decoding: lineData, as: UTF8.self)) }
                }
                return out
            }
            for l in lines { cont.yield(l) }
        }
        stderr.fileHandleForReading.readabilityHandler = { h in _ = h.availableData } // drain
        process.terminationHandler = { _ in cont.finish() }
        try process.run()
    }

    public func send(_ line: String) throws {
        try stdin.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
    }

    public func close() {
        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
        cont.finish()
    }
}

public struct JSONRPCError: Error, Equatable, CustomStringConvertible {
    public var code: Int
    public var message: String
    public var description: String { "JSON-RPC \(code): \(message)" }
}

/// JSON-RPC 2.0 style client (Codex app-server omits the "jsonrpc" header, so we do too).
/// Handles responses, server notifications and server→client requests.
public final class JSONRPCLineClient: @unchecked Sendable {
    public enum Inbound: Sendable {
        case notification(method: String, params: JSONValue)
        case request(id: JSONValue, method: String, params: JSONValue)
    }

    private let transport: LineTransport
    private let lock = NSLock()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    public let inbound: AsyncStream<Inbound>
    private let inboundCont: AsyncStream<Inbound>.Continuation
    private var readTask: Task<Void, Never>?
    private var ended = false
    /// The peer's output ended (process exited or the transport was closed).
    public var isClosed: Bool { lock.withLock { ended } }
    /// Strict JSON-RPC peers (ACP agents) want `"jsonrpc": "2.0"` on every message; Codex app-server omits it.
    private let header: Bool

    public init(transport: LineTransport, jsonrpcHeader: Bool = false) {
        self.transport = transport
        self.header = jsonrpcHeader
        (inbound, inboundCont) = AsyncStream.makeStream(of: Inbound.self)
        readTask = Task { [weak self] in
            for await line in transport.incoming { self?.handle(line) }
            if let self { self.lock.withLock { self.ended = true } }
            self?.failAll(JSONRPCError(code: -32000, message: "transport closed"))
            self?.inboundCont.finish()
        }
    }

    deinit { readTask?.cancel() }

    /// Times out (and frees the slot) so a wedged server can never block callers such as an emergency stop.
    public func request(_ method: String, _ params: JSONValue = .object([:]), timeout: TimeInterval = 30) async throws -> JSONValue {
        let id: Int = lock.withLock { defer { nextID += 1 }; return nextID }
        let msg = framed(["id": .number(Double(id)), "method": .string(method), "params": params])
        let timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            let c = self.lock.withLock { self.pending.removeValue(forKey: id) }
            c?.resume(throwing: JSONRPCError(code: -32001, message: "\(method) timed out after \(Int(timeout))s"))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.withLock { pending[id] = cont }
                do { try transport.send(msg.encodedLine()) }
                catch {
                    let c = lock.withLock { pending.removeValue(forKey: id) }
                    c?.resume(throwing: error)
                }
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            let c = self.lock.withLock { self.pending.removeValue(forKey: id) }
            c?.resume(throwing: CancellationError())
        }
    }

    public func notify(_ method: String, _ params: JSONValue? = nil) throws {
        var o: [String: JSONValue] = ["method": .string(method)]
        if let params { o["params"] = params }
        try transport.send(framed(o).encodedLine())
    }

    private func framed(_ o: [String: JSONValue]) -> JSONValue {
        var o = o
        if header { o["jsonrpc"] = .string("2.0") }
        return .object(o)
    }

    public func respond(to id: JSONValue, result: JSONValue) throws {
        try transport.send(framed(["id": id, "result": result]).encodedLine())
    }

    public func respond(to id: JSONValue, error: JSONRPCError) throws {
        try transport.send(framed(["id": id, "error": ["code": .number(Double(error.code)), "message": .string(error.message)]]).encodedLine())
    }

    public func close() { transport.close() }

    private func handle(_ line: String) {
        guard let msg = JSONValue.parse(line), let obj = msg.object else { return }
        let method = obj["method"]?.string
        if let method, let id = obj["id"] {
            inboundCont.yield(.request(id: id, method: method, params: obj["params"] ?? .null))
        } else if let method {
            inboundCont.yield(.notification(method: method, params: obj["params"] ?? .null))
        } else if case .number(let n)? = obj["id"] {
            let c = lock.withLock { pending.removeValue(forKey: Int(n)) }
            if let err = obj["error"]?.object {
                var code = -1
                if case .number(let c)? = err["code"] { code = Int(c) }
                c?.resume(throwing: JSONRPCError(code: code, message: err["message"]?.string ?? "unknown"))
            } else {
                c?.resume(returning: obj["result"] ?? .null)
            }
        }
    }

    private func failAll(_ e: Error) {
        let all = lock.withLock { () -> [CheckedContinuation<JSONValue, Error>] in
            defer { pending.removeAll() }; return Array(pending.values)
        }
        for c in all { c.resume(throwing: e) }
    }
}
