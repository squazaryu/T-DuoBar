import Combine
import Foundation

@MainActor
final class NetworkConnectionHistory: ObservableObject {
    struct Event: Identifiable {
        enum Kind: Equatable {
            case connected(NetworkTransport)
            case disconnected
            case changedWiFiNetwork
            case changedAccessPoint
        }

        let id = UUID()
        let date: Date
        let kind: Kind
    }

    @Published private(set) var events: [Event] = []
    private var previous: NetworkStatus?
    private(set) var isEnabled = false

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        previous = nil
        if !events.isEmpty { events = [] }
    }

    func observe(_ connection: NetworkStatus, at date: Date = Date()) {
        guard isEnabled else { return }
        guard connection.isAvailable else {
            previous = nil
            return
        }
        defer { previous = connection }
        guard let previous, let kind = Self.event(from: previous, to: connection) else { return }
        events = [Event(date: date, kind: kind)] + events.prefix(7)
    }

    private static func event(from previous: NetworkStatus, to next: NetworkStatus) -> Event.Kind? {
        if !next.isConnected { return previous.isConnected ? .disconnected : nil }
        if !previous.isConnected || previous.transport != next.transport || previous.interfaceName != next.interfaceName {
            return .connected(next.transport)
        }
        guard next.transport == .wifi, let previousSSID = previous.ssid, let nextSSID = next.ssid else { return nil }
        if previousSSID != nextSSID { return .changedWiFiNetwork }
        if let previousBSSID = previous.wifiBSSID, let nextBSSID = next.wifiBSSID, previousBSSID != nextBSSID {
            return .changedAccessPoint
        }
        return nil
    }
}
