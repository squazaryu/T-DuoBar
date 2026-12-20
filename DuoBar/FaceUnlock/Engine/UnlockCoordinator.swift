import AppKit
import AVFoundation
import Combine
import CoreGraphics
import Foundation
import OSLog

enum UnlockScanFailure: Equatable, Sendable {
    case noFace, multipleFaces, reaction, insufficientFrames
    case interrupted, unavailable, noReference, timeout, failed

    var title: String {
        switch self {
        case .noFace: "Лицо не найдено"
        case .multipleFaces: "В кадре несколько лиц"
        case .reaction: "Моргание не подтверждено"
        case .insufficientFrames: "Не хватило подходящих кадров для сравнения"
        case .interrupted: "Съёмка прервана"
        case .unavailable: "Камера недоступна"
        case .noReference: "Образец не записан"
        case .timeout: "Время ожидания истекло"
        case .failed: "Сравнение не выполнено"
        }
    }
}

enum UnlockScanResult: Equatable, Sendable {
    case measured(FaceLabScore)
    case failed(UnlockScanFailure)
}

/// The comparison hardware the coordinator can ask for a lock-screen scan.
/// `FaceUnlockController` is the production implementation; tests substitute a fake.
@MainActor
protocol UnlockScanning: AnyObject {
    var hasReference: Bool { get }
    func startUnlockScan(timeout: Duration,
                         onProgress: @escaping @MainActor (UnlockScanProgress) -> Void,
                         completion: @escaping @MainActor (UnlockScanResult) -> Void)
    func cancelUnlockScan()
    func reportUnlockMatchVerdict(_ verdict: UnlockMatchPolicy.Verdict)
}

extension UnlockScanning {
    func reportUnlockMatchVerdict(_ verdict: UnlockMatchPolicy.Verdict) {}
}

/// Everything the coordinator needs from the system, injectable for tests.
struct UnlockEnvironment: @unchecked Sendable {
    var isLocked: () -> Bool? = { ScreenLock.isLockedNow }
    var lockedSession: () -> ConsoleSession? = { ConsoleSession.lockedCurrent() }
    var displayIsAwake: () -> Bool = { ScreenLock.displayIsAwake }
    var accessibilityTrusted: () -> Bool = { KeystrokeInjector.isAccessibilityTrusted }
    var cameraAuthorized: () -> Bool = { AVCaptureDevice.authorizationStatus(for: .video) == .authorized }
    var loginWindowPID: () -> pid_t? = { KeystrokeInjector.loginWindowProcessID() }
    var wakeDisplay: () -> Void = { DisplayWake.wake() }
    /// Builds the per-key "is the lock screen still up?" check for a session.
    var guardFor: (ConsoleSession) -> @Sendable () -> Bool = { session in
        let guardToken = LockScreenGuard.begin(for: session)
        return { guardToken.isStillLocked() }
    }
    /// Synchronous typing; `canContinue` must be asked before every key-down.
    var submit: @Sendable (Data, @escaping @Sendable () -> Bool) throws -> Void = { data, canContinue in
        try KeystrokeInjector.typeAndReturn(data, canContinue: canContinue)
    }
    /// Polls until the screen unlocks (or the confirmation window ends).
    var confirmUnlock: @Sendable () async -> Bool = {
        for _ in 0..<34 {
            if ScreenLock.isLocked() == false { return true }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return ScreenLock.isLocked() == false
    }
    /// Lets the lock screen settle before the pill is put on top of it.
    var settle: @Sendable (Duration) async -> Void = { duration in
        try? await Task.sleep(for: duration)
    }
}

/// Drives the user-initiated lock-screen unlock:
///
/// lock → pill «Разблокировать по лицу» on the lock screen → tap →
/// face comparison → policy → type the saved password into loginwindow →
/// confirm unlock (or mark the saved password stale).
///
/// Nothing happens until the person taps the pill, so the camera never turns
/// on by itself. The sample stays where Face Lab keeps it: in memory.
@MainActor
final class UnlockCoordinator: ObservableObject {
    enum Phase: Equatable {
        case inactive       // feature switched off
        case waiting        // armed; screen is not locked (or no pill yet)
        case ready          // locked; the pill is on the lock screen
        case scanning       // pill tapped; comparison running
        case submitting     // face matched; password is being typed
        case problem(String)
    }

    static let scanTimeout: Duration = .seconds(20)
    static let lockSettle: Duration = .milliseconds(350)
    static let wakeSettle: Duration = .milliseconds(600)

    @Published private(set) var isEnabled: Bool
    @Published private(set) var accessibilityGranted: Bool
    @Published private(set) var cameraAuthorized: Bool
    @Published private(set) var shortcutAvailable: Bool
    @Published private(set) var shortcut: UnlockShortcut
    @Published private(set) var phase: Phase = .inactive
    @Published private(set) var statusMessage: String?
    @Published private(set) var lastAttemptAt: Date?

    private weak var camera: (any UnlockScanning)?
    private weak var overlay: (any UnlockOverlayPresenting)?

    /// The overlay is held weakly on purpose: whoever owns the coordinator
    /// must keep the overlay alive. Exposed so tests can assert that.
    var hasAttachedOverlay: Bool { overlay != nil }
    private let credentials: any UnlockCredentialProviding
    private let defaults: UserDefaults
    private let policy: UnlockMatchPolicy
    private let environment: UnlockEnvironment
    private let enabledKey = "unlockByFaceEnabledV1"
    private static let shortcutKey = "unlockShortcutV1"
    private let keyMonitor = UnlockKeyMonitor()
    private let log = Logger(subsystem: FaceUnlock.logSubsystem, category: "Unlock")

    private var started = false
    private var observers: [NSObjectProtocol] = []
    private var screenSaverRunning = false
    /// Bumped whenever in-flight work must be ignored (unlock, sleep, cancel).
    private var generation = UUID()
    private var scanActive = false
    private var scanProgress = UnlockScanProgress.starting
    private var scanProgressID = UUID()
    private var submitting = false
    private var overlayVisible = false
    private var typedThisEpisode = false
    private var passwordRejectedThisEpisode = false
    private var pendingPresentation: Task<Void, Never>?
    private var confirmTask: Task<Void, Never>?

    private static let distributedNames = [
        "com.apple.screenIsLocked", "com.apple.screenIsUnlocked",
        "com.apple.screenLockUIIsHidden", "com.apple.shieldWindowLowered",
        "com.apple.screensaver.didstart", "com.apple.screensaver.didstop"
    ]

    init(
        camera: any UnlockScanning,
        credentials: any UnlockCredentialProviding,
        defaults: UserDefaults = .standard,
        policy: UnlockMatchPolicy = .standard,
        environment: UnlockEnvironment = .init()
    ) {
        self.camera = camera
        self.credentials = credentials
        self.defaults = defaults
        self.policy = policy
        self.environment = environment
        self.isEnabled = defaults.bool(forKey: enabledKey)
        self.accessibilityGranted = environment.accessibilityTrusted()
        self.cameraAuthorized = environment.cameraAuthorized()
        self.shortcutAvailable = UnlockKeyMonitor.isAllowed
        if let data = defaults.data(forKey: Self.shortcutKey),
           let stored = try? JSONDecoder().decode(UnlockShortcut.self, from: data), stored.isValid {
            self.shortcut = stored
        } else {
            self.shortcut = .standard
        }
        keyMonitor.onShortcut = { [weak self] in self?.userRequestedScan(source: "keyboard shortcut") }
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        refreshAccessibility()
        phase = isEnabled ? .waiting : .inactive
        let distributed = DistributedNotificationCenter.default()
        for name in Self.distributedNames {
            let token = distributed.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handle(name) }
            }
            observers.append(token)
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification
        ] {
            let token = workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handle(name.rawValue) }
            }
            observers.append(token)
        }
    }

    func stop() {
        guard started else { return }
        started = false
        observers.forEach(DistributedNotificationCenter.default().removeObserver)
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers.removeAll()
        cancelAll()
        dismissOverlay()
        phase = .inactive
    }

    func attach(overlay: any UnlockOverlayPresenting) {
        self.overlay = overlay
        overlay.onActivate = { [weak self] in self?.userRequestedScan() }
    }

    func refreshAccessibility() {
        let granted = environment.accessibilityTrusted()
        if accessibilityGranted != granted { accessibilityGranted = granted }
        let camera = environment.cameraAuthorized()
        if cameraAuthorized != camera { cameraAuthorized = camera }
        let shortcut = UnlockKeyMonitor.isAllowed
        if shortcutAvailable != shortcut { shortcutAvailable = shortcut }
    }

    /// Asks macOS for camera access (the prompt only shows while unlocked).
    func requestCameraAccess() {
        guard !cameraAuthorized else { return }
        AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
            Task { @MainActor in self?.refreshAccessibility() }
        }
    }

    /// Asks for Input Monitoring so ⌃⌥⌘U works on the lock screen. Optional:
    /// the on-screen tab works without it.
    func requestShortcutAccess() {
        _ = UnlockKeyMonitor.requestAccess()
        refreshAccessibility()
    }

    /// Saves the chosen shortcut and rebinds the monitor if it is listening.
    func updateShortcut(_ new: UnlockShortcut) {
        guard new.isValid, new != shortcut else { return }
        shortcut = new
        if let data = try? JSONEncoder().encode(new) { defaults.set(data, forKey: Self.shortcutKey) }
        if keyMonitor.isRunning {
            keyMonitor.stop()
            keyMonitor.start(shortcut: new)
        }
        log.info("Unlock shortcut changed to \(new.display, privacy: .public)")
    }

    // MARK: - Readiness

    private var hasUsablePassword: Bool {
        credentials.hasStoredPassword && !credentials.isStale
    }

    /// Everything the coordinator itself can check. Accessibility is tracked
    /// separately so the button can explain what is missing.
    var canEnable: Bool {
        camera?.hasReference == true && hasUsablePassword
    }

    var isReady: Bool { canEnable && accessibilityGranted && cameraAuthorized }

    /// The user-facing checklist shown on the «Разблокировка» page.
    var requirements: [(ok: Bool, title: String)] {
        [
            (camera?.hasReference == true, "Образец лица в памяти"),
            (credentials.hasStoredPassword, "Пароль сохранён"),
            (!credentials.isStale, "Пароль не помечен как неверный"),
            (cameraAuthorized, "Доступ к камере разрешён"),
            (accessibilityGranted, "Универсальный доступ разрешён")
        ]
    }

    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        if enabled {
            refreshAccessibility()
            guard canEnable else { return false }
            defaults.set(true, forKey: enabledKey)
            isEnabled = true
            phase = .waiting
            statusMessage = "Разблокировка по лицу включена. Заблокируйте Mac (⌃⌘Q), и на экране входа появится кнопка."
            if environment.isLocked() == true { schedulePresentation(after: .milliseconds(100)) }
            return true
        }
        defaults.set(false, forKey: enabledKey)
        isEnabled = false
        cancelAll()
        dismissOverlay()
        phase = .inactive
        statusMessage = "Разблокировка по лицу выключена."
        return true
    }

    // MARK: - Events

    /// Entry point for the notification observers; also driven directly by tests.
    func handle(_ name: String) {
        switch name {
        case "com.apple.screenIsUnlocked":
            screenUnlocked()
        case "com.apple.screenLockUIIsHidden", "com.apple.shieldWindowLowered":
            // Sent just before screenIsUnlocked during an unlock: stop signals only.
            LockScreenGuard.noteUnlock()
        case "com.apple.screensaver.didstart":
            screenSaverRunning = true
            stopInFlight()
            dismissOverlay()
            if isEnabled { phase = .waiting }
        case "com.apple.screensaver.didstop":
            screenSaverRunning = false
            schedulePresentation(after: .milliseconds(200))
        case "com.apple.screenIsLocked":
            if isEnabled {
                phase = .waiting
                statusMessage = "Экран заблокирован. Кнопка разблокировки — на экране входа."
            }
            // With the screen saver covering everything there is nothing to tap;
            // its dismissal shows the pill. A dark display is handled on wake.
            if !screenSaverRunning { schedulePresentation(after: Self.lockSettle) }
        case NSWorkspace.willSleepNotification.rawValue, NSWorkspace.screensDidSleepNotification.rawValue:
            stopInFlight()
            dismissOverlay()
        case NSWorkspace.didWakeNotification.rawValue, NSWorkspace.screensDidWakeNotification.rawValue:
            schedulePresentation(after: Self.wakeSettle)
        default:
            break
        }
    }

    private func screenUnlocked() {
        LockScreenGuard.noteUnlock()
        let faceUnlock = typedThisEpisode && !passwordRejectedThisEpisode
        let previous = phase
        cancelAll()
        dismissOverlay()
        resetEpisode()
        if faceUnlock {
            phase = .waiting
            statusMessage = "Экран разблокирован по лицу."
            lastAttemptAt = Date()
            return
        }
        guard isEnabled else { phase = .inactive; return }
        switch previous {
        case .problem: break   // keep the explanation on screen after a manual unlock
        default: phase = .waiting
        }
    }

    private func cancelAll() {
        generation = UUID()
        pendingPresentation?.cancel()
        pendingPresentation = nil
        confirmTask?.cancel()
        confirmTask = nil
        if scanActive {
            scanActive = false
            camera?.cancelUnlockScan()
        }
        submitting = false
    }

    /// Cancels whatever was in flight because the screen went dark or a
    /// screen saver covered it; the next presentation starts from a clean state.
    private func stopInFlight() {
        generation = UUID()
        pendingPresentation?.cancel()
        pendingPresentation = nil
        confirmTask?.cancel()
        confirmTask = nil
        if scanActive {
            scanActive = false
            camera?.cancelUnlockScan()
        }
        submitting = false
        if isEnabled { phase = .waiting }
    }

    private func resetEpisode() {
        typedThisEpisode = false
        passwordRejectedThisEpisode = false
    }

    private func schedulePresentation(after delay: Duration) {
        pendingPresentation?.cancel()
        let token = generation
        let env = environment
        pendingPresentation = Task { [weak self] in
            await env.settle(delay)
            guard let self, self.generation == token else { return }
            self.pendingPresentation = nil
            self.presentIfPossible()
        }
    }

    // MARK: - Lock-screen pill

    /// Shows the pill only when the screen is locked, the display is on and
    /// the feature is armed and ready. Called after a settle delay and by tests.
    func presentIfPossible() {
        guard started, isEnabled else { return }
        guard environment.isLocked() == true else {
            if overlayVisible { dismissOverlay() }
            switch phase {
            case .ready, .scanning, .submitting: phase = .waiting
            default: break
            }
            return
        }
        guard !screenSaverRunning, environment.displayIsAwake() else { return }
        guard !scanActive, !submitting else { return }
        refreshAccessibility()
        guard isReady else {
            dismissOverlay()
            if phase == .ready || phase == .scanning || phase == .submitting { phase = .waiting }
            if !accessibilityGranted {
                statusMessage = "Разрешите T-DuoBar «Универсальный доступ», чтобы кнопка появилась на экране блокировки."
            } else if camera?.hasReference != true {
                statusMessage = "Образец лица не записан — разблокировка по лицу недоступна."
            } else if !cameraAuthorized {
                statusMessage = "Разрешите T-DuoBar доступ к камере — иначе скан на экране блокировки не сработает."
            } else if credentials.isStale {
                statusMessage = "Сохранённый пароль помечен как неверный. Разблокируйте Mac и сохраните новый."
            } else {
                statusMessage = "Пароль не сохранён или недоступен. Разблокируйте Mac и сохраните пароль заново."
            }
            return
        }
        guard !overlayVisible else { return }
        phase = .ready
        statusMessage = "На экране входа появилась кнопка «Разблокировать по лицу»."
        presentOverlay()
    }

    private var overlayState: UnlockOverlayState? {
        switch phase {
        case .inactive, .waiting:
            return nil
        case .ready:
            return UnlockOverlayState(kind: .action, title: "Разблокировать по лицу", detail: nil)
        case .scanning:
            return UnlockOverlayState(kind: .scanning, title: scanProgress.title, detail: scanProgress.detail)
        case .submitting:
            return UnlockOverlayState(kind: .typing, title: "Лицо совпало. Вводим пароль…", detail: nil)
        case .problem(let reason):
            if passwordRejectedThisEpisode || !isReady {
                return UnlockOverlayState(kind: .message, title: reason, detail: "Войдите обычным способом")
            }
            return UnlockOverlayState(kind: .failure, title: reason, detail: "Нажмите, чтобы попробовать снова")
        }
    }

    private func presentOverlay() {
        guard let overlay, let state = overlayState else { return }
        overlayVisible = true
        overlay.present(state)
        keyMonitor.start(shortcut: shortcut)
    }

    private func updateOverlay() {
        guard overlayVisible, let state = overlayState else { return }
        overlay?.update(state)
    }

    private func dismissOverlay() {
        guard overlayVisible else { return }
        overlayVisible = false
        keyMonitor.stop()
        overlay?.dismiss()
    }

    // MARK: - Scan (started by tapping the pill)

    /// Called when the person taps the lock-screen pill or presses the shortcut.
    func userRequestedScan(source: String = "lock-screen button") {
        guard started, isEnabled, overlayVisible, !scanActive, !submitting, confirmTask == nil else { return }
        guard !passwordRejectedThisEpisode else { return }
        guard environment.isLocked() == true, environment.lockedSession() != nil else { return }
        guard !screenSaverRunning, environment.displayIsAwake() else { return }
        refreshAccessibility()
        guard camera?.hasReference == true else {
            phase = .problem("Образец не записан")
            statusMessage = "В памяти нет образца лица. Разблокируйте Mac обычным способом."
            updateOverlay()
            return
        }
        guard cameraAuthorized else {
            phase = .problem("Нет доступа к камере")
            statusMessage = "Разрешите T-DuoBar доступ к камере в настройках macOS — без него скан не запустится."
            updateOverlay()
            return
        }
        guard hasUsablePassword else {
            phase = .problem("Пароль недоступен")
            statusMessage = "Сохранённый пароль недоступен. Разблокируйте Mac обычным способом и сохраните пароль заново."
            updateOverlay()
            return
        }
        guard accessibilityGranted else {
            phase = .problem("Нужно разрешение «Универсальный доступ»")
            statusMessage = "Разрешите T-DuoBar «Универсальный доступ» в настройках macOS, иначе пароль не ввести."
            updateOverlay()
            return
        }
        typedThisEpisode = false
        passwordRejectedThisEpisode = false
        scanActive = true
        phase = .scanning
        scanProgress = .starting
        scanProgressID = UUID()
        statusMessage = scanProgress.detail
        updateOverlay()
        let token = generation
        let progressID = scanProgressID
        log.info("Lock-screen scan requested from the \(source, privacy: .public)")
        camera?.startUnlockScan(timeout: Self.scanTimeout, onProgress: { [weak self] progress in
            self?.updateScanProgress(progress, generation: token, id: progressID)
        }, completion: { [weak self] result in
            self?.scanFinished(result, token: token)
        })
    }

    private func updateScanProgress(_ progress: UnlockScanProgress, generation token: UUID, id: UUID) {
        guard token == generation, id == scanProgressID, scanActive,
              phase == .scanning, progress != scanProgress else { return }
        scanProgress = progress
        statusMessage = progress.detail
        updateOverlay()
    }

    private func scanFinished(_ result: UnlockScanResult, token: UUID) {
        guard token == generation, scanActive else { return }
        scanActive = false
        guard environment.isLocked() == true, !screenSaverRunning else {
            dismissOverlay()
            if isEnabled { phase = .waiting }
            return
        }
        switch result {
        case .measured(let score):
            lastAttemptAt = Date()
            let verdict = policy.evaluate(score)
            camera?.reportUnlockMatchVerdict(verdict)
            switch verdict {
            case .accepted:
                submitPassword()
            case .rejected(let reason):
                attemptFailed(Self.rejectionTitle(reason))
            }
        case .failed(let failure):
            lastAttemptAt = Date()
            attemptFailed(failure.title)
        }
    }

    private func attemptFailed(_ text: String) {
        phase = .problem(text)
        statusMessage = "\(text). Нажмите кнопку на экране блокировки, чтобы попробовать снова."
        updateOverlay()
    }

    private static func rejectionTitle(_ reason: UnlockMatchPolicy.Rejection) -> String {
        switch reason {
        case .incomplete: "Недостаточно данных для сравнения"
        case .faceSimilarity: "Лицо не совпало"
        case .shapeDistance: "Форма лица не совпала"
        case .imageDistance: "Снимок не совпал с образцом"
        }
    }

    // MARK: - Password submission

    private func submitPassword() {
        guard !submitting else { return }
        guard let session = environment.lockedSession(), environment.isLocked() == true else { return }
        guard let password = credentials.passwordBytes(), !password.isEmpty else {
            phase = .problem("Пароль недоступен")
            statusMessage = "Сохранённый пароль недоступен. Разблокируйте Mac обычным способом и сохраните пароль заново."
            updateOverlay()
            return
        }
        guard accessibilityGranted else {
            phase = .problem("Нужно разрешение «Универсальный доступ»")
            updateOverlay()
            return
        }
        guard environment.loginWindowPID() != nil else {
            phase = .problem("Окно входа не найдено")
            statusMessage = "Не удалось найти окно входа этой сессии. Пароль не введён."
            updateOverlay()
            return
        }
        environment.wakeDisplay()
        // Re-check after waking the display: the lock state can change in between.
        guard environment.isLocked() == true, environment.lockedSession() == session else { return }
        submitting = true
        phase = .submitting
        statusMessage = "Лицо совпало. Вводим пароль…"
        updateOverlay()
        let guardCheck = environment.guardFor(session)
        let env = environment
        let token = generation
        log.notice("Face matched; typing stored password into loginwindow")
        Task.detached(priority: .userInitiated) { [weak self] in
            var copy = password
            defer { copy.resetBytes(in: 0..<copy.count) }
            do {
                try env.submit(copy, guardCheck)
                await self?.submitted(error: nil, token: token)
            } catch {
                await self?.submitted(error: error, token: token)
            }
        }
    }

    private func submitted(error: Error?, token: UUID) {
        submitting = false
        guard token == generation else { return }
        if let error {
            if let keystroke = error as? KeystrokeError, keystroke == .lockScreenDismissed {
                statusMessage = "Ввод остановлен: экран блокировки закрылся."
                dismissOverlay()
                phase = isEnabled ? .waiting : .inactive
                return
            }
            phase = .problem("Пароль не введён")
            statusMessage = "Пароль не введён: \(error.localizedDescription)"
            updateOverlay()
            return
        }
        typedThisEpisode = true
        statusMessage = "Пароль отправлен. Ждём разблокировку…"
        let env = environment
        confirmTask?.cancel()
        confirmTask = Task { [weak self] in
            let unlocked = await env.confirmUnlock()
            guard !Task.isCancelled, let self else { return }
            self.confirmFinished(unlocked: unlocked)
        }
    }

    private func confirmFinished(unlocked: Bool) {
        confirmTask = nil
        guard typedThisEpisode, !passwordRejectedThisEpisode else { return }
        if unlocked {
            dismissOverlay()
            phase = .waiting
            statusMessage = "Экран разблокирован по лицу."
            lastAttemptAt = Date()
        } else if environment.isLocked() == true {
            passwordRejectedThisEpisode = true
            credentials.markStale()
            phase = .problem("Пароль не подошёл")
            statusMessage = "Пароль не подошёл к учётной записи. Разблокируйте обычным способом и сохраните новый пароль."
            updateOverlay()
            log.error("Stored password was not accepted; automatic typing paused")
        }
    }
}
