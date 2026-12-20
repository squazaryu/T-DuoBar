import Foundation

/// Progress text derived from observations. It cannot authorize a scan or change its result.
struct UnlockScanProgress: Equatable, Sendable {
    let stage: ComparisonTimingReport.Stage
    let guidance: Guidance?

    enum Guidance: Equatable, Sendable {
        case missingFace, closer, farther, centered, straight, oneFace, steady, visibleEyes, lighting, lips

        init?(decision: FrameDecision) {
            switch decision {
            case .empty, .lost, .noGeometry, .visionGap: self = .missingFace
            case .tooFar: self = .closer
            case .tooNear: self = .farther
            case .outside, .positionRecovery: self = .centered
            case .pose, .angleMissing: self = .straight
            case .multiple: self = .oneFace
            case .quality: self = .lighting
            case .eyesUnclear: self = .visibleEyes
            case .mouthMotion: self = .lips
            case .holdStill, .trackSettling, .inconsistent: self = .steady
            default: return nil
            }
        }

        var text: String {
            switch self {
            case .missingFace: "Вернитесь в кадр и посмотрите в камеру"
            case .closer: "Подвиньтесь чуть ближе к экрану"
            case .farther: "Отодвиньтесь чуть дальше от экрана"
            case .centered: "Поместите лицо в центр"
            case .straight: "Посмотрите прямо в камеру"
            case .oneFace: "В кадре должно быть одно лицо"
            case .steady: "Ненадолго замрите"
            case .visibleEyes: "Посмотрите в камеру с открытыми глазами"
            case .lighting: "Кадр нечёткий. Замрите и повернитесь к свету"
            case .lips: "Расслабьте губы и ненадолго замрите"
            }
        }
    }

    static let starting = Self(stage: .camera, guidance: nil)

    var title: String {
        if guidance == .missingFace { return "Лицо не видно" }
        return switch stage {
        case .camera: "Запускаем камеру"
        case .face: "Ищем лицо"
        case .reaction: "Ждём моргания"
        case .comparison: "Моргание засчитано"
        }
    }

    var detail: String {
        if let guidance { return guidance.text }
        switch stage {
        case .camera: return "Смотрите в камеру"
        case .face: return "Держите лицо в центре кадра"
        case .reaction: return "Моргните как обычно"
        case .comparison: return "Сравниваем лицо. Ненадолго замрите"
        }
    }
}

/// Advance a measured stage immediately. Wait for a second frame with the
/// same guidance to avoid flickering on isolated classification changes.
struct UnlockScanProgressTracker {
    private var current = UnlockScanProgress.starting
    private var proposed: UnlockScanProgress?

    mutating func observe(stage: ComparisonTimingReport.Stage, decision: FrameDecision) -> UnlockScanProgress? {
        let guidance = UnlockScanProgress.Guidance(decision: decision)
        let next = UnlockScanProgress(stage: stage, guidance: stage == .face && guidance == .missingFace ? nil : guidance)
        if stage != current.stage {
            current = UnlockScanProgress(stage: stage, guidance: nil)
            proposed = next == current ? nil : next
            return current
        }
        guard next != current else { proposed = nil; return nil }
        guard proposed == next else { proposed = next; return nil }
        current = next
        proposed = nil
        return next
    }
}
