import AVFoundation
import Combine
import OSLog
import SwiftUI

/// Drives the face-unlock feature inside T-DuoBar: records the face sample
/// (Face Lab enrollment, ported as is) and runs the lock-screen comparison
/// for `UnlockCoordinator`.
@MainActor
final class FaceUnlockController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case requestingPermission
        case starting
        case capturing
        case enrolled
        case problem(String)
    }

    let vault: CredentialVault
    let samples: FaceSampleStore
    let capture: any FaceLabCapturing
    private let cameraAuthorizationStatus: () -> AVAuthorizationStatus
    private let requestCameraAccess: (@escaping @Sendable (Bool) -> Void) -> Void
    private let uptime: () -> TimeInterval
    private let log = Logger(subsystem: FaceUnlock.logSubsystem, category: "FaceUnlock")

    private let firstFrameLimit: Duration
    private let attemptLimit: Duration

    /// Retained here because `UnlockCoordinator` keeps its overlay reference
    /// weak: a local in `unlocker`'s initializer is released immediately and
    /// the tab would never appear on the lock screen.
    let lockOverlay: LockScreenOverlayController

    /// The lock-screen coordinator. Created on first use so the controller
    /// itself can act as its `UnlockScanning` camera.
    lazy var unlocker: UnlockCoordinator = {
        let coordinator = UnlockCoordinator(camera: self, credentials: vault)
        coordinator.attach(overlay: lockOverlay)
        return coordinator
    }()

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var hasReference = false
    @Published private(set) var hasStoredSample: Bool
    @Published private(set) var sweepProgress = FaceLabSweepProgress.empty
    @Published private(set) var captureQuality: Float?
    @Published private(set) var currentHint: String?
    @Published private(set) var preview: ScanPreview?
    @Published private(set) var template: MeshMap?
    @Published private(set) var lastUnlockDiagnostics: UnlockScanDiagnostics?

    private var attemptID: UUID?
    private var timeout: Task<Void, Never>?
    private var stallWatch: Task<Void, Never>?
    private var lastPreviewAt: Double?
    private var lastFrameAt: Double?
    private var pendingHint: (issue: FaceLabCapture.Issue, since: TimeInterval, changedAt: TimeInterval)?

    var session: AVCaptureSession { capture.session }

    /// Face Lab required its own window to be key; here the settings window or
    /// any T-DuoBar window being active is enough. Tests override this.
    var canCapture: () -> Bool = { NSApp.isActive }

    init(
        capture: any FaceLabCapturing = FaceLabCapture(),
        cameraAuthorizationStatus: @escaping () -> AVAuthorizationStatus = {
            AVCaptureDevice.authorizationStatus(for: .video)
        },
        requestCameraAccess: @escaping (@escaping @Sendable (Bool) -> Void) -> Void = {
            AVCaptureDevice.requestAccess(for: .video, completionHandler: $0)
        },
        vault: CredentialVault? = nil,
        samples: FaceSampleStore? = nil,
        firstFrameLimit: Duration = .seconds(8),
        attemptLimit: Duration = .seconds(45),
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.capture = capture
        self.cameraAuthorizationStatus = cameraAuthorizationStatus
        self.requestCameraAccess = requestCameraAccess
        self.vault = vault ?? CredentialVault()
        let store = samples ?? FaceSampleStore()
        self.samples = store
        self.lockOverlay = LockScreenOverlayController()
        self.firstFrameLimit = firstFrameLimit
        self.attemptLimit = attemptLimit
        self.uptime = uptime
        _hasStoredSample = Published(initialValue: store.hasStoredSample)
    }

    // MARK: - Stored sample

    /// Loads the encrypted enrollment saved by a previous session.
    func restoreStoredSample() {
        guard !hasReference, !isBusy, unlockScanID == nil, hasStoredSample else { return }
        guard let data = samples.load() else {
            log.error("Stored face sample could not be read")
            return
        }
        capture.restoreReference(from: data) { [weak self] map in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let map else {
                    self.log.error("Stored face sample could not be restored")
                    return
                }
                self.template = map
                self.hasReference = true
                self.phase = .idle
                self.log.info("Stored face sample restored")
                self.prepareUnlockAccess()
            }
        }
    }

    /// Asks for camera access and warms the Keychain-backed password while the
    /// app is in the foreground. With a restored face sample the first camera
    /// or Keychain use would otherwise happen on the lock screen, where macOS
    /// cannot show its prompts.
    func prepareUnlockAccess() {
        if cameraAuthorizationStatus() == .notDetermined, hasReference || hasStoredSample || unlocker.isEnabled {
            requestCameraAccess { _ in }
        }
        // The Keychain read may show an access prompt after a rebuild; never
        // do it synchronously inside a window callback.
        guard vault.needsPreparation else { return }
        DispatchQueue.main.async { [weak self] in self?.vault.prepare() }
    }

    /// Deletes the sample from memory and from disk along with its key.
    func clearSample() {
        guard !isBusy, unlockScanID == nil else { return }
        capture.stop(clearReference: true)
        template = nil
        hasReference = false
        samples.delete()
        hasStoredSample = false
        lastUnlockDiagnostics = nil
        resetProgress()
        phase = .idle
        log.info("Face sample deleted")
    }

    /// App termination: stop the camera and the lock-screen coordinator but
    /// keep the encrypted sample on disk for the next launch.
    func shutdown() {
        cancel()
        if unlockScanID != nil { cancelUnlockScan() }
        unlocker.stop()
        capture.stop(clearReference: false)
    }

    // MARK: - Enrollment

    var isBusy: Bool { attemptID != nil }
    var isCapturing: Bool { phase == .capturing }
    var needsCameraPermission: Bool { phase == .problem(Self.permissionDenied) }

    func beginEnrollment() {
        guard !isBusy, unlockScanID == nil else { return }
        resetProgress()
        let id = UUID()
        attemptID = id
        log.info("User initiated face enrollment")
        switch cameraAuthorizationStatus() {
        case .authorized:
            start(id: id)
        case .notDetermined:
            phase = .requestingPermission
            requestCameraAccess { [weak self] granted in
                Task { @MainActor in
                    guard let self, self.attemptID == id else { return }
                    guard granted else {
                        self.fail(Self.permissionDenied, id: id)
                        return
                    }
                    // The system prompt can return before AppKit restores the key window.
                    for _ in 0..<8 where !self.canCapture() {
                        try? await Task.sleep(for: .milliseconds(125))
                        guard self.attemptID == id else { return }
                    }
                    self.start(id: id)
                }
            }
        case .restricted:
            fail("macOS ограничивает доступ к камере.", id: id)
        default:
            fail(Self.permissionDenied, id: id)
        }
    }

    func cancel() {
        guard isBusy else { return }
        finishAttempt()
        resetProgress()
        phase = .idle
    }

    private func start(id: UUID) {
        guard canCapture() else {
            fail("Вернитесь в окно T-DuoBar и запустите запись снова.", id: id)
            return
        }
        phase = .starting
        preview = nil
        template = nil
        sweepProgress = .empty
        captureQuality = nil
        currentHint = nil
        lastPreviewAt = nil
        lastFrameAt = nil
        let mailbox = PreviewMailbox()
        capture.start(.enrollment, reactionStyle: .natural) { [weak self] update in
            if case let .frame(frame, image) = update {
                let version = mailbox.put(image)
                DispatchQueue.main.async {
                    let preview = mailbox.take(version)
                    self?.handle(.frame(frame, preview), id: id, superseded: version != mailbox.currentVersion)
                }
            } else {
                let version = mailbox.currentVersion
                DispatchQueue.main.async {
                    self?.handle(update, id: id, superseded: version != mailbox.currentVersion)
                }
            }
        }
        let limit = firstFrameLimit
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            guard let self, self.attemptID == id, self.phase == .starting else { return }
            self.fail("Нет первого кадра. Проверьте, свободна ли камера.", id: id)
        }
    }

    private func startWatchIfNeeded(id: UUID) {
        guard phase == .starting else { return }
        timeout?.cancel()
        phase = .capturing
        let limit = attemptLimit
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: limit) } catch { return }
            guard let self, self.attemptID == id else { return }
            let hint = self.currentHint ?? "Начните заново, когда будете готовы."
            self.fail("Время истекло. " + hint, id: id)
        }
        stallWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard let self, self.attemptID == id else { return }
                if let stamp = self.lastPreviewAt, !Self.isFresh(stamp) {
                    self.lastPreviewAt = nil
                    self.preview = nil
                }
                if let stamp = self.lastFrameAt, ProcessInfo.processInfo.systemUptime - stamp > 4 {
                    self.fail("Камера перестала передавать кадры. Повторите попытку.", id: id)
                    return
                }
            }
        }
    }

    private func handle(_ update: FaceLabCapture.Update, id: UUID, superseded: Bool) {
        guard attemptID == id else { return }
        switch update {
        case let .frame(frame, image):
            lastFrameAt = frame.receivedAt
            startWatchIfNeeded(id: id)
            guard !superseded else { lastPreviewAt = nil; return }
            if let image, Self.isFresh(frame.receivedAt) {
                lastPreviewAt = frame.receivedAt
                preview = image
            } else {
                preview = nil
                lastPreviewAt = nil
            }
        case .blinkTrace:
            break
        case .template(let map):
            template = map
        case let .reference(data):
            if samples.save(data) {
                hasStoredSample = true
            } else {
                log.error("Could not store the face sample")
            }
        case let .enrollmentProgress(progress, quality, issue):
            startWatchIfNeeded(id: id)
            let stamp = lastFrameAt ?? ProcessInfo.processInfo.systemUptime
            guard !superseded else { return }
            if captureQuality != quality { captureQuality = quality }
            // A normal blink pauses sampling immediately. Only a sustained
            // expression should interrupt the user's direction prompt.
            if let issue, progress.isCentered, issue.isExpressionHint {
                let began = pendingHint?.since ?? stamp
                if pendingHint?.issue != issue { pendingHint = (issue, began, stamp) }
                if stamp - began < 0.20 {
                    updateHint(nil)
                    if progress.fraction == sweepProgress.fraction { return }
                } else if currentHint == nil || stamp - (pendingHint?.changedAt ?? stamp) >= 0.20 {
                    updateHint(issue)
                }
            } else {
                pendingHint = nil
                updateHint(issue)
            }
            if sweepProgress != progress { sweepProgress = progress }
        case let .comparisonProgress(_, issue):
            startWatchIfNeeded(id: id)
            guard !superseded else { return }
            updateHint(issue)
        case let .enrolled(bestQuality):
            finishAttempt()
            captureQuality = bestQuality
            hasReference = true
            phase = .enrolled
            log.info("Face sample recorded")
        case .measured:
            break
        case let .stopped(issue):
            let text = issue == .trackingLost ? Self.trackingMessage() : Self.message(issue)
            fail(text, id: id)
            log.info("Face enrollment stopped")
        }
    }

    private func updateHint(_ issue: FaceLabCapture.Issue?) {
        let hint = issue.map(Self.message)
        if currentHint != hint { currentHint = hint }
    }

    private func resetProgress() {
        sweepProgress = .empty
        currentHint = nil
        pendingHint = nil
        captureQuality = nil
        preview = nil
        lastPreviewAt = nil
        lastFrameAt = nil
    }

    private func finishAttempt() {
        attemptID = nil
        timeout?.cancel()
        timeout = nil
        stallWatch?.cancel()
        stallWatch = nil
        preview = nil
        lastPreviewAt = nil
        lastFrameAt = nil
    }

    private func fail(_ message: String, id: UUID) {
        guard attemptID == id else { return }
        finishAttempt()
        resetProgress()
        capture.stop(clearReference: !hasReference)
        if !hasReference { template = nil }
        phase = .problem(message)
    }

    private static func isFresh(_ timestamp: Double) -> Bool {
        let age = ProcessInfo.processInfo.systemUptime - timestamp
        return age >= 0 && age < ReactionGate.maximumGap
    }

    private static func trackingMessage() -> String {
        "Не удалось удержать лицо в центре. Начните заново и опишите носом круг поменьше."
    }

    private static let permissionDenied = "Разрешите T-DuoBar доступ к камере в настройках macOS."

    private static func message(_ issue: FaceLabCapture.Issue) -> String {
        switch issue {
        case .reactionMissing: "Посмотрите в камеру и моргните, затем ещё раз посмотрите в камеру."
        case .insufficientSamples: "Не хватило подходящих кадров. При повторе смотрите прямо в камеру."
        case .expressionUnavailable: "Не удалось прочитать мимику. Проверьте освещение и повторите попытку."
        case .openEyes: "Посмотрите в камеру, чтобы были видны оба глаза."
        case .relaxMouth: "Расслабьте губы и на мгновение замрите."
        case .nodEyes: "Чуть приподнимите подбородок и посмотрите в камеру."
        case .nodMouth: "Уменьшите наклон и ненадолго расслабьте губы."
        case .adjustSide: "Слегка измените наклон и задержитесь в этом положении."
        case .holdSteady: "Замрите на мгновение, пока камера настраивается."
        case .recenter: "Уменьшите поворот и вернитесь к центру круга. Пройденные участки сохранены."
        case .trackingLost: trackingMessage()
        case .mismatch: "Рамка Vision и точки лица разошлись. Посмотрите прямо в камеру."
        case .meshUnavailable: "Не удалось построить сетку лица. Вернитесь в центр круга."
        case .embeddingFailed: "Недостаточно данных для полного сравнения. Повторите запись при ровном свете."
        case .noCamera: "Встроенная камера не найдена."
        case .unavailable: "Камера недоступна. Проверьте, не использует ли её другое приложение."
        case .noReference: "Сначала запишите образец."
        case .noFace: "Поместите лицо в круг и повернитесь к свету."
        case .moveCloser: "Подвиньтесь чуть ближе к экрану."
        case .moveBack: "Отодвиньтесь немного от экрана."
        case .centerFace: "Поместите лицо в центр круга."
        case .moreThanOneFace: "Области лиц трудно разделить. Оставьте одно лицо в центре круга."
        case .faceForward: "Вернитесь в исходное положение."
        case .turnLess: "Поверните голову чуть меньше."
        case .angleUnavailable: "Угол не определён. Посмотрите прямо в камеру."
        case .lowCaptureQuality: "Качество кадра низкое. Повернитесь к свету и замрите."
        case .imageAnalysisFailed: "Не удалось обработать кадр."
        }
    }

    // MARK: - Lock-screen comparison

    private var unlockScanID: UUID?
    private var unlockTimingTracker: ComparisonTimingTracker?
    private var unlockProgressTracker = UnlockScanProgressTracker()
    private var unlockProgress: (@MainActor (UnlockScanProgress) -> Void)?
    private var unlockTimeout: Task<Void, Never>?
    private var unlockCompletion: (@MainActor (UnlockScanResult) -> Void)?
    /// Production requires the authoritative lock. Tests override this only.
    var unlockScreenLocked: () -> Bool = { ConsoleSession.lockedCurrent() != nil }

    /// Runs the existing comparison pipeline. The progress callback receives
    /// technical status only, with no camera images or biometric measurements.
    func startUnlockScan(timeout: Duration,
                         onProgress: @escaping @MainActor (UnlockScanProgress) -> Void,
                         completion: @escaping @MainActor (UnlockScanResult) -> Void) {
        guard unlockScanID == nil, hasReference, !isBusy else { completion(.failed(.failed)); return }
        guard unlockScreenLocked() else { completion(.failed(.failed)); return }
        guard cameraAuthorizationStatus() == .authorized else { completion(.failed(.unavailable)); return }
        let id = UUID()
        unlockScanID = id
        unlockCompletion = completion
        lastUnlockDiagnostics = nil
        unlockTimingTracker = ComparisonTimingTracker(startedAt: uptime())
        unlockProgressTracker = UnlockScanProgressTracker()
        unlockProgress = onProgress
        log.info("Lock-screen comparison started")
        capture.start(.comparison, reactionStyle: .natural) { [weak self] update in
            switch update {
            case let .frame(frame, _):
                DispatchQueue.main.async { self?.handleUnlockUpdate(.frame(frame, nil), id: id) }
            case .measured, .stopped:
                DispatchQueue.main.async { self?.handleUnlockUpdate(update, id: id) }
            default: break
            }
        }
        unlockTimeout = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, self.unlockScanID == id else { return }
            self.finishUnlock(.failed(.timeout), id: id, stopCapture: true)
        }
    }

    func cancelUnlockScan() {
        guard let id = unlockScanID else { return }
        unlockScanID = nil
        unlockTimeout?.cancel()
        unlockTimeout = nil
        unlockCompletion = nil
        finishUnlockTiming(.cancelled)
        capture.stop(clearReference: false)
        log.info("Lock-screen comparison cancelled \(id.uuidString.prefix(6), privacy: .public)")
    }

    private func handleUnlockUpdate(_ update: FaceLabCapture.Update, id: UUID) {
        guard unlockScanID == id else { return }
        switch update {
        case let .frame(frame, _):
            unlockTimingTracker?.recordFrame(receivedAt: frame.receivedAt, decision: frame.decision,
                                             event: frame.comparisonTimingEvent)
            if let stage = unlockTimingTracker?.stage,
               let progress = unlockProgressTracker.observe(stage: stage, decision: frame.decision) {
                unlockProgress?(progress)
            }
        case .measured(let score):
            finishUnlock(.measured(score), id: id, stopCapture: false)
        case .stopped(let issue):
            finishUnlock(.failed(Self.unlockFailure(issue)), id: id, stopCapture: false)
        default:
            break
        }
    }

    private func finishUnlock(_ result: UnlockScanResult, id: UUID, stopCapture: Bool) {
        guard unlockScanID == id else { return }
        unlockScanID = nil
        unlockTimeout?.cancel()
        unlockTimeout = nil
        let completion = unlockCompletion
        unlockCompletion = nil
        if stopCapture { capture.stop(clearReference: false) }
        let outcome: ScanOutcome = switch result {
        case .measured: .completed
        case .failed(.multipleFaces): .mixedFaces
        case .failed(.reaction): .reactionMissing
        case .failed(.noFace), .failed(.insufficientFrames): .incomplete
        case .failed(.interrupted), .failed(.unavailable): .interrupted
        case .failed(.noReference): .noReference
        case .failed(.timeout): .timeout
        case .failed(.failed): .processingError
        }
        let failure: UnlockScanFailure? = if case .failed(let reason) = result { reason } else { nil }
        finishUnlockTiming(outcome, failure: failure)
        log.info("Lock-screen comparison finished")
        completion?(result)
    }

    func reportUnlockMatchVerdict(_ verdict: UnlockMatchPolicy.Verdict) {
        guard var diagnostics = lastUnlockDiagnostics, diagnostics.timing.outcome == .completed else { return }
        diagnostics.verdict = verdict
        lastUnlockDiagnostics = diagnostics
    }

    private func finishUnlockTiming(_ outcome: ScanOutcome, failure: UnlockScanFailure? = nil) {
        let timing = unlockTimingTracker?.finish(outcome, at: uptime())
        unlockTimingTracker = nil
        unlockProgress = nil
        lastUnlockDiagnostics = timing.map { UnlockScanDiagnostics(timing: $0, failure: failure) }
    }

    private static func unlockFailure(_ issue: FaceLabCapture.Issue) -> UnlockScanFailure {
        switch issue {
        case .moreThanOneFace: .multipleFaces
        case .reactionMissing: .reaction
        case .insufficientSamples: .insufficientFrames
        case .trackingLost: .interrupted
        case .noCamera, .unavailable: .unavailable
        case .noReference: .noReference
        case .noFace, .moveCloser, .moveBack, .centerFace, .faceForward, .turnLess, .lowCaptureQuality: .noFace
        default: .failed
        }
    }
}

extension FaceUnlockController: UnlockScanning {}
