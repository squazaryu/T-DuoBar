import Foundation
import simd

/// Only geometry from one enrollment, in camera coordinates. The temporary
/// buffers go away once each supported pose has been reduced to a median.
struct FacePoseLibrary {
    private struct Observation {
        let offset: SIMD2<Double>
        let shape: FaceGeometry
        let quality: Float
        let direction: FaceLabDirection?
    }

    private struct View {
        let offset: SIMD2<Double>
        let shape: FaceGeometry
        var radius: Double { simd_length(offset) }
    }

    private static let sectors = 8
    private static let rings = 3
    static let capacity = 1 + sectors * rings
    private static let bucketLimit = 9
    let baseline: FaceLabAngles
    let frontal: FaceGeometry
    private var neutralAxis: SIMD2<Double>?
    private var buckets = [[Observation]](repeating: [], count: capacity - 1)
    private var frozen: [[View]]?
    private var confirmed: [Int: View] = [:]
    private var lastOffer: TimeInterval?
    private var upperNod: NodLandmarks?
    private var sawPartialNod = false

    init(baseline: FaceLabAngles, frontal: FaceGeometry, neutralOrientations: [SIMD3<Float>] = []) {
        self.baseline = baseline
        self.frontal = frontal
        upperNod = NodLandmarks(frontal: frontal)
        let axes = neutralOrientations.compactMap(Self.angles)
        if axes.count >= 3 {
            neutralAxis = Self.median(axes)
        } else {
            neutralAxis = nil
        }
    }

    var count: Int { 1 + (frozen ?? fuse()).reduce(0) { $0 + $1.count } }
    var hasUpperNod: Bool { upperNod?.hasPreview == true }
    var hasRequiredViews: Bool { count >= 5 || (hasUpperNod && count >= 4) }

    func upperNodMap(for shape: FaceGeometry, at angles: FaceLabAngles) -> MeshMap? {
        guard hasUpperNod, let delta = offset(for: angles, orientation: shape.orientation),
              angles.pitch - baseline.pitch >= 0.04 else { return nil }
        return upperNod?.map(for: shape, offset: delta)
    }

    mutating func finish() {
        guard frozen == nil else { return }
        let full = fuse()
        frozen = full
        // A later return through the same arc can supply a complete view.
        if !hasUpperNod || (full.joined().count >= 4 && full.joined().contains(where: { upperNod?.supports($0.offset) == true })) {
            upperNod = nil
        }
        buckets.removeAll()
        confirmed.removeAll()
        lastOffer = nil
    }

    private static func angles(_ normal: SIMD3<Float>) -> SIMD2<Double>? {
        guard normal.z > 0.25, (0.98...1.02).contains(simd_length(normal)) else { return nil }
        let x = Double(normal.x), y = Double(normal.y), z = Double(normal.z)
        return SIMD2(atan2(x, z), atan2(-y, hypot(x,z)))
    }

    private static func median(_ values: [SIMD2<Double>]) -> SIMD2<Double> {
        func middle(_ axis: Int) -> Double {
            let v = values.map { $0[axis] }.sorted()
            return (v[(v.count - 1) / 2] + v[v.count / 2]) / 2
        }
        return SIMD2(middle(0), middle(1))
    }

    /// Each estimate has its own zero at the user's starting camera tilt.
    /// Never substitute Vision for missing mesh evidence in this check.
    func nod(at angles: FaceLabAngles, orientation: SIMD3<Float>?, maintaining: Bool = false) -> Nod? {
        guard baseline.isUsable, angles.isUsable, let neutralAxis, let orientation,
              let axis = Self.angles(orientation) else { return nil }
        let mesh = axis - neutralAxis
        let pitch = angles.pitch - baseline.pitch
        let yaw = abs(angles.yaw - baseline.yaw)
        // A raised chin can enlarge the apparent gap between the lips.
        // This evidence is for expression filtering only. Upward motion
        // still has to pass the standard sector classifier.
        if (-0.45 ... -0.08).contains(pitch), (-0.50 ... -0.06).contains(mesh.y),
           yaw <= 0.16, abs(mesh.x) <= min(0.18, -mesh.y) {
            return Nod(reachesSector: false, frontal: frontal, chinRaised: true)
        }
        // A weak downward component of a sideways sweep is not a nod.
        guard (0.020...0.45).contains(pitch), (0.020...0.50).contains(mesh.y),
              yaw < 0.16, abs(mesh.x) < 0.165,
              yaw <= pitch * 1.6 + 0.02, abs(mesh.x) <= mesh.y + 0.03 else { return nil }
        // Small turns are enough only when both estimates point down and
        // lateral motion does not dominate. The normal dwell still applies.
        let downward = pitch >= (maintaining ? 0.040 : 0.050) &&
            mesh.y >= (maintaining ? 0.050 : 0.060) && yaw < 0.12 && abs(mesh.x) <= mesh.y
        return Nod(reachesSector: downward, frontal: frontal)
    }

    struct Nod {
        let reachesSector: Bool
        let frontal: FaceGeometry
        var chinRaised = false
    }

    /// The library uses one coordinate system for the whole enrollment.
    private func offset(for angles: FaceLabAngles, orientation: SIMD3<Float>?) -> SIMD2<Double>? {
        guard baseline.isUsable, angles.isUsable else { return nil }
        let yaw = angles.yaw - baseline.yaw, pitch = angles.pitch - baseline.pitch
        guard abs(yaw) <= 0.72, abs(pitch) <= 0.60 else { return nil }
        if let neutralAxis {
            guard let orientation, let axis = Self.angles(orientation) else { return nil }
            let delta = axis - neutralAxis
            guard abs(delta.x) < 0.86, abs(delta.y) < 0.72 else { return nil }
            return delta / SIMD2(0.165, 0.12)
        }
        return SIMD2(yaw / 0.19, pitch / 0.135)
    }

    private func slot(for offset: SIMD2<Double>, direction: FaceLabDirection? = nil) -> Int? {
        // A large Vision angle must not credit the opposite mesh sector.
        // Require only the sign and a small margin for compressed depth.
        if direction == .down && offset.y < 0.17 { return nil }
        if direction == .up && offset.y > -0.17 { return nil }
        let reach = simd_length(offset)
        guard reach >= 0.35 else { return nil }
        let ring = reach < 1.38 ? 0 : (reach < 2.32 ? 1 : 2)
        let angle = atan2(offset.y, offset.x) * Double(Self.sectors) / (2 * .pi)
        return ring * Self.sectors + (Int(angle.rounded()) + Self.sectors) % Self.sectors
    }

    func wantsView(at angles: FaceLabAngles, time: TimeInterval, orientation: SIMD3<Float>? = nil) -> Bool {
        guard frozen == nil, time.isFinite, lastOffer.map({ time >= $0 + 0.095 }) ?? true,
              let offset = offset(for: angles, orientation: orientation), let index = slot(for: offset) else { return false }
        let captured = buckets[index]
        return captured.count < Self.bucketLimit || !captured.contains { simd_distance($0.offset, offset) < 0.22 }
    }

    func supports(_ angles: FaceLabAngles, orientation: SIMD3<Float>?, direction: FaceLabDirection? = nil) -> Bool {
        guard let offset = offset(for: angles, orientation: orientation) else { return false }
        return slot(for: offset, direction: direction) != nil
    }

    func supportsUpperNod(_ angles: FaceLabAngles, orientation: SIMD3<Float>?) -> Bool {
        guard neutralAxis != nil, angles.pitch - baseline.pitch >= 0.04,
              let delta = offset(for: angles, orientation: orientation),
              delta.y >= 0.35, delta.y >= abs(delta.x) * 0.65 else { return false }
        return true
    }

    @discardableResult
    mutating func add(_ geometry: FaceGeometry, angles: FaceLabAngles, quality: Float, at time: TimeInterval,
                      direction: FaceLabDirection? = nil, upperOnly: Bool = false) -> Bool {
        // Reject duplicate or implausibly close timestamps. A distinct frame at
        // the capture pipeline's highest cadence (29 ms) remains eligible.
        guard frozen == nil, time.isFinite, lastOffer.map({ time - $0 + 1e-9 >= 0.029 }) ?? true,
              FaceLabCaptureQuality.accepts(quality, motionOnly: true),
              let offset = offset(for: angles, orientation: geometry.orientation),
              let index = slot(for: offset, direction: direction) else { return false }
        if direction == .down, supportsUpperNod(angles, orientation: geometry.orientation) {
            let added = upperNod?.add(geometry, offset: offset) == true
            if upperOnly {
                if added {
                    sawPartialNod = true
                    lastOffer = time
                }
                return added
            }
        } else if upperOnly { return false }
        lastOffer = time
        let sample = Observation(offset: offset, shape: geometry, quality: quality, direction: direction)
        if buckets[index].count < Self.bucketLimit {
            buckets[index].append(sample)
        } else if let direction, confirmed[index] == nil {
            // Keep room for a fresh, stable hold even after a quick, scattered pass.
            let oldest = buckets[index].firstIndex { $0.direction != direction } ?? 0
            buckets[index].remove(at: oldest)
            buckets[index].append(sample)
        } else if let weakest = buckets[index].indices.min(by: {
            merit(buckets[index][$0]) < merit(buckets[index][$1])
        }), merit(sample) > merit(buckets[index][weakest]) {
            buckets[index][weakest] = sample
        }
        // A valid observation can confirm the dwell even if the buffer was full.
        return true
    }

    private func merit(_ sample: Observation) -> Float {
        let sector = atan2(sample.offset.y, sample.offset.x) * Double(Self.sectors) / (2 * .pi)
        let offAxis = abs(sector - sector.rounded())
        return sample.quality + Float(0.08 * simd_length(sample.offset) - 0.16 * offAxis)
    }

    /// At a cell boundary the observations can be split across two cells.
    /// Only combine geometrically nearby views in the same direction.
    private func medianView(around seed: Observation, in all: [Observation]) -> View? {
        let nearby = all.filter {
            simd_distance_squared($0.offset, seed.offset) <= 0.72 * 0.72 &&
            simd_dot($0.offset, seed.offset) > 0.70 * simd_length($0.offset) * simd_length(seed.offset)
        }
        guard nearby.count >= 3 else { return nil }
        let cluster = nearby.sorted {
            simd_distance_squared($0.offset, seed.offset) < simd_distance_squared($1.offset, seed.offset)
        }.prefix(nearby.count >= 5 ? 5 : 3)
        guard let merged = FaceGeometry.aggregate(cluster.map(\.shape)) else { return nil }
        return View(offset: Self.median(cluster.map(\.offset)), shape: merged)
    }

    /// Preserve a usable median for each completed direction, even if later
    /// observations would evict its supporting frames from the rolling buffers.
    mutating func confirm(_ direction: FaceLabDirection) -> Bool {
        guard frozen == nil else { return false }
        let candidates = buckets.flatMap { $0 }.filter { $0.direction == direction }
        for seed in candidates.sorted(by: { merit($0) > merit($1) }) {
            guard let index = slot(for: seed.offset), confirmed[index] == nil,
                  let view = medianView(around: seed, in: candidates), slot(for: view.offset) == index else { continue }
            confirmed[index] = view
            if direction == .down { upperNod = nil }
            return true
        }
        return direction == .down && sawPartialNod && upperNod?.confirm() == true
    }

    private func fuse() -> [[View]] {
        var result = [[View]](repeating: [], count: Self.sectors)
        let all = buckets.flatMap { $0 }
        for (index, bucket) in buckets.enumerated() where !bucket.isEmpty {
            if let view = confirmed[index] {
                result[index % Self.sectors].append(view)
                continue
            }
            for seed in bucket.sorted(by: { merit($0) > merit($1) }) {
                guard let view = medianView(around: seed, in: all), slot(for: view.offset) == index else { continue }
                result[index % Self.sectors].append(view)
                break
            }
        }
        return result
    }

    /// Interpolate in angle, never by similarity to the query face. Interpolate
    /// between measured radii first, then blend nearby directions continuously.
    func template(at angles: FaceLabAngles, orientation: SIMD3<Float>? = nil) -> FaceGeometry? {
        guard let query = offset(for: angles, orientation: orientation) else { return nil }
        // Never use an interpolated jaw or a frontal fallback in a pose
        // where the only measured reference was the upper part of the face.
        if angles.pitch - baseline.pitch >= 0.04 && upperNod?.supports(query) == true { return nil }
        let radius = simd_length(query)
        if radius < 0.01 { return frontal }
        let unit = query / radius
        var inputs: [(shape: FaceGeometry, weight: Float)] = []
        for ray in frozen ?? fuse() where !ray.isEmpty {
            var low: View?
            var high: View?
            for view in ray {
                if view.radius < radius { low = view }
                else { high = view; break }
            }
            guard let anchor = high ?? low else { continue }
            let start = low?.radius ?? 0
            let extent = max(0.0001, anchor.radius - start)
            let t = high == nil ? 1 : min(1, max(0, (radius - start) / extent))
            if high == nil && radius - start > 1.08 { continue }
            if high != nil && extent > 3.5 && radius - start > 1 && anchor.radius - radius > 1 { continue }
            let interpolated = (low?.offset ?? .zero) * (1 - t) + anchor.offset * t
            let cosine = simd_dot(unit, simd_normalize(interpolated))
            let error = simd_distance_squared(interpolated, query)
            guard cosine > 0.62, error < 1.44 else { continue }
            if error < 1e-10 && t >= 0.99999 { return anchor.shape }
            let taper = (1 - error / 1.44) * (cosine - 0.62)
            let weight = Float(taper * taper / max(error, 0.0025))
            if t > 0 { inputs.append((anchor.shape, weight * Float(t))) }
            if t < 1 { inputs.append((low?.shape ?? frontal, weight * Float(1 - t))) }
        }
        if inputs.isEmpty { return radius < 1.05 ? frontal : nil }
        return FaceGeometry.blend(inputs)
    }
}

extension FacePoseLibrary {
    /// The finished library only: frozen rays, the upper-nod preview and the
    /// calibration fields are all `template(at:)` and `upperNodMap` need.
    func archive() -> FacePoseLibraryArchive {
        let rays = (frozen ?? fuse()).map { ray in
            ray.map { FacePoseLibraryViewArchive(offset: $0.offset, shape: $0.shape) }
        }
        return FacePoseLibraryArchive(baseline: baseline, frontal: frontal, neutralAxis: neutralAxis,
                                      views: rays, upperNod: upperNod?.archive(), sawPartialNod: sawPartialNod)
    }

    init?(archive: FacePoseLibraryArchive) {
        guard archive.views.count == Self.sectors,
              archive.baseline.isUsable,
              archive.frontal.alignedPoints.count == 478,
              archive.views.allSatisfy({ ray in
                  ray.allSatisfy { $0.shape.alignedPoints.count == 478 && $0.offset.x.isFinite && $0.offset.y.isFinite }
              })
        else { return nil }
        var restoredNod: NodLandmarks?
        if let nod = archive.upperNod {
            guard let decoded = NodLandmarks(archive: nod) else { return nil }
            restoredNod = decoded
        }
        self.init(baseline: archive.baseline, frontal: archive.frontal)
        neutralAxis = archive.neutralAxis
        frozen = archive.views.map { ray in ray.map { View(offset: $0.offset, shape: $0.shape) } }
        sawPartialNod = archive.sawPartialNod
        upperNod = restoredNod
    }
}
