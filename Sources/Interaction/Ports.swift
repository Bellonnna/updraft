import Foundation
import UpdraftCore

/// Ports the interaction controller needs from lower layers. Concrete adapters live in the app target,
/// so this module never depends on CUA/Overlay/Capture implementations directly.

public enum Annotation: Sendable, Equatable {
    case point(x: Double, y: Double, label: String?)          // Quartz global points
    case circle(x: Double, y: Double, radius: Double, label: String?)
    case arrow(fromX: Double, fromY: Double, toX: Double, toY: Double, label: String?)
    case caption(String)
}

public protocol OverlaySink: Sendable {
    func show(_ a: Annotation) async
    func clear() async
}

public enum HUDState: String, Sendable { case off, standby, listening, thinking, speaking, acting }

public protocol HUDSink: Sendable {
    func setState(_ s: HUDState) async
    func toast(_ text: String) async
    func showTasks(_ tasks: [TaskSnapshot]) async
}

/// Fast-path actions the realtime model may call directly (single, unambiguous steps).
public protocol QuickActions: Sendable {
    var tools: [ToolSpec] { get }
    /// Returns a JSON string result for the model.
    func perform(name: String, argumentsJSON: String) async -> String
}

/// Produces the wake-time context pack from the local ring buffers.
public protocol ContextSource: Sendable {
    func snapshot(for source: WakeSource) async -> ContextPack
    /// Live frames while active (already redacted).
    func liveFrames() -> AsyncStream<EncodedFrame>
}

public protocol AudioIO: Sendable {
    /// 16 kHz mono PCM16 chunks from the microphone while active.
    func micStream() -> AsyncStream<Data>
    func play(_ pcm: Data, sampleRate: Int)
    func flushPlayback()
}

/// Trusted local approval surface (a real UI click / local hotkey). The model can never approve on its own:
/// anything it "hears" or "sees" could be prompt injection.
public protocol ConfirmationUI: Sendable {
    func requestApproval(taskID: TaskID, prompt: String) async -> Bool
}
