import Foundation

/// Where one voice turn's time went, measured from the moment the user stopped talking.
/// Logged per turn so "it feels slow" can be traced to a segment: our frame, the model's first sound, a tool.
public struct TurnTiming: Sendable, CustomStringConvertible {
    public struct Tool: Sendable {
        public let name: String
        public let startMs: Double
        public let durationMs: Double
    }
    public let stoppedAt: Date
    public var frameMs: Double?          // local turn-frame assembly (crop + encode)
    public var frameAttached: Bool?
    public var firstAudioMs: Double?     // first assistant audio after speech end
    public var tools: [Tool] = []
    public var lastDoneMs: Double?       // last assistantTurnDone of this turn
    public var interrupted = false       // the user spoke again before the turn finished

    init(stoppedAt: Date) { self.stoppedAt = stoppedAt }

    func since(_ d: Date) -> Double { d.timeIntervalSince(stoppedAt) * 1000 }

    public var description: String {
        func ms(_ v: Double?) -> String { v.map { "\(Int($0.rounded()))ms" } ?? "—" }
        var parts = ["首音 \(ms(firstAudioMs))"]
        if let frameMs { parts.append("截帧 \(Int(frameMs.rounded()))ms\(frameAttached == true ? "" : "(未附)")") }
        for t in tools { parts.append("\(t.name) \(Int(t.durationMs.rounded()))ms@\(Int(t.startMs.rounded()))") }
        parts.append("结束 \(ms(lastDoneMs))")
        if interrupted { parts.append("被打断") }
        return "回合耗时：" + parts.joined(separator: " · ")
    }
}
