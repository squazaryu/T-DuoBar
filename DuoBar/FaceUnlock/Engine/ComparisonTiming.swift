enum ComparisonTimingMilestone: Equatable, Sendable {
    case faceReady, reactionConfirmed
}

struct ComparisonTimingEvent: Sendable {
    let milestone: ComparisonTimingMilestone
    let at: Double
}

struct ComparisonTimingReport: Equatable, Sendable {
    enum Stage: Equatable, Sendable {
        case camera, face, reaction, comparison
    }

    let totalMS: Double
    let firstFrameMS: Double?
    let faceSearchMS: Double?
    let reactionMS: Double?
    let comparisonMS: Double?
    let outcome: ScanOutcome
    let lastRejection: FrameDecision?
    let interruptedStage: Stage?
}

/// One comparison attempt. All timestamps use monotonic uptime in seconds.
struct ComparisonTimingTracker {
    private let startedAt: Double
    private var firstFrameAt: Double?
    private var lastFrameAt: Double?
    private var faceReadyAt: Double?
    private var reactionConfirmedAt: Double?
    private var lastRejection: FrameDecision?

    init(startedAt: Double) {
        self.startedAt = startedAt
    }

    mutating func recordFrame(receivedAt: Double, decision: FrameDecision, event: ComparisonTimingEvent?) {
        guard receivedAt >= startedAt, elapsedMS(from: startedAt, to: receivedAt).isFinite else { return }
        if let lastFrameAt, receivedAt <= lastFrameAt { return }
        if let lastMilestoneAt = reactionConfirmedAt ?? faceReadyAt, receivedAt < lastMilestoneAt { return }

        if firstFrameAt == nil { firstFrameAt = receivedAt }
        lastFrameAt = receivedAt
        if decision.isRejection { lastRejection = decision }

        guard let event, event.at >= receivedAt, elapsedMS(from: startedAt, to: event.at).isFinite else { return }
        switch (event.milestone, stage) {
        case (.faceReady, .face):
            faceReadyAt = event.at
        case (.reactionConfirmed, .reaction):
            reactionConfirmedAt = event.at
        default:
            return
        }
        lastRejection = nil
    }

    func finish(_ outcome: ScanOutcome, at end: Double) -> ComparisonTimingReport? {
        let totalMS = elapsedMS(from: startedAt, to: end)
        guard totalMS.isFinite, end >= (lastFrameAt ?? startedAt),
              end >= (reactionConfirmedAt ?? faceReadyAt ?? startedAt) else { return nil }

        let interruptedStage = outcome == .completed ? nil : stage
        let firstFrameMS = firstFrameAt.map { elapsedMS(from: startedAt, to: $0) }
        let faceSearchMS = firstFrameAt.flatMap { firstFrameAt in
            (faceReadyAt ?? (interruptedStage == .face ? end : nil)).map {
                elapsedMS(from: firstFrameAt, to: $0)
            }
        }
        let reactionMS = faceReadyAt.flatMap { faceReadyAt in
            (reactionConfirmedAt ?? (interruptedStage == .reaction ? end : nil)).map {
                elapsedMS(from: faceReadyAt, to: $0)
            }
        }

        return ComparisonTimingReport(
            totalMS: totalMS,
            firstFrameMS: firstFrameMS ?? (interruptedStage == .camera ? totalMS : nil),
            faceSearchMS: faceSearchMS,
            reactionMS: reactionMS,
            comparisonMS: reactionConfirmedAt.map { elapsedMS(from: $0, to: end) },
            outcome: outcome,
            lastRejection: interruptedStage == nil ? nil : lastRejection,
            interruptedStage: interruptedStage
        )
    }

    var stage: ComparisonTimingReport.Stage {
        if reactionConfirmedAt != nil { return .comparison }
        if faceReadyAt != nil { return .reaction }
        if firstFrameAt != nil { return .face }
        return .camera
    }

    private func elapsedMS(from start: Double, to end: Double) -> Double {
        (end - start) * 1_000
    }
}
