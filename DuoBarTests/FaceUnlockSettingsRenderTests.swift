import AppKit
import SwiftUI
import XCTest
@testable import DuoBar

/// Renders the Face Lab-styled settings window pages for visual inspection.
@MainActor
final class FaceUnlockSettingsRenderTests: XCTestCase {
    private final class MemoryKeyStore: CredentialKeyStore {
        var items: [String: Data] = [:]
        func load(account: String) throws -> Data? { items[account] }
        func create(account: String, data: Data) throws { items[account] = data }
        func delete(account: String) throws { items.removeValue(forKey: account) }
    }

    private func makeController() -> (FaceUnlockController, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("TDuoFaceUnlock-\(UUID().uuidString)")
        let keys = MemoryKeyStore()
        let vault = CredentialVault(directory: dir.appendingPathComponent("vault"), keyStore: keys,
                                    verifyAccount: { _ in true })
        let samples = FaceSampleStore(directory: dir.appendingPathComponent("samples"), keyStore: keys)
        let controller = FaceUnlockController(vault: vault, samples: samples)
        return (controller, dir)
    }

    private func render<Content: View>(_ content: Content, name: String,
                                       size: CGSize = CGSize(width: 900, height: 660)) throws {
        let host = NSHostingView(rootView: content.frame(width: size.width, height: size.height))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        for _ in 0..<6 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(host.bounds.width, size.width, accuracy: 1)
        XCTAssertEqual(host.bounds.height, size.height, accuracy: 1)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let output = URL(fileURLWithPath: "/tmp/tduo-visuals", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: output.appendingPathComponent(name + ".png"))
    }

    func testSettingsPagesRender() throws {
        let (controller, dir) = makeController()
        defer { try? FileManager.default.removeItem(at: dir) }
        let delegate = AppDelegate()
        delegate.faceUnlock = controller
        try render(SettingsView(appDelegate: delegate), name: "settings-unlock")
        let plain = AppDelegate()
        try render(SettingsView(appDelegate: plain, initialPage: .general), name: "settings-general")
        try render(SettingsView(appDelegate: plain, initialPage: .notifications), name: "settings-notifications")
        try render(SettingsView(appDelegate: plain, initialPage: .updates), name: "settings-updates")
    }

    func testLockScreenProgressAndDiagnosticsRender() throws {
        let timing = ComparisonTimingReport(
            totalMS: 7_000, firstFrameMS: 500, faceSearchMS: 1_500, reactionMS: 1_000, comparisonMS: 4_000,
            outcome: .incomplete, lastRejection: .quality, interruptedStage: .comparison
        )
        let diagnostics = UnlockScanDiagnostics(timing: timing, failure: .insufficientFrames)
        try render(
            UnlockScanDiagnosticsView(diagnostics: diagnostics)
                .padding(20)
                .background(Color(red: 0.06, green: 0.09, blue: 0.16)),
            name: "settings-unlock-last-scan",
            size: CGSize(width: 600, height: 310)
        )

        let progress = UnlockScanProgress(stage: .comparison, guidance: .lighting)
        let model = LockOverlayModel()
        model.state = UnlockOverlayState(kind: .scanning, title: progress.title, detail: progress.detail)
        try render(
            LockOverlayContentView(model: model)
                .frame(width: LockOverlayMetrics.windowSize.width, height: LockOverlayMetrics.windowSize.height)
                .background(Color(red: 0.18, green: 0.24, blue: 0.35)),
            name: "unlock-overlay-scan-progress",
            size: LockOverlayMetrics.windowSize
        )
    }
}
