import Foundation

enum FaceLabDirection: Int, CaseIterable, Hashable, Sendable {
    case up, right, down, left

    static let previewIsMirrored = true

    /// The arrows are in preview coordinates. The raw camera stays unmirrored.
    static func classify(yaw: Double, pitchDelta: Double, excluding recorded: Set<Self> = []) -> Self? {
        guard yaw.isFinite, pitchDelta.isFinite, abs(yaw) <= 0.66, abs(pitchDelta) <= 0.58 else { return nil }
        let x = (previewIsMirrored ? -yaw : yaw) / 0.16
        let y = pitchDelta / (pitchDelta > 0 ? 0.085 : 0.10)
        let axes: [(Self, Double)] = [(x > 0 ? .right : .left, abs(x)), (y > 0 ? .down : .up, abs(y))]
        let dominant = max(abs(x), abs(y))
        return axes.filter { !recorded.contains($0.0) && $0.1 >= 1 && $0.1 >= dominant * 0.72 }
            .max(by: { $0.1 < $1.1 })?.0
    }
}

struct FaceLabSweepProgress: Equatable, Sendable {
    let isCentered: Bool
    let directions: Set<FaceLabDirection>
    var fractions: [FaceLabDirection: Double] = [:]
    var activeDirection: FaceLabDirection? = nil
    var neutralFraction: Double = 0

    static let empty = Self(isCentered: false, directions: [])

    var fraction: Double {
        let total = FaceLabDirection.allCases.reduce(0.0) { sum, direction in
            if directions.contains(direction) { return sum + 1 }
            guard let value = fractions[direction], value.isFinite else { return sum }
            return sum + min(1, max(0, value))
        }
        return total / Double(FaceLabDirection.allCases.count)
    }
}

struct FaceLabAngles: Equatable, Sendable, Codable {
    let yaw: Double
    let pitch: Double

    var isUsable: Bool {
        yaw.isFinite && pitch.isFinite && abs(yaw) <= 0.80 && abs(pitch) <= 1.30
    }

    func isNeutral(relativeTo baseline: Self) -> Bool {
        isUsable && abs(yaw - baseline.yaw) <= 0.20 && abs(pitch - baseline.pitch) <= 0.24
    }
}

struct FaceLabReference<Sample> {
    let value: Sample
    let angles: FaceLabAngles
    let quality: Float
    var poses: FacePoseLibrary?
    var eyelids: BlinkProfile?
}

/// Establishes a camera-relative reference before any movement can advance the sweep.
struct FaceLabEnrollment<Sample> {
    enum Candidate: Equatable {
        case center
        case direction(FaceLabDirection)
        case extraView

        var motionOnly: Bool { self != .center }

        var sector: FaceLabDirection? {
            if case .direction(let direction) = self { return direction }
            return nil
        }
    }

    private static var requiredNeutralFrames: Int { 6 }
    private static var neutralDuration: TimeInterval { 0.75 }

    /// Credit only time bracketed by two good observations in this sector.
    /// Leaving and returning preserves earlier credit without counting the gap.
    private struct Sector {
        var frames = 0
        var duration: TimeInterval = 0

        var fraction: Double {
            let elapsed = duration + 1e-9 >= 0.72 ? 1.0 : duration / 0.72
            return min(Double(frames) / 4, elapsed)
        }

        mutating func accept(interval: TimeInterval?) {
            frames += 1
            if let interval, interval > 0, interval <= 0.25 + 1e-9 { duration += interval }
        }
    }

    private(set) var reference: FaceLabReference<Sample>?
    private var neutralAngles: [FaceLabAngles] = []
    private var neutralShapes: [FaceGeometry] = []
    private var coveredAt: TimeInterval?
    private var startBearing: Double?
    private var tailBearing: Double?
    private var lastTailMotion: TimeInterval?
    private var firstNeutralTime: TimeInterval?
    private var lastNeutralTime: TimeInterval?
    private var bestNeutralFrame: (value: Sample, quality: Float)?
    private var sectors: [FaceLabDirection: Sector] = [:]
    private var completedAt: [FaceLabDirection: FaceLabAngles] = [:]
    private var activeDirection: FaceLabDirection?
    private var lastFrameTime: TimeInterval?
    private var lastFaceTime: TimeInterval?

    var progress: FaceLabSweepProgress {
        var fractions = sectors.mapValues(\.fraction)
        for direction in fractions.keys where completedAt[direction] == nil {
            fractions[direction] = min(0.95, fractions[direction] ?? 0)
        }
        return FaceLabSweepProgress(isCentered: reference != nil, directions: Set(completedAt.keys),
                                    fractions: fractions, activeDirection: activeDirection,
                                    neutralFraction: neutralFraction)
    }

    var neutralFrameCount: Int { neutralAngles.count }

    private var neutralFraction: Double {
        if reference != nil { return 1 }
        guard let firstNeutralTime, let lastNeutralTime else { return 0 }
        return min(1, Double(neutralFrameCount) / Double(Self.requiredNeutralFrames),
                   (lastNeutralTime - firstNeutralTime) / Self.neutralDuration)
    }

    var isComplete: Bool { completedAt.count == FaceLabDirection.allCases.count }

    // The fourth dwell may finish well before the final diagonal. Continue
    // while the user is moving along the arc, with a bounded end for a hold.
    var readyToFinish: Bool {
        guard isComplete else { return false }
        guard let coveredAt, let lastFrameTime else { return true }
        let elapsed = lastFrameTime - coveredAt
        return elapsed >= 3.0 || (elapsed >= 0.85 && lastFrameTime - (lastTailMotion ?? coveredAt) >= 0.65)
    }

    private mutating func followArc(_ angles: FaceLabAngles, at time: TimeInterval) {
        guard let origin = reference?.angles else { return }
        let x = (angles.yaw - origin.yaw) / 0.19
        let y = (angles.pitch - origin.pitch) / 0.135
        guard hypot(x, y) >= 0.55 else { return }
        let bearing = atan2(y, x)
        if startBearing == nil { startBearing = bearing }
        guard let coveredAt, let startBearing else { return }
        if time - coveredAt >= 0.20 && cos(bearing - startBearing) >= cos(0.095) {
            self.coveredAt = nil
        } else if let previous = tailBearing, cos(bearing - previous) < cos(0.12) {
            lastTailMotion = time
            tailBearing = bearing
        } else if tailBearing == nil {
            tailBearing = bearing
        }
    }

    func candidate(yaw: Double, pitch: Double, at time: TimeInterval,
                   orientation: SIMD3<Float>? = nil) -> Candidate? {
        let angles = FaceLabAngles(yaw: yaw, pitch: pitch)
        guard !readyToFinish, time.isFinite, angles.isUsable,
              lastFrameTime.map({ time > $0 }) ?? true else { return nil }
        guard let baseline = reference?.angles, !hasLostFace(at: time) else {
            guard abs(yaw) <= 0.42, lastNeutralTime.map({ time - $0 + 1e-9 >= 0.12 }) ?? true else { return nil }
            return .center
        }
        // Holding an unfinished pose is useful. Once a diagonal is credited,
        // the same position must not start filling its other component.
        let moved = completedAt.values.allSatisfy {
            hypot((yaw - $0.yaw) / 0.07, (pitch - $0.pitch) / 0.055) >= 1
        }
        if moved, let direction = FaceLabDirection.classify(yaw: yaw - baseline.yaw,
            pitchDelta: pitch - baseline.pitch, excluding: Set(completedAt.keys)) {
            return .direction(direction)
        }
        // A small amount of hysteresis avoids resetting a genuine hold at
        // every other frame. A missed or ineligible observation ends it.
        let holding = activeDirection == .down && lastFrameTime.map { time - $0 <= 0.25 } == true
        if moved, completedAt[.down] == nil,
           reference?.poses?.nod(at: angles, orientation: orientation, maintaining: holding)?.reachesSector == true {
            return .direction(.down)
        }
        return reference?.poses?.wantsView(at: angles, time: time, orientation: orientation) == true ? .extraView : nil
    }

    mutating func record(
        _ sample: Sample?, quality: Float?, yaw: Double?, pitch: Double?, at time: TimeInterval,
        visibleFace: Bool, multipleFaces: Bool = false, shape: FaceGeometry? = nil, upperOnly: Bool = false
    ) {
        guard !readyToFinish, time.isFinite, lastFrameTime.map({ time > $0 }) ?? true else { return }
        if multipleFaces || hasLostFace(at: time) {
            self = Self()
        }
        var creditedDirection: FaceLabDirection?
        defer {
            activeDirection = creditedDirection
            lastFrameTime = time
        }
        guard visibleFace, !multipleFaces else { return }
        lastFaceTime = time
        guard let yaw, let pitch else { return }
        let angles = FaceLabAngles(yaw: yaw, pitch: pitch)
        if isComplete, let origin = reference?.angles, angles.isUsable {
            if abs(yaw - origin.yaw) < 0.08, abs(pitch - origin.pitch) < 0.055 {
                coveredAt = nil
                return
            }
            followArc(angles, at: time)
        }
        guard let quality, let candidate = candidate(yaw: yaw, pitch: pitch, at: time,
                                                      orientation: shape?.orientation) else { return }
        guard !upperOnly || (candidate.sector == .down && reference?.poses != nil) else { return }
        switch candidate {
        case .center:
            guard let sample, FaceLabCaptureQuality.accepts(quality) else { return }
            recordNeutral(sample, quality: quality, angles: angles, shape: shape, at: time)
        case .direction, .extraView:
            guard FaceLabCaptureQuality.accepts(quality, motionOnly: true) else { return }
            if reference?.poses != nil {
                guard let shape, reference?.poses?.add(shape, angles: angles, quality: quality, at: time,
                                                       direction: candidate.sector, upperOnly: upperOnly) == true
                else { return }
            }
            if case let .direction(direction) = candidate {
                let interval = activeDirection == direction ? lastFrameTime.map { time - $0 } : nil
                var sector = sectors[direction] ?? Sector()
                sector.accept(interval: interval)
                sectors[direction] = sector
                if sector.fraction == 1, reference?.poses?.confirm(direction) ?? true {
                    completedAt[direction] = angles
                    if isComplete { coveredAt = time }
                } else {
                    creditedDirection = direction
                }
                followArc(angles, at: time)
            }
        }
    }

    private mutating func recordNeutral(_ sample: Sample, quality: Float, angles: FaceLabAngles,
                                        shape: FaceGeometry?, at time: TimeInterval) {
        let unstable = neutralAngles.contains {
            abs($0.yaw - angles.yaw) > 0.085 || abs($0.pitch - angles.pitch) > 0.085
        }
        if unstable || (lastNeutralTime.map { time - $0 > 0.55 } ?? false) {
            neutralAngles.removeAll(keepingCapacity: true)
            neutralShapes.removeAll(keepingCapacity: true)
            firstNeutralTime = nil
            bestNeutralFrame = nil
        }
        if firstNeutralTime == nil { firstNeutralTime = time }
        lastNeutralTime = time
        // The 120 ms spacing bounds this window to eight observations.
        neutralAngles.append(angles)
        if let shape { neutralShapes.append(shape) }
        if quality > (bestNeutralFrame?.quality ?? -1) { bestNeutralFrame = (sample, quality) }
        guard neutralAngles.count >= Self.requiredNeutralFrames, let firstNeutralTime,
              time - firstNeutralTime + 1e-9 >= Self.neutralDuration, let best = bestNeutralFrame else { return }

        func middle(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            let mid = sorted.count / 2
            return (sorted[(sorted.count - 1) / 2] + sorted[mid]) / 2
        }
        let baseline = FaceLabAngles(yaw: middle(neutralAngles.map(\.yaw)), pitch: middle(neutralAngles.map(\.pitch)))
        let poses = FaceGeometry.aggregate(neutralShapes).map {
            FacePoseLibrary(baseline: baseline, frontal: $0, neutralOrientations: neutralShapes.compactMap(\.orientation))
        }
        reference = FaceLabReference(value: best.value, angles: baseline, quality: best.quality, poses: poses)
        bestNeutralFrame = nil
        neutralAngles.removeAll()
        neutralShapes.removeAll()
    }

    private func hasLostFace(at time: TimeInterval) -> Bool {
        lastFaceTime.map { time - $0 > 2.5 } ?? false
    }
}

enum FaceLabCaptureQuality {
    static func accepts(_ quality: Float, motionOnly: Bool = false) -> Bool {
        quality.isFinite && ((motionOnly ? 0.18 : 0.25)...1).contains(quality)
    }
}

/// Collects fresh frames only after the capture queue has checked the reaction.
struct FaceLabComparison<Sample> {
    private(set) var samples: [Sample] = []
    private var lastFrameTime: TimeInterval?
    private var lastSampleTime: TimeInterval?

    var sampleCount: Int { samples.count }
    var isComplete: Bool { sampleCount == 3 }
    var progress: Double { Double(sampleCount) / 3 }

    private static var sampleInterval: TimeInterval { 0.16 }

    func needsSample(at time: TimeInterval) -> Bool {
        guard !isComplete, isFresh(time) else { return false }
        return lastSampleTime.map { time >= $0 + Self.sampleInterval } ?? true
    }

    /// Take the first fresh frame after a reaction, then the first frame
    /// crossing each sample deadline. An ineligible frame cannot keep the
    /// camera in high-cadence mode while waiting for better positioning.
    func crossesSampleDeadline(at time: TimeInterval, after previous: TimeInterval) -> Bool {
        guard previous.isFinite, time >= previous + 0.029, needsSample(at: time) else { return false }
        guard let lastSampleTime else { return lastFrameTime == nil }
        return previous < lastSampleTime + Self.sampleInterval
    }

    mutating func record(_ sample: Sample?, at time: TimeInterval, multipleFaces: Bool = false) {
        guard !isComplete, isFresh(time) else { return }
        if multipleFaces || (lastSampleTime.map { time - $0 > 0.55 } ?? false) {
            samples.removeAll(keepingCapacity: true)
            lastSampleTime = nil
        }
        let shouldKeep = !multipleFaces && needsSample(at: time)
        lastFrameTime = time
        if shouldKeep, let sample {
            samples.append(sample)
            lastSampleTime = time
        }
    }

    private func isFresh(_ time: TimeInterval) -> Bool {
        time.isFinite && (lastFrameTime.map { time > $0 } ?? true)
    }
}

struct FaceLabScore: Equatable, Sendable {
    let overall: Float
    var shape: ShapeComparison?
    var faceCosine: Float?

    static func compare<Sample>(
        _ attempt: [Sample], to reference: Sample,
        distance: (Sample, Sample) throws -> Float
    ) rethrows -> Self? {
        guard !attempt.isEmpty else { return nil }
        let distances = try attempt.map { try distance($0, reference) }
        guard distances.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
        let sorted = distances.sorted()
        let middle = sorted.count / 2
        let median = sorted.count.isMultiple(of: 2)
            ? sorted[middle - 1] / 2 + sorted[middle] / 2
            : sorted[middle]
        return Self(overall: median)
    }
}
