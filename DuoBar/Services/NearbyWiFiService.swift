// Public CoreWLAN provider adapted from Mikeli7666/DuoBar v1.3.2 (MIT).
@preconcurrency import CoreWLAN
import Foundation

final class CoreWLANNearbyWiFiProvider: @unchecked Sendable, NearbyWiFiProviding {
    private let client: CWWiFiClient
    private let queue = DispatchQueue(label: "com.mikeli.duobar.nearby-wifi", qos: .userInitiated)
    private var scannedNetworksByID: [String: CWNetwork] = [:]

    init(client: CWWiFiClient = .shared()) {
        self.client = client
    }

    func scan() async throws -> NearbyWiFiScanResult {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    guard let interface = client.interface() else {
                        throw NearbyWiFiProviderError.interfaceUnavailable
                    }
                    guard interface.powerOn() else {
                        scannedNetworksByID = [:]
                        continuation.resume(returning: NearbyWiFiScanResult(
                            isWiFiPoweredOn: false,
                            networks: []
                        ))
                        return
                    }

                    let currentSSID = SSIDValue.normalized(interface.ssid())
                    let currentBSSID = interface.bssid()?.lowercased()
                    let currentSecurity = interface.security()
                    let scanned = try interface.scanForNetworks(withName: nil)
                    var retained: [String: CWNetwork] = [:]
                    let candidates = scanned.compactMap { network -> NearbyWiFiScanCandidate? in
                        guard let ssid = SSIDValue.normalized(network.ssid) else { return nil }
                        let bssid = network.bssid?.lowercased()
                        let security = Self.security(for: network)
                        let id = Self.identifier(ssid: ssid, bssid: bssid, security: security)
                        retained[id] = network
                        return NearbyWiFiScanCandidate(
                            id: id,
                            ssid: ssid,
                            bssid: bssid,
                            rssi: network.rssiValue,
                            channelNumber: network.wlanChannel?.channelNumber,
                            security: security,
                            isCurrent: currentBSSID != nil
                                ? bssid == currentBSSID
                                : ssid == currentSSID && network.supportsSecurity(currentSecurity),
                            advertisesPersonalHotspot: PersonalHotspotAdvertisement.isPresent(in: network.informationElementData)
                        )
                    }
                    scannedNetworksByID = retained
                    continuation.resume(returning: NearbyWiFiScanResult(
                        isWiFiPoweredOn: true,
                        networks: candidates
                    ))
                } catch let error as NearbyWiFiProviderError {
                    continuation.resume(throwing: error)
                } catch {
                    continuation.resume(throwing: NearbyWiFiProviderError.scanFailed)
                }
            }
        }
    }

    func associate(networkID: String, password: String?) async throws {
        if let password, password.utf8.count > 256 || password.contains("\0") {
            throw NearbyWiFiProviderError.associationUnsupported
        }
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    guard let interface = client.interface() else {
                        throw NearbyWiFiProviderError.interfaceUnavailable
                    }
                    guard interface.powerOn() else {
                        throw NearbyWiFiProviderError.wifiOff
                    }
                    guard let network = scannedNetworksByID[networkID] else {
                        throw NearbyWiFiProviderError.networkUnavailable
                    }
                    let security = Self.security(for: network)
                    guard security.supportsDirectAssociation else {
                        throw NearbyWiFiProviderError.associationUnsupported
                    }
                    try interface.associate(
                        to: network,
                        password: security.requiresPassword ? password : nil
                    )
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func identifier(
        ssid: String,
        bssid: String?,
        security: NearbyWiFiSecurity
    ) -> String {
        "\(ssid)|\(security.rawValue)|\(bssid ?? "unknown")"
    }

    private static func security(for network: CWNetwork) -> NearbyWiFiSecurity {
        if network.supportsSecurity(.none) { return .open }

        let enterprise: [CWSecurity] = [
            .dynamicWEP, .wpaEnterprise, .wpaEnterpriseMixed,
            .wpa2Enterprise, .enterprise, .wpa3Enterprise
        ]
        if enterprise.contains(where: network.supportsSecurity) { return .enterprise }

        let personal: [CWSecurity] = [
            .WEP, .wpaPersonal, .wpaPersonalMixed, .wpa2Personal,
            .personal, .wpa3Personal, .wpa3Transition
        ]
        if personal.contains(where: network.supportsSecurity) { return .personal }

        return .unsupported
    }
}

enum PersonalHotspotAdvertisement {
    // Apple's Personal Hotspot vendor element in Wi-Fi scan results.
    // https://www.cmand.org/furiousmac/Handoff_All_Your_Privacy.pdf#page=16
    private static let marker: [UInt8] = [0x00, 0x17, 0xf2, 0x06]

    static func isPresent(in elements: Data?) -> Bool {
        guard let elements else { return false }
        var index = elements.startIndex
        while elements.endIndex - index >= 2 {
            let length = Int(elements[index + 1])
            let payload = index + 2
            let end = payload + length
            guard end <= elements.endIndex else { return false }

            // Read only the vendor and type. The remaining payload is unused.
            if elements[index] == 221, length > marker.count,
               elements[payload..<end].starts(with: marker) {
                return true
            }
            index = end
        }
        return false
    }
}
