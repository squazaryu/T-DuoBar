import Vision

/// Advisory 2D geometry only. The sample and decision to finish a recording
/// never depend on this estimate. A missing pupil is an inconclusive reading.
enum AttentionProbe {
    struct Eye {
        let contour: [CGPoint]
        let pupil: CGPoint?

        // Use the longest chord as the local eye axis to tolerate head roll.
        func reading() -> AttentionSignal {
            guard contour.count >= 5, contour.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return .unavailable }
            var a = CGPoint.zero, b = CGPoint.zero
            var length: CGFloat = 0
            for (i, p) in contour.enumerated() {
                for q in contour.dropFirst(i + 1) {
                    let span = hypot(q.x - p.x, q.y - p.y)
                    if span > length { a = p; b = q; length = span }
                }
            }
            guard length >= 5 else { return .unavailable }
            let dx = (b.x - a.x) / length, dy = (b.y - a.y) / length
            let offsets = contour.map { ($0.y - a.y) * dx - ($0.x - a.x) * dy }
            guard let low = offsets.min(), let high = offsets.max() else { return .unavailable }
            if (high - low) / length < 0.14 { return .eyesNarrow }
            guard let pupil, pupil.x.isFinite, pupil.y.isFinite else { return .unavailable }
            let along = ((pupil.x - a.x) * dx + (pupil.y - a.y) * dy) / length
            let height = (pupil.y - a.y) * dx - (pupil.x - a.x) * dy
            guard (0...1).contains(along), (low...high).contains(height) else { return .unavailable }
            return abs(along - 0.5) <= 0.22 ? .centered : .offCenter
        }
    }

    static func classify(_ left: AttentionSignal, _ right: AttentionSignal) -> AttentionSignal {
        guard left != .unavailable && right != .unavailable else { return .unavailable }
        if left == .eyesNarrow || right == .eyesNarrow { return .eyesNarrow }
        return left == .centered && right == .centered ? .centered : .offCenter
    }

    static func measure(_ face: VNFaceObservation, in pixels: CVPixelBuffer) -> AttentionSignal {
        let request = VNDetectFaceLandmarksRequest()
        request.inputFaceObservations = [face]
        do {
            try VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up).perform([request])
        } catch { return .unavailable }
        guard let marks = request.results?.first?.landmarks else { return .unavailable }
        let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        func read(_ eye: VNFaceLandmarkRegion2D?, _ pupil: VNFaceLandmarkRegion2D?) -> AttentionSignal {
            guard let eye else { return .unavailable }
            return Eye(contour: eye.pointsInImage(imageSize: size),
                       pupil: pupil?.pointsInImage(imageSize: size).first).reading()
        }
        return classify(read(marks.leftEye, marks.leftPupil), read(marks.rightEye, marks.rightPupil))
    }
}
