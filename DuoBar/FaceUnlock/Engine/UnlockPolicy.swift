import Foundation

/// Fixed acceptance limits for the password-unlock path.
///
/// These are first-calibration numbers, not a measured operating point for a
/// population. What was measured on this project:
/// - same face, 8 varied frames of one public portrait: SFace cosine 0.986…0.997,
///   shape distance 0.004…0.016, Vision distance 0.09…0.31;
/// - two different public portraits: SFace cosine 0.065, Vision distance 1.136.
/// The limits sit well inside those gaps (cosine ≥ 0.60, shape ≤ 0.075,
/// Vision ≤ 0.50) and all three signals must pass. They do not turn a camera
/// match into proof of identity; see README.
struct UnlockMatchPolicy: Equatable, Sendable {
    var minimumFaceSimilarity: Float
    var maximumShapeDistance: Float
    var maximumImageDistance: Float

    static let standard = UnlockMatchPolicy(
        minimumFaceSimilarity: 0.60, maximumShapeDistance: 0.075, maximumImageDistance: 0.50
    )

    enum Rejection: String, Equatable, Sendable {
        case incomplete, faceSimilarity, shapeDistance, imageDistance
    }

    enum Verdict: Equatable, Sendable {
        case accepted
        case rejected(Rejection)
    }

    func evaluate(_ score: FaceLabScore) -> Verdict {
        guard let cosine = score.faceCosine, let shape = score.shape?.distance else {
            return .rejected(.incomplete)
        }
        guard cosine.isFinite, shape.isFinite, score.overall.isFinite else { return .rejected(.incomplete) }
        guard cosine >= minimumFaceSimilarity else { return .rejected(.faceSimilarity) }
        guard shape <= maximumShapeDistance else { return .rejected(.shapeDistance) }
        guard score.overall <= maximumImageDistance else { return .rejected(.imageDistance) }
        return .accepted
    }
}
