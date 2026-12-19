import Foundation

/// Serialized form of one enrollment reference. It is encoded as a binary
/// property list and sealed by `FaceSampleStore` (AES-GCM) before it is
/// written to disk; the plaintext never exists as a file.
struct FacePoseLibraryViewArchive: Codable {
    var offset: SIMD2<Double>
    var shape: FaceGeometry
}

struct NodLandmarksArchive: Codable {
    var indices: [Int]
    var omitted: [Int]
    var offset: SIMD2<Double>
    var points: [FacePoint]
}

struct FacePoseLibraryArchive: Codable {
    var baseline: FaceLabAngles
    var frontal: FaceGeometry
    var neutralAxis: SIMD2<Double>?
    var views: [[FacePoseLibraryViewArchive]]
    var upperNod: NodLandmarksArchive?
    var sawPartialNod: Bool
}

struct FaceReferenceArchive: Codable {
    static let currentVersion = 1
    var version: Int
    var angles: FaceLabAngles
    var quality: Float
    var embedding: [Float]
    /// `VNFeaturePrintObservation` archived with `NSKeyedArchiver`; it supports
    /// secure coding, so `computeDistance` works on the restored object.
    var featurePrint: Data
    var geometry: FaceGeometry
    var poses: FacePoseLibraryArchive?
    var eyelids: BlinkProfile?
    var templatePoints: [FacePoint]
    var referenceViews: Int?
    var hasUpperNod: Bool
    var hasBlinkProfile: Bool
}
