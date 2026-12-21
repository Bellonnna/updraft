import Foundation

/// A worker that carries out multi-step tasks in the background (Codex, Claude Code, dsh, built-in CUA loop…).
/// Executors never talk to the user directly; everything flows through `TaskHub`.
public protocol Executor: Sendable {
    var id: String { get }
    var capabilities: ExecutorCaps { get }
    /// Whether the executor can currently run (binary installed, logged in, key present…).
    func isAvailable() async -> Bool
    func start(_ taskID: TaskID, _ spec: TaskSpec) -> AsyncThrowingStream<ExecEvent, Error>
    func steer(_ taskID: TaskID, _ message: String) async throws
    func cancel(_ taskID: TaskID) async
    /// Answer the most recent `.needsConfirmation` for this task.
    func resolveConfirmation(_ taskID: TaskID, approved: Bool) async throws
    /// Start the expensive part (process spawn, handshake, session) ahead of a likely task, e.g. while the user is
    /// still talking. Must be cheap to call repeatedly and must not spend model tokens.
    func prewarm() async
}

public extension Executor {
    func prewarm() async {}

    /// Default: treat approval as a steering message; rejection cancels the task.
    func resolveConfirmation(_ taskID: TaskID, approved: Bool) async throws {
        if approved { try await steer(taskID, "用户已确认，继续执行。") } else { await cancel(taskID) }
    }
}

// MARK: - Realtime interaction layer

public struct ToolSpec: Sendable {
    public var name: String
    public var description: String
    /// JSON Schema of the arguments, as a JSON string.
    public var parametersJSON: String
    public init(name: String, description: String, parametersJSON: String) {
        self.name = name; self.description = description; self.parametersJSON = parametersJSON
    }
}

public struct RealtimeSessionConfig: Sendable {
    public var instructions: String
    public var tools: [ToolSpec]
    public var voice: String?
    public var language: String?
    public init(instructions: String, tools: [ToolSpec], voice: String? = nil, language: String? = nil) {
        self.instructions = instructions; self.tools = tools; self.voice = voice; self.language = language
    }
}

public enum RealtimeEvent: Sendable {
    case connected
    case userTranscript(text: String, final: Bool)
    case assistantTranscript(text: String, final: Bool)
    /// 16 kHz/24 kHz PCM16 chunk to play; sample rate given by the provider.
    case audioOut(Data, sampleRate: Int)
    /// Provider says: stop playback now and flush queued audio (user barged in).
    case stopPlayback
    case toolCall(callID: String, name: String, argumentsJSON: String)
    case userStartedSpeaking
    case userStoppedSpeaking
    case assistantTurnDone
    case disconnected(reason: String?)
    case error(String)
}

/// A screen frame attached to the user's turn without a tool call, so a "look at this" request is answered
/// in one model round instead of two (call look_screen → read the result → reply).
public struct TurnFrame: Sendable {
    public let frame: EncodedFrame
    /// One line for the model: what the frame covers and its shot_id for overlay coordinates.
    public let note: String
    /// The provider calls this once the frame is actually on its way to the model. Frames that are fetched but
    /// dropped (deadline, barge-in) must not count as seen, or the next turn would skip a frame the model never got.
    public let delivered: @Sendable () -> Void
    public init(frame: EncodedFrame, note: String, delivered: @escaping @Sendable () -> Void = {}) {
        self.frame = frame; self.note = note; self.delivered = delivered
    }
}

/// Returns nil when the screen hasn't changed since the last attached frame (the model already has it),
/// when auto-attach is off, or when no screen is available. Must be fast: it reads the capture ring.
public typealias TurnFrameSource = @Sendable () async -> TurnFrame?

public protocol RealtimeProvider: AnyObject, Sendable {
    var id: String { get }
    /// Whether pre-roll audio may be pushed faster than realtime.
    var acceptsFasterThanRealtimeAudio: Bool { get }
    /// Requirement (not just an extension member) so calls on `any RealtimeProvider` dispatch dynamically.
    var wantsLiveVideo: Bool { get }
    var events: AsyncStream<RealtimeEvent> { get }
    func connect(_ config: RealtimeSessionConfig) async throws
    func sendAudio(_ pcm16k: Data)
    func sendFrame(_ frame: EncodedFrame)
    func injectContext(_ pack: ContextPack) async
    func injectNotice(_ text: String, priority: NoticePriority) async
    func sendToolResult(callID: String, outputJSON: String) async
    /// Stop the assistant's current speech (barge-in from app side).
    func interrupt()
    func close() async
    /// Providers without live video call this when the user stops talking and attach the result to the turn.
    func setTurnFrameSource(_ source: TurnFrameSource?)
}

public extension RealtimeProvider {
    /// Whether the provider wants the continuous live screen stream while active. Providers that pay
    /// per image (text models behind a cascade) say no and only get frames from explicit looks.
    var wantsLiveVideo: Bool { true }
    /// Live-video providers already see the screen; they ignore turn frames.
    func setTurnFrameSource(_ source: TurnFrameSource?) {}
}
