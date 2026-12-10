import SwiftUI

struct MergeClipsSheetView: View {
    let appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            Divider()

            clipListSection

            if let plan = appState.merge.plan {
                summaryRow(plan)

                if !plan.issues.isEmpty {
                    issuesSection(plan.issues)
                }
            }

            if let progress = appState.merge.progress, appState.merge.isMerging {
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

            if let error = appState.merge.error {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            Divider()

            footer
        }
        .padding(20)
        .frame(width: 560)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("Merge Compatible Videos (Stream Copy)")
                    .font(.system(size: 15, weight: .semibold))
                Text("Joins clips with matching codec, resolution, pixel format, and audio layout without re-encoding.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Add Clips…") {
                appState.merge.addClips()
            }
            .disabled(appState.merge.isMerging)
        }
    }

    private var clipListSection: some View {
        ScrollView {
            VStack(spacing: 6) {
                if appState.merge.clips.isEmpty {
                    Text("No clips selected yet. Click “Add Clips…” to add two or more matching files.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 24)
                        .frame(maxWidth: .infinity)
                } else {
                    ForEach(Array(appState.merge.clips.enumerated()), id: \.element.id) { index, clip in
                        HStack(spacing: 8) {
                            Text("\(index + 1).")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 22, alignment: .leading)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(clip.url.lastPathComponent)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                if let info = clip.mediaInfo {
                                    Text("\(info.statusBarSummary) · \(TimeFormatting.formatTimecode(info.duration))")
                                        .font(.system(size: 10).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                } else if let err = clip.probeError {
                                    Text(err)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.red)
                                } else {
                                    Text("Probing…")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Spacer()

                            Button {
                                appState.merge.moveClipUp(id: clip.id)
                            } label: {
                                Image(systemName: "chevron.up")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.borderless)
                            .disabled(index == 0 || appState.merge.isMerging)

                            Button {
                                appState.merge.moveClipDown(id: clip.id)
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.borderless)
                            .disabled(index == appState.merge.clips.count - 1 || appState.merge.isMerging)

                            Button {
                                appState.merge.removeClip(id: clip.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.borderless)
                            .disabled(appState.merge.isMerging)
                        }
                        .padding(8)
                        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
        .frame(height: 190)
    }

    private func summaryRow(_ plan: MergePlan) -> some View {
        HStack {
            Text("Total Duration: \(TimeFormatting.formatTimecode(plan.totalDuration))")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
            Spacer()
            Text("\(plan.clips.count) clip(s) · \(plan.containerExtension.uppercased())")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
    }

    private func issuesSection(_ issues: [MergeCompatibilityIssue]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(issues) { issue in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: issue.isBlocking ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(issue.isBlocking ? .red : .orange)
                    Text("\(issue.clipName): \(issue.message)")
                        .font(.system(size: 11))
                        .foregroundStyle(issue.isBlocking ? .red.opacity(0.95) : .white.opacity(0.85))
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
    }

    private var footer: some View {
        HStack {
            if appState.merge.isMerging {
                Button("Cancel Merge", role: .destructive) {
                    appState.merge.cancelMerge()
                }
            } else {
                Button("Close") {
                    appState.merge.dismissSheet()
                }
                .keyboardShortcut(.cancelAction)
            }

            Spacer()

            Button("Merge & Save…") {
                appState.chooseDestinationAndMerge()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(appState.merge.isMerging || appState.merge.plan?.canMerge != true)
        }
    }
}
