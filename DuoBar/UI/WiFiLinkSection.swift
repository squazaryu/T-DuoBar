import SwiftUI

struct WiFiLinkSection: View {
    @Environment(\.statusSectionExpanded) private var expanded
    @State private var reading: Reading?
    let network: NetworkStatus
    let menuIsVisible: Bool

    private struct Reading {
        let network: NetworkStatus
        let rate: Int
    }

    var body: some View {
        Group {
            StatusDetailLine(title: "Signal", value: network.rssi.map { "\($0) dBm" })
            StatusDetailLine(title: "Band", value: network.wifiBand)
            StatusDetailLine(title: "Channel", value: channel)
            if let reading, reading.network == network, activeNetwork != nil {
                StatusDetailLine(title: "Wi-Fi link speed", value: localized("%d Mbps", reading.rate))
                    .help(localized("Reported Wi-Fi transmit rate between your Mac and the access point."))
            }
        }
        .task(id: activeNetwork) {
            reading = nil
            guard let network = activeNetwork, let interface = network.interfaceName,
                  let rate = await NetworkService.readWiFiLinkRate(interfaceName: interface),
                  !Task.isCancelled, rate > 0 else { return }
            reading = Reading(network: network, rate: rate)
        }
    }

    private var activeNetwork: NetworkStatus? { expanded && menuIsVisible ? network : nil }

    private var channel: String? {
        guard let number = network.wifiChannel else { return nil }
        guard let width = network.wifiChannelWidthMHz else { return String(number) }
        return localized("%d · %d MHz", number, width)
    }
}
