import CoreGraphics

/// Aggregate diagnostic categories, never used to suppress a second face.
/// No bounding box or landmark is persisted.
enum DetectorConflict: String, Sendable, CaseIterable {
    case overlap, edge, distinct, meshOnly, both, separateBackground
    case meshOverlap, meshApart, meshWithoutBox, meshIncomplete

    var title: String {
        switch self {
        case .overlap: "Рамки Vision перекрываются"
        case .edge: "Рамка Vision у края круга"
        case .distinct: "Раздельные рамки Vision"
        case .meshOnly: "Несколько лиц по MediaPipe"
        case .both: "Несколько лиц по обоим детекторам"
        case .separateBackground: "Отдельная область на фоне"
        case .meshOverlap: "Сетки перекрылись при одной рамке Vision"
        case .meshApart: "Раздельные сетки при одной рамке Vision"
        case .meshWithoutBox: "Несколько сеток без рамки Vision"
        case .meshIncomplete: "Не удалось проверить границы двух сеток"
        }
    }

    /// Diagnostics after a failed selection only. No coordinates leave the video queue.
    func rejectionDetail(visionCount: Int, meshes: [[FacePoint]]) -> Self {
        guard self == .meshOnly else { return self }
        guard visionCount == 1 else { return .meshWithoutBox }
        guard meshes.count == 2, let a = TrackedSubject.meshBounds(meshes[0]),
              let b = TrackedSubject.meshBounds(meshes[1]) else { return .meshIncomplete }
        return a.intersects(b) ? .meshOverlap : .meshApart
    }

    static func classify(boxes: [CGRect], meshMultiple: Bool) -> Self? {
        if meshMultiple { return boxes.count > 1 ? .both : .meshOnly }
        guard boxes.count > 1 else { return nil }
        if boxes.count == 2 {
            let a = boxes[0], b = boxes[1]
            let shared = a.intersection(b)
            let area = shared.width * shared.height
            let union = a.width * a.height + b.width * b.height - area
            if !shared.isEmpty, union > 0, area / union >= 0.75 { return .overlap }
        }
        if boxes.contains(where: { hypot($0.midX - 0.5, $0.midY - 0.5) + max($0.width, $0.height) / 2 > 0.46 }) {
            return .edge
        }
        return .distinct
    }
}
