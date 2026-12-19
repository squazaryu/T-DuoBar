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

    private func render<Content: View>(_ content: Content, name: String) throws {
        let host = NSHostingView(rootView: content)
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = NSRect(origin: .zero, size: NSSize(width: 900, height: 660))
        let window = NSWindow(contentRect: host.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        for _ in 0..<6 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
            host.layoutSubtreeIfNeeded()
        }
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
}
