import AppKit
import SwiftUI

/// A passive window with its own lifetime, anchored to the menu-bar button.
@MainActor
final class LowBatteryAlertPanel: NSPanel {
    static let displayDuration: Duration = .seconds(10)
    private var dismissTask: Task<Void, Never>?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
    }

    func show(percentage: Int, minutes: Int?, relativeTo anchor: NSView?, avoiding menu: NSWindow?, sound: Bool) {
        dismiss()
        let view = LowBatteryAlertView(percentage: percentage, minutes: minutes)
        let host = NSHostingView(rootView: view)
        let size = host.fittingSize
        guard size.width > 0, size.height > 0 else { return }
        host.sizingOptions = []
        title = view.title
        contentView = host
        setContentSize(NSSize(width: ceil(size.width), height: ceil(size.height)))
        guard reposition(relativeTo: anchor, avoiding: menu) else {
            contentView = nil
            return
        }
        orderFrontRegardless()
        if sound { NSSound.beep() }
        let announcement = [view.title, view.charge, view.remainingTime].compactMap { $0 }.joined(separator: ", ")
        NSAccessibility.post(element: host, notification: .announcementRequested, userInfo: [
            .announcement: announcement,
            .priority: NSAccessibilityPriorityLevel.high.rawValue
        ])
        dismissTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.displayDuration) }
            catch { return }
            self?.dismiss()
        }
    }

    @discardableResult
    func reposition(relativeTo anchor: NSView?, avoiding menu: NSWindow?) -> Bool {
        var anchorRect: NSRect?
        if let anchor, let window = anchor.window, window.isVisible, !anchor.isHiddenOrHasHiddenAncestor {
            anchorRect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        }
        let anchorScreen = anchorRect.flatMap { rect in
            NSScreen.screens.first { $0.frame.intersects(rect) }
        }
        guard let screen = anchorScreen ?? NSScreen.main ?? NSScreen.screens.first else { return false }
        let position = Self.frame(size: frame.size, anchor: anchorScreen == nil ? nil : anchorRect,
            visibleFrame: screen.visibleFrame, menu: menu?.isVisible == true ? menu?.frame : nil)
        setFrameOrigin(position.origin)
        return true
    }

    nonisolated static func frame(size: NSSize, anchor: NSRect?, visibleFrame: NSRect, menu: NSRect? = nil) -> NSRect {
        let margin: CGFloat = 8
        let minX = visibleFrame.minX + margin
        let maxX = max(minX, visibleFrame.maxX - margin - size.width)
        let middle = anchor.map { $0.midX - size.width / 2 } ?? maxX
        let top = min(visibleFrame.maxY, anchor?.minY ?? visibleFrame.maxY) - margin
        var frame = NSRect(x: min(maxX, max(minX, middle)),
            y: max(visibleFrame.minY + margin, top - size.height), width: size.width, height: size.height)
        if let menu, frame.intersects(menu) {
            if menu.minX - margin - size.width >= minX {
                frame.origin.x = menu.minX - margin - size.width
            } else if menu.maxX + margin <= maxX {
                frame.origin.x = menu.maxX + margin
            }
        }
        return frame
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        orderOut(nil)
        contentView = nil
    }

    deinit { dismissTask?.cancel() }
}
