import Foundation

/// Relative eyelid travel for one event. No image, user-specific blink signature
/// or interpolated samples. A held state alone cannot establish motion.
struct EyelidMotion {
    private struct Observation {
        let at: TimeInterval
        let narrowing: SIMD2<Float>
        let activation: SIMD2<Float>
        let deep: Bool

        init(_ value: FaceExpression, baseline: FaceExpression, at time: TimeInterval) {
            at = time
            narrowing = SIMD2(1 - value.leftGap / baseline.leftGap, 1 - value.rightGap / baseline.rightGap)
            activation = SIMD2(value.leftBlink - baseline.leftBlink, value.rightBlink - baseline.rightBlink)
            deep = min(value.leftBlink, value.rightBlink) >= 0.52 &&
                min(activation.x, activation.y) >= 0.27 && min(narrowing.x, narrowing.y) >= 0.38
        }

        // Both lids must travel in the same direction between two actual
        // observations. One can be on either side of maximum closure.
        func extends(_ earlier: Self) -> Bool {
            let gapChange = narrowing - earlier.narrowing
            let signalChange = activation - earlier.activation
            return deep && min(earlier.narrowing.x, earlier.narrowing.y) >= 0.14 &&
                min(earlier.activation.x, earlier.activation.y) >= 0.10 &&
                min(gapChange.x, gapChange.y) >= 0.13 && min(signalChange.x, signalChange.y) >= 0.09
        }
    }

    private var recent: [Observation] = []
    private(set) var observedTravel = false

    mutating func record(_ value: FaceExpression, relativeTo baseline: FaceExpression, at time: TimeInterval) {
        guard baseline.eyesOpen, time.isFinite else { self = Self(); return }
        if let last = recent.last, time <= last.at || time - last.at > 0.18 { self = Self() }
        let now = Observation(value, baseline: baseline, at: time)
        recent.removeAll { time - $0.at > 0.18 }
        for sample in recent where time - sample.at >= 0.023 {
            if now.extends(sample) || sample.extends(now) {
                observedTravel = true
                break
            }
        }
        if recent.count == 8 { recent.removeFirst() }
        recent.append(now)
    }
}
