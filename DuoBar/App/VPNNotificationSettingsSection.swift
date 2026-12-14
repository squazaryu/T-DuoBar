import SwiftUI

struct VPNNotificationSettingsSection: View {
    @AppStorage(PreferenceKeys.vpnDisconnectNotificationProfile) private var profileID = ""
    @State private var profiles: VPNStatus?
    @State private var requestingPermission = false

    var body: some View {
        Section(localized("VPN disconnect alert")) {
            Picker(localized("VPN profile"), selection: Binding(get: { profileID }, set: selectProfile)) {
                Text(localized("Off")).tag("")
                if !profileID.isEmpty, profiles?.connections.contains(where: { $0.id == profileID }) != true {
                    Text(localized(profiles == nil ? "Reading VPN status…" : "Selected VPN profile unavailable")).tag(profileID)
                }
                ForEach(profiles?.connections ?? []) { profile in
                    Text(verbatim: profile.displayName).tag(profile.id)
                }
            }
            .disabled(requestingPermission)
            Text(localized("Notify when the selected VPN disconnects, including with the menu closed."))
                .font(.caption).foregroundStyle(.secondary)
            if let profiles, !profiles.isAvailable || profiles.connections.isEmpty {
                Text(profiles.summary).foregroundStyle(.secondary)
            }
            Button(localized("Refresh")) {
                Task { await loadProfiles() }
            }.buttonStyle(.link)
        }
        .task { await loadProfiles() }
    }

    private func loadProfiles() async {
        let value = await VPNStatusService.readSystemStatus()
        if !Task.isCancelled { profiles = value }
    }

    private func selectProfile(_ id: String) {
        guard !id.isEmpty else { profileID = ""; return }
        guard profiles?.connections.contains(where: { $0.id == id }) == true else { return }
        requestingPermission = true
        Task { @MainActor in
            defer { requestingPermission = false }
            if await BatteryNotificationService.shared.requestPermission() { profileID = id }
        }
    }
}
