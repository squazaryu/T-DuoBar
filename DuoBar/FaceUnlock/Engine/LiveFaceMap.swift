import Foundation
import MediaPipeTasksVision
import simd

/// A nod can move the jaw coefficient even when the lips are stationary.
/// Only enrollment views after neutral calibration may use this cross-check.
/// Never change the signals supplied to the blink, frontal or comparison gates.
struct NodExpression {
    let mouthActive: Bool
    let eyesVisible: Bool

    init?(pose: FacePoseLibrary.Nod, shape: FaceGeometry, expression: FaceExpression) {
        let front = FaceExpression.openings(pose.frontal.alignedPoints)
        let current = FaceExpression.openings(shape.alignedPoints)
        guard (0.09...0.65).contains(front.left), (0.09...0.65).contains(front.right),
              (0...0.23).contains(front.lips),
              (0...0.65).contains(current.left), (0...0.65).contains(current.right),
              (0...1).contains(current.lips) else { return nil }

        if pose.chinRaised {
            // Reconsider only a borderline image-plane opening. Real changes
            // in aligned lip spacing, the jaw, or lip expression still block.
            guard (0.21..<0.24).contains(expression.lipGap),
                  expression.jawOpen < 0.15, expression.mouthMovement < 0.20,
                  current.lips < 0.21, abs(current.lips - front.lips) <= 0.025,
                  current.left >= front.left * 0.72, current.right >= front.right * 0.72
            else { return nil }
            let chin = shape.alignedPoints[152].y - pose.frontal.alignedPoints[152].y
            guard (-0.08...0.03).contains(chin) else { return nil }
            eyesVisible = expression.eyesOpen
            mouthActive = false
            return
        }

        // Require a visible aperture in BOTH coordinate systems. A blink,
        // wink or a markedly smaller opening still suspends collection.
        eyesVisible = max(expression.leftBlink, expression.rightBlink) < 0.50 &&
            min(expression.leftGap, expression.rightGap) > 0.085 &&
            current.left >= max(0.105, front.left * 0.72) &&
            current.right >= max(0.105, front.right * 0.72)
        mouthActive = expression.jawOpen >= 0.30 || expression.mouthMovement >= 0.52 ||
            expression.lipGap >= 0.21 || current.lips >= 0.23 ||
            abs(current.lips - front.lips) > 0.045
    }
}

/// Only for interpreting the current frame. A label never substitutes for a
/// detector, grants a reaction or changes the enrolled identity measurements.
struct FaceActivity {
    let hiddenEye: FaceEye?
    let movingMouth: Bool
    let quiet: Bool
    let canRecordSide: Bool
    private let eyesVisible: Bool

    enum CapturePlan: Equatable {
        case full, upperOnly, skip(FaceLabCapture.Issue)
    }

    func capturePlan(motionOnly: Bool, down: Bool, supportsUpperNod: Bool) -> CapturePlan {
        if down && !eyesVisible { return .skip(.nodEyes) }
        if motionOnly && down && movingMouth && supportsUpperNod { return .upperOnly }
        if let issue = recordingIssue(motionOnly: motionOnly, down: down) { return .skip(issue) }
        return .full
    }

    func recordingIssue(motionOnly: Bool, down: Bool) -> FaceLabCapture.Issue? {
        if down && hiddenEye != nil { return .nodEyes }
        guard !(motionOnly ? canRecordSide : quiet) else { return nil }
        if movingMouth { return down ? .nodMouth : .relaxMouth }
        return down ? .nodEyes : .openEyes
    }

    init(shape: FaceGeometry, expression: FaceExpression, yaw: Double, reference: FaceGeometry?,
         recentlyMovingMouth: Bool = false, nod: NodExpression? = nil) {
        let raw = shape.imagePoints
        func width(_ eye: FaceEye) -> Float {
            let vector = raw[eye.outer] - raw[eye.inner]
            return hypot(vector.x, vector.y)
        }
        let left = width(.left), right = width(.right)
        let narrow = min(left, right) / max(0.001, max(left, right))
        // A turn alone is not evidence that an eye has disappeared. Require
        // foreshortening in the measured image too, independent of mirroring.
        let turned = abs(yaw) > 0.27 || abs(shape.orientation?.x ?? 0) > 0.30
        hiddenEye = turned && narrow < 0.76 ? (left < right ? .left : .right) : nil
        eyesVisible = hiddenEye == nil && (nod?.eyesVisible ?? expression.eyesOpen)
        var parted = false
        if let reference {
            let p = reference.alignedPoints
            let span = simd_distance(p[61], p[291])
            if span > 0.10 {
                let gap = abs(p[13].y - p[14].y) / span
                parted = expression.jawOpen > 0.05 && expression.lipGap > gap + 0.065
            }
        }
        movingMouth = recentlyMovingMouth || parted || (nod?.mouthActive ?? expression.mouthActive)
        quiet = expression.suitableForReference && !movingMouth && hiddenEye == nil
        if let hiddenEye {
            let near: FaceEye = hiddenEye == .left ? .right : .left
            canRecordSide = !movingMouth && near.activation(expression) < 0.40 && near.gap(expression) > 0.105
        } else if let nod {
            canRecordSide = !movingMouth && nod.eyesVisible
        } else {
            canRecordSide = quiet
        }
    }
}

/// Avoid flashing the jaw colors during a brief pause between syllables.
/// Only expression signals are used. This never uses a microphone.
struct MouthMotionWindow {
    private var previous: (time: TimeInterval, gap: Float, jaw: Float)?
    private var lastMovement: TimeInterval?

    mutating func activity(shape: FaceGeometry, expression: FaceExpression, yaw: Double,
                           reference: FaceGeometry?, pose: FacePoseLibrary.Nod?, at time: TimeInterval) -> FaceActivity {
        let nod = pose.flatMap { NodExpression(pose: $0, shape: shape, expression: expression) }
        let recent = observe(expression, at: time, nod: nod)
        return FaceActivity(shape: shape, expression: expression, yaw: yaw, reference: reference,
                            recentlyMovingMouth: recent, nod: nod)
    }

    mutating func observe(_ expression: FaceExpression, at time: TimeInterval, nod: NodExpression? = nil) -> Bool {
        guard time.isFinite else { self = Self(); return false }
        if let previous, time <= previous.time || time - previous.time > 0.25 { self = Self() }
        let changed = previous.map {
            abs(expression.lipGap - $0.gap) > 0.05 && abs(expression.jawOpen - $0.jaw) > 0.035
        } ?? false
        previous = (time, expression.lipGap, expression.jawOpen)
        if changed || (nod?.mouthActive ?? expression.mouthActive) {
            lastMovement = time
        }
        return lastMovement.map { time - $0 < 0.18 } ?? false
    }
}

extension MeshMap {
    struct Motion: OptionSet, Sendable {
        let rawValue: UInt8
        static let blink = Self(rawValue: 1)
        static let expression = Self(rawValue: 2)
        static let foreshortened = Self(rawValue: 4)
        static let upperFace = Self(rawValue: 8)
    }

    mutating func excludeIrises() {
        // Iris position follows the gaze. The global metric also excludes it.
        if points.count == 478 { excluded.insert(integersIn: 468..<478) }
    }
}

extension FaceGeometry {
    static let lips: IndexSet = {
        var points = IndexSet()
        for edge in FaceLandmarker.lipsConnections {
            points.insert(edge.start)
            points.insert(edge.end)
        }
        return points
    }()

    /// Preserve both the raw distances and all original vertices. Only the
    /// reported displacements for supported lid movement are adjusted.
    func liveMap(comparedTo reference: Self, expression: FaceExpression,
                 activity: FaceActivity, blink: BlinkProfile?) -> MeshMap {
        var map = self.map(comparedTo: reference)
        map.excludeIrises()
        let target = reference.alignedPoints

        for eye in FaceEye.allCases {
            if eye == activity.hiddenEye {
                map.excluded.formUnion(IndexSet(eye.outline))
                map.motion.insert(.foreshortened)
                continue
            }
            let gap = eye.gap(expression)
            let activation = eye.activation(expression)
            let extent = blink?[eye]
            let narrowing = extent.map { 1 - gap / $0.openGap } ?? 0
            guard activation >= 0.40 || gap < 0.105 || (activation >= 0.25 && narrowing > 0.18) else { continue }

            // An ambiguous expression or missing calibration is unmeasured.
            // Do not manufacture a zero residual or a green mark.
            guard let extent, activation >= 0.22, narrowing > 0.12,
                  let axes = eye.coordinates(reference) else {
                map.excluded.formUnion(IndexSet(eye.movable))
                map.motion.insert(.expression)
                continue
            }
            let progress = min(1, max(0, (extent.openGap - gap) / (extent.openGap - extent.closedGap)))
            let offsets = extent.travel
            for (i, id) in eye.movable.enumerated() {
                let expected = target[id] + axes.down * (axes.span * progress * offsets[i])
                map.adjusted[id] = simd_distance(alignedPoints[id], expected)
            }
            map.motion.insert(.blink)
        }

        if activity.movingMouth {
            // Use the enrolled shape for the boundary so the moving chin
            // cannot move the mask. Leave the upper cheeks and nose visible.
            let line = (target[61].y + target[291].y) * 0.5
            map.excluded.formUnion(Self.lips)
            for i in 0..<468 where target[i].y >= line ||
                (target[i].y > line - 0.16 && abs(target[i].x) < 0.35) {
                map.excluded.insert(i)
            }
            map.motion.insert(.expression)
        }
        return map
    }
}
