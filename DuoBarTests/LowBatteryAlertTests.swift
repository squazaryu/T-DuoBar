import AppKit
import SwiftUI
import XCTest
@testable import DuoBar

final class LowBatteryAlertTests: XCTestCase {
    @MainActor
    func testProductionAlertContentAndRenderPreview() throws {
        let defaults = UserDefaults.standard
        let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain(arguments.merging([PreferenceKeys.language: "ru"]) { _, new in new },
            forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }

        let alert = LowBatteryAlertView(percentage: 20, minutes: 38)
        XCTAssertEqual(alert.title, "Низкий заряд")
        XCTAssertEqual(alert.charge, "20%")
        XCTAssertEqual(alert.remainingTime, "≈38 мин осталось")
        XCTAssertNil(LowBatteryAlertView(percentage: 20, minutes: nil).remainingTime)
        XCTAssertNil(LowBatteryAlertView(percentage: 20, minutes: -1).remainingTime)
        XCTAssertEqual(LowBatteryAlertView(percentage: 10, minutes: 0).remainingTime, "меньше минуты")

        for (appearance, name) in [(ColorScheme.light, "light"), (.dark, "dark")] {
            let card = alert.padding(8).environment(\.colorScheme, appearance)
            let renderer = ImageRenderer(content: card)
            renderer.scale = 2
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
            try png.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("T-DuoBar-LowBattery-\(name).png"),
                options: .atomic)
        }
    }

    func testPlacementStaysOnTheAnchorScreenAndClearsOpenMenu() {
        let screen = NSRect(x: -1280, y: 20, width: 1280, height: 770)
        let anchor = NSRect(x: -51, y: 791, width: 24, height: 22)
        let size = NSSize(width: 196, height: 34)
        let nearIcon = LowBatteryAlertPanel.frame(size: size, anchor: anchor, visibleFrame: screen)
        XCTAssertTrue(screen.contains(nearIcon))
        XCTAssertLessThan(nearIcon.maxY, anchor.minY)
        XCTAssertEqual(nearIcon.maxX, screen.maxX - 8)
        let menu = NSRect(x: -313, y: 497, width: 304, height: 285)
        let besideMenu = LowBatteryAlertPanel.frame(size: size, anchor: anchor, visibleFrame: screen, menu: menu)
        XCTAssertTrue(screen.contains(besideMenu))
        XCTAssertFalse(besideMenu.intersects(menu))
    }

    @MainActor
    func testCrossingShowsIndependentPanelUntilDeadlineAndDoesNotRepeat() async throws {
        let suite = "LowBatteryAlertTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: PreferenceKeys.lowBatteryNotificationEnabled)
        defaults.set(20, forKey: PreferenceKeys.lowBatteryNotificationThreshold)
        let store = SystemStatusStore(startServices: false)
        let menu = MenuBarController(statusStore: store, defaults: defaults)
        defer { menu.invalidate() }

        let keyWindow = NSApp.keyWindow
        let activeApplication = NSWorkspace.shared.frontmostApplication?.processIdentifier
        func battery(_ level: Int, plugged: Bool = false) -> BatteryStatus {
            BatteryStatus(percentage: level, isCharging: false, isPluggedIn: plugged,
                isFullyCharged: false, isAvailable: true, timeToEmptyMinutes: 38)
        }
        func visibleAlert() -> LowBatteryAlertPanel? {
            NSApp.windows.lazy.compactMap { $0 as? LowBatteryAlertPanel }.first { $0.isVisible }
        }
        store.applyDebugBatteryStatus(battery(21))
        XCTAssertNil(visibleAlert())
        store.applyDebugBatteryStatus(battery(20))
        let panel = try XCTUnwrap(visibleAlert())
        XCTAssertGreaterThan(panel.frame.width, 100)
        XCTAssertGreaterThan(panel.frame.height, 20)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertTrue(NSApp.keyWindow === keyWindow)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, activeApplication)
        XCTAssertFalse(store.isPopoverVisible)
        XCTAssertNil(menu.menuWindow)
        XCTAssertEqual(LowBatteryAlertPanel.displayDuration, .seconds(10))

        // Check the real timer rather than only verifying the configured constant.
        try await Task.sleep(for: .seconds(9))
        XCTAssertTrue(panel.isVisible)
        try await Task.sleep(for: .seconds(2))
        XCTAssertFalse(panel.isVisible)
        store.applyDebugBatteryStatus(battery(19))
        XCTAssertNil(visibleAlert())

        // Settings preview is deliberately independent of the real charge/power.
        store.applyDebugBatteryStatus(battery(90, plugged: true))
        menu.previewLowBatteryAlert()
        XCTAssertNotNil(visibleAlert())
        menu.setScreensAwake(false)
        XCTAssertNil(visibleAlert())
        menu.setScreensAwake(true)
        XCTAssertNil(visibleAlert())

        menu.setScreensAwake(false)
        store.applyDebugBatteryStatus(battery(21))
        store.applyDebugBatteryStatus(battery(20))
        XCTAssertNil(visibleAlert())
        menu.setScreensAwake(true)
        XCTAssertNotNil(visibleAlert())
        XCTAssertFalse(store.isPopoverVisible)
    }
}
