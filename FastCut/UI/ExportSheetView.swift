import SwiftUI

@MainActor
private final class ExportSheetPresetModel: ObservableObject {
    @Published var newPresetName: String = ""
    @Published var isPromptingPresetName: Bool = false
}

struct ExportSheetView: View {
    let appState: AppState
    @StateObject private var presetModel = ExportSheetPresetModel()

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useKB, .useMB, .useGB]
        f.countStyle = .file
        return f
    }()

    private var plan: ExportPlan? {
        appState.export.activePlan
    }

    private var isAudioOnlySource: Bool {
        appState.mediaInfo?.isAudioOnly == true
    }

    private var isAudioExportFlow: Bool {
        isAudioOnlySource || appState.export.operation == .extractAudio || appState.export.mode == .audioConvert
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            Divider()

            presetBar

            operationPicker

            if isAudioOnlySource {
                audioModeRow
            } else if appState.export.operation == .singleFile || appState.export.operation == .separateSegments {
                modeAndContainerRow
            } else if appState.export.operation == .extractAudio {
                audioModeRow
            } else if appState.export.operation == .remuxOnly {
                containerOnlyRow
            }

            if appState.export.mode == .audioConvert && isAudioExportFlow {
                audioConversionSection
            }

            if let plan {
                summaryRow(plan)

                if let smart = plan.smartCutSummary {
                    smartCutSummaryBox(smart)
                }

                if appState.export.operation != .remuxOnly {
                    segmentsSection(plan)
                }

                streamsSelectionSection(plan)

                advancedOptionsSection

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
        .frame(width: 560)
        .preferredColorScheme(.dark)
        .onAppear {
            if let s = appState.session,
               s.rotationDeltaDegrees != 0 || s.stripMetadata || s.externalAudioURL != nil || s.externalSubtitleURL != nil {
                appState.export.showAdvancedOptions = true
            }
        }
        .alert("Save Export Preset", isPresented: $presetModel.isPromptingPresetName) {
            TextField("Preset name", text: $presetModel.newPresetName)
            Button("Save") {
                let name = presetModel.newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    _ = appState.saveCurrentExportAsPreset(name: name)
                }
                presetModel.newPresetName = ""
            }
            Button("Cancel", role: .cancel) {
                presetModel.newPresetName = ""
            }
        }
    }

    private var presetBar: some View {
        HStack(spacing: 8) {
            Menu {
                if appState.presetStore.presets.isEmpty {
                    Text("No presets saved")
                } else {
                    ForEach(appState.presetStore.presets) { preset in
                        Button(preset.name) {
                            _ = appState.applyPreset(preset)
                        }
                    }
                }
            } label: {
                Label("Apply Preset", systemImage: "slider.horizontal.3")
                    .font(.system(size: 11, weight: .medium))
            }
            .controlSize(.small)

            Button("Save as Preset…") {
                presetModel.newPresetName = "\(appState.export.operation.displayName) (\(appState.export.selectedOutputContainer.displayName))"
                presetModel.isPromptingPresetName = true
            }
            .controlSize(.small)

            Spacer()

            Button("Manage Presets…") {
                appState.export.dismissSheet()
                appState.isShowingPresetsSheet = true
            }
            .controlSize(.small)
        }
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
        let availableOps: [ExportOperation] = isAudioOnlySource
            ? [.singleFile, .separateSegments]
            : ExportOperation.allCases
        return Picker(
            "Operation",
            selection: Binding(
                get: { appState.export.operation },
                set: {
                    appState.export.operation = $0
                    if $0 == .remuxOnly {
                        appState.export.mode = .streamCopy
                    } else if $0 == .extractAudio && appState.export.mode == .smartCutExperimental {
                        appState.export.mode = .streamCopy
                    } else if !isAudioOnlySource && ($0 == .singleFile || $0 == .separateSegments) && appState.export.mode == .audioConvert {
                        appState.export.mode = .streamCopy
                    }
                    appState.refreshActiveExportPlan()
                }
            )
        ) {
            ForEach(availableOps) { op in
                Text(op.displayName).tag(op)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(appState.export.isExporting)
    }

    private var audioModeRow: some View {
        HStack(spacing: 12) {
            Text("Mode")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Picker(
                "Mode",
                selection: Binding(
                    get: { appState.export.mode == .audioConvert ? ExportMode.audioConvert : ExportMode.streamCopy },
                    set: {
                        appState.export.mode = $0
                        appState.refreshActiveExportPlan()
                    }
                )
            ) {
                Text("Stream Copy (Lossless)").tag(ExportMode.streamCopy)
                Text("Convert Audio").tag(ExportMode.audioConvert)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(appState.export.isExporting)
        }
    }

    private var audioConversionSection: some View {
        let convBinding = Binding<AudioConversionSettings>(
            get: { appState.export.audioConversion },
            set: {
                appState.export.audioConversion = $0
                appState.refreshActiveExportPlan()
            }
        )
        let conv = appState.export.audioConversion
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Format")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    Picker(
                        "Format",
                        selection: Binding(
                            get: { conv.format },
                            set: { var updated = conv; updated.format = $0; convBinding.wrappedValue = updated }
                        )
                    ) {
                        ForEach(AudioOutputFormat.allCases) { fmt in
                            Text(fmt.displayName).tag(fmt)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 138)
                }

                if conv.format.isLossy {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Rate Control")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                        Picker(
                            "Rate Control",
                            selection: Binding(
                                get: { conv.bitrateMode },
                                set: { var updated = conv; updated.bitrateMode = $0; convBinding.wrappedValue = updated }
                            )
                        ) {
                            ForEach(AudioBitrateMode.allCases) { m in
                                Text(m.displayName).tag(m)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 96)
                    }

                    if conv.bitrateMode == .cbr {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Bitrate")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                            Picker(
                                "Bitrate",
                                selection: Binding(
                                    get: { conv.bitrateKbps },
                                    set: { var updated = conv; updated.bitrateKbps = $0; convBinding.wrappedValue = updated }
                                )
                            ) {
                                ForEach(AudioConversionSettings.bitratePresetsKbps, id: \.self) { kbps in
                                    Text("\(kbps) kbps").tag(kbps)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 102)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Quality")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                            Picker(
                                "Quality",
                                selection: Binding(
                                    get: { conv.vbrQuality },
                                    set: { var updated = conv; updated.vbrQuality = $0; convBinding.wrappedValue = updated }
                                )
                            ) {
                                ForEach(AudioVBRQuality.allCases) { q in
                                    Text(q.displayName).tag(q)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 102)
                        }
                    }
                } else if conv.format.isPCM {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Bit Depth")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                        Picker(
                            "Bit Depth",
                            selection: Binding(
                                get: { conv.pcmBitDepth },
                                set: { var updated = conv; updated.pcmBitDepth = $0; convBinding.wrappedValue = updated }
                            )
                        ) {
                            ForEach(AudioPCMBitDepth.allCases) { depth in
                                Text(depth.displayName).tag(depth)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 118)
                    }
                } else if conv.format == .flac {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Compression (\(conv.flacCompressionLevel))")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                        Stepper(
                            value: Binding(
                                get: { conv.flacCompressionLevel },
                                set: { var updated = conv; updated.flacCompressionLevel = $0; convBinding.wrappedValue = updated }
                            ),
                            in: 0...8
                        ) {
                            Text("Level \(conv.flacCompressionLevel)")
                                .font(.system(size: 11).monospacedDigit())
                        }
                        .frame(width: 118)
                    }
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Sample Rate")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    Picker(
                        "Sample Rate",
                        selection: Binding(
                            get: { conv.sampleRate },
                            set: { var updated = conv; updated.sampleRate = $0; convBinding.wrappedValue = updated }
                        )
                    ) {
                        ForEach(AudioSampleRateOption.allCases) { opt in
                            Text(opt.displayName).tag(opt)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 120)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("Channels")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    Picker(
                        "Channels",
                        selection: Binding(
                            get: { conv.channels },
                            set: { var updated = conv; updated.channels = $0; convBinding.wrappedValue = updated }
                        )
                    ) {
                        ForEach(AudioChannelOption.allCases) { ch in
                            Text(ch.displayName).tag(ch)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 120)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("Fade In (s)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField(
                        "0",
                        value: Binding(
                            get: { conv.fadeInSeconds },
                            set: { var updated = conv; updated.fadeInSeconds = max(0, $0); convBinding.wrappedValue = updated }
                        ),
                        format: .number.precision(.fractionLength(0...2))
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11).monospacedDigit())
                    .frame(width: 72)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("Fade Out (s)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField(
                        "0",
                        value: Binding(
                            get: { conv.fadeOutSeconds },
                            set: { var updated = conv; updated.fadeOutSeconds = max(0, $0); convBinding.wrappedValue = updated }
                        ),
                        format: .number.precision(.fractionLength(0...2))
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11).monospacedDigit())
                    .frame(width: 72)
                }

                Spacer(minLength: 0)
            }

            HStack(spacing: 12) {
                Toggle(
                    "Normalize Loudness (EBU R128)",
                    isOn: Binding(
                        get: { conv.loudnessNormalization.enabled },
                        set: { var updated = conv; updated.loudnessNormalization.enabled = $0; convBinding.wrappedValue = updated }
                    )
                )
                .toggleStyle(.checkbox)
                .font(.system(size: 11))

                if conv.loudnessNormalization.enabled {
                    Picker(
                        "Target",
                        selection: Binding(
                            get: { conv.loudnessNormalization.preset },
                            set: { var updated = conv; updated.loudnessNormalization.preset = $0; convBinding.wrappedValue = updated }
                        )
                    ) {
                        ForEach(AudioLoudnessPreset.allCases.filter { $0 != .custom }) { p in
                            Text(p.displayName).tag(p)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 158)
                }

                Spacer(minLength: 0)

                if conv.format.supportsCoverArt && appState.mediaInfo?.attachedPictureStream != nil {
                    Toggle(
                        "Keep cover art",
                        isOn: Binding(
                            get: { conv.preserveCoverArt },
                            set: { var updated = conv; updated.preserveCoverArt = $0; convBinding.wrappedValue = updated }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .disabled(appState.session?.stripMetadata == true)
                }
            }
        }
        .padding(10)
        .background(Color.cyan.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.cyan.opacity(0.18), lineWidth: 1))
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
                    ForEach(ExportMode.allCases.filter { $0 != .audioConvert }) { mode in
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
                Text(plan.warnings.contains { $0.code == "audio_packet_estimate" } ? "Estimated Output" : "Planned Output")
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
            HStack {
                Text("Kept Segments (\(plan.plannedSegments.count))")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                if plan.usesCustomOrder {
                    Text("· Reordered")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.cyan)
                }
            }

            ScrollView {
                VStack(spacing: 4) {
                    ForEach(plan.plannedSegments) { seg in
                        let label = seg.index < plan.segmentLabels.count ? plan.segmentLabels[seg.index] : nil
                        HStack(spacing: 8) {
                            Text("#\(seg.index + 1)")
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 24, alignment: .leading)

                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text("\(TimeFormatting.formatTimecode(seg.actualRange.start)) → \(TimeFormatting.formatTimecode(seg.actualRange.end))")
                                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                                    if let label, !label.isEmpty {
                                        Text(label)
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.cyan)
                                            .lineLimit(1)
                                    }
                                }
                                if !seg.isExact {
                                    Text("Requested: \(TimeFormatting.formatTimecode(seg.requestedRange.start)) → \(TimeFormatting.formatTimecode(seg.requestedRange.end))")
                                        .font(.system(size: 10).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Spacer()

                            if plan.warnings.contains(where: { $0.code == "audio_packet_estimate" }) {
                                Text("Estimated")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.orange)
                            } else if seg.isExact {
                                Text(plan.warnings.contains { $0.code == "audio_packet_boundaries" } ? "Packet-aligned" : "Exact")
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
            .frame(maxHeight: 100)
        }
    }

    private func streamsSelectionSection(_ plan: ExportPlan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Streams & Audio Tracks")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 4) {
                if let info = appState.mediaInfo {
                    if let primaryVideo = info.primaryVideo, !isAudioExportFlow {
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
                        let isReplaced = !isAudioExportFlow && appState.session?.externalAudioURL != nil
                            && appState.session?.replaceSourceAudioWithExternal == true
                        let isSelected = !isReplaced && (appState.session?.isAudioStreamSelected(audio.index) ?? true)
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
                                Text(isReplaced ? "Replaced" : (isSelected ? (appState.export.mode == .audioConvert ? "Convert" : "Copy") : "Skip"))
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.checkbox)
                        .disabled(appState.export.isExporting || isReplaced)
                    }

                    let hasCompatibleSubs = info.auxiliaryStreams.contains { aux in
                        aux.codecType == "subtitle"
                    }
                    if hasCompatibleSubs && !isAudioExportFlow {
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

    private var advancedOptionsSection: some View {
        DisclosureGroup(
            isAudioExportFlow ? "Metadata & Naming" : "Transforms, External Tracks & Naming",
            isExpanded: Binding(
                get: { appState.export.showAdvancedOptions },
                set: { appState.export.showAdvancedOptions = $0 }
            )
        ) {
            VStack(alignment: .leading, spacing: 8) {
                if !isAudioExportFlow {
                    HStack {
                        Text("Lossless Rotation")
                            .font(.system(size: 11))
                        Spacer()
                        Picker(
                            "Rotation",
                            selection: Binding(
                                get: { appState.session?.rotationDeltaDegrees ?? 0 },
                                set: { appState.setRotationDelta($0) }
                            )
                        ) {
                            Text("None (0°)").tag(0)
                            Text("90° CW").tag(-90)
                            Text("180°").tag(180)
                            Text("90° CCW").tag(90)
                        }
                        .labelsHidden()
                        .frame(width: 130)
                        .disabled(appState.export.isExporting)
                    }
                }

                Toggle(
                    isAudioExportFlow
                        ? "Strip container metadata & embedded cover art (ID3/tags)"
                        : "Strip container metadata (GPS, camera tags, creation dates)",
                    isOn: Binding(
                        get: { appState.session?.stripMetadata ?? false },
                        set: { appState.setStripMetadata($0) }
                    )
                )
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .disabled(appState.export.isExporting)

                if !isAudioExportFlow {
                    HStack(spacing: 8) {
                        Text("External Audio:")
                            .font(.system(size: 11))
                        if let extAudio = appState.session?.externalAudioURL {
                            Text(extAudio.lastPathComponent)
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Toggle(
                                "Replace source",
                                isOn: Binding(
                                    get: { appState.session?.replaceSourceAudioWithExternal ?? false },
                                    set: { appState.setReplaceSourceAudioWithExternal($0) }
                                )
                            )
                            .toggleStyle(.checkbox)
                            .font(.system(size: 10))
                            Button("Clear") {
                                appState.setExternalAudio(url: nil)
                            }
                            .controlSize(.small)
                        } else {
                            Spacer()
                            Button("Add Audio…") {
                                appState.chooseExternalAudio()
                            }
                            .controlSize(.small)
                        }
                    }

                    HStack(spacing: 8) {
                        Text("External Subtitles:")
                            .font(.system(size: 11))
                        if let extSub = appState.session?.externalSubtitleURL {
                            Text(extSub.lastPathComponent)
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("Clear") {
                                appState.setExternalSubtitle(url: nil)
                            }
                            .controlSize(.small)
                        } else {
                            Spacer()
                            Button("Add .srt / .vtt / .ass…") {
                                appState.chooseExternalSubtitle()
                            }
                            .controlSize(.small)
                        }
                    }
                }

                if appState.export.operation == .separateSegments {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Filename template:")
                                .font(.system(size: 11))
                            TextField(
                                "{name}_part{index}_{label}",
                                text: Binding(
                                    get: { appState.export.segmentFilenameTemplateOverride ?? "{name}_part{index}" },
                                    set: {
                                        appState.export.segmentFilenameTemplateOverride = $0
                                        appState.refreshActiveExportPlan()
                                    }
                                )
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11))
                        }
                        if let firstName = plan?.outputFileURLs.first?.lastPathComponent {
                            Text("Preview: \(firstName)")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.top, 6)
        }
        .font(.system(size: 11, weight: .medium))
        .padding(8)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
        .disabled(appState.export.isExporting)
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

            if !appState.export.isExporting {
                if !appState.currentJoinPoints.isEmpty {
                    Button("Inspect Joins…") {
                        appState.export.dismissSheet()
                        appState.openJoinInspector()
                    }
                }
                Button("Queue in Background") {
                    appState.chooseDestinationAndExport(runInBackground: true)
                }
                .disabled(plan?.canExport != true)
            }

            Button(appState.export.operation == .separateSegments ? "Choose Folder & Export…" : "Export…") {
                appState.chooseDestinationAndExport(runInBackground: false)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(appState.export.isExporting || plan?.canExport != true)
        }
    }
}
