import SwiftUI

/// T-DuoBar settings window in the Face Lab visual language: twilight backdrop,
/// capsule tab bar, rounded cards and ice accents.
struct SettingsView: View {
    @ObservedObject var appDelegate: AppDelegate

    enum Page: CaseIterable, Identifiable {
        case unlock, general, notifications, updates
        var id: Self { self }
        var title: String {
            switch self {
            case .unlock: localized("Face Unlock")
            case .general: localized("General")
            case .notifications: localized("Notifications")
            case .updates: localized("Updates")
            }
        }
        var icon: String {
            switch self {
            case .unlock: "faceid"
            case .general: "gearshape"
            case .notifications: "bell"
            case .updates: "arrow.triangle.2.circlepath"
            }
        }
    }

    @State private var page: Page
    @AppStorage(PreferenceKeys.language) private var languageRaw = AppLanguage.system.rawValue
    private let identity = AppIdentity()

    init(appDelegate: AppDelegate, initialPage: Page = .unlock) {
        self.appDelegate = appDelegate
        _page = State(initialValue: initialPage)
    }

    var body: some View {
        ZStack {
            LabBackdrop().ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                stage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .id(languageRaw)
                bottomBar
            }
        }
        .frame(width: 900, height: 660)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .tint(LabStyle.ice)
        .environment(\.locale, (AppLanguage(rawValue: languageRaw) ?? .system).locale)
        .navigationTitle(localized("T-DuoBar Settings"))
        .onAppear { NSApp.activate(ignoringOtherApps: true) }
    }

    private var topBar: some View {
        ZStack {
            HStack(spacing: 2) {
                ForEach(Page.allCases) { tab in
                    Button {
                        page = tab
                    } label: {
                        Label(tab.title, systemImage: tab.icon)
                            .font(.system(size: 13, weight: page == tab ? .semibold : .medium))
                            .foregroundStyle(page == tab ? Color.white : LabStyle.text)
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .background(Capsule().fill(.white.opacity(page == tab ? 0.17 : 0)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(page == tab ? [.isSelected] : [])
                    .accessibilityIdentifier("settings.tab.\(tab)")
                }
            }
            .padding(4)
            .background(.black.opacity(0.19), in: Capsule())
            .overlay(Capsule().stroke(LabStyle.border, lineWidth: 0.8))

            HStack(spacing: 9) {
                LabGlyph().frame(width: 25, height: 25)
                Text("T-DuoBar").font(.system(size: 16, weight: .semibold, design: .rounded))
                Spacer()
            }
            .padding(.leading, 24)
            .padding(.trailing, 23)
        }
        .frame(height: 72)
    }

    @ViewBuilder
    private var stage: some View {
        switch page {
        case .unlock:
            if let controller = appDelegate.faceUnlock {
                FaceUnlockSettingsView(controller: controller)
            } else {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Готовим разблокировку…")
                        .font(.system(size: 13)).foregroundStyle(LabStyle.quiet)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .general:
            settingsCard { GeneralSettingsView(onPreviewPopover: appDelegate.previewPopover) }
        case .notifications:
            settingsCard { NotificationSettingsView(onPreviewLowBatteryAlert: appDelegate.previewLowBatteryAlert) }
        case .updates:
            settingsCard { Form { HomebrewUpdateSettingsView() } }
        }
    }

    /// Existing grouped settings pages, framed in the same round card as the
    /// Face Lab panels with their own scroll background hidden.
    private func settingsCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .scrollContentBackground(.hidden)
            .formStyle(.grouped)
            .toggleStyle(.switch)
            .controlSize(.small)
            .background {
                RoundedRectangle(cornerRadius: 21, style: .continuous)
                    .fill(LabStyle.surface.opacity(0.76))
                    .overlay {
                        RoundedRectangle(cornerRadius: 21, style: .continuous)
                            .stroke(LabStyle.border, lineWidth: 0.8)
                    }
            }
            .padding(.horizontal, 28)
            .padding(.top, 8)
            .padding(.bottom, 12)
    }

    private var bottomBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .foregroundStyle(LabStyle.ice)
            Text("\(AppIdentity.name) \(identity.version) (\(identity.build))")
            Spacer()
            Button(localized("About T-DuoBar")) { AboutPanel.show() }
                .buttonStyle(.plain)
                .foregroundStyle(LabStyle.text)
        }
        .foregroundStyle(LabStyle.quiet)
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 29)
        .frame(height: 54)
    }
}
