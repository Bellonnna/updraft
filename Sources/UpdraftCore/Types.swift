import Foundation

// MARK: - Identifiers

public struct TaskID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let raw: String
    public init(_ raw: String = String(UUID().uuidString.prefix(8)).lowercased()) { self.raw = raw }
    public var description: String { raw }
}

// MARK: - Interaction mode

/// Off → Standby (local ring buffer only, nothing uploaded) → Active (streaming to the realtime model).
public enum InteractionMode: String, Sendable, Codable {
    case off, standby, active
}

public enum WakeSource: String, Sendable, Codable {
    case hotkey, wakeWord, click, taskEvent, providerStandby
    /// The user typed instead of talking (meetings, quiet places): no microphone uplink, no pre-roll audio.
    case typed
}

// MARK: - Context captured around a wake

public struct EncodedFrame: Sendable, Codable {
    public var jpeg: Data
    public var capturedAt: Date
    public var displayID: UInt32
    /// Size in pixels of the encoded image (after downscale).
    public var pixelWidth: Int
    public var pixelHeight: Int
    /// Points-per-pixel scale used to map model pixel coords back to screen points.
    public var pointsPerPixel: Double
    /// Optional single-frame H.264 IDR (Annex-B) of the same image, for providers that only take video (MOSS-Live).
    public var h264AnnexB: Data?
    public init(jpeg: Data, capturedAt: Date, displayID: UInt32, pixelWidth: Int, pixelHeight: Int, pointsPerPixel: Double,
                h264AnnexB: Data? = nil) {
        self.jpeg = jpeg; self.capturedAt = capturedAt; self.displayID = displayID
        self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight; self.pointsPerPixel = pointsPerPixel
        self.h264AnnexB = h264AnnexB
    }
}

/// Cheap semantic events kept for ~60 s in standby (app switches, focus, selection…).
public struct TimelineEvent: Sendable, Codable {
    public enum Kind: String, Sendable, Codable { case appActivated, windowTitle, focusedElement, selection, clipboardKind, userSpeech }
    public var kind: Kind
    public var at: Date
    public var app: String?
    public var detail: String
    public init(kind: Kind, at: Date, app: String? = nil, detail: String) {
        self.kind = kind; self.at = at; self.app = app; self.detail = detail
    }
}

/// What gets injected into the realtime session when the user wakes the assistant.
public struct ContextPack: Sendable, Codable {
    public var wakeSource: WakeSource
    public var wokeAt: Date
    /// 16 kHz mono PCM16 little-endian audio captured *before* the wake.
    public var preRollAudio: Data?
    /// Local transcript of the pre-roll audio, for providers that only accept realtime-paced audio.
    public var preRollTranscript: String?
    /// The frame at wake time first, then older change keyframes (newest → oldest).
    public var frames: [EncodedFrame]
    public var timeline: [TimelineEvent]

    public init(wakeSource: WakeSource, wokeAt: Date = Date(), preRollAudio: Data? = nil,
                preRollTranscript: String? = nil, frames: [EncodedFrame] = [], timeline: [TimelineEvent] = []) {
        self.wakeSource = wakeSource; self.wokeAt = wokeAt; self.preRollAudio = preRollAudio
        self.preRollTranscript = preRollTranscript; self.frames = frames; self.timeline = timeline
    }

    /// Human-readable summary of the timeline, e.g. for text-only injection.
    public func timelineSummary(maxItems: Int = 12) -> String {
        let fmt = DateFormatter(); fmt.dateFormat = "HH:mm:ss"
        return timeline.suffix(maxItems).map { e in
            "[\(fmt.string(from: e.at))] \(e.kind.rawValue)\(e.app.map { " @\($0)" } ?? ""): \(e.detail)"
        }.joined(separator: "\n")
    }
}

// MARK: - Tasks

public struct TaskSpec: Sendable, Codable {
    public var goal: String
    /// Free-form context from the interaction layer (what the user said / saw).
    public var context: String
    public var executorHint: String?
    public var needsGUI: Bool
    public init(goal: String, context: String = "", executorHint: String? = nil, needsGUI: Bool = false) {
        self.goal = goal; self.context = context; self.executorHint = executorHint; self.needsGUI = needsGUI
    }
}

public enum TaskState: Sendable, Equatable, Codable {
    case queued
    case running
    case waitingConfirmation(prompt: String)
    case waitingEvent(description: String)
    case succeeded(summary: String)
    case failed(message: String)
    case cancelled

    public var isTerminal: Bool {
        switch self { case .succeeded, .failed, .cancelled: true; default: false }
    }
}

public struct TaskSnapshot: Sendable, Codable {
    public var id: TaskID
    public var spec: TaskSpec
    public var executorID: String
    public var state: TaskState
    public var lastProgress: String?
    public var createdAt: Date
    public var updatedAt: Date
}

/// The user's answer to a confirmation, from a physical click on the local approval card.
public enum ConfirmDecision: Sendable, Equatable { case deny, once, always }

/// Events an executor emits while working.
public enum ExecEvent: Sendable, Equatable {
    case started(sessionRef: String?)
    case progress(String)
    /// Executor wants a human decision before a consequential step. `allowAlways`: the executor's tool can
    /// remember an approval itself (Codex per-app approvals), so the user may also choose 始终允许.
    case needsConfirmation(prompt: String, allowAlways: Bool = false)
    case artifact(name: String, path: String)
    case done(summary: String)
}

public struct ExecutorCaps: OptionSet, Sendable, Codable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let gui = ExecutorCaps(rawValue: 1 << 0)
    public static let shell = ExecutorCaps(rawValue: 1 << 1)
    public static let code = ExecutorCaps(rawValue: 1 << 2)
    public static let web = ExecutorCaps(rawValue: 1 << 3)
}

// MARK: - Hub → interaction layer

public enum NoticePriority: Int, Sendable, Codable, Comparable {
    case ambient = 0      // HUD only
    case normal = 1       // say it when the user is not talking
    case urgent = 2       // interrupt / wake from standby
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

public enum HubEvent: Sendable {
    case taskChanged(TaskSnapshot)
    case progress(TaskID, String)
    case needsConfirmation(TaskID, prompt: String, allowAlways: Bool = false)
}
