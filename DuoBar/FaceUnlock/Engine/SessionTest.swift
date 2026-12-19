import Foundation

/// A workspace switch, a sleeping display and protected-data availability are
/// distinct signals. None is a proof of the identity or of how macOS signed in.
enum SessionSignal: String, Codable, Sendable, CaseIterable {
    case appInactive, screen, sleep, userSession, protectedData

    var title: String {
        switch self {
        case .appInactive: "Возврат в окно · блокировка не подтверждена"
        case .screen: "Пробуждение экрана"
        case .sleep: "Выход Mac из сна"
        case .userSession: "Возврат в сеанс"
        case .protectedData: "Защищённые данные снова доступны"
        }
    }
}

struct SessionReturn: Equatable, Sendable {
    let signal: SessionSignal
    let at: Double
}

struct SessionTest: Equatable {
    private(set) var blockers = Set<SessionSignal>()
    private(set) var armed = false
    private(set) var returned: SessionReturn?
    private var observed = Set<SessionSignal>()

    var isPaused: Bool { !blockers.isEmpty }
    var isWaiting: Bool { armed && returned == nil }

    mutating func arm() {
        guard !isPaused else { return }
        observed.removeAll()
        returned = nil
        armed = true
    }

    mutating func cancel() {
        armed = false
        returned = nil
        observed.removeAll()
    }

    mutating func pause(_ signal: SessionSignal) {
        guard blockers.insert(signal).inserted, armed else { return }
        if returned != nil { observed.removeAll() }
        returned = nil
        observed.insert(signal)
    }

    mutating func resume(_ signal: SessionSignal, at time: Double) {
        guard blockers.remove(signal) != nil, !isPaused, armed,
              let reason = SessionSignal.allCases.last(where: observed.contains) else { return }
        returned = SessionReturn(signal: reason, at: time)
    }
}
