import CoreVideo
import Foundation
import MediaPipeTasksCommon
import MediaPipeTasksVision
import simd

typealias FacePoint = SIMD3<Float>

/// Relative shape in units of the outer eye-corner span. Depth is predicted
/// from RGB by Face Landmarker. This value never grants access to anything.
struct FaceGeometry: Sendable, Codable {
    private let points: [FacePoint]
    var alignedPoints: [FacePoint] { points }
    let imagePoints: [FacePoint]
    /// Local +Z in the unmirrored camera frame. Synthesized shapes have no camera pose.
    let orientation: SIMD3<Float>?
    private static let count = 478
    private static let surfaceCount = 468 // The remaining points follow the irises.

    init?(landmarks: [FacePoint], aspectHeightOverWidth aspect: Float) {
        guard landmarks.count >= Self.count, aspect.isFinite, aspect > 0 else { return nil }
        let raw = landmarks.prefix(Self.count).map { FacePoint($0.x, $0.y * aspect, $0.z) }
        guard raw.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else { return nil }
        guard let alignment = RigidFaceAlignment(raw) else { return nil }
        let aligned = raw.map { alignment.transform($0) }
        guard aligned.allSatisfy({ simd_length($0) < 4 }) else { return nil }
        points = aligned
        orientation = alignment.orientation
        imagePoints = Array(landmarks.prefix(Self.count))
    }

    private init(aligned: [FacePoint]) {
        points = aligned
        orientation = nil
        // Uniform fit of the static view. Keep all points, including the chin,
        // inside the viewport even when the measured proportions vary.
        let lo = aligned.reduce(FacePoint(repeating: .infinity)) { simd_min($0, $1) }
        let hi = aligned.reduce(FacePoint(repeating: -.infinity)) { simd_max($0, $1) }
        let span = max(hi.x - lo.x, hi.y - lo.y, 0.01)
        let offset = (hi + lo) / 2
        imagePoints = aligned.map { ($0 - offset) * (0.92 / span) + FacePoint(0.5, 0.5, 0) }
    }

    func map(comparedTo reference: Self? = nil) -> MeshMap {
        MeshMap(points: imagePoints, distances: reference.map { anchor in
            zip(points, anchor.points).map { simd_distance($0, $1) }
        })
    }

    static func blend(_ views: [(shape: Self, weight: Float)]) -> Self? {
        guard !views.isEmpty, views.allSatisfy({ $0.weight.isFinite && $0.weight > 0 }) else { return nil }
        if views.count == 1 { return Self(aligned: views[0].shape.points) }
        let total = views.reduce(Float.zero) { $0 + $1.weight }
        guard total.isFinite, total > 0 else { return nil }
        var points = [FacePoint](repeating: .zero, count: count)
        for (shape, weight) in views {
            let fraction = weight / total
            for index in points.indices { points[index] += shape.points[index] * fraction }
        }
        return Self(aligned: points)
    }

    /// Median coordinates limit the contribution of a single noisy pose.
    static func aggregate(_ views: [Self]) -> Self? {
        guard !views.isEmpty else { return nil }
        let merged = (0..<count).map { index -> FacePoint in
            let values = views.map { $0.points[index] }
            return FacePoint(median(values.map(\.x)), median(values.map(\.y)), median(values.map(\.z)))
        }
        return Self(aligned: merged)
    }

    func distance(to other: Self) -> Float {
        Self.median(zip(points, other.points).prefix(Self.surfaceCount).map { simd_distance($0, $1) })
    }

    private static func median(_ values: [Float]) -> Float {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }
}

enum MeshFailure: String, Error, Equatable, Sendable {
    case model, inference, noMesh, multiple, invalid, coverage

    var title: String {
        switch self {
        case .model: "Модель не загрузилась"
        case .inference: "Сбой обработки формы"
        case .noMesh: "Нет точек лица"
        case .multiple: "Несколько лиц"
        case .invalid: "Неполная геометрия"
        case .coverage: "Недостаточно ракурсов"
        }
    }
}

/// Created lazily on the video queue. The model is part of the signed bundle.
final class MeshEstimator {
    private let engine: FaceLandmarker

    init(url: URL?) throws {
        guard let url else { throw MeshFailure.model }
        var options = FaceLandmarkerOptions()
        options.baseOptions.modelAssetPath = url.path
        options.runningMode = .image
        options.numFaces = 2
        options.outputFaceBlendshapes = true
        engine = try FaceLandmarker(options: options)
    }

    func detections(in buffer: CVPixelBuffer) throws -> MeshDetections {
        let result = try engine.detect(image: MPImage(pixelBuffer: buffer))
        let ratio = Float(CVPixelBufferGetHeight(buffer)) / Float(CVPixelBufferGetWidth(buffer))
        return MeshDetections(landmarks: result.faceLandmarks.map { face in
            face.map { FacePoint($0.x, $0.y, $0.z) }
        }, expressions: result.faceBlendshapes, aspect: ratio)
    }

    func boxes(in buffer: CVPixelBuffer) throws -> [CGRect] {
        try detections(in: buffer).landmarks.map {
            guard let box = TrackedSubject.meshBounds($0, clipped: true) else { throw MeshFailure.invalid }
            return box
        }
    }

    func estimate(in buffer: CVPixelBuffer) throws -> FaceGeometry {
        try analyze(in: buffer).geometry
    }

    func analyze(in buffer: CVPixelBuffer) throws -> (geometry: FaceGeometry, expression: FaceExpression?) {
        let frame = try detections(in: buffer)
        guard frame.landmarks.count <= 1 else { throw MeshFailure.multiple }
        return try frame.sample(at: 0)
    }
}

/// The detector returns landmarks and expression coefficients in parallel.
/// Keep their original order until the tracker has resolved one unique pair.
struct MeshDetections {
    let landmarks: [[FacePoint]]
    let expressions: [Classifications]
    let aspect: Float

    func sample(at index: Int) throws -> (geometry: FaceGeometry, expression: FaceExpression?) {
        guard landmarks.indices.contains(index) else { throw MeshFailure.noMesh }
        guard let geometry = FaceGeometry(landmarks: landmarks[index], aspectHeightOverWidth: aspect)
        else { throw MeshFailure.invalid }
        guard expressions.count == landmarks.count else { return (geometry, nil) }
        let categories = expressions[index].categories
        guard let left = categories.first(where: { $0.categoryName == "eyeBlinkLeft" })?.score,
              let right = categories.first(where: { $0.categoryName == "eyeBlinkRight" })?.score,
              let jaw = categories.first(where: { $0.categoryName == "jawOpen" })?.score
        else { return (geometry, nil) }
        var expression = FaceExpression(points: geometry.imagePoints, aspect: aspect,
                                        leftBlink: left, rightBlink: right, jawOpen: jaw)
        let extra = categories.lazy.filter {
            switch $0.categoryName {
            case "jawLeft", "jawRight", "mouthFunnel", "mouthPucker": return $0.score.isFinite
            default: return false
            }
        }.map(\.score).max()
        expression?.mouthMovement = extra ?? 0
        return (geometry, expression)
    }
}

struct ShapeComparison: Equatable, Sendable {
    let distance: Float?
    let enrolledViews: Int
    let queryViews: Int
    let failure: MeshFailure?
    var map: MeshMap?

    /// For an actual measurement every query frame supplies its angle-matched
    /// reference. Aggregate both trios with the same robust estimator.
    static func compare(reference: [FaceGeometry], samples: [FaceGeometry], failure: MeshFailure?,
                        enrolledViews: Int? = nil) -> Self {
        let views = enrolledViews ?? reference.count
        let probes = samples.count
        guard views >= 3, probes >= 2, reference.count >= 3,
              enrolledViews == nil || reference.count == probes,
              let template = FaceGeometry.aggregate(reference),
              let attempt = FaceGeometry.aggregate(samples) else {
            return Self(distance: nil, enrolledViews: views, queryViews: probes, failure: failure ?? .coverage)
        }
        return Self(distance: template.distance(to: attempt), enrolledViews: views, queryViews: probes, failure: nil,
                    map: attempt.map(comparedTo: template))
    }
}
