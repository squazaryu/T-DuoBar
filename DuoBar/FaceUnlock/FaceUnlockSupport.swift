import AVFoundation
import Foundation

/// Shared constants for the Face Unlock feature (ported from Face Lab).
enum FaceUnlock {
    /// Subsystem for `os.Logger`.
    static let logSubsystem = "com.mikeli.duobar"
}

@MainActor
protocol FaceLabCapturing: AnyObject {
    var session: AVCaptureSession { get }
    func start(_ mode: FaceLabCapture.Mode, reactionStyle: ReactionStyle, onUpdate: @escaping @Sendable (FaceLabCapture.Update) -> Void)
    func takeMeasurement()
    func stop(clearReference: Bool)
    func restoreReference(from data: Data, completion: @escaping @Sendable (MeshMap?) -> Void)
}

extension FaceLabCapturing {
    func restoreReference(from data: Data, completion: @escaping @Sendable (MeshMap?) -> Void) { completion(nil) }
}

extension FaceLabCapture: FaceLabCapturing {}
