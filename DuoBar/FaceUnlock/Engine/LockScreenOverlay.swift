import AppKit
import CoreGraphics
import Foundation
import OSLog
import SwiftUI

/// Puts a window on the real macOS lock screen.
///
/// Raising `NSWindow.level` does not help: the lock screen is a separate
/// window-server *space* and the compositor does not draw ordinary spaces
/// while it is up. What works is creating our own space, pinning its absolute
/// level to the one macOS uses for Notification Center at the lock screen
/// (400), and moving the window into it by window number.
///
/// This is unsupported SkyLight SPI (the same technique used by Glance, Gaze
/// and DynamicNotch). Every symbol is resolved at runtime; if anything is
/// missing the app simply has no lock-screen button, nothing else changes.
@MainActor
final class LockScreenSpace {
    static let shared = LockScreenSpace()
    private static let logger = Logger(subsystem: FaceUnlock.logSubsystem, category: "LockScreenSpace")

    private typealias MainConnectionID = @convention(c) () -> Int32
    private typealias SpaceCreate = @convention(c) (Int32, Int32, Int32) -> Int32
    private typealias SpaceSetAbsoluteLevel = @convention(c) (Int32, Int32, Int32) -> Int32
    private typealias ShowSpaces = @convention(c) (Int32, CFArray) -> Int32
    private typealias SpaceAddWindows = @convention(c) (Int32, Int32, CFArray, Int32) -> Int32
    private typealias RemoveWindows = @convention(c) (Int32, CFArray, CFArray) -> Int32

    private let connection: Int32
    private let space: Int32
    private let addWindows: SpaceAddWindows?
    private let removeWindows: RemoveWindows?

    private(set) var isAvailable = false

    private init() {
        guard let handle = dlopen(
            "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_NOW
        ) else {
            connection = 0
            space = 0
            addWindows = nil
            removeWindows = nil
            return
        }
        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            guard let pointer = dlsym(handle, name) else { return nil }
            return unsafeBitCast(pointer, to: type)
        }
        guard
            let mainConnection = symbol("SLSMainConnectionID", as: MainConnectionID.self),
            let createSpace = symbol("SLSSpaceCreate", as: SpaceCreate.self),
            let setLevel = symbol("SLSSpaceSetAbsoluteLevel", as: SpaceSetAbsoluteLevel.self),
            let showSpaces = symbol("SLSShowSpaces", as: ShowSpaces.self),
            let add = symbol("SLSSpaceAddWindowsAndRemoveFromSpaces", as: SpaceAddWindows.self),
            let remove = symbol("SLSRemoveWindowsFromSpaces", as: RemoveWindows.self)
        else {
            connection = 0
            space = 0
            addWindows = nil
            removeWindows = nil
            return
        }
        let conn = mainConnection()
        let sp = createSpace(conn, 1, 0)
        guard conn != 0, sp != 0 else {
            connection = 0
            space = 0
            addWindows = nil
            removeWindows = nil
            return
        }
        _ = setLevel(conn, sp, 400)
        _ = showSpaces(conn, [sp] as CFArray)
        connection = conn
        space = sp
        addWindows = add
        removeWindows = remove
        isAvailable = true
        Self.logger.info("Lock-screen space ready")
    }

    /// Must be called after the window is on screen: it is addressed by number.
    /// The SPI's return value is not a reliable status code (observed values
    /// vary between macOS builds), so success is judged by the window number.
    @discardableResult
    func adopt(_ window: NSWindow) -> Bool {
        guard isAvailable, let addWindows else { return false }
        let number = window.windowNumber
        guard number > 0 else { return false }
        // The trailing 7 is the selector mask SkyLight expects for a full move.
        _ = addWindows(connection, space, [number] as CFArray, 7)
        return true
    }

    func release(_ window: NSWindow) {
        guard isAvailable, let removeWindows else { return }
        _ = removeWindows(connection, [window.windowNumber] as CFArray, [space] as CFArray)
    }
}

/// What the lock-screen notch tab shows.
/// - `action`: the small Face ID tab hanging from the top edge; clickable.
/// - `scanning`: expanded, face-scan animation running.
/// - `typing`: expanded, face matched and the password is being typed.
/// - `failure`: expanded, attempt failed; clickable to retry.
/// - `message`: expanded, informational only (e.g. password rejected).
struct UnlockOverlayState: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case action, scanning, typing, failure, message }
    let kind: Kind
    let title: String
    let detail: String?

    var isClickable: Bool { kind == .action || kind == .failure }
}

enum LockOverlayMetrics {
    /// Fixed transparent window; the visible tab/panel animates inside it.
    /// The window sits below the notch (`NSScreen.safeAreaInsets.top`) so the
    /// physical notch never covers the tab or the panel.
    static let windowSize = CGSize(width: 340, height: 240)
    static let compactSize = CGSize(width: 76, height: 32)
    static let expandedSize = CGSize(width: 272, height: 186)
    static let notchGap: CGFloat = 8
}

@MainActor
protocol UnlockOverlayPresenting: AnyObject {
    var onActivate: (() -> Void)? { get set }
    func present(_ state: UnlockOverlayState)
    func update(_ state: UnlockOverlayState)
    func dismiss()
}

/// Owns the window that hangs from the top edge (the notch) on the lock screen.
///
/// The visual content is SwiftUI (so the tab can grow out of the notch with a
/// spring and run the face-scan animation, and text is laid out by SwiftUI
/// inside its own background instead of by hand). Clicks are handled by an
/// AppKit container view: a SwiftUI button in a non-key panel misses the first
/// click, while `acceptsFirstMouse` on the container does not.
@MainActor
final class LockScreenOverlayController: UnlockOverlayPresenting {
    static var isSupported: Bool { LockScreenSpace.shared.isAvailable }

    var onActivate: (() -> Void)?
    private let model = LockOverlayModel()
    private var panel: LockOverlayPanel?
    private var container: LockOverlayContainerView?
    private var current: UnlockOverlayState?
    private var adopted = false
    private var visible = false
    private var cursorTimer: Timer?
    private var screenObserver: NSObjectProtocol?

    init() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.visible, let panel = self.panel else { return }
                self.position(panel)
            }
        }
    }

    func present(_ state: UnlockOverlayState) {
        guard Self.isSupported else { return }
        let panel = panelIfNeeded()
        apply(state)
        position(panel)
        panel.orderFrontRegardless()
        if !adopted { adopted = LockScreenSpace.shared.adopt(panel) }
        visible = true
        updateCursorPolling()
    }

    func update(_ state: UnlockOverlayState) {
        guard visible, let panel else { return }
        apply(state)
        position(panel)
    }

    func dismiss() {
        guard let panel else { return }
        if adopted {
            LockScreenSpace.shared.release(panel)
            adopted = false
        }
        panel.orderOut(nil)
        visible = false
        current = nil
        updateCursorPolling()
    }

    private func panelIfNeeded() -> LockOverlayPanel {
        if let panel { return panel }
        let container = LockOverlayContainerView(model: model)
        container.onTap = { [weak self] in self?.onActivate?() }
        let panel = LockOverlayPanel(content: container)
        self.panel = panel
        self.container = container
        return panel
    }

    private func apply(_ state: UnlockOverlayState) {
        current = state
        model.state = state
        container?.isClickable = state.isClickable
    }

    private func preferredScreen() -> NSScreen? {
        let point = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// Distance from the top edge of the screen to the top of the visible tab:
    /// the notch height plus a small gap, so nothing hides behind the notch.
    private func topInset(for screen: NSScreen) -> CGFloat {
        max(screen.safeAreaInsets.top, 0) + LockOverlayMetrics.notchGap
    }

    private func position(_ panel: NSWindow) {
        guard let screen = preferredScreen() else { return }
        let size = LockOverlayMetrics.windowSize
        panel.setFrameOrigin(NSPoint(
            x: (screen.frame.midX - size.width / 2).rounded(),
            y: screen.frame.maxY - topInset(for: screen) - size.height
        ))
    }

    // MARK: - Click-through outside the visible tab

    /// Screen rect (bottom-left origin) of the visible tab/panel plus a small
    /// margin. While the window is clickable, `ignoresMouseEvents` is off only
    /// while the cursor is inside this rect, so the transparent window margin
    /// never swallows clicks meant for the lock screen beneath it.
    private var interactiveRect: CGRect? {
        guard let state = current, state.isClickable, let screen = preferredScreen() else { return nil }
        let size = state.kind == .action ? LockOverlayMetrics.compactSize : LockOverlayMetrics.expandedSize
        let width = size.width + 14
        let height = size.height + 8
        return CGRect(
            x: screen.frame.midX - width / 2,
            y: screen.frame.maxY - topInset(for: screen) - height,
            width: width, height: height
        )
    }

    private func updateMousePassthrough() {
        guard let panel, visible else { return }
        guard let rect = interactiveRect else {
            if !panel.ignoresMouseEvents { panel.ignoresMouseEvents = true }
            return
        }
        let inside = rect.contains(NSEvent.mouseLocation)
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
    }

    private func updateCursorPolling() {
        let shouldPoll = visible && (current?.isClickable ?? false)
        if shouldPoll, cursorTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateMousePassthrough() }
            }
            RunLoop.main.add(timer, forMode: .common)
            cursorTimer = timer
        } else if !shouldPoll {
            cursorTimer?.invalidate()
            cursorTimer = nil
        }
        updateMousePassthrough()
    }
}

final class LockOverlayPanel: NSPanel {
    init(content: NSView) {
        super.init(
            contentRect: NSRect(origin: .zero, size: LockOverlayMetrics.windowSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) + 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        contentView = content
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Transparent AppKit host for the SwiftUI tab. Handles the click itself so
/// the first click works even though the panel never becomes the active app.
final class LockOverlayContainerView: NSView {
    var onTap: (() -> Void)?
    var isClickable = false {
        didSet {
            window?.invalidateCursorRects(for: self)
            if !isClickable, window?.ignoresMouseEvents == false { window?.ignoresMouseEvents = true }
        }
    }

    private let hosting: NSHostingView<AnyView>

    init(model: LockOverlayModel) {
        hosting = NSHostingView(rootView: AnyView(LockOverlayContentView(model: model).allowsHitTesting(false)))
        super.init(frame: .zero)
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func layout() {
        super.layout()
        hosting.frame = bounds
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { isClickable }
    override func hitTest(_ point: NSPoint) -> NSView? { isClickable ? self : nil }
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: isClickable ? .pointingHand : .arrow)
    }

    override func mouseUp(with event: NSEvent) {
        guard isClickable else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        onTap?()
    }
}

// MARK: - SwiftUI content

@MainActor
final class LockOverlayModel: ObservableObject {
    @Published var state = UnlockOverlayState(kind: .action, title: "Разблокировать по лицу", detail: nil)
}

/// A tab hanging from the top edge of the screen: square top corners, round
/// bottom corners. Collapsed it is a small Face ID pill inside the notch;
/// expanded it grows downward out of the notch as the scan panel.
struct LockOverlayContentView: View {
    @ObservedObject var model: LockOverlayModel
    private static let ice = Color(red: 0.46, green: 0.95, blue: 0.91)

    var body: some View {
        ZStack(alignment: .top) {
            if model.state.kind == .action {
                compact
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.7, anchor: .top).combined(with: .opacity),
                        removal: .scale(scale: 0.45, anchor: .top).combined(with: .opacity)
                    ))
            } else {
                expanded
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.30, anchor: .top).combined(with: .opacity),
                        removal: .opacity
                    ))
            }
        }
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: model.state.kind)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.colorScheme, .dark)
    }

    private var compact: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color.black)
            .frame(width: LockOverlayMetrics.compactSize.width, height: LockOverlayMetrics.compactSize.height)
            .overlay {
                Image(systemName: "faceid")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Self.ice)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(.white.opacity(0.16), lineWidth: 0.8)
            }
            .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
    }

    private var expanded: some View {
        VStack(spacing: 10) {
            glyph
            VStack(spacing: 4) {
                Text(model.state.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = model.state.detail {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.62))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.top, 16)
        .padding(.bottom, 18)
        .padding(.horizontal, 22)
        .frame(width: LockOverlayMetrics.expandedSize.width)
        .background {
            let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
            shape
                .fill(Color.black.opacity(0.94))
                .overlay { shape.stroke(.white.opacity(0.14), lineWidth: 0.8) }
                .shadow(color: .black.opacity(0.45), radius: 16, y: 6)
        }
    }

    @ViewBuilder
    private var glyph: some View {
        switch model.state.kind {
        case .scanning:
            FaceScanGlyph()
        case .typing:
            BadgeFaceGlyph(tint: Self.ice, badge: "checkmark.circle.fill", badgeTint: Self.ice)
        case .failure:
            BadgeFaceGlyph(tint: .orange, badge: "exclamationmark.circle.fill", badgeTint: .orange)
        case .message:
            BadgeFaceGlyph(tint: .white.opacity(0.5), badge: "exclamationmark.circle.fill", badgeTint: .orange)
        case .action:
            EmptyView()
        }
    }
}

/// Face ID glyph with a glowing band sweeping over it while the comparison runs.
struct FaceScanGlyph: View {
    @State private var sweep = false
    private static let ice = Color(red: 0.46, green: 0.95, blue: 0.91)

    var body: some View {
        ZStack {
            Image(systemName: "faceid")
                .font(.system(size: 46, weight: .regular))
                .foregroundStyle(Self.ice.opacity(0.40))
            Image(systemName: "faceid")
                .font(.system(size: 46, weight: .regular))
                .foregroundStyle(Self.ice)
                .mask {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.white)
                        .frame(width: 78, height: 20)
                        .blur(radius: 3)
                        .offset(y: sweep ? 24 : -24)
                }
        }
        .frame(width: 60, height: 60)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                sweep = true
            }
        }
    }
}

struct BadgeFaceGlyph: View {
    let tint: Color
    let badge: String
    let badgeTint: Color

    var body: some View {
        ZStack {
            Image(systemName: "faceid")
                .font(.system(size: 46, weight: .regular))
                .foregroundStyle(tint)
            Image(systemName: badge)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(badgeTint)
                .padding(2)
                .background(Circle().fill(Color.black))
                .offset(x: 19, y: 17)
        }
        .frame(width: 60, height: 60)
    }
}
