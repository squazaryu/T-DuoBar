import Vision

/// A single, matched pair from one camera frame. Geometry, expression, Vision
/// features, and crop must always refer to the same spatially tracked subject.
struct SubjectFrame {
    var face: VNFaceObservation?
    var shape: FaceGeometry?
    var expression: FaceExpression?
    var issue: FaceLabCapture.Issue?
    var conflict: DetectorConflict?
    var failure: MeshFailure?
    var rejection: FrameDecision?
    var held = false
    var guidance: MeshMap?
    var detections: BackgroundDetections?

    var matched: Bool { face != nil && shape != nil && expression != nil }
    var canFinalizeEnrollment: Bool { !held && matched && issue == nil }

    /// Do not run an additional landmark request on every frame with an
    /// ordinary separated background object. Only a gap or overlap needs it.
    static func needsVisionAnchor(_ meshes: [[FacePoint]]) -> Bool {
        if meshes.isEmpty { return true }
        guard meshes.count == 2, let first = TrackedSubject.meshBounds(meshes[0]),
              let second = TrackedSubject.meshBounds(meshes[1]) else { return false }
        return first.intersects(second)
    }

    static func resolve(vision: [VNFaceObservation], detections: MeshDetections, at time: Double,
                        track: inout TrackedSubject, allowHold: Bool, evidence: VisionAnchor? = nil) -> Self {
        let boxes = vision.map(\.boundingBox)
        let meshes = detections.landmarks
        let conflict = DetectorConflict.classify(boxes: boxes, meshMultiple: meshes.count > 1)
        let wasTracking = track.hasAnchor
        let details = conflict.map { _ in
            BackgroundDetections(visionBoxes: boxes,
                                 meshBoxes: meshes.compactMap { TrackedSubject.meshBounds($0, clipped: true) })
        }
        if allowHold, track.holdForVision(vision: boxes, meshes: meshes, at: time) {
            return Self(issue: .holdSteady, rejection: track.reason ?? .visionGap, held: true,
                        guidance: MeshMap(points: meshes[0], distances: nil))
        }
        if allowHold, boxes.count == 1, let box = boxes.first, let evidence,
           meshes.isEmpty || meshes.count == 2, detections.expressions.count == meshes.count,
           FaceLabCapture.framingIssue(box, imageSize: CGSize(width: 1, height: 1)) == nil,
           track.holdForMesh(box: box, evidence: evidence, meshes: meshes, at: time) {
            return Self(issue: .holdSteady, conflict: conflict, failure: meshes.isEmpty ? .noMesh : .multiple,
                        rejection: track.reason, held: true)
        }
        let selection = track.choose(vision: boxes, meshes: meshes, at: time, allowRecovery: allowHold)
        switch selection {
        case let .subject(visionIndex, meshIndex, background):
            let face = vision[visionIndex]
            do {
                let sample = try detections.sample(at: meshIndex)
                guard let signal = sample.expression else {
                    return Self(issue: .expressionUnavailable, conflict: conflict)
                }
                if track.isVerifyingMesh {
                    return Self(issue: .holdSteady, rejection: .trackSettling, held: true,
                                guidance: sample.geometry.map())
                }
                if track.isRecentering {
                    return Self(face: face, shape: sample.geometry, expression: signal,
                                issue: .recenter, rejection: track.reason)
                }
                let framing = FaceLabCapture.framingIssue(face.boundingBox, imageSize: CGSize(width: 1, height: 1))
                return Self(face: face, shape: sample.geometry, expression: signal, issue: framing,
                            conflict: background ? .separateBackground : nil, detections: details)
            } catch {
                return Self(issue: .meshUnavailable, conflict: conflict, failure: error as? MeshFailure ?? .inference)
            }
        case .ambiguous, .missing:
            if let conflict {
                let diagnostic = conflict.rejectionDetail(visionCount: boxes.count, meshes: meshes)
                return Self(issue: .moreThanOneFace, conflict: diagnostic,
                            failure: meshes.count > 1 ? .multiple : nil, detections: details)
            }
            guard let face = vision.first else {
                return Self(issue: wasTracking ? .trackingLost : .noFace,
                            rejection: wasTracking && meshes.count == 1 ? .visionGap : .empty)
            }
            if !wasTracking {
                if let issue = FaceLabCapture.framingIssue(face.boundingBox, imageSize: CGSize(width: 1, height: 1)) {
                    return Self(issue: issue)
                }
                if hypot(face.boundingBox.midX - 0.5, face.boundingBox.midY - 0.5) > 0.20 {
                    return Self(issue: .centerFace)
                }
            }
            guard let points = meshes.first else {
                return Self(issue: wasTracking ? .trackingLost : .meshUnavailable, failure: .noMesh, rejection: .noGeometry)
            }
            if !FaceAssociation.isConsistent(visionBox: face.boundingBox, points: points) {
                return Self(issue: .mismatch)
            }
            return Self(issue: wasTracking ? .trackingLost : .holdSteady, rejection: track.reason ?? .anchorJump)
        }
    }
}
