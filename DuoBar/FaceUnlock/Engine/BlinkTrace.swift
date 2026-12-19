import Foundation

/// Display-only measurements for the start of the most recent completed scan.
/// Never Codable, logged, used for identity matching or stored in the reference.
struct BlinkTrace: Sendable {
    struct Reading: Sendable {
        let time: TimeInterval
        let left: Float
        let right: Float
    }

    private(set) var readings: [Reading] = []

    mutating func append(_ value: FaceExpression, at time: TimeInterval) {
        guard time.isFinite else { self = Self(); return }
        if let previous = readings.last, time <= previous.time || time - previous.time > 0.18 {
            readings.removeAll(keepingCapacity: true)
        }
        readings.removeAll { time - $0.time > 1.2 }
        if readings.count == 40 { readings.removeFirst() }
        readings.append(Reading(time: time, left: value.leftGap, right: value.rightGap))
    }

    var duration: TimeInterval {
        guard let first = readings.first, let last = readings.last else { return 0 }
        return last.time - first.time
    }
}
