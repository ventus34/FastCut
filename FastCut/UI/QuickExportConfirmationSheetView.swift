import CoreMedia
import SwiftUI

struct QuickExportConfirmationSheetView: View {
    let appState: AppState
    let pending: ExportCoordinator.PendingQuickExport

    private var plan: ExportPlan { pending.plan }
    private var impact: ExportPlanImpact { plan.impact }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: impact.restoresRemovedMaterial || impact.hasCollapsedGaps
                      ? "exclamationmark.triangle.fill"
                      : "info.circle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(impact.restoresRemovedMaterial || impact.hasCollapsedGaps ? .orange : .yellow)

                VStack(alignment: .leading, spacing: 2) {
                    Text(impact.hasCollapsedGaps
                         ? "Quick Export Would Restore Cut Material"
                         : "Quick Export Will Shift Cut Boundaries")
                        .font(.system(size: 15, weight: .semibold))
                    Text(plan.isAudioOnlyOutput
                         ? "Stream Copy retains complete compressed audio packets within the selected ranges."
                         : "Lossless Stream Copy aligns cuts to keyframes without re-encoding.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Requested Output")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text(TimeFormatting.formatTimecode(plan.requestedOutputDuration))
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                }

                Image(systemName: "arrow.right")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Actual Planned Output")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text(TimeFormatting.formatTimecode(plan.plannedOutputDuration))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.orange)
                }

                Spacer()

                let totalDelta = CMTimeSubtract(plan.plannedOutputDuration, plan.requestedOutputDuration)
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Duration Difference")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text(TimeFormatting.formatSignedDelta(totalDelta))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.orange)
                }
            }
            .padding(10)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))

            if !impact.restoredRemovedRanges.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Removed Material Included in Output (\(TimeFormatting.formatTimecode(impact.totalRestoredDuration)))")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.orange)

                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(impact.restoredRemovedRanges) { item in
                                HStack(spacing: 8) {
                                    Text("\(TimeFormatting.formatTimecode(item.removedRange.start)) → \(TimeFormatting.formatTimecode(item.removedRange.end))")
                                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                                    Text("(\(TimeFormatting.formatTimecode(item.removedRange.duration)))")
                                        .font(.system(size: 10).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if item.causedGapCollapse {
                                        Text("Cut gap collapsed")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.red)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                                    } else {
                                        Text("Boundary overlap")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.orange)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                            }
                        }
                    }
                    .frame(maxHeight: 110)
                }
            }

            if !impact.boundaryShifts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Keyframe-Shifted Boundaries")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)

                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(impact.boundaryShifts) { shift in
                                HStack(spacing: 8) {
                                    Text("#\(shift.segmentIndex + 1)")
                                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 24, alignment: .leading)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text("Actual: \(TimeFormatting.formatTimecode(shift.actualRange.start)) → \(TimeFormatting.formatTimecode(shift.actualRange.end))")
                                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                                        Text("Requested: \(TimeFormatting.formatTimecode(shift.requestedRange.start)) → \(TimeFormatting.formatTimecode(shift.requestedRange.end))")
                                            .font(.system(size: 10).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("\(TimeFormatting.formatSignedDelta(shift.startDelta)) / \(TimeFormatting.formatSignedDelta(shift.endDelta))")
                                        .font(.system(size: 10).monospacedDigit())
                                        .foregroundStyle(.orange)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 5))
                            }
                        }
                    }
                    .frame(maxHeight: 110)
                }
            }

            Divider()

            HStack {
                Button("Cancel", role: .cancel) {
                    appState.cancelPendingQuickExport()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Review Export Plan…") {
                    appState.reviewPendingQuickExportInSheet()
                }

                Button("Export Anyway (Stream Copy)") {
                    appState.confirmPendingQuickExport()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540)
        .preferredColorScheme(.dark)
    }
}
