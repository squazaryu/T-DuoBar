import Foundation
import simd

/// Transient signals from one frame. Nothing here is part of the reference or the journal.
/// Both estimates come from the same RGB camera and are not independent proof of presence.
struct FaceExpression: Sendable {
    let leftBlink: Float
    let rightBlink: Float
    let jawOpen: Float
    let leftGap: Float
    let rightGap: Float
    let lipGap: Float
    var mouthMovement: Float = 0

    init?(leftBlink: Float, rightBlink: Float, jawOpen: Float,
          leftGap: Float, rightGap: Float, lipGap: Float) {
        guard [leftBlink, rightBlink, jawOpen].allSatisfy({ (0...1).contains($0) }),
              [leftGap, rightGap, lipGap].allSatisfy({ (0...1.5).contains($0) }) else { return nil }
        self.leftBlink = leftBlink
        self.rightBlink = rightBlink
        self.jawOpen = jawOpen
        self.leftGap = leftGap
        self.rightGap = rightGap
        self.lipGap = lipGap
    }

    init?(points: [FacePoint], aspect: Float, leftBlink: Float, rightBlink: Float, jawOpen: Float) {
        guard points.count == 478, aspect.isFinite, aspect > 0 else { return nil }
        let gaps = Self.openings(points, aspect: aspect)
        self.init(leftBlink: leftBlink, rightBlink: rightBlink, jawOpen: jawOpen,
                  leftGap: gaps.left, rightGap: gaps.right, lipGap: gaps.lips)
    }

    /// Use identical landmarks on the image plane and the pose-aligned mesh.
    static func openings(_ points: [FacePoint], aspect: Float = 1) -> (left: Float, right: Float, lips: Float) {
        guard points.count == 478 else { return (.nan, .nan, .nan) }
        // Project onto the local normal so head roll and image aspect do not change the ratio.
        func vector(_ a: Int, _ b: Int) -> SIMD2<Float> {
            let d = points[b] - points[a]
            return SIMD2(d.x, d.y * aspect)
        }
        func gap(_ a: Int, _ b: Int, pairs: [(Int, Int)]) -> Float {
            let axis = vector(a, b)
            let widthSquared = simd_length_squared(axis)
            guard widthSquared > 0.0001 else { return .nan }
            let normal = SIMD2(-axis.y, axis.x)
            let total = pairs.reduce(Float.zero) { $0 + abs(simd_dot(normal, vector($1.0, $1.1))) }
            return total / (Float(pairs.count) * widthSquared)
        }
        return (gap(362, 263, pairs: [(386, 374), (385, 380), (387, 373)]),
                gap(33, 133, pairs: [(159, 145), (158, 153), (160, 144)]),
                gap(61, 291, pairs: [(13, 14), (82, 87), (312, 317)]))
    }

    // Experimental signal cutoffs, not match probabilities or a PAD operating point.
    var eyesOpen: Bool {
        max(leftBlink, rightBlink) < 0.40 && min(leftGap, rightGap) > 0.105
    }

    var mouthActive: Bool { !mouthResting || mouthMovement >= 0.52 }

    private var mouthResting: Bool { jawOpen < 0.20 && lipGap < 0.21 }
    var resting: Bool { eyesOpen && mouthResting }

    // Both eyes must be open for a frontal reference or a measurement.
    // Foreshortening during the sweep is handled by the visibility check.
    var suitableForReference: Bool { resting }

    func shows(_ action: ReactionAction, relativeTo baseline: Self) -> Bool {
        switch action {
        case .eyes:
            mouthResting && min(leftBlink, rightBlink) >= 0.55 &&
                leftBlink - baseline.leftBlink >= 0.32 && rightBlink - baseline.rightBlink >= 0.32 &&
                leftGap < baseline.leftGap * 0.60 && rightGap < baseline.rightGap * 0.60
        case .mouth:
            eyesOpen && jawOpen >= 0.28 && jawOpen - baseline.jawOpen >= 0.20 &&
                lipGap - baseline.lipGap >= 0.15
        }
    }

    func hasReturned(to baseline: Self) -> Bool {
        resting && leftGap >= baseline.leftGap * 0.70 && rightGap >= baseline.rightGap * 0.70 &&
            lipGap <= baseline.lipGap + 0.055
    }
}

enum ReactionStyle: Sendable { case natural, guided }

enum ReactionAction: Sendable, CaseIterable {
    case eyes, mouth

    var other: Self { self == .eyes ? .mouth : .eyes }
}

struct ReactionPrompt: Equatable, Sendable {
    enum Stage: Equatable, Sendable {
        case observing, blink, neutral, perform(ReactionAction), release(ReactionAction), retry(ReactionAction)
    }
    let stage: Stage
    let step: Int
    let secondsLeft: Int?

    var title: String {
        switch stage {
        case .observing: "Смотрите в камеру"
        case .blink: "Моргните"
        case .neutral: "Смотрите прямо"
        case .retry: "Расслабьте лицо"
        case .perform(.eyes): "Закройте глаза на полсекунды"
        case .release(.eyes): "Откройте глаза"
        case .perform(.mouth): "Откройте рот"
        case .release(.mouth): "Закройте рот"
        }
    }

    var detail: String {
        switch stage {
        case .observing: "Держите голову прямо и расслабьте лицо."
        case .blink: "Как обычно, один раз. Затем посмотрите прямо в камеру."
        case .neutral: "Держите глаза открытыми и расслабьте губы. Дождитесь первой подсказки."
        case .retry: "Движение началось слишком рано. Откройте глаза, закройте рот и дождитесь повтора."
        case .perform(.eyes): "Закройте оба глаза, затем откройте. Держите голову прямо."
        case .perform(.mouth): "Приоткройте рот, как для звука «а», и задержитесь на полсекунды."
        case .release: "Вернитесь к спокойному выражению лица и посмотрите в камеру."
        }
    }

    var caption: String {
        let label = switch stage {
        case .observing: "Подготовка"
        case .blink: "Осталось"
        case .neutral: "Проверка реакции"
        default: "Реакция · \(step) из 2"
        }
        if stage == .blink, let secondsLeft { return "Осталось \(secondsLeft) с" }
        return secondsLeft.map { "\(label) · \($0) с" } ?? label
    }
}

enum ReactionStatus: Equatable, Sendable {
    case waiting(ReactionPrompt), passed, expired
}

/// Ordered neutral → action → neutral transitions. Missing data cannot bridge two
/// partial reactions. A single deadline also covers repeated resets and poor input.
struct ReactionChallenge {
    static let duration: TimeInterval = 12
    static let hintDelay: TimeInterval = 3
    let style: ReactionStyle
    private var blink = NaturalBlink()
    var verifiedClosure: ClosedRange<TimeInterval>? { blink.verifiedClosure }
    private var guidedLids = EyelidMotion()
    private(set) var trace = BlinkTrace()
    private let first: ReactionAction
    private var stage: ReactionPrompt.Stage = .neutral
    private var baseline: FaceExpression?
    private var deadline: TimeInterval?
    private var lastTime: TimeInterval?
    private var promptedAt: TimeInterval?
    private var sustainedSince: TimeInterval?
    private var completed = 0
    private var expired = false

    init(style: ReactionStyle = .guided, first: ReactionAction = Bool.random() ? .eyes : .mouth) {
        self.style = style
        self.first = first
    }

    var hasStarted: Bool { deadline != nil }

    var initial: ReactionStatus {
        .waiting(style == .guided ? .initial : .init(stage: .observing, step: 1, secondsLeft: nil))
    }

    mutating func observe(_ expression: FaceExpression?, at time: TimeInterval) -> ReactionStatus {
        guard !expired, time.isFinite, lastTime.map({ time > $0 }) ?? true,
              deadline.map({ time < $0 }) ?? true else {
            expired = true
            baseline = nil
            return .expired
        }
        let interrupted = lastTime.map { time - $0 > ReactionGate.maximumGap } ?? false
        lastTime = time
        if interrupted || expression == nil {
            blink = NaturalBlink()
            guidedLids = EyelidMotion()
            trace = BlinkTrace()
            stage = .neutral
            baseline = nil
            sustainedSince = nil
            promptedAt = nil
            completed = 0
            return waiting(at: time)
        }
        guard let expression else { return waiting(at: time) }
        if deadline == nil { deadline = time + Self.duration }
        if style == .natural {
            trace.append(expression, at: time)
            return blink.observe(expression, at: time) ? .passed : waiting(at: time)
        }
        if completed == 2 { return .passed }
        if stage == .perform(.eyes) || stage == .release(.eyes) {
            trace.append(expression, at: time)
        }
        switch stage {
        case .observing, .blink:
            return .expired
        case .neutral:
            if sustained(expression.resting, for: 0.20, at: time) {
                baseline = expression
                promptedAt = time
                stage = .perform(first)
            }
        case let .perform(action):
            guard let baseline, let promptedAt else { return waiting(at: time) }
            // Require a fresh onset after the prompt. A gesture already held doesn't count.
            if time - promptedAt < 0.15 {
                if !expression.hasReturned(to: baseline) { stage = .retry(action) }
            } else {
                if action == .eyes {
                    if expression.hasReturned(to: baseline) { guidedLids = EyelidMotion() }
                    guidedLids.record(expression, relativeTo: baseline, at: time)
                }
                if sustained(expression.shows(action, relativeTo: baseline), for: 0.09, at: time) {
                    stage = .release(action)
                }
            }
        case let .retry(action):
            guard let baseline else { return waiting(at: time) }
            if sustained(expression.hasReturned(to: baseline), for: 0.14, at: time) {
                promptedAt = time
                stage = .perform(action)
            }
        case let .release(action):
            guard let baseline else { return waiting(at: time) }
            if action == .eyes { guidedLids.record(expression, relativeTo: baseline, at: time) }
            if sustained(expression.hasReturned(to: baseline), for: 0.14, at: time) {
                if action == .eyes, !guidedLids.observedTravel {
                    guidedLids = EyelidMotion()
                    trace = BlinkTrace()
                    promptedAt = time
                    stage = .perform(.eyes)
                    return waiting(at: time)
                }
                guidedLids = EyelidMotion()
                completed += 1
                if completed == 2 {
                    self.baseline = nil
                    return .passed
                }
                promptedAt = time
                stage = .perform(first.other)
            }
        }
        return waiting(at: time)
    }

    private mutating func sustained(_ matches: Bool, for duration: TimeInterval, at time: TimeInterval) -> Bool {
        guard matches else { sustainedSince = nil; return false }
        guard let since = sustainedSince else { sustainedSince = time; return false }
        guard time - since >= duration else { return false }
        sustainedSince = nil
        return true
    }

    private func waiting(at time: TimeInterval) -> ReactionStatus {
        let remaining = deadline.map { max(1, Int(ceil(min(Self.duration, $0 - time)))) }
        if style == .natural {
            let hintDue = deadline.map { time >= $0 - (Self.duration - Self.hintDelay) } ?? false
            return hintDue ? .waiting(.init(stage: .blink, step: 1, secondsLeft: remaining)) : initial
        }
        return .waiting(ReactionPrompt(stage: stage, step: completed + 1, secondsLeft: remaining))
    }
}

/// The video queue owns this state. A fresh capture always starts with a fresh challenge.
/// A passed reaction belongs only to this uninterrupted track and has a short lifetime.
struct ReactionGate {
    static let maximumGap: TimeInterval = 0.40
    static let liveWindow: TimeInterval = 12
    private var challenge: ReactionChallenge
    private var passedAt: TimeInterval?
    private var burstStarted = false
    private var canStartBurst = false
    private var watchingBlink = false
    private var renewal = NaturalBlink()
    private var lastTime: TimeInterval?
    private(set) var status: ReactionStatus

    init(challenge: ReactionChallenge = ReactionChallenge(style: .natural)) {
        self.challenge = challenge
        status = challenge.initial
    }

    /// Use the available camera cadence only when a short blink is expected.
    var analysisInterval: TimeInterval {
        watchingBlink ? 0.029 : 0.060
    }

    var permitsMeasurement: Bool { status == .passed }
    var hasStartedChallenge: Bool { challenge.hasStarted }
    var verifiedClosure: ClosedRange<TimeInterval>? { permitsMeasurement ? challenge.verifiedClosure : nil }
    var completedTrace: BlinkTrace? { permitsMeasurement && challenge.trace.duration > 0 ? challenge.trace : nil }

    var liveSecondsLeft: Int? {
        guard permitsMeasurement, let passedAt, let lastTime else { return nil }
        return max(0, Int(ceil(Self.liveWindow - (lastTime - passedAt))))
    }

    struct FrameAdmission {
        let status: ReactionStatus
        let justPassed: Bool
        let canShowDistances: Bool
        let canCollectSample: Bool

        var waitingDecision: FrameDecision {
            if justPassed { return .reactionComplete }
            if case let .waiting(prompt) = status, prompt.stage == .blink { return .reactionHint }
            return .reaction
        }
    }

    /// Both camera modes use this decision for extraction and display. The last
    /// frame of a reaction is never reused as the first frame of a comparison.
    mutating func assess(_ expression: FaceExpression?, at time: TimeInterval, mode: FaceLabCapture.Mode,
                         issue: FaceLabCapture.Issue?) -> FrameAdmission {
        if mode == .background {
            return FrameAdmission(status: .expired, justPassed: false, canShowDistances: false, canCollectSample: false)
        }
        let previouslyPassed = permitsMeasurement
        let positioned = issue == nil
        // The caller provides signals only from a single associated, tracked face.
        let usable = issue?.abortsMeasurement == true ? nil : expression
        let state = update(usable, at: time, positioned: positioned, mode: mode)
        let valid = previouslyPassed && state == .passed
        let inspectingAngle = mode == .inspection && issue == .faceForward
        return FrameAdmission(status: state, justPassed: !previouslyPassed && state == .passed,
                              canShowDistances: valid && (positioned || inspectingAngle),
                              canCollectSample: valid && positioned && mode != .inspection)
    }

    mutating func update(_ expression: FaceExpression?, at time: TimeInterval,
                         positioned: Bool = true, mode: FaceLabCapture.Mode) -> ReactionStatus {
        canStartBurst = false
        watchingBlink = false
        guard status != .expired, time.isFinite, lastTime.map({ time > $0 }) ?? true else {
            status = .expired
            return status
        }
        let continuous = lastTime.map { time - $0 <= Self.maximumGap } ?? true
        lastTime = time
        if let passedAt {
            let limit: TimeInterval = switch mode {
            case .enrollment: 45
            case .comparison: 4
            case .inspection: Self.liveWindow
            case .background: 0
            }
            if let expression, continuous, time < passedAt + limit {
                canStartBurst = mode == .inspection && positioned
                // Keep the live map flowing when a later ordinary blink is seen
                // on the same track. A gap or lost face always revokes first.
                if canStartBurst && challenge.style == .natural {
                    if renewal.observe(expression, at: time) { self.passedAt = time }
                    watchingBlink = renewal.inMotion
                } else {
                    renewal = NaturalBlink()
                }
                return .passed
            }
            guard mode == .inspection else {
                status = .expired
                return status
            }
            // Hide distances immediately and require a whole new sequence in live view.
            self = ReactionGate(challenge: ReactionChallenge(style: challenge.style))
            return status
        }
        status = challenge.observe(positioned ? expression : nil, at: time)
        if status == .passed { passedAt = time }
        if case .waiting = status {
            watchingBlink = challenge.style == .natural && positioned && expression != nil
        }
        return status
    }

    /// A detector gap never earns a sample or a renewal. The original
    /// deadline and last verified timestamp remain in force.
    mutating func withholdFrame() {
        canStartBurst = false
        renewal = NaturalBlink()
        watchingBlink = false
    }

    /// Commit the current live track to a single new burst. Switching views must
    /// neither authorize a pending challenge nor import a previous track.
    mutating func beginBurst() -> Bool {
        guard permitsMeasurement, canStartBurst, !burstStarted, let lastTime else { return false }
        burstStarted = true
        passedAt = lastTime
        return true
    }
}

extension ReactionPrompt {
    static let initial = Self(stage: .neutral, step: 1, secondsLeft: nil)
}
