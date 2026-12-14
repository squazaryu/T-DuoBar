import SwiftUI

struct LowBatteryAlertView: View {
    let percentage: Int
    let minutes: Int?

    var title: String { localized("Low battery notification title") }
    var charge: String { localized("%d%%", percentage) }
    var remainingTime: String? {
        guard let minutes, minutes >= 0 else { return nil }
        return minutes == 0 ? localized("Less than one minute") : localized("≈%d min left", minutes)
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "battery.25percent")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.red)
                .accessibilityHidden(true)
            Text(verbatim: charge).font(.system(size: 14, weight: .semibold)).monospacedDigit()
            if let remainingTime {
                Text("·").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(verbatim: remainingTime).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .fixedSize()
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.13), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: [charge, remainingTime].compactMap { $0 }.joined(separator: ", ")))
    }
}
