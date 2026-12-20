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
        var send: (@Sendable (FaceLabCapture.Update) -> Void)?

        func start(_ mode: FaceLabCapture.Mode, reactionStyle: ReactionStyle,
                   onUpdate: @escaping @Sendable (FaceLabCapture.Update) -> Void) {
            send = onUpdate
        }

        func takeMeasurement() {}
        func stop(clearReference: Bool) {}
    }

    private func makeController(uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime })
        -> (FaceUnlockController, FakeCapture, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TDuoFaceUnlock-\(UUID().uuidString)")
        let keys = MemoryKeyStore()
        let vault = CredentialVault(directory: dir.appendingPathComponent("vault"), keyStore: keys,
                                    verifyAccount: { _ in true })
        let samples = FaceSampleStore(directory: dir.appendingPathComponent("samples"), keyStore: keys)
        let capture = FakeCapture()
        let controller = FaceUnlockController(capture: capture, cameraAuthorizationStatus: { .authorized },
                                              vault: vault, samples: samples, uptime: uptime)
        controller.canCapture = { true }
        return (controller, capture, dir)
    }

    private func drainUpdates() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func fakeEnrollment(_ controller: FaceUnlockController, _ capture: FakeCapture) async throws {
        controller.beginEnrollment()
        try XCTUnwrap(capture.send)(.enrolled(bestQuality: 0.85))
        await drainUpdates()
        XCTAssertTrue(controller.hasReference)
        controller.unlockScreenLocked = { true }
    }

    /// `UnlockCoordinator` keeps its overlay weakly; the controller must own
    /// it, otherwise the tab never appears on the lock screen.
    func testCoordinatorKeepsOverlayAlive() {
        let (controller, _, dir) = makeController()
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertTrue(controller.unlocker.hasAttachedOverlay)
    }

    func testLockScanReportsStagesAndTheActualPostBlinkFailure() async throws {
        var uptime = 100.0
        let (controller, capture, dir) = makeController { uptime }
        defer { try? FileManager.default.removeItem(at: dir) }
        try await fakeEnrollment(controller, capture)

        var progress: [UnlockScanProgress] = []
        var outcomes: [UnlockScanResult] = []
        controller.startUnlockScan(timeout: .seconds(5), onProgress: { progress.append($0) }) { outcomes.append($0) }
        let emit = try XCTUnwrap(capture.send)
        func frame(_ time: Double, _ decision: FrameDecision, _ event: ComparisonTimingEvent? = nil) {
            emit(.frame(.init(receivedAt: time, processingMS: 4, decision: decision, comparisonTimingEvent: event), nil))
        }
        frame(100.25, .tooFar)
        frame(100.375, .empty)
        frame(100.5, .tooFar)
        frame(100.625, .tooFar)
        frame(101, .reaction, .init(milestone: .faceReady, at: 101.125))
        frame(101.25, .empty)
        frame(101.375, .visionGap)
        frame(101.5, .reaction)
        frame(101.625, .reaction)
        frame(102, .reactionComplete, .init(milestone: .reactionConfirmed, at: 102.125))
        frame(102.375, .quality)
        frame(102.5, .quality)
        uptime = 103
        emit(.stopped(.insufficientSamples))
        await drainUpdates()

        XCTAssertEqual(progress, [
            .init(stage: .face, guidance: nil),
            .init(stage: .face, guidance: .closer),
            .init(stage: .reaction, guidance: nil),
            .init(stage: .reaction, guidance: .missingFace),
            .init(stage: .reaction, guidance: nil),
            .init(stage: .comparison, guidance: nil),
            .init(stage: .comparison, guidance: .lighting)
        ])
        XCTAssertEqual(outcomes, [.failed(.insufficientFrames)])
        let diagnostics = try XCTUnwrap(controller.lastUnlockDiagnostics)
        XCTAssertEqual(diagnostics.status, "Не хватило подходящих кадров для сравнения")
        XCTAssertEqual(diagnostics.timing, ComparisonTimingReport(
            totalMS: 3_000, firstFrameMS: 250, faceSearchMS: 875, reactionMS: 1_000, comparisonMS: 875,
            outcome: .incomplete, lastRejection: .quality, interruptedStage: .comparison
        ))
        XCTAssertNil(diagnostics.verdict)
        XCTAssertNil(controller.preview)
    }

    func testCancelledLockScanDoesNotContaminateTheNextDiagnostic() async throws {
        var uptime = 100.0
        let (controller, capture, dir) = makeController { uptime }
        defer { try? FileManager.default.removeItem(at: dir) }
        try await fakeEnrollment(controller, capture)

        controller.startUnlockScan(timeout: .seconds(5), onProgress: { _ in }) { _ in
            XCTFail("Cancelled attempts shouldn't deliver a result")
        }
        let previous = try XCTUnwrap(capture.send)
        uptime = 100.5
        controller.cancelUnlockScan()
        XCTAssertEqual(controller.lastUnlockDiagnostics?.timing.outcome, .cancelled)

        var results: [UnlockScanResult] = []
        var progress: [UnlockScanProgress] = []
        controller.startUnlockScan(timeout: .seconds(5), onProgress: { progress.append($0) }) { results.append($0) }
        XCTAssertNil(controller.lastUnlockDiagnostics)
        previous(.frame(.init(receivedAt: 100.75, processingMS: 5, decision: .tooNear), nil))
        previous(.stopped(.reactionMissing))
        let score = FaceLabScore(overall: 0.24, faceCosine: 0.15)
        uptime = 101
        try XCTUnwrap(capture.send)(.measured(score))
        await drainUpdates()

        XCTAssertTrue(progress.isEmpty)
        XCTAssertEqual(results, [.measured(score)])
        XCTAssertEqual(controller.lastUnlockDiagnostics?.timing.totalMS, 500)
        controller.reportUnlockMatchVerdict(.rejected(.faceSimilarity))
        XCTAssertEqual(controller.lastUnlockDiagnostics?.status, "Недостаточное сходство лица")
        controller.clearSample()
        XCTAssertNil(controller.lastUnlockDiagnostics)
    }
}
