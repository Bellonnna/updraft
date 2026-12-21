import Foundation
import UpdraftCore

public enum BrainGrounderError: Error, LocalizedError, Sendable, Equatable {
    case timeout(Duration)
    case brainError(String)

    public var errorDescription: String? {
        switch self {
        case .timeout(let duration):
            return "视觉定位超时（\(duration)）"
        case .brainError(let message):
            return "视觉定位模型出错：\(message)"
        }
    }
}

/// Visual grounding backed by a vision-capable `ChatBrain`.
/// Lazily starts one brain, serializes calls, and recreates the brain after errors.
public final class BrainGrounder: ScreenGrounder, @unchecked Sendable {
    private let worker: SerialWorker

    public init(makeBrain: @escaping @Sendable () -> any ChatBrain, timeout: Duration = .seconds(20)) {
        self.worker = SerialWorker(makeBrain: makeBrain, timeout: timeout)
    }

    public func locate(imageJPEG: Data, pixelWidth: Int, pixelHeight: Int, target: String) async throws -> GroundingAnswer {
        try await worker.locate(imageJPEG: imageJPEG, pixelWidth: pixelWidth, pixelHeight: pixelHeight, target: target)
    }

    public func close() async {
        await worker.close()
    }

    /// Tolerantly parse a model reply into a point inside `0..<width` × `0..<height` or `.notFound`.
    /// Returns `nil` when the reply does not match any supported coordinate or `NONE` format.
    public static func parse(_ reply: String, width: Int, height: Int) -> GroundingAnswer? {
        for raw in reply.split(whereSeparator: \.isNewline) {
            if let answer = parseLine(String(raw), width: width, height: height) {
                return answer
            }
        }
        return nil
    }

    private static func parseLine(_ raw: String, width: Int, height: Int) -> GroundingAnswer? {
        var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.hasPrefix("`"), line.hasSuffix("`"), line.count >= 2 {
            line = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !line.isEmpty else { return nil }
        // Brains append spoken-style rules, so a reply may open with "好的。" before the answer: start at the keyword.
        for keyword in ["POINT", "NONE"] {
            if let r = line.range(of: keyword, options: .caseInsensitive), r.lowerBound != line.startIndex {
                line = String(line[r.lowerBound...])
                break
            }
        }

        // Check NONE [<reason>]
        if line.prefix(4).uppercased() == "NONE" {
            let rest = line.dropFirst(4)
            let restNoPeriod = rest.trimmingCharacters(in: CharacterSet(charactersIn: ".。").union(.whitespaces))
            if rest.isEmpty || restNoPeriod.isEmpty {
                return .notFound("未找到目标")
            }
            if let first = rest.first, first.isWhitespace || first == ":" || first == "：" {
                let reason = rest
                    .drop(while: { $0.isWhitespace || $0 == ":" || $0 == "：" })
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return .notFound(reason.isEmpty ? "未找到目标" : reason)
            }
        }

        // Normalize full-width punctuation and trailing period for coordinate parsing.
        var body = line
            .replacingOccurrences(of: "：", with: ":")
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "（", with: "(")
            .replacingOccurrences(of: "）", with: ")")
            .replacingOccurrences(of: "\u{3000}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while body.hasSuffix(".") || body.hasSuffix("。") {
            body.removeLast()
            body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if body.prefix(5).uppercased() == "POINT" {
            let after = body.dropFirst(5)
            guard let first = after.first, first.isWhitespace || first == ":" || first == "(" else {
                return nil
            }
            body = String(after.drop(while: { $0.isWhitespace || $0 == ":" }))
        }

        if body.hasPrefix("("), body.hasSuffix(")") {
            body = String(body.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let parts: [String]
        if body.contains(",") {
            parts = body.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
        } else {
            parts = body.split(whereSeparator: \.isWhitespace).map(String.init)
        }
        guard parts.count == 2,
              let x = parseFiniteDouble(parts[0]),
              let y = parseFiniteDouble(parts[1]) else {
            return nil
        }
        guard width > 0, height > 0,
              x >= 0, x < Double(width),
              y >= 0, y < Double(height) else {
            return .notFound("坐标超出截图范围")
        }
        return .point(GroundedPoint(x: x, y: y))
    }

    private static func parseFiniteDouble(_ token: String) -> Double? {
        guard !token.isEmpty else { return nil }
        guard token.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "." || $0 == "+" || $0 == "-") }) else {
            return nil
        }
        guard let value = Double(token), value.isFinite else { return nil }
        return value
    }
}

private actor SerialWorker {
    private static let instructions = """
    你是屏幕视觉定位器。每次你会收到一张宽 W、高 H 像素的截图和要查找的目标描述。
    只输出恰好一行，不要任何其他文字、解释或 Markdown：
    - 找到目标时输出：POINT x y（整数，单位为截图像素，左上角为原点，指向目标中心）
    - 找不到时输出：NONE <简短原因>
    """

    private let makeBrain: @Sendable () -> any ChatBrain
    private let timeout: Duration
    private var brain: (any ChatBrain)?
    /// Every call adds a screenshot to the brain's conversation; start over before that history slows it down.
    private static let turnsPerBrain = 6
    private var turnsOnBrain = 0
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(makeBrain: @escaping @Sendable () -> any ChatBrain, timeout: Duration) {
        self.makeBrain = makeBrain
        self.timeout = timeout
    }

    func locate(imageJPEG: Data, pixelWidth: Int, pixelHeight: Int, target: String) async throws -> GroundingAnswer {
        await acquire()
        defer { release() }

        if turnsOnBrain >= Self.turnsPerBrain, let old = brain {
            brain = nil
            await old.close()
        }
        let activeBrain = try await ensureBrain()
        turnsOnBrain += 1
        let prompt = "新截图，和之前的无关。截图尺寸：\(pixelWidth)×\(pixelHeight) 像素（左上角为 0,0）。请找出目标中心坐标：\(target)"

        do {
            let reply = try await runTurn(on: activeBrain, text: prompt, imageJPEG: imageJPEG)
            return BrainGrounder.parse(reply, width: pixelWidth, height: pixelHeight)
                ?? .notFound("模型没有给出坐标")
        } catch {
            brain = nil
            await activeBrain.close()
            throw error
        }
    }

    func close() async {
        await acquire()
        defer { release() }
        if let existing = brain {
            brain = nil
            await existing.close()
        }
    }

    private func ensureBrain() async throws -> any ChatBrain {
        if let existing = brain {
            return existing
        }
        let fresh = makeBrain()
        do {
            try await fresh.start(instructions: Self.instructions, tools: [])
        } catch {
            await fresh.close()
            throw error
        }
        brain = fresh
        turnsOnBrain = 0
        return fresh
    }

    private func runTurn(on brain: any ChatBrain, text: String, imageJPEG: Data) async throws -> String {
        let limit = timeout
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                let stream = try await brain.send(text: text, imageJPEG: imageJPEG)
                var collected = ""
                for await event in stream {
                    switch event {
                    case .textDelta(let delta):
                        collected += delta
                    case .toolCall:
                        break
                    case .turnDone:
                        return collected
                    case .error(let message):
                        throw BrainGrounderError.brainError(message)
                    }
                }
                try Task.checkCancellation()
                throw BrainGrounderError.brainError("模型响应在完成前中断")
            }
            group.addTask {
                try await Task.sleep(for: limit)
                throw BrainGrounderError.timeout(limit)
            }
            do {
                guard let result = try await group.next() else {
                    throw BrainGrounderError.timeout(limit)
                }
                group.cancelAll()
                return result
            } catch {
                group.cancelAll()
                if let err = error as? BrainGrounderError, case .timeout = err {
                    await brain.cancelTurn()
                } else if error is CancellationError {
                    await brain.cancelTurn()
                }
                throw error
            }
        }
    }

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
