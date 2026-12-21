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
    /// One-sentence news that stays on screen (also over full-screen apps) until clicked; clicking calls `onClick`.
    /// `sound`: a soft chime, off during calls.
    func notice(_ text: String, sound: Bool, onClick: @escaping @Sendable () -> Void) async
    /// Remove the notice (it was said or is out of date).
    func clearNotice() async
}

public extension HUDSink {
    func notice(_ text: String, sound: Bool, onClick: @escaping @Sendable () -> Void) async { await toast(text) }
    func clearNotice() async {}
}

/// Fast-path actions the realtime model may call directly (single, unambiguous steps).
/// On-demand vision ("voice always on, vision on demand"). Nothing is sent to a model unless a look is taken.
public enum LookTarget: String, Sendable, CaseIterable {
    case pointer      // crop around the mouse: for "this / here"
    case focus        // the focused AX element plus margin
    case screen       // the display under the mouse
    case all          // multi-display composite (main display large, others as thumbnails)
}

public struct LookShot: Sendable {
    public let id: String
    public let frame: EncodedFrame
    /// Human/model-readable note on what the image covers.
    public let note: String
    public init(id: String, frame: EncodedFrame, note: String) { self.id = id; self.frame = frame; self.note = note }
}

public protocol VisionSource: Sendable {
    /// Grab from the in-memory latest frame(s); does not start a new capture.
    func look(_ target: LookTarget) async throws -> LookShot
    /// Map a pixel in a previous shot to global screen points. Throws if the display layout changed since.
    func toGlobal(shotID: String, x: Double, y: Double) async throws -> (x: Double, y: Double)
    /// Local sentinel: yields whenever the target region changes visibly. Cancel the consuming task to stop.
    func watch(_ target: LookTarget, threshold: Double) -> AsyncStream<Void>
    /// Capture one app's own window (works for background windows and under Stage Manager; never activates the app).
    func lookApp(_ app: String) async throws -> LookShot
    /// 32×32 luminance of the latest captured screen, for cheap "did anything change" checks. nil if unknown.
    func screenSignature() async -> [UInt8]?
    /// Owner of the topmost normal window at a global point (ignoring Updraft's own windows). nil if unknown.
    func windowOwner(atX x: Double, y: Double) async -> WindowOwner?
}

public extension VisionSource {
    func screenSignature() async -> [UInt8]? { nil }
    func windowOwner(atX x: Double, y: Double) async -> WindowOwner? { nil }
}

/// The app owning the topmost ordinary window at a screen point.
public struct WindowOwner: Sendable, Equatable {
    public let name: String
    public let bundleID: String?
    public init(name: String, bundleID: String?) { self.name = name; self.bundleID = bundleID }
    /// Whether `app` (a name or bundle id, as the model passes it) refers to this owner.
    public func matches(_ app: String) -> Bool {
        if let bundleID, bundleID.caseInsensitiveCompare(app) == .orderedSame { return true }
        return name.caseInsensitiveCompare(app) == .orderedSame || name.localizedCaseInsensitiveContains(app)
    }
}

public struct VisionUnsupported: Error, CustomStringConvertible {
    public var description: String { "这个截图来源不支持按应用窗口截图" }
}

public extension VisionSource {
    func lookApp(_ app: String) async throws -> LookShot { throw VisionUnsupported() }
}

public protocol QuickActions: Sendable {
    var tools: [ToolSpec] { get }
    /// Returns a JSON string result for the model.
    func perform(name: String, argumentsJSON: String) async -> String
    /// Release engine resources (AX enablement in other apps) when the assistant stands by or stops.
    func release() async
}

public extension QuickActions {
    func release() async {}
}

/// Produces the wake-time context pack from the local ring buffers.
public protocol ContextSource: Sendable {
    func snapshot(for source: WakeSource) async -> ContextPack
    /// Live frames while active (already redacted).
    func liveFrames() -> AsyncStream<EncodedFrame>
    /// Change the live frame rate while active (pacing for live-video providers).
    func setLiveFPS(_ fps: Int) async
}

public extension ContextSource {
    func setLiveFPS(_ fps: Int) async {}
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
