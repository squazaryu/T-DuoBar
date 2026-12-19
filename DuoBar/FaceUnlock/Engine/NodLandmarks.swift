import Foundation
import simd

/// A pose-only sample never becomes a FaceGeometry, feature print or
/// embedding. Store just the stable upper landmarks in the aligned frame.
struct NodLandmarks {
    private struct Reading {
        let offset: SIMD2<Double>
        let points: [FacePoint]
    }

    private let indices: [Int]
    private let omitted: IndexSet
    private var readings: [Reading] = []
    private var preview: Reading?
    var hasPreview: Bool { preview != nil }

    init(frontal: FaceGeometry) {
        // Freeze the mask on the calibrated front, so speaking or closing
        // the jaw cannot move the boundary. Omit lids and irises as well.
        let front = frontal.alignedPoints
        let limit = min(front[4].y, front[13].y - 0.10)
        var movable = IndexSet(FaceEye.left.movable + FaceEye.right.movable)
        movable.formUnion(FaceGeometry.lips)
        movable.formUnion(IndexSet([172,136,150,149,176,148,152,377,400,378,379,365,397]))
        indices = (0..<468).filter { front[$0].y <= limit && !movable.contains($0) }
        omitted = IndexSet(integersIn: 0..<478).subtracting(IndexSet(indices))
    }

    mutating func add(_ shape: FaceGeometry, offset: SIMD2<Double>) -> Bool {
        guard preview == nil, indices.count >= 80, offset.y > 0 else { return false }
        let points = shape.alignedPoints
        if readings.count == 18 { readings.removeFirst() }
        readings.append(Reading(offset: offset, points: indices.map { points[$0] }))
        return true
    }

    /// Only used when a full neutral-expression cluster was unavailable.
    /// Three nearby observations are required even after a valid dwell.
    mutating func confirm() -> Bool {
        guard readings.count >= 3 else { return false }
        let nearby = readings.map { seed in
            readings.filter {
                simd_distance_squared($0.offset, seed.offset) <= 0.72 * 0.72 &&
                simd_dot($0.offset, seed.offset) > 0.70 * simd_length($0.offset) * simd_length(seed.offset)
            }
        }.max { $0.count < $1.count } ?? []
        guard nearby.count >= 3 else { return false }
        let center = nearby.reduce(SIMD2<Double>.zero) { $0 + $1.offset } / Double(nearby.count)
        let subset = nearby.sorted {
            simd_distance_squared($0.offset, center) < simd_distance_squared($1.offset, center)
        }.prefix(nearby.count >= 5 ? 5 : 3)
        func median<T: Comparable>(_ values: [T]) -> T { values.sorted()[values.count / 2] }
        let points = indices.indices.map { i in
            FacePoint(median(subset.map { $0.points[i].x }),
                      median(subset.map { $0.points[i].y }),
                      median(subset.map { $0.points[i].z }))
        }
        let offset = SIMD2(median(subset.map { $0.offset.x }), median(subset.map { $0.offset.y }))
        preview = Reading(offset: offset, points: points)
        readings.removeAll()
        return true
    }

    func supports(_ offset: SIMD2<Double>) -> Bool {
        guard let preview, offset.y >= 0.35 else { return false }
        return simd_distance_squared(preview.offset, offset) <= 0.72 * 0.72 &&
            simd_dot(preview.offset, offset) > 0.70 * simd_length(preview.offset) * simd_length(offset)
    }

    func map(for shape: FaceGeometry, offset: SIMD2<Double>) -> MeshMap? {
        guard let preview, supports(offset) else { return nil }
        var distances = [Float](repeating: -1, count: 478)
        let aligned = shape.alignedPoints
        for (index, point) in zip(indices, preview.points) {
            distances[index] = simd_distance(aligned[index], point)
        }
        return MeshMap(points: shape.imagePoints, distances: distances, excluded: omitted, motion: .upperFace)
    }
}

extension NodLandmarks {
    func archive() -> NodLandmarksArchive? {
        guard let preview else { return nil }
        return NodLandmarksArchive(indices: indices, omitted: Array(omitted),
                                   offset: preview.offset, points: preview.points)
    }

    init?(archive: NodLandmarksArchive) {
        guard archive.indices.count == archive.points.count, archive.indices.count >= 80,
              archive.indices.allSatisfy({ (0..<478).contains($0) }),
              archive.points.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }),
              archive.offset.x.isFinite, archive.offset.y.isFinite
        else { return nil }
        indices = archive.indices
        omitted = IndexSet(archive.omitted.filter { (0..<478).contains($0) })
        readings = []
        preview = Reading(offset: archive.offset, points: archive.points)
    }
}
