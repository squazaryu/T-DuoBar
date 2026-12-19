import CoreGraphics
import simd

/// Geometry continuity for a single attempt. This cannot identify a person.
/// A failed track must be replaced explicitly before another subject is selected.
struct TrackedSubject {
    enum Selection: Equatable, Sendable {
        case subject(vision: Int, mesh: Int, background: Bool)
        case ambiguous
        case missing
    }

    /// Camera coordinates, unmirrored, origin at the top left. Avoid lid,
    /// pupil and mouth landmarks that move during the reaction itself.
    private struct Anchor {
        let box: CGRect
        let time: Double
        let points: [FacePoint]
        let span: Float
        let proportions: SIMD3<Float>
        let normal: SIMD3<Float>?
        let noseBridge: Float
        var center: FacePoint { (points[0] + points[3]) * 0.5 }
        var visionBox: CGRect {
            CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
        }

        init?(box: CGRect, landmarks: [FacePoint], at time: Double) {
            let points = [33, 133, 362, 263, 1].map { landmarks[$0] }
            let across = points[3] - points[0]
            let span = simd_length(across)
            guard span.isFinite, span > 0.03, across.x > Float(box.width) * 0.28,
                  points[0].x < points[1].x, points[1].x < points[2].x,
                  points[2].x < points[3].x else { return nil }
            let proportions = SIMD3(
                simd_distance(points[0], points[1]),
                simd_distance(points[2], points[3]),
                simd_distance((points[0] + points[3]) * 0.5, points[4])
            ) / span
            guard (0.08...0.48).contains(proportions.x),
                  (0.08...0.48).contains(proportions.y),
                  (0.08...0.95).contains(proportions.z) else { return nil }
            self.box = box
            self.time = time
            self.points = points
            self.span = span
            self.proportions = proportions
            self.normal = RigidFaceAlignment(landmarks)?.orientation
            self.noseBridge = simd_distance((points[0] + points[3]) * 0.5, landmarks[4]) / span
        }

        static func boxFollows(_ box: CGRect, _ previous: CGRect) -> Bool {
            let shared = box.intersection(previous)
            return !shared.isEmpty &&
                shared.width * shared.height >= 0.58 * max(box.width * box.height, previous.width * previous.height)
        }

        func agrees(with marks: VisionAnchor, box: CGRect) -> Bool {
            let shared = box.intersection(visionBox)
            guard !shared.isEmpty, shared.width * shared.height >=
                    0.85 * max(box.width * box.height, visionBox.width * visionBox.height) else { return false }
            func xy(_ p: FacePoint) -> SIMD2<Float> { SIMD2(p.x, p.y) }
            let first = xy((points[0] + points[1]) * 0.5)
            let second = xy((points[2] + points[3]) * 0.5)
            let spacing = simd_distance(marks.firstEye, marks.secondEye) / simd_distance(first, second)
            return (0.87...1.13).contains(spacing) &&
                simd_distance(first, marks.firstEye) < 0.10 * span &&
                simd_distance(second, marks.secondEye) < 0.10 * span &&
                simd_distance(xy(points[4]), marks.nose) < 0.16 * span
        }

        func staysNear(_ other: Anchor, scale: ClosedRange<Float>, maxMotion: Float) -> Bool {
            scale.contains(span / other.span) && zip(points, other.points).allSatisfy {
                simd_distance($0, $1) < other.span * maxMotion
            }
        }

        // Local motion and the reference established by the blink are separate
        // checks. A smooth path alone may never replace the original reference.
        func deviation(from last: Anchor, fixed: Anchor) -> FrameDecision? {
            guard Self.boxFollows(box, last.box) else { return .trackBox }
            guard (0.75...1.33).contains(span / last.span),
                  (0.65...1.54).contains(span / fixed.span) else { return .trackScale }
            for (a, b) in zip(points, last.points) {
                let displacement = SIMD2(a.x - b.x, a.y - b.y)
                guard simd_length(displacement) <= 0.27 * min(span, last.span),
                      simd_distance((a - center) / span, (b - last.center) / last.span) <= 0.19
                else { return .anchorJump }
            }
            let change = simd_abs(proportions - fixed.proportions)
            guard change.x <= 0.10, change.y <= 0.10 else { return .trackShape }
            guard change.z <= 0.16 else { return .trackNose }
            return offset(from: fixed) <= 0.70 ? nil : .trackDrift
        }

        private func offset(from fixed: Anchor) -> Float {
            let delta = center - fixed.center
            return simd_length(SIMD2(delta.x, delta.y)) / fixed.span
        }

        /// Only a continuously observed, single face can wait for a smaller
        /// turn. These limits never admit a frame for capture.
        func canWait(for deviation: FrameDecision, last: Anchor, fixed: Anchor) -> Bool {
            guard offset(from: fixed) <= 1, time - last.time <= 0.16,
                  (0.9...1.11).contains(span / last.span) else { return false }
            if deviation == .trackDrift { return true }
            guard deviation == .trackNose, let normal, let initial = fixed.normal,
                  let prior = last.normal, simd_distance(normal, initial) > 0.24,
                  simd_distance(normal, prior) < 0.14 else { return false }
            // A projected change in nose length has to follow the neighboring
            // nose landmark as well. An isolated landmark jump is not a turn.
            let tip = proportions.z - fixed.proportions.z
            let bridge = noseBridge - fixed.noseBridge
            return abs(tip) < 0.24 && abs(tip - bridge) < 0.045
        }
    }

    private var previous: Anchor?
    private var fixed: Anchor?
    private var confirmed = false
    private var lost = false
    private var held = false
    private var meshGap: (at: Double, before: Anchor, returned: Bool)?
    var isVerifyingMesh: Bool { meshGap?.returned == true }
    private var pauseStart: Double?
    private var stableReturns = 0
    private(set) var reason: FrameDecision?
    var isRecentering: Bool { pauseStart != nil }

    var hasAnchor: Bool { previous != nil && !lost }

    /// Ignore a single missing or inconsistent Vision rectangle during
    /// enrollment only if the same five landmarks remain continuously visible.
    /// Do not sample the suspect frame or replace either tracking anchor.
    mutating func holdForVision(vision: [CGRect], meshes: [[FacePoint]], at time: Double) -> Bool {
        guard confirmed, !lost, !held, meshGap == nil, pauseStart == nil, let previous, let fixed,
              vision.count <= 1, meshes.count == 1, let points = meshes.first,
              time > previous.time, time - previous.time <= 0.14 else { return false }
        if let rectangle = vision.first {
            guard Self.normalized(rectangle), !Anchor.boxFollows(rectangle, previous.visionBox),
                  !rectangle.intersection(previous.visionBox).isEmpty,
                  FaceAssociation.isConsistent(visionBox: rectangle, points: points) else { return false }
        }
        guard Self.meshBounds(points) != nil,
              FaceAssociation.isConsistent(visionBox: previous.visionBox, points: points),
              let current = Anchor(box: previous.box, landmarks: points, at: time),
              current.deviation(from: previous, fixed: fixed) == nil,
              current.staysNear(previous, scale: 0.93...1.07, maxMotion: 0.10) else { return false }
        held = true
        reason = vision.isEmpty ? .visionGap : .boxRecovery
        return true
    }

    /// Withhold one empty result or one near-identical pair. Never choose
    /// either disputed mesh, update an anchor or use a rectangle alone.
    mutating func holdForMesh(box: CGRect, evidence: VisionAnchor, meshes: [[FacePoint]], at time: Double) -> Bool {
        guard confirmed, !lost, !held, meshGap == nil, pauseStart == nil, let previous, let fixed,
              time > previous.time, time - previous.time <= 0.14, Self.normalized(box),
              previous.agrees(with: evidence, box: box) else { return false }
        if !meshes.isEmpty {
            // Compare every point in camera space, including predicted depth.
            // A common bounding box or a single plausible mesh is insufficient.
            guard meshes.count == 2, meshes.allSatisfy({ Self.meshBounds($0) != nil }),
                  zip(meshes[0], meshes[1]).allSatisfy({
                      simd_distance($0, $1) < 0.045 * previous.span
                  }) else { return false }
            let currentBox = CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
            for points in meshes {
                guard FaceAssociation.isConsistent(visionBox: box, points: points),
                      let current = Anchor(box: currentBox, landmarks: points, at: time),
                      current.agrees(with: evidence, box: box),
                      current.deviation(from: previous, fixed: fixed) == nil,
                      current.staysNear(previous, scale: 0.94...1.06, maxMotion: 0.08) else { return false }
            }
        }
        meshGap = (time, previous, false)
        reason = meshes.isEmpty ? .meshGap : .meshConflictPause
        return true
    }

    mutating func confirmReaction() {
        guard !lost, !confirmed, let previous else { return }
        fixed = previous
        confirmed = true
    }

    mutating func choose(vision: [CGRect], meshes: [[FacePoint]], at time: Double,
                         allowRecovery: Bool = false) -> Selection {
        reason = nil
        guard !lost, time.isFinite else { return reject(.missing, reason: .trackTime) }
        if let previous, time <= previous.time || time > previous.time + ReactionGate.maximumGap {
            return reject(.missing, reason: .trackTime)
        }
        let single = allowRecovery && confirmed && !held && vision.count == 1 && meshes.count == 1
        if let gap = meshGap, !single || time <= gap.at || time - gap.at > 0.24 {
            return reject(.missing, reason: .noGeometry)
        }
        // The user must be back within two seconds. If the first good
        // frame met that deadline, allow one timely confirmation only.
        let expired = pauseStart.map { time - $0 > 2 } ?? false
        let confirming = stableReturns == 1 && previous.map { time - $0.time <= 0.14 } == true
        if pauseStart != nil, !single || (expired && !confirming) {
            return reject(.missing, reason: .trackRecoveryExpired)
        }
        let canPause = single && meshGap == nil && !expired
        guard !vision.isEmpty, !meshes.isEmpty else { return reject(.missing) }
        let boxes = vision.map { CGRect(x: $0.origin.x, y: 1 - $0.maxY, width: $0.size.width, height: $0.size.height) }
        let bounds = meshes.compactMap { Self.meshBounds($0) }
        guard boxes.allSatisfy(Self.normalized), bounds.count == meshes.count,
              Self.disjoint(boxes), Self.disjoint(bounds) else { return reject(.ambiguous, reason: .trackBounds) }

        var selected: (vision: Int, mesh: Int, anchor: Anchor)?
        var rejected: FrameDecision?
        for i in vision.indices {
            let box = boxes[i]
            // A small framing warning on an already associated, unique
            // subject must not be confused with losing the entire track.
            if previous == nil {
                guard Self.eccentricity(box) <= 0.20,
                      FaceLabCapture.framingIssue(vision[i], imageSize: CGSize(width: 1, height: 1)) == nil
                else { continue }
            }
            for j in meshes.indices where FaceAssociation.isConsistent(visionBox: vision[i], points: meshes[j]) {
                guard let current = Anchor(box: box, landmarks: meshes[j], at: time) else {
                    rejected = .trackBounds
                    continue
                }
                if let previous, let fixed {
                    if let deviation = current.deviation(from: previous, fixed: fixed) {
                        guard canPause, current.canWait(for: deviation, last: previous, fixed: fixed) else {
                            rejected = deviation
                            continue
                        }
                        pauseStart = pauseStart ?? time
                        stableReturns = 0
                        reason = deviation == .trackDrift ? .positionRecovery : .turnRecovery
                    } else if pauseStart != nil {
                        stableReturns += 1
                        if stableReturns >= 2 {
                            pauseStart = nil
                            stableReturns = 0
                        } else {
                            reason = .trackSettling
                        }
                    }
                }
                guard selected == nil else { return reject(.ambiguous) }
                selected = (i, j, current)
            }
        }
        guard let selected else {
            return reject(vision.count > 1 || meshes.count > 1 ? .ambiguous : .missing, reason: rejected)
        }
        if let gap = meshGap, let previous {
            // Two close, full detections must return within the original
            // reaction window. The first cannot earn time or end a scan.
            guard selected.anchor.staysNear(previous, scale: 0.92...1.08, maxMotion: 0.14) else {
                return reject(.missing, reason: .anchorJump)
            }
            if gap.returned {
                // Two individually small steps must not move the subject
                // outside the same bound relative to the last clean frame.
                guard selected.anchor.staysNear(gap.before, scale: 0.92...1.08, maxMotion: 0.14) else {
                    return reject(.missing, reason: .anchorJump)
                }
                meshGap = nil
            } else {
                meshGap?.returned = true
                reason = .trackSettling
            }
        }
        let box = boxes[selected.vision]
        let mesh = bounds[selected.mesh]
        let footprint = box.union(mesh)
        for i in boxes.indices where i != selected.vision {
            guard Self.isBackground(boxes[i], beside: box, footprint: footprint) else { return reject(.ambiguous) }
        }
        for j in bounds.indices where j != selected.mesh {
            guard Self.isBackground(bounds[j], beside: mesh, footprint: footprint) else { return reject(.ambiguous) }
        }
        if fixed == nil { fixed = selected.anchor }
        previous = selected.anchor
        held = false
        return .subject(vision: selected.vision, mesh: selected.mesh,
                        background: vision.count > 1 || meshes.count > 1)
    }

    private mutating func reject(_ result: Selection, reason: FrameDecision? = nil) -> Selection {
        self.reason = reason
        pauseStart = nil
        meshGap = nil
        stableReturns = 0
        if previous != nil {
            previous = nil
            fixed = nil
            lost = true
        }
        return result
    }

    private static func normalized(_ box: CGRect) -> Bool {
        box.origin.x.isFinite && box.origin.y.isFinite && box.size.width > 0 && box.size.height > 0 &&
            box.minX >= 0 && box.minY >= 0 && box.maxX <= 1 && box.maxY <= 1
    }

    /// A duplicate from one detector is ambiguous even if it is off to one
    /// side. Do not collapse duplicate boxes or meshes inside the tracker.
    private static func disjoint(_ boxes: [CGRect]) -> Bool {
        for i in boxes.indices where boxes[..<i].contains(where: { $0.intersects(boxes[i]) }) {
            return false
        }
        return true
    }

    static func meshBounds(_ points: [FacePoint], clipped: Bool = false) -> CGRect? {
        guard points.count == 478, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
        else { return nil }
        var lo = SIMD2<Float>(repeating: .infinity), hi = -lo
        for point in points.prefix(468) {
            let xy = SIMD2(point.x, point.y)
            lo = simd_min(lo, xy)
            hi = simd_max(hi, xy)
        }
        let box = CGRect(x: CGFloat(lo.x), y: CGFloat(lo.y), width: CGFloat(hi.x - lo.x), height: CGFloat(hi.y - lo.y))
        let bounds = clipped ? box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1)) : box
        return normalized(bounds) ? bounds : nil
    }

    private static func eccentricity(_ box: CGRect) -> CGFloat {
        hypot(box.midX - 0.5, box.midY - 0.5)
    }

    private static func isBackground(_ other: CGRect, beside target: CGRect, footprint: CGRect) -> Bool {
        let padded = footprint.insetBy(dx: -0.025 * footprint.width, dy: -0.025 * footprint.height)
        return !padded.intersects(other) &&
            other.width <= target.width * 0.70 && other.height <= target.height * 0.70 &&
            eccentricity(other) >= max(0.23, eccentricity(target) + 0.08)
    }
}
