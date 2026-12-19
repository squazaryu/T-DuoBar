import Foundation

/// Short bilateral motion, measured in the current track only. Neural estimates
/// and lid spacing are correlated RGB signals, not proof of physical presence.
struct NaturalBlink {
    private struct Closure {
        let began: TimeInterval
        var last: TimeInterval
        var motion = EyelidMotion()
    }

    private var baseline: FaceExpression?
    private var openSince: TimeInterval?
    private var lastFrame: TimeInterval?
    private var closure: Closure?
    private var reopenedAt: TimeInterval?

    var inMotion: Bool { closure != nil }
    private(set) var verifiedClosure: ClosedRange<TimeInterval>?

    mutating func observe(_ value: FaceExpression, at time: TimeInterval) -> Bool {
        verifiedClosure = nil
        guard time.isFinite else { self = Self(); return false }
        if let previous = lastFrame, time <= previous || time - previous > 0.14 {
            self = Self()
        }
        lastFrame = time
        guard let baseline else {
            guard value.eyesOpen else { openSince = nil; return false }
            if let openSince {
                if time - openSince >= 0.15 { self.baseline = value }
            } else { openSince = time }
            return false
        }

        let blink = min(value.leftBlink, value.rightBlink)
        let leftChange = value.leftBlink - baseline.leftBlink
        let rightChange = value.rightBlink - baseline.rightBlink
        let leftRatio = value.leftGap / baseline.leftGap
        let rightRatio = value.rightGap / baseline.rightGap
        let closing = blink >= 0.24 && min(leftChange, rightChange) >= 0.10 &&
            max(leftRatio, rightRatio) <= 0.86

        if let closure, time - closure.began > 0.85 {
            self = Self()
            return false
        }
        if closing {
            if let previous = closure, reopenedAt == nil, time - previous.last <= 0.12 {
                closure?.last = time
            } else {
                closure = Closure(began: time, last: time)
            }
            closure?.motion.record(value, relativeTo: baseline, at: time)
            reopenedAt = nil
            return false
        }

        let open = value.eyesOpen && value.leftGap >= baseline.leftGap * 0.72 &&
            value.rightGap >= baseline.rightGap * 0.72
        guard let movement = closure else {
            // Both eyes must remain near their open state. A single narrowed
            // lid just before a real blink must not become the new baseline.
            if open && max(leftChange, rightChange) < 0.08 && min(leftRatio, rightRatio) >= 0.93 {
                self.baseline = value
            }
            return false
        }
        guard movement.motion.observedTravel else {
            closure = nil
            return false
        }
        guard open else {
            reopenedAt = nil
            if time - movement.last > 0.15 { self = Self() }
            return false
        }
        guard let reopenedAt else {
            self.reopenedAt = time
            return false
        }
        guard time - reopenedAt >= 0.075 else { return false }
        self = Self()
        verifiedClosure = movement.began...movement.last
        return true
    }
}
