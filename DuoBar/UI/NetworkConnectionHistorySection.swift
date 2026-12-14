import SwiftUI

struct NetworkConnectionHistorySection: View {
    @ObservedObject var history: NetworkConnectionHistory
    @Environment(\.menuTypography) private var typography

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(localized("Recent network changes")).fontWeight(.semibold)
            if history.events.isEmpty {
                Text(localized("No changes recorded yet.")).foregroundStyle(typography.secondary)
            }
            ForEach(history.events) { event in
                HStack {
                    Text(Self.title(for: event.kind))
                    Spacer(minLength: 6)
                    Text(event.date, style: .time).monospacedDigit().foregroundStyle(typography.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private static func title(for kind: NetworkConnectionHistory.Event.Kind) -> String {
        switch kind {
        case .connected(.wifi): localized("Connected via Wi-Fi")
        case .connected(.ethernet): localized("Connected via Ethernet")
        case .connected: localized("Network connected")
        case .disconnected: localized("Network connection lost")
        case .changedWiFiNetwork: localized("Switched Wi-Fi network")
        case .changedAccessPoint: localized("Switched Wi-Fi access point")
        }
    }
}
