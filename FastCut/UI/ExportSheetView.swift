import SwiftUI

struct ExportSheetView: View {
    let appState: AppState

    private var plan: ExportPlan? {
        appState.activeExportPlan
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            Divider()

            if let plan {
                summaryRow(plan)

                segmentsSection(plan)

                streamsSection(plan)

                if !plan.warnings.isEmpty {
                    warningsSection(plan.warnings)
                }

                if !plan.blockingIssues.isEmpty {
                    blockingSection(plan.blockingIssues)
                }
            }

            if let progress = appState.exportProgress, appState.isExporting {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: progress.fractionCompleted)
                    HStack {
                        Text(progress.stageDescription)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int((progress.fractionCompleted * 100).rounded()))%")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let error = appState.exportError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .foregroundStyle(.red)
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.red.opacity(0.95))
                        .textSelection(.enabled)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            Divider()

            footer
        }
        .padding(20)
        .frame(width: 500)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Export Video — Stream Copy")
                .font(.system(size: 15, weight: .semibold))

            if let url = appState.sourceURL {
                Text("\(url.lastPathComponent) · \(appState.mediaInfo?.statusBarSummary ?? "")")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private func summaryRow(_ plan: ExportPlan) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Source")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text(TimeFormatting.formatTimecode(appState.duration))
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
            }

            Image(systemName: "arrow.right")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 2) {
                Text("Planned Output")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text(TimeFormatting.formatTimecode(plan.plannedOutputDuration))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0))
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text("Mode")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text("No Re-encoding · \(plan.plannedSegments.count) segment\(plan.plannedSegments.count == 1 ? "" : "s")")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }

    private func segmentsSection(_ plan: ExportPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Kept Segments (Requested vs. Actual Stream Copy)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)

            ScrollView {
                VStack(spacing: 4) {
                    ForEach(plan.plannedSegments) { seg in
                        HStack(spacing: 8) {
                            Text("#\(seg.index + 1)")
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 24, alignment: .leading)

                            VStack(alignment: .leading, spacing: 1) {
                                Text("Actual: \(TimeFormatting.formatTimecode(seg.actualRange.start)) → \(TimeFormatting.formatTimecode(seg.actualRange.end))")
                                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                                if !seg.isExact {
                                    Text("Requested: \(TimeFormatting.formatTimecode(seg.requestedRange.start)) → \(TimeFormatting.formatTimecode(seg.requestedRange.end))")
                                        .font(.system(size: 10).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Spacer()

                            if seg.isExact {
                                Text("Exact")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0))
                            } else {
                                Text("\(TimeFormatting.formatSignedDelta(seg.startDelta)) / \(TimeFormatting.formatSignedDelta(seg.endDelta))")
                                    .font(.system(size: 10).monospacedDigit())
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
                    }
                }
            }
            .frame(maxHeight: 130)
        }
    }

    private func streamsSection(_ plan: ExportPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Streams")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 3) {
                ForEach(plan.streamDecisions) { decision in
                    HStack(spacing: 6) {
                        Image(systemName: decision.included ? "checkmark.circle.fill" : "minus.circle")
                            .font(.system(size: 10))
                            .foregroundStyle(decision.included ? Color.green.opacity(0.85) : Color.orange.opacity(0.85))
                        Text("#\(decision.streamIndex) \(decision.codecType.capitalized) (\(decision.codecName))")
                            .font(.system(size: 11, weight: .medium))
                        Spacer()
                        Text(decision.included ? "Copy" : "Omit")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(8)
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func warningsSection(_ warnings: [ExportWarning]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(warnings) { warning in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text(warning.message)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
    }

    private func blockingSection(_ issues: [ExportBlockingIssue]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                VStack(alignment: .leading, spacing: 2) {
                    Text(issue.message)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.red)
                    Text(issue.remediation)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private var footer: some View {
        HStack {
            if appState.isExporting {
                Button("Cancel Export", role: .destructive) {
                    appState.cancelExport()
                }
            } else {
                Button("Cancel") {
                    appState.dismissExportSheet()
                }
                .keyboardShortcut(.cancelAction)
            }

            Spacer()

            Button("Export…") {
                appState.chooseDestinationAndExport()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(appState.isExporting || plan?.canExport != true)
        }
    }
}
