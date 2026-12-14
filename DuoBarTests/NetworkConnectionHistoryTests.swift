import XCTest
@testable import DuoBar

final class NetworkConnectionHistoryTests: XCTestCase {
    @MainActor
    func testRecordsActualHandoffsAndAccessPointChangesButIgnoresSignalUpdates() {
        let history = NetworkConnectionHistory()
        history.setEnabled(true)
        var wifi = NetworkStatus(isAvailable: true, isConnected: true, transport: .wifi,
            interfaceName: "en0", isWiFiPoweredOn: true, ssid: "Mesh", rssi: -50, wifiBSSID: "a")
        history.observe(wifi)
        wifi.rssi = -67
        history.observe(wifi)
        XCTAssertTrue(history.events.isEmpty)
        wifi.wifiBSSID = "b"
        history.observe(wifi)
        wifi.ssid = "Other"
        history.observe(wifi)
        wifi.transport = .ethernet
        wifi.interfaceName = "en1"
        history.observe(wifi)
        wifi.isConnected = false
        history.observe(wifi)
        XCTAssertEqual(history.events.map(\.kind), [.disconnected, .connected(.ethernet),
            .changedWiFiNetwork, .changedAccessPoint])
    }

    @MainActor
    func testHistoryIsBoundedAndDisablingClearsIt() {
        let history = NetworkConnectionHistory()
        history.setEnabled(true)
        var status = NetworkStatus(isAvailable: true, isConnected: true, transport: .wifi,
            interfaceName: "en0", isWiFiPoweredOn: true, ssid: "Mesh", rssi: -50, wifiBSSID: "a")
        history.observe(status)
        for sequence in 1...12 {
            status.isConnected.toggle()
            history.observe(status, at: Date(timeIntervalSince1970: Double(sequence)))
        }
        XCTAssertEqual(history.events.map { $0.date.timeIntervalSince1970 }, [12, 11, 10, 9, 8, 7, 6, 5])
        history.setEnabled(false)
        XCTAssertTrue(history.events.isEmpty)
        status.isConnected.toggle()
        history.observe(status)
        XCTAssertTrue(history.events.isEmpty)
    }
}
