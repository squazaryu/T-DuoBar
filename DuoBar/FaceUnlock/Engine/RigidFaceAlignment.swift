import simd

/// One rigid frame and one uniform scale per mesh. No query/reference fitting.
struct RigidFaceAlignment {
    private let center: FacePoint
    private let span: Float
    private let axes: simd_float3x3
    let orientation: FacePoint?

    // Paired landmarks lateral to the eye corners, outside lids and irises.
    private static let lateralPairs = [(130, 359), (113, 342), (124, 353), (35, 265)]
    private static let forehead = [10, 109, 338, 67, 297, 151]
    // In the canonical mesh this centroid has a similar depth to the forehead.
    // Using the chin here makes opening the jaw pitch the entire face.
    private static let midface = [4, 51, 281, 116, 345, 117, 346, 118, 347]

    init?(_ raw: [FacePoint]) {
        guard raw.count >= 468 else { return nil }
        let center = (raw[33] + raw[263]) * 0.5
        let eyeLine = raw[263] - raw[33]
        let span = simd_length(eyeLine)
        guard span.isFinite, span > 0.01 else { return nil }

        // Equal contributions per direction prevent a single wide pair from
        // dominating. Reject collapsed, reversed and inconsistent pairs.
        let initialX = eyeLine / span
        var horizontal = initialX
        var supportingPairs = 0
        for (a, b) in Self.lateralPairs {
            let line = raw[b] - raw[a]
            let width = simd_length(line)
            guard (0.75...1.65).contains(width / span) else { continue }
            let direction = line / width
            guard simd_dot(direction, initialX) > 0.90 else { continue }
            horizontal += direction
            supportingPairs += 1
        }

        func centroid(_ indices: [Int]) -> FacePoint {
            indices.reduce(FacePoint.zero) { $0 + raw[$1] } / Float(indices.count)
        }
        let vertical = centroid(Self.midface) - centroid(Self.forehead)
        let fallback = center - raw[10]
        let upperX = simd_normalize(horizontal)
        let verticalSpan = simd_length(simd_cross(upperX, vertical)) / span
        let supported = supportingPairs >= 2 && (0.30...1.55).contains(verticalSpan)
            && simd_dot(vertical, fallback) > 0

        // A partial or non-anatomical layout can still be normalized, but
        // two corners and one forehead point alone cannot certify orientation.
        let x = supported ? upperX : initialX
        let normal = simd_cross(x, supported ? vertical : fallback)
        let length = simd_length(normal)
        guard length.isFinite, length > 0.01 else { return nil }
        let z = normal / length
        self.center = center
        self.span = span
        self.axes = simd_float3x3(columns: (x, simd_cross(z, x), z)).transpose
        self.orientation = supported ? z : nil
    }

    func transform(_ point: FacePoint) -> FacePoint {
        axes * ((point - center) / span)
    }
}
