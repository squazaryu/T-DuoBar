import Foundation
import simd

/// Positions are anatomical. Only the renderer mirrors the camera image.
enum FaceEye: CaseIterable, Sendable {
    case left, right

    var outer: Int { self == .left ? 263 : 33 }
    var inner: Int { self == .left ? 362 : 133 }
    var lids: [Int] {
        switch self {
        case .left: [249,390,373,374,380,381,382,466,388,387,386,385,384,398]
        case .right: [7,163,144,145,153,154,155,246,161,160,159,158,157,173]
        }
    }
    var surround: [Int] {
        switch self {
        case .left: [252,253,254,255,256,257,258,259,260,286,339,341,359,414,463,467]
        case .right: [22,23,24,25,26,27,28,29,30,56,110,112,130,190,243,247]
        }
    }
    var movable: [Int] { lids + surround }
    var outline: [Int] { movable + [outer, inner] }

    func gap(_ value: FaceExpression) -> Float { self == .left ? value.leftGap : value.rightGap }
    func activation(_ value: FaceExpression) -> Float { self == .left ? value.leftBlink : value.rightBlink }

    /// Local eyelid heights in units of eye width, independent of roll and scale.
    func coordinates(_ shape: FaceGeometry) -> (mid: FacePoint, down: FacePoint, span: Float)? {
        let p = shape.alignedPoints
        let axis = p[inner] - p[outer]
        let width = simd_length(axis)
        guard (0.10...0.60).contains(width) else { return nil }
        let x = axis / width
        let y = FacePoint(0, 1, 0) - x * x.y
        guard simd_length(y) > 0.7 else { return nil }
        return ((p[inner] + p[outer]) * 0.5, simd_normalize(y), width)
    }

    func heights(_ shape: FaceGeometry) -> [Float]? {
        guard let eye = coordinates(shape) else { return nil }
        let points = shape.alignedPoints
        return movable.map { simd_dot(points[$0] - eye.mid, eye.down) / eye.span }
    }
}

/// The reference contains only per-lid changes from the verified enrollment
/// blink. This calibration is used for the live overlay, never for admission.
struct BlinkProfile: Sendable, Codable {
    struct Lid: Sendable, Codable {
        let openGap: Float
        let closedGap: Float
        let travel: [Float]
    }
    let left: Lid
    let right: Lid

    subscript(_ eye: FaceEye) -> Lid { eye == .left ? left : right }
}

/// A short buffer on the serial video queue. No images, complete meshes,
/// identity vectors or samples from later comparisons are retained here.
struct BlinkProfileCapture {
    private struct Sample {
        let time: TimeInterval
        let expression: FaceExpression
        let left: [Float]
        let right: [Float]
    }
    private var samples: [Sample] = []

    mutating func observe(_ shape: FaceGeometry?, expression: FaceExpression?, at time: TimeInterval) {
        guard let shape, let expression, time.isFinite,
              let left = FaceEye.left.heights(shape), let right = FaceEye.right.heights(shape) else {
            self = Self()
            return
        }
        if let previous = samples.last, time <= previous.time || time - previous.time > 0.14 {
            samples.removeAll(keepingCapacity: true)
        }
        samples.removeAll { time - $0.time > 1.2 }
        if samples.count >= 40 { samples.removeFirst() }
        samples.append(Sample(time: time, expression: expression, left: left, right: right))
    }

    mutating func finish(verified interval: ClosedRange<TimeInterval>?) -> BlinkProfile? {
        defer { self = Self() }
        guard let interval else { return nil }
        let before = samples.filter { $0.time < interval.lowerBound && $0.expression.eyesOpen }.suffix(3)
        let after = samples.filter { $0.time > interval.upperBound && $0.expression.eyesOpen }.prefix(3)
        let movement = samples.filter { interval.contains($0.time) }
        guard before.count >= 2, after.count >= 2, movement.count >= 2 else { return nil }
        let resting = Array(before) + Array(after)
        func median(_ input: [Float]) -> Float {
            let ordered = input.sorted()
            return (ordered[(ordered.count - 1) / 2] + ordered[ordered.count / 2]) / 2
        }
        func profile(_ eye: FaceEye) -> BlinkProfile.Lid? {
            let openGap = median(resting.map { eye.gap($0.expression) })
            let peak = movement.filter { eye.activation($0.expression) >= 0.52 }
                .min { eye.gap($0.expression) < eye.gap($1.expression) }
            guard let peak else { return nil }
            let closedGap = eye.gap(peak.expression)
            guard openGap - closedGap >= 0.05, closedGap < openGap * 0.70 else { return nil }
            let closed = eye == .left ? peak.left : peak.right
            let travel = closed.indices.map { i in
                closed[i] - median(resting.map { (eye == .left ? $0.left : $0.right)[i] })
            }
            guard travel.allSatisfy({ $0.isFinite && abs($0) <= 0.48 }) else { return nil }
            return .init(openGap: openGap, closedGap: closedGap, travel: travel)
        }
        guard let left = profile(.left), let right = profile(.right) else { return nil }
        return BlinkProfile(left: left, right: right)
    }
}
