import SwiftUI

struct CompilationExportSheetView: View {
    let appState: AppState

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useKB, .useMB, .useGB]
        f.countStyle = .file
        return f
    }()

    private var comp: CompilationCoordinator {
        appState.compilation
    }

    private var plan: CompilationExportPlan? {
        comp.plan
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            Divider()

            modeAndContainerSection

            if comp.exportMode == .normalizeEncode {
                normalizationSettingsSection
            }

            if let plan {
                summaryRow(plan)

                if !plan.generalBlockingIssues.isEmpty {
                    generalBlockingBox(plan.generalBlockingIssues)
                }
                if comp.exportMode == .streamCopy && plan.clips.contains(where: { $0.keyframeIndexError != nil }) {
                    Button("Retry Keyframe Indexing") {
                        comp.prepareStreamCopyIndexes()
                    }
                    .controlSize(.small)
                    .disabled(comp.isExporting)
                }

                if !plan.blockingStreamCopyIssues.isEmpty && comp.exportMode == .streamCopy {
                    streamCopyIssuesBox(plan.blockingStreamCopyIssues)
                } else if !plan.warnings.isEmpty {
                    warningsBox(plan.warnings)
                }

                clipPreviewList(plan)
            }

            if let progress = comp.progress, comp.isExporting {
                progressSection(progress)
            }

            if let error = comp.error {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                    .textSelection(.enabled)
            }

            Divider()

            footer
        }
        .padding(20)
        .frame(width: 610)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("Export Compilation")
                    .font(.system(size: 15, weight: .semibold))
                Text(
                    comp.exportMode == .streamCopy
                        ? "Lossless Stream Copy joins matching clips directly without re-encoding."
                        : "Hardware VideoToolbox normalizes mixed resolutions, orientations, and frame rates."
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private var modeAndContainerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Mode", selection: Binding(
                get: { comp.exportMode },
                set: { comp.exportMode = $0 }
            )) {
                ForEach(CompilationExportMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .disabled(comp.isExporting)

            HStack(spacing: 16) {
                Picker("Container", selection: Binding(
                    get: { comp.outputContainer },
                    set: { comp.outputContainer = $0 }
                )) {
                    ForEach(OutputContainer.allCases.filter { comp.exportMode == .streamCopy || $0 != .webm }, id: \.self) { container in
                        Text(container.displayName).tag(container)
                    }
                }
                .frame(width: 190)
                .disabled(comp.isExporting)

                Picker("Chapters", selection: Binding(
                    get: { comp.chapterMode },
                    set: { comp.chapterMode = $0 }
                )) {
                    ForEach(CompilationChapterMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .disabled(comp.isExporting)

                Spacer()
            }
        }
    }

    private var normalizationSettingsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Picker("Codec", selection: Binding(
                    get: { comp.normalization.codec },
                    set: { comp.normalization.codec = $0 }
                )) {
                    ForEach(NormalizationCodec.allCases) { codec in
                        Text(codec.displayName).tag(codec)
                    }
                }
                .frame(width: 200)

                Picker("Resolution", selection: Binding(
                    get: { comp.normalization.resolutionPreset },
                    set: { comp.normalization.resolutionPreset = $0 }
                )) {
                    ForEach(NormalizationResolutionPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
            }

            HStack(spacing: 12) {
                Picker("Frame Rate", selection: Binding(
                    get: { comp.normalization.fpsPreset },
                    set: { comp.normalization.fpsPreset = $0 }
                )) {
                    ForEach(NormalizationFPSPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .frame(width: 200)

                Picker("Aspect", selection: Binding(
                    get: { comp.normalization.aspectPolicy },
                    set: { comp.normalization.aspectPolicy = $0 }
                )) {
                    ForEach(NormalizationAspectPolicy.allCases) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
            }

            if let plan, let w = plan.resolvedTargetWidth, let h = plan.resolvedTargetHeight, let fps = plan.resolvedTargetFPS {
                Text("Output target: \(w)×\(h) · \(TimeFormatting.formatFPS(fps)) · AAC 48 kHz stereo (VideoToolbox with software fallback)")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.cyan.opacity(0.9))
            }
        }
        .padding(10)
        .background(Color.cyan.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.cyan.opacity(0.22), lineWidth: 1))
        .disabled(comp.isExporting)
    }

    private func summaryRow(_ plan: CompilationExportPlan) -> some View {
        HStack {
            Text("Duration: \(TimeFormatting.formatTimecode(plan.totalDuration))")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
            Spacer()
            let sizeStr = plan.estimatedOutputBytes.map { "~\(Self.byteFormatter.string(fromByteCount: $0)) · " } ?? ""
            Text("\(sizeStr)\(plan.clips.count) clip(s) · \(plan.totalSegmentCount) seg · \(plan.containerExtension.uppercased())")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
    }

    private func generalBlockingBox(_ messages: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(messages, id: \.self) { msg in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "xmark.octagon.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                    Text(msg)
                        .font(.system(size: 11))
                        .foregroundStyle(.red.opacity(0.95))
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
    }

    private func streamCopyIssuesBox(_ issues: [CompilationCompatibilityIssue]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                Text("Stream Copy is blocked because some clips differ:")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.orange)
                Spacer()
            }

            VStack(alignment: .leading, spacing: 3) {
                ForEach(issues.prefix(5)) { issue in
                    Text("• \(issue.clipName): \(issue.message)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.85))
                }
                if issues.count > 5 {
                    Text("… and \(issues.count - 5) more difference(s).")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Button("Switch to Normalize & Encode") {
                    comp.exportMode = .normalizeEncode
                }
                .controlSize(.small)

                Button("Exclude Incompatible Clips") {
                    comp.excludeIncompatibleClips()
                }
                .controlSize(.small)
            }
            .padding(.top, 2)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.orange.opacity(0.28), lineWidth: 1))
    }

    private func warningsBox(_ warnings: [CompilationCompatibilityIssue]) -> some View {
        let hasGOPCollapse = warnings.contains { $0.shortBadge == "GOP Collapse" }
        return VStack(alignment: .leading, spacing: 5) {
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(warnings) { warning in
                        HStack(spacing: 6) {
                            Image(systemName: warning.shortBadge == "GOP Collapse" ? "exclamationmark.triangle.fill" : "info.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.orange.opacity(0.95))
                            Text("\(warning.clipName): \(warning.message)")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                    }
                }
            }
            .frame(maxHeight: 140)
            if hasGOPCollapse && comp.exportMode == .streamCopy {
                Button("Switch to Normalize & Encode (Exact Cuts)") {
                    comp.exportMode = .normalizeEncode
                }
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
    }

    private func clipPreviewList(_ plan: CompilationExportPlan) -> some View {
        let badIDs = plan.incompatibleClipIDs
        return ScrollView {
            VStack(spacing: 4) {
                ForEach(Array(plan.clips.enumerated()), id: \.element.id) { index, clip in
                    HStack(spacing: 8) {
                        Text("\(index + 1).")
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 24, alignment: .leading)

                        Text(clip.url.lastPathComponent)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer()

                        if clip.keptSegmentCount > 1 {
                            Text("\(clip.keptSegmentCount) seg")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.cyan)
                        } else if clip.hasTimeEdits {
                            Text("Trimmed")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0))
                        }

                        if badIDs.contains(clip.id) && comp.exportMode == .streamCopy {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.orange)
                        }

                        Text(TimeFormatting.formatTimecode(clip.effectiveDuration))
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 82, alignment: .trailing)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 5))
                }
            }
        }
        .frame(height: 155)
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
    }

    private func progressSection(_ progress: ExportProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: progress.fractionCompleted)
            HStack {
                Text(progress.stageDescription)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text("\(Int((progress.fractionCompleted * 100).rounded()))%")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        HStack {
            if comp.isExporting {
                Button("Cancel Export", role: .destructive) {
                    comp.cancelExport()
                }
            } else {
                Button("Close") {
                    comp.dismissExportSheet()
                }
                .keyboardShortcut(.cancelAction)
            }

            Spacer()

            if !comp.isExporting {
                Button("Queue in Background") {
                    appState.chooseDestinationAndExportCompilation(runInBackground: true)
                }
                .disabled(comp.plan?.canExport != true)
            }

            Button("Export & Save…") {
                appState.chooseDestinationAndExportCompilation(runInBackground: false)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(comp.isExporting || comp.plan?.canExport != true)
        }
    }
}
