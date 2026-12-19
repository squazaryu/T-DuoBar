import CoreML
import CoreVideo
import Foundation
import simd

/// Experimental, local SFace features. No identity labels or authorization thresholds.
final class FaceEmbedding {
    enum Failure: Error { case model, landmarks, pixels, output }

    private let model: MLModel

    init(url: URL?) throws {
        guard let url, url.isFileURL else { throw Failure.model }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly // same FP32 path as the conversion check
        model = try MLModel(contentsOf: url, configuration: configuration)
    }

    func vector(in pixels: CVPixelBuffer, landmarks: [SIMD3<Float>]) throws -> [Float] {
        try predict(Self.alignedRGB(in: pixels, landmarks: landmarks))
    }

    func warmUp() throws {
        let data = try MLMultiArray(shape: [3, 112, 112], dataType: .float32)
        data.withUnsafeMutableBufferPointer(ofType: Float.self) { values, _ in
            values.update(repeating: 128)
        }
        _ = try predict(data)
    }

    private func predict(_ data: MLMultiArray) throws -> [Float] {
        let inputs = try MLDictionaryFeatureProvider(dictionary: ["data": MLFeatureValue(multiArray: data)])
        let prediction = try model.prediction(from: inputs)
        guard let output = prediction.featureValue(for: "fc1")?.multiArrayValue,
              output.count == 128 else { throw Failure.output }
        let values = (0..<output.count).map { output[$0].floatValue }
        guard values.allSatisfy(\.isFinite), values.contains(where: { $0 != 0 }) else { throw Failure.output }
        return values
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float? {
        guard !a.isEmpty, a.count == b.count else { return nil }
        var dot = 0.0, aa = 0.0, bb = 0.0
        for (x, y) in zip(a, b) {
            dot += Double(x) * Double(y)
            aa += Double(x) * Double(x)
            bb += Double(y) * Double(y)
        }
        guard aa > 0, bb > 0, dot.isFinite else { return nil }
        return Float(min(1, max(-1, dot / sqrt(aa * bb))))
    }

    // OpenCV FaceRecognizerSF template in the unmirrored image, origin at top left.
    private static let target: [SIMD2<Float>] = [
        .init(38.2946, 51.6963), .init(73.5318, 51.5014), .init(56.0252, 71.7366),
        .init(41.5493, 92.3655), .init(70.7299, 92.2041)
    ]

    /// Fit source -> template by least squares with rotation, uniform scale and
    /// translation only. Return its inverse for sampling the original BGRA frame.
    private static func samplingTransform(_ landmarks: [SIMD3<Float>], size: SIMD2<Float>) throws
        -> (origin: SIMD2<Float>, dx: SIMD2<Float>, dy: SIMD2<Float>) {
        guard landmarks.count == 478 else { throw Failure.landmarks }
        func point(_ index: Int) throws -> SIMD2<Float> {
            let p = landmarks[index]
            guard (0...1).contains(p.x), (0...1).contains(p.y) else { throw Failure.landmarks }
            return SIMD2(p.x, p.y) * size
        }
        // Midpoints of eye corners are independent of pupil motion.
        let source = try [(point(33) + point(133)) / 2, (point(362) + point(263)) / 2,
                          point(1), point(61), point(291)]
        let eyes = source[1] - source[0]
        let mouth = (source[3] + source[4]) / 2 - source[0]
        guard eyes.x > 1, eyes.x * mouth.y > eyes.y * mouth.x else { throw Failure.landmarks }

        let center = source.reduce(.zero, +) / 5
        let destination = target.reduce(.zero, +) / 5
        var dot: Float = 0, cross: Float = 0, energy: Float = 0
        for (p, q) in zip(source, target) {
            let from = p - center
            let to = q - destination
            dot += simd_dot(from, to)
            cross += from.x * to.y - from.y * to.x
            energy += simd_length_squared(from)
        }
        let determinant = dot * dot + cross * cross
        guard determinant > 0, determinant.isFinite else { throw Failure.landmarks }
        let scale = energy / determinant
        let dx = SIMD2(dot, -cross) * scale
        let dy = SIMD2(cross, dot) * scale
        // Reject a near-singular inverse before converting sample positions to integers.
        guard simd_length_squared(dx) <= simd_length_squared(size) else { throw Failure.landmarks }
        return (center - dx * destination.x - dy * destination.y, dx, dy)
    }

    static func alignedRGB(in pixels: CVPixelBuffer, landmarks: [SIMD3<Float>]) throws -> MLMultiArray {
        guard CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_32BGRA else { throw Failure.pixels }
        let width = CVPixelBufferGetWidth(pixels)
        let height = CVPixelBufferGetHeight(pixels)
        let map = try samplingTransform(landmarks, size: SIMD2(Float(width), Float(height)))
        let data = try MLMultiArray(shape: [3, 112, 112], dataType: .float32)
        guard CVPixelBufferLockBaseAddress(pixels, .readOnly) == kCVReturnSuccess else { throw Failure.pixels }
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { throw Failure.pixels }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pixels)

        func rgb(_ x: Int, _ y: Int) -> SIMD3<Float> {
            guard x >= 0, y >= 0, x < width, y < height else { return .zero }
            let i = y * stride + 4 * x
            return SIMD3(Float(bytes[i + 2]), Float(bytes[i + 1]), Float(bytes[i]))
        }

        // OpenCV INTER_LINEAR uses 32 fractional steps and black border pixels.
        // The model itself performs (RGB - 127.5) / 128.
        data.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, strides in
            for y in 0..<112 {
                let row = map.origin + map.dy * Float(y)
                for x in 0..<112 {
                    let pixel = row + map.dx * Float(x)
                    let p = (pixel * Float(32)).rounded(.toNearestOrAwayFromZero) / Float(32)
                    let ix = Int(floor(p.x)), iy = Int(floor(p.y))
                    let fx = p.x - Float(ix), fy = p.y - Float(iy)
                    let top = rgb(ix, iy) * (1 - fx) + rgb(ix + 1, iy) * fx
                    let bottom = rgb(ix, iy + 1) * (1 - fx) + rgb(ix + 1, iy + 1) * fx
                    let color = (top * (1 - fy) + bottom * fy).rounded(.toNearestOrAwayFromZero)
                    let offset = y * strides[1] + x * strides[2]
                    for channel in 0..<3 {
                        buffer[offset + channel * strides[0]] = color[channel]
                    }
                }
            }
        }
        return data
    }
}
