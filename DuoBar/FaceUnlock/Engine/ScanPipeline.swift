import CoreVideo
import Darwin
import Foundation
import Vision

/// The capture queue owns this pipeline. Only the read-only Vision work
/// leaves it; both branches always join before the next frame or teardown.
final class ScanPipeline {
    enum Failure: Error { case vision, embedding }

    private let visionQueue = DispatchQueue(label: "com.mikeli.duobar.facelab.vision", qos: .userInitiated)
    private var rectangles: VNDetectFaceRectanglesRequest?

    /// Drop any observations retained by Vision when the stream closes.
    func reset() { rectangles = nil }

    /// The local model stays on its original queue. There is no cross-frame
    /// work queue and no shared "latest result" that could pair two people.
    func joined<V, M>(vision: @escaping () throws -> V, model: () throws -> M) throws -> (V, M) {
        var output: Result<V, Error>?
        let work = DispatchWorkItem {
            output = Result { try autoreleasepool(invoking: vision) }
        }
        visionQueue.async(execute: work)
        let local = Result { try model() }
        work.wait()
        guard let output else { throw Failure.vision }
        return (try output.get(), try local.get())
    }

    /// Vision can shift its first rectangle after loading the quality
    /// estimator. Prime that request on a uniform, non-camera image while
    /// Core ML is loading. Only the actual capture can supply a quality score.
    private static func primeVision() throws {
        var buffer: CVPixelBuffer?
        let layout = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
        guard CVPixelBufferCreate(nil, 480, 480, kCVPixelFormatType_32BGRA, layout as CFDictionary,
                                  &buffer) == kCVReturnSuccess,
              let frame = buffer, CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess
        else { throw Failure.vision }
        guard let bytes = CVPixelBufferGetBaseAddress(frame) else {
            CVPixelBufferUnlockBaseAddress(frame, [])
            throw Failure.vision
        }
        var gray: UInt32 = 0xff808080
        memset_pattern4(bytes, &gray, CVPixelBufferGetDataSize(frame))
        guard CVPixelBufferUnlockBaseAddress(frame, []) == kCVReturnSuccess else { throw Failure.vision }
        _ = try faces(in: frame)
        let region = VNFaceObservation(requestRevision: VNDetectFaceRectanglesRequestRevision3,
                                       boundingBox: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5),
                                       roll: 0, yaw: 0, pitch: 0)
        try VNImageRequestHandler(cvPixelBuffer: frame, orientation: .up).perform([qualityRequest(for: region)])
    }

    static func qualityRequest(for face: VNFaceObservation) -> VNDetectFaceCaptureQualityRequest {
        let request = VNDetectFaceCaptureQualityRequest()
        request.revision = VNDetectFaceCaptureQualityRequestRevision2
        request.inputFaceObservations = [face]
        return request
    }

    func prepareEmbedding(url: URL?) throws -> FaceEmbedding {
        let (_, engine) = try joined(vision: {
            // A system version may decline a synthetic face. Real quality
            // measurements must still succeed before accepting a sample.
            try? Self.primeVision()
        }, model: {
            let engine = try FaceEmbedding(url: url)
            try engine.warmUp()
            return engine
        })
        return engine
    }

    private static func makeRequest() -> VNDetectFaceRectanglesRequest {
        let request = VNDetectFaceRectanglesRequest()
        request.revision = VNDetectFaceRectanglesRequestRevision3
        return request
    }

    static func faces(in pixels: CVPixelBuffer) throws -> [VNFaceObservation] {
        try faces(in: pixels, request: makeRequest())
    }

    private static func faces(in pixels: CVPixelBuffer, request: VNDetectFaceRectanglesRequest) throws -> [VNFaceObservation] {
        do {
            return try rectanglesForFrame(request) { detector in
                try VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up).perform([detector])
                return (detector.results ?? []).filter { $0.confidence >= 0.65 }
            }
        } catch { throw Failure.vision }
    }

    /// A switch between IOSurface and plain buffers can fail the first
    /// Vision transfer (VNErrorInternalError). Retry only that class of
    /// error, once, on the same immutable frame with a fresh request.
    static func rectanglesForFrame(_ request: VNDetectFaceRectanglesRequest,
                                   perform: (VNDetectFaceRectanglesRequest) throws -> [VNFaceObservation])
        throws -> [VNFaceObservation] {
        do { return try perform(request) }
        catch let error as NSError where error.domain == VNErrorDomain &&
            error.code == VNErrorCode.internalError.rawValue {
            return try perform(makeRequest())
        }
    }

    func detect(in pixels: CVPixelBuffer, tracking: Bool, mesh: () throws -> MeshDetections)
        throws -> ([VNFaceObservation], MeshDetections)? {
        // Reuse Vision's detector during one stream only. Results are
        // consumed after perform succeeds and before the next request.
        let request = rectangles ?? Self.makeRequest()
        rectangles = request
        let vision = { try Self.faces(in: pixels, request: request) }
        if !tracking {
            let faces = try vision()
            guard !faces.isEmpty else { return nil }
            return (faces, try mesh())
        }
        return try joined(vision: vision, model: mesh)
    }

    func features(in pixels: CVPixelBuffer, face: VNFaceObservation, shape: FaceGeometry,
                  engine: FaceEmbedding) throws -> (VNFeaturePrintObservation, [Float], AttentionSignal) {
        let box = face.boundingBox
        let ((feature, attention), vector) = try joined(vision: {
            let attention = AttentionProbe.measure(face, in: pixels)
            return (try FaceLabCapture.describeFace(box, in: pixels), attention)
        }, model: {
            do { return try engine.vector(in: pixels, landmarks: shape.imagePoints) }
            catch { throw Failure.embedding }
        })
        return (feature, vector, attention)
    }
}
