import AppKit
import SwiftUI
import XCTest
@testable import DuoBar

final class UpstreamFeaturesRenderTests: XCTestCase {
    @MainActor
    func testFittedGlyphInkStaysInsideActualMenuBarViewport() throws {
        for backing: CGFloat in [1, 2] {
            for scale in [0.8, 1.0, 1.05, 1.1, 1.15, 1.2] {
                for digits in [false, true] {
                    for value in [8, 80, 100] {
                        let metrics = DuoGlyphMetrics.standard.scaled(by: scale).fittedToMenuBarHeight()
                        let width = ceil(MenuBarIconSize.statusItemWidth(for: scale))
                        let view = DuoGlyphView(status: status(value), metrics: metrics, animationsEnabled: false,
                            batteryColorCodingEnabled: true, showsBatteryPercentage: digits)
                            .offset(y: metrics.menuBarYOffset)
                            .frame(width: width, height: 22).padding(4)
                            .environment(\.colorScheme, .light).environment(\.displayScale, backing)
                        let renderer = ImageRenderer(content: view)
                        renderer.scale = backing
                        let image = try XCTUnwrap(renderer.cgImage)
                        let bitmap = NSBitmapImageRep(cgImage: image)
                        var clippedInk = false
                        for y in 0..<image.height {
                            for x in 0..<image.width {
                                if CGFloat(y) < 4 * backing || CGFloat(y) >= 26 * backing {
                                    if (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 { clippedInk = true }
                                }
                            }
                        }
                        XCTAssertFalse(clippedInk, "size=\(scale), digits=\(digits), value=\(value), backing=\(backing)")
                    }
                }
            }
        }
    }

    @MainActor
    func testRenderWiFiAndSizePreview() async throws {
        let suite = "NearbyHotspotPreview.\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(arguments.merging([PreferenceKeys.language: "ru"]) { _, new in new },
            forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
        preferences.set(false, forKey: PreferenceKeys.animationsEnabled)
        var labels = NearbyHotspotLabels(data: Data())
        labels.toggle(NearbyWiFiNetwork(id: "labeled", ssid: "Demo Android", rssi: -60, security: .personal, isCurrent: false))
        preferences.set(try XCTUnwrap(labels.data), forKey: PreferenceKeys.labeledPersonalHotspots)
        let provider = WiFiArtworkProvider()
        let store = SystemStatusStore(startServices: false, nearbyWiFiProvider: provider)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("T-DuoBar-UpstreamFeatures")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        for dark in [false, true] {
            store.nearbyWiFiController.setMenuVisible(true)
            await store.nearbyWiFiController.activate()
            store.nearbyWiFiController.setMenuVisible(false)
            let content = VStack(alignment: .leading, spacing: 20) {
                Text("T-DuoBar").font(.system(size: 20, weight: .semibold, design: .rounded))
                NearbyWiFiSection(store: store, initiallyExpanded: true, onOpenSettings: {})
                    .defaultAppStorage(preferences)
                    .font(.system(size: 11))
                    .padding(14).background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
                    .frame(width: 304)
                Text("Icon Size · fitted to menu bar height").font(.system(size: 12, weight: .medium))
                HStack(spacing: 25) {
                    ForEach([1.0, 1.05, 1.1, 1.2], id: \.self) { scale in
                        let metrics = DuoGlyphMetrics.standard.scaled(by: scale).fittedToMenuBarHeight()
                        VStack(spacing: 10) {
                            DuoGlyphView(status: self.status(80), metrics: metrics, animationsEnabled: false,
                                batteryColorCodingEnabled: true, showsBatteryPercentage: true)
                                .offset(y: metrics.menuBarYOffset)
                                .frame(width: 34, height: 22).clipped()
                            Text("\(Int((scale * 100).rounded()))%")
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                    }
                }
            }.padding(22)
                .background(dark ? Color(red: 0.08, green: 0.085, blue: 0.10) : Color.white)
                .environment(\.colorScheme, dark ? .dark : .light).environment(\.displayScale, 2)
            let host = NSHostingView(rootView: content)
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            let window = NSWindow(contentRect: host.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            for _ in 0..<4 {
                try await Task.sleep(for: .milliseconds(20))
                window.setContentSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
            }
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: output.appendingPathComponent("wifi-\(dark ? "dark" : "light").png"))
        }
    }

    private func status(_ value: Int) -> SystemStatus {
        var status = SystemStatus.unavailable
        status.battery = BatteryStatus(percentage: value, isCharging: true, isPluggedIn: true,
            isFullyCharged: false, isAvailable: true)
        status.network = DebugNetworkState.strong.status
        status.audio.volume = OutputVolumeStatus(level: 0.75, isMuted: false, isSettable: true)
        return status
    }
}

private struct WiFiArtworkProvider: NearbyWiFiProviding {
    func scan() async throws -> NearbyWiFiScanResult {
        let networks = [
            NearbyWiFiScanCandidate(id: "phone", ssid: "Demo iPhone", bssid: nil, rssi: -54, channelNumber: 6,
                security: .personal, isCurrent: false, advertisesPersonalHotspot: true),
            NearbyWiFiScanCandidate(id: "android", ssid: "Demo Android", bssid: nil, rssi: -67, channelNumber: 44,
                security: .personal, isCurrent: false),
            NearbyWiFiScanCandidate(id: "home", ssid: "Home network", bssid: nil, rssi: -60, channelNumber: 36, security: .personal, isCurrent: true),
            NearbyWiFiScanCandidate(id: "guest", ssid: "Guest network", bssid: nil, rssi: -71, channelNumber: 1, security: .open, isCurrent: false)
        ]
        return NearbyWiFiScanResult(isWiFiPoweredOn: true, networks: networks)
    }
    func associate(networkID: String, password: String?) async throws { }
}
