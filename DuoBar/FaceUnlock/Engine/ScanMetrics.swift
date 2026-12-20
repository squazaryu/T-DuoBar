import Darwin
import Foundation

/// Codes are deliberately finite. No free text, face features, angles or scores on disk.
enum ScanMode: String, Codable, Sendable {
    case enrollment, comparison, inspection, afterReturn, controlled
    var title: String {
        switch self {
        case .enrollment: "Запись"
        case .comparison: "Сравнение"
        case .inspection: "Карта вживую"
        case .controlled: "Контроль"
        case .afterReturn: "После возврата"
        }
    }
}

enum ScanOutcome: String, Codable, CaseIterable, Sendable {
    case completed, cancelled, focusLost, systemPause, denied, restricted
    case mixedFaces, discontinuity, inconsistent, incomplete, reactionMissing
    case noCamera, interrupted, noReference, firstFrameTimeout, noFrames, timeout, processingError

    var title: String {
        switch self {
        case .completed: "Завершено"
        case .cancelled: "Отмена"
        case .focusLost: "Смена окна"
        case .systemPause: "Системная пауза"
        case .denied: "Доступ отклонён"
        case .restricted: "Доступ ограничен"
        case .mixedFaces: "Несколько лиц"
        case .discontinuity: "Потеря лица"
        case .inconsistent: "Разные области лица"
        case .incomplete: "Нет полной оценки"
        case .reactionMissing: "Реакция не подтверждена"
        case .noCamera: "Камера не найдена"
        case .interrupted: "Камера недоступна"
        case .noReference: "Нет образца"
        case .firstFrameTimeout: "Нет первого кадра"
        case .noFrames: "Поток прервался"
        case .timeout: "Время истекло"
        case .processingError: "Ошибка обработки"
        }
    }
}

enum FrameDecision: String, Codable, Sendable, CaseIterable {
    case accepted, spacing, preview, waitingForTurn, holdStill, empty, multiple, reaction, reactionHint, reactionComplete
    case tooNear, tooFar, outside, pose, angleMissing, quality, analysis, inconsistent, lost, noGeometry
    case angledPreview, poseUnavailable, visionGap, meshGap, meshConflictPause, anchorJump
    case trackTime, trackBounds, trackBox, trackScale, trackShape, trackNose, trackDrift, trackRecoveryExpired
    case boxRecovery, positionRecovery, turnRecovery, trackSettling
    case eyesUnclear, mouthMotion, nodEyes, nodMouth, nodAccepted, nodUpper, nodQuality
    var title: String {
        switch self {
        case .accepted: "Кадр принят"
        case .preview: "Просмотр карты"
        case .reaction: "Ожидание реакции"
        case .reactionHint: "Ожидание с подсказкой"
        case .reactionComplete: "Реакция отмечена"
        case .spacing: "Интервал между кадрами"
        case .waitingForTurn: "Ожидание нового направления"
        case .holdStill: "Нестабильное положение"
        case .eyesUnclear: "Плохо видны глаза"
        case .mouthMotion: "Движение губ"
        case .nodEyes: "Наклон вниз · видимость глаз"
        case .nodMouth: "Наклон вниз · движение губ"
        case .nodAccepted: "Наклон вниз · кадр принят"
        case .nodUpper: "Наклон вниз · верх лица"
        case .nodQuality: "Наклон вниз · качество кадра"
        case .empty: "Лицо не найдено"
        case .multiple: "Несколько лиц"
        case .tooNear: "Слишком близко"
        case .tooFar: "Слишком далеко"
        case .outside: "За границей круга"
        case .pose: "Положение головы"
        case .angledPreview: "Карта при повороте"
        case .poseUnavailable: "Ракурс вне образца"
        case .visionGap: "Пропуск рамки Vision"
        case .meshGap: "Пауза при пропуске сетки"
        case .meshConflictPause: "Повторная проверка двух сеток"
        case .anchorJump: "Скачок точки между кадрами"
        case .trackTime: "Разрыв между кадрами"
        case .trackBounds: "Неполные ориентиры"
        case .trackBox: "Скачок рамки Vision"
        case .trackScale: "Изменился масштаб лица"
        case .trackShape: "Изменились пропорции глаз"
        case .trackNose: "Изменилось положение носа"
        case .trackDrift: "Смещение от исходной позы"
        case .trackRecoveryExpired: "Возврат в центр прерван"
        case .boxRecovery: "Пропущен скачок рамки"
        case .positionRecovery: "Ожидание возврата в центр"
        case .turnRecovery: "Слишком широкий поворот"
        case .trackSettling: "Повторная проверка позы"
        case .angleMissing: "Угол не определён"
        case .quality: "Низкое качество"
        case .inconsistent: "Рамка не совпала с сеткой"
        case .lost: "Прервано отслеживание"
        case .noGeometry: "Нет сетки"
        case .analysis: "Сбой анализа"
        }
    }

    var isRejection: Bool {
        switch self {
        case .accepted, .nodAccepted, .nodUpper, .spacing, .preview, .angledPreview, .waitingForTurn,
             .reaction, .reactionHint, .reactionComplete: false
        default: true
        }
    }
}

/// Transient observation for the diagnostic UI only. Missing landmarks mean "unknown".
enum AttentionSignal: String, Sendable, CaseIterable {
    case centered, offCenter, eyesNarrow, unavailable
    var title: String {
        switch self {
        case .centered: "Взгляд по центру"
        case .offCenter: "Взгляд в сторону"
        case .eyesNarrow: "Глаза прикрыты"
        case .unavailable: "Взгляд не определён"
        }
    }
}

struct FrameMeasurement: Sendable {
    let receivedAt: Double
    let processingMS: Double
    let decision: FrameDecision
    var inputFrames = 0
    var droppedFrames = 0
    var attention: AttentionSignal?
    var meshFailure: MeshFailure?
    var embeddingUnavailable = false
    var conflict: DetectorConflict?
    // Window-only, never inserted in the Codable summary.
    var extraPosition: BackgroundDetections.Position?
    // Consumed by the separate window and lock-screen comparison timers.
    var comparisonTimingEvent: ComparisonTimingEvent?
}

struct ProcessSample: Sendable {
    let uptime: Double
    let cpuSeconds: Double?
    let residentMB: Double?

    static func read() -> Self {
        var usage = rusage()
        let ok = getrusage(RUSAGE_SELF, &usage) == 0
        func seconds(_ value: timeval) -> Double {
            Double(value.tv_sec) + Double(value.tv_usec) / 1_000_000
        }
        var info = mach_task_basic_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return Self(
            uptime: ProcessInfo.processInfo.systemUptime,
            cpuSeconds: ok ? seconds(usage.ru_utime) + seconds(usage.ru_stime) : nil,
            residentMB: result == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : nil
        )
    }
}

struct ScanSummary: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let mode: ScanMode
    let outcome: ScanOutcome
    let elapsedMS: Double
    let firstFrameMS: Double?
    let processed: Int
    let input: Int
    let dropped: Int
    let p50MS: Double?
    let p95MS: Double?
    let cpuPercent: Double?
    let residentMB: Double?
    let reasons: [String: Int]
    let meshFailures: [String: Int]
    let unavailableVectors: Int
    let sectors: Int
    let resets: Int
    let longestWaitMS: Double
    let returnSignal: SessionSignal?
    let returnToStartMS: Double?
    let build: String
    var conflicts: [String: Int]?

    var accepted: Int {
        [FrameDecision.accepted, .nodAccepted, .nodUpper].reduce(0) { $0 + (reasons[$1.rawValue] ?? 0) }
    }
    var rejected: Int { FrameDecision.allCases.filter(\.isRejection).reduce(0) { $0 + (reasons[$1.rawValue] ?? 0) } }
    var throttled: Int { max(0, input - processed) }
    var breakdown: [(FrameDecision, Int)] {
        FrameDecision.allCases.compactMap { decision in
            guard let count = reasons[decision.rawValue], count > 0 else { return nil }
            return (decision, count)
        }.sorted { $0.1 == $1.1 ? $0.0.rawValue < $1.0.rawValue : $0.1 > $1.1 }
    }
}

struct ScanRecorder {
    let mode: ScanMode
    let started: ProcessSample
    let returnSignal: SessionSignal?
    let returnToStartMS: Double?
    private var captureStart: Double?
    private var firstFrameMS: Double?
    private var samples: [Double] = []
    private var reasons: [String: Int] = [:]
    private var meshFailures: [String: Int] = [:]
    private var conflicts: [String: Int] = [:]
    private var unavailableVectors = 0
    private var dropped = 0
    private var input = 0
    private var sectors = 0
    private var resets = 0
    private var lastProgress: Double?
    private var longestWaitMS = 0.0
    private(set) var lastFrame: Double?
    private(set) var attention: [AttentionSignal: Int] = [:]

    init(mode: ScanMode, started: ProcessSample, returned: SessionReturn? = nil) {
        self.mode = mode
        self.started = started
        self.returnSignal = returned?.signal
        self.returnToStartMS = returned.map { max(0, started.uptime - $0.at) * 1000 }
    }

    mutating func cameraRequested(at time: Double) { captureStart = time }

    mutating func add(_ frame: FrameMeasurement) {
        guard frame.receivedAt.isFinite, frame.processingMS.isFinite, frame.processingMS >= 0 else { return }
        if firstFrameMS == nil {
            firstFrameMS = max(0, frame.receivedAt - (captureStart ?? started.uptime)) * 1000
            lastProgress = frame.receivedAt
        }
        lastFrame = frame.receivedAt
        samples.append(frame.processingMS)
        input = max(input, frame.inputFrames)
        dropped = max(dropped, frame.droppedFrames)
        reasons[frame.decision.rawValue, default: 0] += 1
        if let conflict = frame.conflict { conflicts[conflict.rawValue, default: 0] += 1 }
        if frame.embeddingUnavailable { unavailableVectors += 1 }
        if let reason = frame.meshFailure { meshFailures[reason.rawValue, default: 0] += 1 }
        if let signal = frame.attention { attention[signal, default: 0] += 1 }
    }

    mutating func advance(sectors count: Int, at time: Double) {
        guard count != sectors else { return }
        if count < sectors { resets += 1 }
        sectors = count
        if let lastProgress { longestWaitMS = max(longestWaitMS, (time - lastProgress) * 1000) }
        lastProgress = time
    }

    static func percentile(_ sorted: [Double], _ p: Double) -> Double? {
        guard !sorted.isEmpty else { return nil }
        return sorted[max(0, min(sorted.count - 1, Int(ceil(Double(sorted.count) * p)) - 1))]
    }

    func finish(_ outcome: ScanOutcome, at end: ProcessSample) -> ScanSummary {
        let span = max(0, end.uptime - started.uptime)
        let sorted = samples.sorted()
        var cpu: Double?
        if span > 0.01, let before = started.cpuSeconds, let after = end.cpuSeconds, after >= before {
            cpu = (after - before) / span * 100
        }
        let waitEnd = outcome == .noFrames ? end.uptime : (lastFrame ?? end.uptime)
        let lastWait = lastProgress.map { max(0, waitEnd - $0) * 1000 } ?? 0
        return ScanSummary(
            id: UUID(), mode: mode, outcome: outcome, elapsedMS: span * 1000, firstFrameMS: firstFrameMS,
            processed: sorted.count, input: max(input, sorted.count), dropped: dropped,
            p50MS: Self.percentile(sorted, 0.5), p95MS: Self.percentile(sorted, 0.95),
            cpuPercent: cpu, residentMB: end.residentMB, reasons: reasons, meshFailures: meshFailures, unavailableVectors: unavailableVectors,
            sectors: sectors, resets: resets,
            longestWaitMS: max(longestWaitMS, lastWait), returnSignal: returnSignal, returnToStartMS: returnToStartMS,
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "test",
            conflicts: conflicts.isEmpty ? nil : conflicts
        )
    }
}
