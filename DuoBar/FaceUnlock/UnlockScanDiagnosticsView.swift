import SwiftUI

struct UnlockScanDiagnosticsView: View {
    let diagnostics: UnlockScanDiagnostics

    private var timing: ComparisonTimingReport { diagnostics.timing }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "stopwatch").foregroundStyle(LabStyle.ice)
                    .accessibilityHidden(true)
                Text("Последний скан на экране блокировки")
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Text(seconds(timing.totalMS)).monospacedDigit()
            }
            .font(.headline)

            Text(diagnostics.status)
                .font(.callout.weight(.semibold))
                .foregroundStyle(diagnostics.verdict == .accepted ? LabStyle.ice : LabStyle.text)

            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 6) {
                durationRow("До первого кадра", timing.firstFrameMS, stage: .camera)
                durationRow("Поиск лица", timing.faceSearchMS, stage: .face)
                durationRow("Ожидание моргания", timing.reactionMS, stage: .reaction)
                durationRow("Сбор кадров и сравнение", timing.comparisonMS, stage: .comparison)
            }
            .font(.callout)

            if let rejection = timing.lastRejection {
                Text("Последний отклонённый кадр — \(rejection.title.lowercased())")
                    .font(.caption)
                    .foregroundStyle(LabStyle.text)
            }
            Text("От запуска скана до окончания сравнения. Время входа в macOS сюда не входит.")
                .font(.caption)
                .foregroundStyle(LabStyle.quiet)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .labSurface(padding: 20)
        .accessibilityIdentifier("unlock.lastScan")
    }

    private func durationRow(_ title: String, _ time: Double?, stage: ComparisonTimingReport.Stage) -> some View {
        GridRow {
            Text(title).foregroundStyle(LabStyle.text)
            Text(time.map(seconds) ?? "—").monospacedDigit()
                .gridColumnAlignment(.trailing)
            if timing.interruptedStage == stage {
                Label("Остановлено", systemImage: "pause.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
            }
        }
    }

    private func seconds(_ milliseconds: Double) -> String {
        (milliseconds / 1000).formatted(.number.precision(.fractionLength(2))) + " с"
    }
}
