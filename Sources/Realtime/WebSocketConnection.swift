import Foundation

public enum WSMessage: Sendable, Equatable {
    case text(String)
    case binary(Data)
}

/// Minimal WebSocket abstraction so providers can be tested with fakes.
public protocol WSConnection: Sendable {
    func send(_ m: WSMessage) async throws
    func receive() async throws -> WSMessage
    func close()
}

public final class URLSessionWSConnection: WSConnection, @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    public init(request: URLRequest, session: URLSession = .shared) {
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = 16 * 1024 * 1024
        task.resume()
    }
    public func send(_ m: WSMessage) async throws {
        switch m {
        case .text(let s): try await task.send(.string(s))
        case .binary(let d): try await task.send(.data(d))
        }
    }
    public func receive() async throws -> WSMessage {
        switch try await task.receive() {
        case .string(let s): return .text(s)
        case .data(let d): return .binary(d)
        @unknown default: return .text("")
        }
    }
    public func close() { task.cancel(with: .normalClosure, reason: nil) }
}

enum JSONText {
    static func encode(_ obj: [String: Any]) -> String {
        let d = (try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: d, as: UTF8.self)
    }
    static func decode(_ s: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any]
    }
    /// Parses a JSON-Schema string into an object (falls back to an empty object schema).
    static func schema(_ s: String) -> Any {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8))) ?? ["type": "object", "properties": [String: Any]()]
    }
}
