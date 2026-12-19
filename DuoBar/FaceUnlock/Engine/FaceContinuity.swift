import CoreGraphics
import Vision

/// Temporary cross-check on the very frame for which the mesh was absent.
/// Vision uses bottom-left coordinates, the tracked mesh uses top-left.
struct VisionAnchor {
    let firstEye: SIMD2<Float>
    let secondEye: SIMD2<Float>
    let nose: SIMD2<Float>

    static func measure(_ face: VNFaceObservation, in pixels: CVPixelBuffer) -> Self? {
        let request = VNDetectFaceLandmarksRequest()
        request.inputFaceObservations = [face]
        do {
            try VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up).perform([request])
        } catch { return nil }
        guard request.results?.count == 1, let marks = request.results?.first?.landmarks else { return nil }
        let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        func center(_ region: VNFaceLandmarkRegion2D?) -> SIMD2<Float>? {
            guard let region, region.pointCount >= 4 else { return nil }
            let points = region.pointsInImage(imageSize: size)
            var sum = SIMD2<Float>.zero
            for point in points {
                let x = Float(point.x / size.width), y = Float(1 - point.y / size.height)
                guard (0...1).contains(x), (0...1).contains(y) else { return nil }
                sum += SIMD2(x, y)
            }
            return sum / Float(points.count)
        }
        guard let a = center(marks.leftEye), let b = center(marks.rightEye),
              let nose = center(marks.nose) else { return nil }
        return Self(firstEye: a.x < b.x ? a : b, secondEye: a.x < b.x ? b : a, nose: nose)
    }
}

private extension CGRect {
    var isNormalizedFaceBox: Bool {
        origin.x.isFinite && origin.y.isFinite && size.width > 0 && size.height > 0 &&
            minX >= 0 && minY >= 0 && maxX <= 1 && maxY <= 1
    }

    func overlap(with other: CGRect) -> CGFloat {
        let shared = intersection(other)
        guard !shared.isEmpty else { return 0 }
        let area = shared.width * shared.height
        return area / (width * height + other.width * other.height - area)
    }
}

/// Spatial consistency in one raw, unmirrored frame. Neither this check nor
/// continuity establishes who is in the frame.
enum FaceAssociation {
    static func isConsistent(visionBox: CGRect, points: [SIMD3<Float>]) -> Bool {
        guard visionBox.isNormalizedFaceBox, points.count == 478 else { return false }
        // Vision's origin is lower left. MediaPipe's is upper left.
        let box = CGRect(x: visionBox.minX, y: 1 - visionBox.maxY,
                         width: visionBox.width, height: visionBox.height)
        var minX = CGFloat.infinity, minY = CGFloat.infinity
        var maxX = -CGFloat.infinity, maxY = -CGFloat.infinity
        // Ignore the ten mobile iris landmarks when measuring the face extent.
        for p in points.prefix(468) {
            guard p.x.isFinite, p.y.isFinite else { return false }
            minX = min(minX, CGFloat(p.x))
            minY = min(minY, CGFloat(p.y))
            maxX = max(maxX, CGFloat(p.x))
            maxY = max(maxY, CGFloat(p.y))
        }
        let bounds = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        // The mesh can include more forehead than the detection rectangle.
        // Allow different extents and head tilt, but require the eyes, nose
        // and mouth corners to belong to the same region as the Vision crop.
        guard bounds.overlap(with: box) >= 0.35 else { return false }
        let region = box.insetBy(dx: -0.12 * box.width, dy: -0.12 * box.height)
        return [33, 263, 1, 61, 291].allSatisfy { index in
            let p = points[index]
            return (0...1).contains(p.x) && (0...1).contains(p.y) &&
                region.contains(CGPoint(x: CGFloat(p.x), y: CGFloat(p.y)))
        }
    }
}

/// One instance per capture attempt. Retains only the previous rectangle and
/// its timestamp. A break discards both, including the frame causing the break.
struct FaceContinuity {
    private var previous: (box: CGRect, time: Double)?

    mutating func update(box: CGRect?, at time: Double) -> Bool {
        let last = previous
        previous = nil
        // Before detection, waiting for a face is not a broken track.
        guard let box else { return last == nil }
        guard time.isFinite, box.isNormalizedFaceBox else { return false }
        if let last {
            // Allow smooth movement, including a turn that narrows the box.
            // A large scale change on either axis is suspect even at fixed center.
            guard time > last.time, time <= last.time + 0.55,
                  box.overlap(with: last.box) >= 0.35,
                  max(box.width, last.box.width) <= 1.6 * min(box.width, last.box.width),
                  max(box.height, last.box.height) <= 1.6 * min(box.height, last.box.height)
            else { return false }
        }
        previous = (box, time)
        return true
    }
}
