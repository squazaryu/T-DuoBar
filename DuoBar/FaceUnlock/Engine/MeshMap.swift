import CoreGraphics
import Foundation

/// Bands describe local displacement in normalized model space. They are
/// for visualization only, and are never an authentication threshold.
enum MatchBand: Int, CaseIterable, Sendable {
    case close, partial, far

    static let closeLimit: Float = 0.035
    static let partialLimit: Float = 0.075

    static func classify(_ value: Float) -> Self {
        if value < closeLimit { return .close }
        return value < partialLimit ? .partial : .far
    }

    var title: String {
        switch self {
        case .close: "Близко"
        case .partial: "Частично"
        case .far: "Далеко"
        }
    }
}

struct MeshMap: Sendable, Equatable {
    let points: [SIMD3<Float>]
    let distances: [Float]?
    var referenceViews: Int?
    var hasBlinkProfile = false
    var hasUpperNod = false
    var excluded = IndexSet()
    var adjusted: [Int: Float] = [:]
    var motion: Motion = []

    func distance(at index: Int) -> Float? {
        guard let distances, points.indices.contains(index), distances.indices.contains(index),
              !excluded.contains(index) else { return nil }
        let value = adjusted[index] ?? distances[index]
        return value.isFinite && value >= 0 ? value : nil
    }

    var counts: [Int] {
        var totals = Array(repeating: 0, count: MatchBand.allCases.count)
        guard distances != nil else { return totals }
        for i in points.indices {
            if let d = distance(at: i) { totals[MatchBand.classify(d).rawValue] += 1 }
        }
        return totals
    }
}

/// Same-buffer pairing avoids drawing a stale landmark map over a newer frame.
struct ScanPreview: Sendable {
    let frame: CGImage
    let mesh: MeshMap?
    let issue: MeshFailure?
    var displayOnly: Bool
    let reaction: ReactionStatus
    let liveWindowLeft: Int?
    let missingPose: Bool
    var detections: BackgroundDetections?

    init(frame: CGImage, mesh: MeshMap?, issue: MeshFailure?, displayOnly: Bool = false,
         reaction: ReactionStatus, liveWindowLeft: Int? = nil, missingPose: Bool = false) {
        self.frame = frame
        self.issue = issue
        self.reaction = reaction
        self.liveWindowLeft = reaction == .passed ? liveWindowLeft : nil
        self.missingPose = missingPose && reaction == .passed && issue == nil
        let restricted = displayOnly || reaction != .passed || issue != nil || missingPose
        self.displayOnly = restricted
        self.mesh = restricted ? mesh.map { MeshMap(points: $0.points, distances: nil) } : mesh
    }

    var size: CGSize { CGSize(width: frame.width, height: frame.height) }
}

/// Keep a single waiting preview during UI stalls. Lightweight timing records
/// still reach the journal, without queuing a video buffer for every callback.
final class PreviewMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var version = 0
    private var latest: ScanPreview?

    /// The capture queue reports progress immediately after its corresponding frame.
    var currentVersion: Int { lock.withLock { version } }

    func put(_ preview: ScanPreview?) -> Int {
        lock.withLock {
            version &+= 1
            latest = preview
            return version
        }
    }

    func take(_ requested: Int) -> ScanPreview? {
        lock.withLock {
            guard requested == version else { return nil }
            defer { latest = nil }
            return latest
        }
    }
}
