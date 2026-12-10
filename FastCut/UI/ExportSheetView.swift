import SwiftUI

struct ExportSheetView: View {
    let appState: AppState

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useKB, .useMB, .useGB]
        f.countStyle = .file
        return f
    }()

    private var plan: ExportPlan? {
        appState.export.activePlan
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            Divider()

            operationPicker

            if appState.export.operation == .singleFile || appState.export.operation == .separateSegments {
                modeAndContainerRow
            } else if appState.export.operation == .remuxOnly {
                containerOnlyRow
            }

            if let plan {
                summaryRow(plan)

                if let smart = plan.smartCutSummary {
                    smartCutSummaryBox(smart)
                }

                if appState.export.operation != .extractAudio && appState.export.operation != .remuxOnly {
                    segmentsSection(plan)
                }

                streamsSelectionSection(plan)

                if !plan.warnings.isEmpty {
                    warningsSection(plan.warnings)
                }

                if !plan.blockingIssues.isEmpty {
                    blockingSection(plan.blockingIssues)
                }
            }

            if let progress = appState.export.progress, appState.export.isExporting {
                progressSection(progress)
            }

            if let error = appState.export.error {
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
        .frame(width: 540)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Export Media")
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

    private var operationPicker: some View {
        Picker(
            "Operation",
            selection: Binding(
                get: { appState.export.operation },
                set: {
                    appState.export.operation = $0
                    if $0 == .remuxOnly || $0 == .extractAudio {
                        appState.export.mode = .streamCopy
                    }
                    appState.refreshActiveExportPlan()
                }
            )
        ) {
            ForEach(ExportOperation.allCases) { op in
                Text(op.displayName).tag(op)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(appState.export.isExporting)
    }

    private var modeAndContainerRow: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Mode")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker(
                    "Mode",
                    selection: Binding(
                        get: { appState.export.mode },
                        set: {
                            appState.export.mode = $0
                            appState.refreshActiveExportPlan()
                        }
                    )
                ) {
                    ForEach(ExportMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .disabled(appState.export.isExporting)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Container")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker(
                    "Container",
                    selection: Binding(
                        get: { appState.export.selectedOutputContainer },
                        set: {
                            appState.export.selectedOutputContainer = $0
                            appState.refreshActiveExportPlan()
                        }
                    )
                ) {
                    ForEach(OutputContainer.allCases) { container in
                        Text(container.displayName).tag(container)
                    }
                }
                .labelsHidden()
                .frame(width: 110)
                .disabled(appState.export.isExporting)
            }
        }
    }

    private var containerOnlyRow: some View {
        HStack {
            Text("Target Container")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer()
            Picker(
                "Container",
                selection: Binding(
                    get: { appState.export.selectedOutputContainer },
                    set: {
                        appState.export.selectedOutputContainer = $0
                        appState.refreshActiveExportPlan()
                    }
                )
            ) {
                ForEach(OutputContainer.allCases) { container in
                    Text(container.displayName).tag(container)
                }
            }
            .labelsHidden()
            .frame(width: 120)
            .disabled(appState.export.isExporting)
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
                Text("Estimated Size · Output")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                let sizeLabel = plan.estimatedOutputBytes.map { "~\(Self.byteFormatter.string(fromByteCount: $0))" } ?? "—"
                let segLabel = plan.operation == .separateSegments
                    ? "\(plan.plannedSegments.count) files"
                    : "\(plan.containerExtension.uppercased())"
                Text("\(sizeLabel) · \(segLabel)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }

    private func smartCutSummaryBox(_ smart: SmartCutSummary) -> some View {
        HStack {
            Text(String(format: "Stream Copy: %.0f%%", smart.streamCopyPercentage))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0))
            Spacer()
            Text("Boundary re-encode: \(TimeFormatting.formatTimecode(smart.reencodedBoundaryDuration)) (\(smart.reencodedBoundaryCount) region\(smart.reencodedBoundaryCount == 1 ? "" : "s"))")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.orange)
        }
        .padding(8)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
    }

    private func segmentsSection(_ plan: ExportPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Kept Segments (\(plan.plannedSegments.count))")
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
                                Text("\(TimeFormatting.formatTimecode(seg.actualRange.start)) → \(TimeFormatting.formatTimecode(seg.actualRange.end))")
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
            .frame(maxHeight: 110)
        }
    }

    private func streamsSelectionSection(_ plan: ExportPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Streams & Audio Tracks")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 4) {
                if let info = appState.mediaInfo {
                    if let primaryVideo = info.primaryVideo, appState.export.operation != .extractAudio {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Color.green.opacity(0.85))
                            Text("#\(primaryVideo.index) Video (\(primaryVideo.displayCodecName) · \(primaryVideo.displayDimensions))")
                                .font(.system(size: 11, weight: .medium))
                            Spacer()
                            Text(appState.export.mode == .smartCutExperimental ? "Smart Cut" : "Copy")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }

                    ForEach(info.audioStreams, id: \.index) { audio in
                        let isSelected = appState.session?.isAudioStreamSelected(audio.index) ?? true
                        Toggle(
                            isOn: Binding(
                                get: { isSelected },
                                set: { _ in appState.toggleAudioStream(audio.index) }
                            )
                        ) {
                            HStack {
                                Text("#\(audio.index) Audio (\(audio.detailDescription))")
                                    .font(.system(size: 11, weight: .medium))
                                Spacer()
                                Text(isSelected ? "Copy" : "Skip")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.checkbox)
                        .disabled(appState.export.isExporting)
                    }

                    let hasCompatibleSubs = info.auxiliaryStreams.contains { aux in
                        aux.codecType == "subtitle"
                    }
                    if hasCompatibleSubs && appState.export.operation != .extractAudio {
                        Toggle(
                            "Copy compatible subtitle tracks",
                            isOn: Binding(
                                get: { appState.session?.includeCompatibleSubtitles ?? true },
                                set: { appState.setIncludeCompatibleSubtitles($0) }
                            )
                        )
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11))
                        .disabled(appState.export.isExporting)
                    }
                } else {
                    ForEach(plan.streamDecisions) { decision in
                        Text("#\(decision.streamIndex) \(decision.codecType) (\(decision.codecName))")
                            .font(.system(size: 11))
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

    private func progressSection(_ progress: ExportProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: progress.fractionCompleted)
            HStack {
                Text(progress.stageDescription)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                let details = buildProgressStats(progress)
                Text(details)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func buildProgressStats(_ progress: ExportProgress) -> String {
        var parts = ["\(Int((progress.fractionCompleted * 100).rounded()))%"]
        if let bytes = progress.bytesWritten, bytes > 0 {
            parts.append(Self.byteFormatter.string(fromByteCount: bytes))
        }
        if let speed = progress.speedMultiplier {
            parts.append(String(format: "%.1f×", speed))
        }
        if let eta = progress.estimatedRemainingSeconds {
            parts.append(String(format: "~%.0fs left", eta))
        }
        return parts.joined(separator: " · ")
    }

    private var footer: some View {
        HStack {
            if appState.export.isExporting {
                Button("Cancel Export", role: .destructive) {
                    appState.export.cancelExport()
                }
            } else {
                Button("Cancel") {
                    appState.export.dismissSheet()
                }
                .keyboardShortcut(.cancelAction)
            }

            Spacer()

            Button(appState.export.operation == .separateSegments ? "Choose Folder & Export…" : "Export…") {
                appState.chooseDestinationAndExport()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(appState.export.isExporting || plan?.canExport != true)
        }
    }
}
