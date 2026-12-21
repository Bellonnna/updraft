import Foundation

/// A point in image pixel coordinates, with origin at the top-left corner.
public struct GroundedPoint: Sendable, Equatable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public enum GroundingAnswer: Sendable, Equatable {
    case point(GroundedPoint)
    case notFound(String)
}

public protocol ScreenGrounder: Sendable {
    /// `imageJPEG` is `pixelWidth`×`pixelHeight`. Returns a point inside the image or .notFound with a short reason.
    func locate(imageJPEG: Data, pixelWidth: Int, pixelHeight: Int, target: String) async throws -> GroundingAnswer
}
