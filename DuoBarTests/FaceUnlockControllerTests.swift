import AVFoundation
import XCTest
@testable import DuoBar

@MainActor
final class FaceUnlockControllerTests: XCTestCase {
    private final class MemoryKeyStore: CredentialKeyStore {
        var items: [String: Data] = [:]
        func load(account: String) throws -> Data? { items[account] }
        func create(account: String, data: Data) throws { items[account] = data }
        func delete(account: String) throws { items.removeValue(forKey: account) }
    }

    private final class FakeCapture: FaceLabCapturing {
        let session = AVCaptureSession()
        func start(_ mode: FaceLabCapture.Mode, reactionStyle: ReactionStyle,
                   onUpdate: @escaping @Sendable (FaceLabCapture.Update) -> Void) {}
        func takeMeasurement() {}
        func stop(clearReference: Bool) {}
    }

    private func makeController() -> (FaceUnlockController, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TDuoFaceUnlock-\(UUID().uuidString)")
        let keys = MemoryKeyStore()
        let vault = CredentialVault(directory: dir.appendingPathComponent("vault"), keyStore: keys,
                                    verifyAccount: { _ in true })
        let samples = FaceSampleStore(directory: dir.appendingPathComponent("samples"), keyStore: keys)
        let controller = FaceUnlockController(capture: FakeCapture(), vault: vault, samples: samples)
        return (controller, dir)
    }

    /// `UnlockCoordinator` keeps its overlay weakly; the controller must own
    /// it, otherwise the tab never appears on the lock screen.
    func testCoordinatorKeepsOverlayAlive() {
        let (controller, dir) = makeController()
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertTrue(controller.unlocker.hasAttachedOverlay)
    }
}
