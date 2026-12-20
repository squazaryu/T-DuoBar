/// The most recent scan in this process. This contains no images, face
/// scores or credentials, and is not written to preferences or a journal.
struct UnlockScanDiagnostics: Equatable, Sendable {
    let timing: ComparisonTimingReport
    let failure: UnlockScanFailure?
    var verdict: UnlockMatchPolicy.Verdict?

    var status: String {
        if let failure { return failure.title }
        if let verdict {
            switch verdict {
            case .accepted: return "Лицо совпало"
            case .rejected(.incomplete): return "Недостаточно данных для сравнения"
            case .rejected(.faceSimilarity): return "Недостаточное сходство лица"
            case .rejected(.shapeDistance): return "Форма лица не совпала"
            case .rejected(.imageDistance): return "Снимок не совпал с образцом"
            }
        }
        return timing.outcome == .completed ? "Сравнение завершено" : timing.outcome.title
    }
}
