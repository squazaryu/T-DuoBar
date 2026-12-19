import CoreGraphics
import CoreVideo
import Darwin
import Foundation

/// The only path from an AVCapture frame to inference. Copy just the pixels
/// inside the centered, aspect-fill preview. Do not mutate the camera buffer.
/// Used only on the video queue. The pool reuses buffers once the last reader exits.
final class CircularCameraInput {
    enum Failure: Error { case format, allocation, access }

    private struct Plan {
        let side: Int
        let slices: [Range<Int>]
        let pool: CVPixelBufferPool

        init(side: Int) throws {
            self.side = side
            let radius = Double(side) / 2
            slices = (0..<side).map { row in
                // Pixel centers are at (column + 0.5, row + 0.5).
                let dy = Double(row) + 0.5 - radius
                let dx = sqrt(max(0, radius * radius - dy * dy))
                let left = max(0, Int(ceil(radius - dx - 0.5)))
                return left..<(side - left)
            }
            let attributes: [String: Any] = [
                kCVPixelBufferWidthKey as String: side,
                kCVPixelBufferHeightKey as String: side,
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ]
            var created: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &created) == kCVReturnSuccess,
                  let created else { throw Failure.allocation }
            pool = created
        }
    }

    private var cached: Plan?

    func prepare(_ source: CVPixelBuffer) throws -> CVPixelBuffer {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let side = min(width, height)
        guard side > 0, !CVPixelBufferIsPlanar(source),
              CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA else {
            throw Failure.format
        }
        if cached?.side != side { cached = try Plan(side: side) }
        guard let plan = cached else { throw Failure.allocation }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, plan.pool, &buffer) == kCVReturnSuccess,
              let buffer else { throw Failure.allocation }
        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { throw Failure.access }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw Failure.access }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let srcStride = CVPixelBufferGetBytesPerRow(source)
        let dstStride = CVPixelBufferGetBytesPerRow(buffer)
        guard let src = CVPixelBufferGetBaseAddress(source), let dst = CVPixelBufferGetBaseAddress(buffer),
              srcStride >= width * 4, dstStride >= side * 4 else { throw Failure.access }

        let start = src + ((height - side) / 2) * srcStride + ((width - side) / 2) * 4
        var black: UInt32 = 0xff000000
        for (row, range) in plan.slices.enumerated() {
            let out = dst + row * dstStride
            let left = range.lowerBound * 4
            let right = range.upperBound * 4
            memset_pattern4(out, &black, left)
            memcpy(out + left, start + row * srcStride + left, right - left)
            // Clear padding too, including any bytes left over from a prior frame.
            memset_pattern4(out + right, &black, dstStride - right)
        }
        return buffer
    }

    /// The input has already been cropped and masked. Copy its BGRA bytes
    /// once, before pool reuse, so an image and its overlay cannot diverge.
    static func preview(of masked: CVPixelBuffer) -> CGImage? {
        let side = CVPixelBufferGetWidth(masked)
        let stride = CVPixelBufferGetBytesPerRow(masked)
        guard side > 0, side == CVPixelBufferGetHeight(masked),
              CVPixelBufferGetPixelFormatType(masked) == kCVPixelFormatType_32BGRA,
              !CVPixelBufferIsPlanar(masked), stride / 4 >= side, stride <= Int.max / side,
              CVPixelBufferLockBaseAddress(masked, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(masked, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(masked),
              let data = CFDataCreate(nil, base.assumingMemoryBound(to: UInt8.self), stride * side),
              let provider = CGDataProvider(data: data),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let alpha = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                       space: space, bitmapInfo: [.byteOrder32Little, alpha], provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    func reset() { cached = nil }
}
