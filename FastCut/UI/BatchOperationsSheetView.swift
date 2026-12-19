import AppKit
import SwiftUI

@MainActor
private final class BatchSheetModel: ObservableObject {
    enum AudioMode: String, CaseIterable, Identifiable {
        case all = "All"
        case first = "First"
        case none = "Mute"
        case languages = "Language"
        var id: String { rawValue }
    }

    @Published var operation: ExportOperation = .singleFile
    @Published var mode: ExportMode = .streamCopy
    @Published var audioConversion = AudioConversionSettings()
    @Published var useSourceContainer: Bool = true
    @Published var container: OutputContainer = .mp4
    @Published var trimStartSeconds: Double = 0
    @Published var trimEndSeconds: Double = 0
    @Published var removeEdgeBlackFrames: Bool = false
    @Published var enableSplitByDuration: Bool = false
    @Published var splitChunkSeconds: Double = 60
    @Published var audioMode: AudioMode = .all
    @Published var languagesText: String = "eng"
    @Published var missingPolicy: MissingLanguagePolicy = .blockExport
    @Published var subtitleRule: SubtitleSelectionRule = .copyCompatible
    @Published var stripMetadata: Bool = false
    @Published var outputDirPath: String = ""
    @Published var filenameTemplate: String = "{name}_cut"

    func syncFrom(_ config: BatchOperationConfig) {
        operation = config.operation
        mode = config.mode == .audioConvert ? .audioConvert : .streamCopy
        if let conv = config.audioConversion {
            audioConversion = conv
        }
        useSourceContainer = config.outputContainer == nil
        container = config.outputContainer ?? .mp4
        trimStartSeconds = config.trimStartSeconds
        trimEndSeconds = config.trimEndSeconds
        removeEdgeBlackFrames = config.removeEdgeBlackFrames
        if let split = config.splitChunkSeconds, split >= 0.5 {
            enableSplitByDuration = true
            splitChunkSeconds = split
        } else {
            enableSplitByDuration = false
        }
        switch config.audioRule {
        case .all: audioMode = .all
        case .first: audioMode = .first
        case .none: audioMode = .none
        case .languages(let langs):
            audioMode = .languages
            languagesText = langs.joined(separator: ", ")
        }
        missingPolicy = config.missingLanguagePolicy
        subtitleRule = config.subtitleRule
        stripMetadata = config.stripMetadata
        outputDirPath = config.outputDirectoryURL?.path ?? ""
        filenameTemplate = config.filenameTemplate
    }

    func toConfig() -> BatchOperationConfig {
        let rule: AudioTrackSelectionRule
        switch audioMode {
        case .all: rule = .all
        case .first: rule = .first
        case .none: rule = .none
        case .languages:
            let langs = languagesText
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            rule = .languages(langs)
        }
        let trimmedDir = outputDirPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return BatchOperationConfig(
            operation: enableSplitByDuration ? .separateSegments : operation,
            mode: operation == .remuxOnly ? .streamCopy : mode,
            outputContainer: useSourceContainer ? nil : container,
            trimStartSeconds: trimStartSeconds,
            trimEndSeconds: trimEndSeconds,
            removeEdgeBlackFrames: removeEdgeBlackFrames,
            splitChunkSeconds: enableSplitByDuration ? max(0.5, splitChunkSeconds) : nil,
            audioRule: rule,
            missingLanguagePolicy: missingPolicy,
            subtitleRule: subtitleRule,
            stripMetadata: stripMetadata,
            outputDirectoryURL: trimmedDir.isEmpty ? nil : URL(fileURLWithPath: trimmedDir, isDirectory: true),
            filenameTemplate: filenameTemplate,
            audioConversion: (operation != .remuxOnly && mode == .audioConvert) ? audioConversion : nil
        )
    }
}

struct BatchOperationsSheetView: View {
    let appState: AppState
    @StateObject private var model = BatchSheetModel()

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useKB, .useMB, .useGB]
        f.countStyle = .file
        return f
    }()

    private var batch: BatchCoordinator {
        appState.batch
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            Divider()

            HStack(alignment: .top, spacing: 14) {
                configColumn
                    .frame(width: 290)
                planPreviewColumn
            }
            .frame(height: 410)

            Divider()

            footer
        }
        .padding(20)
        .frame(width: 780)
        .preferredColorScheme(.dark)
        .onAppear {
            model.syncFrom(batch.config)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Batch Process Media")
                    .font(.system(size: 15, weight: .semibold))
                Text("Lossless Stream Copy by default, or opt in to Audio Conversion. Inspect outputs and errors before queueing.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Menu("Load Preset") {
                if appState.presetStore.presets.isEmpty {
                    Text("No saved presets")
                } else {
                    ForEach(appState.presetStore.presets) { preset in
                        Button(preset.name) {
                            batch.applyPreset(preset)
                            model.syncFrom(batch.config)
                        }
                    }
                }
            }
            Button("Clear") {
                batch.clearFiles()
            }
            .disabled(batch.sourceURLs.isEmpty || batch.isPlanning)
            Button("Add Files…") {
                batch.addFilesPicker()
            }
            .disabled(batch.isPlanning)
        }
    }

    private var configColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Group {
                    Text("Operation")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Picker("Operation", selection: $model.operation) {
                        Text("Trim / Process").tag(ExportOperation.singleFile)
                        Text("Audio Only").tag(ExportOperation.extractAudio)
                        Text("Remux").tag(ExportOperation.remuxOnly)
                        Text("Split").tag(ExportOperation.separateSegments)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .onChange(of: model.operation) { _, newValue in
                        if newValue == .separateSegments {
                            model.enableSplitByDuration = true
                        } else if model.enableSplitByDuration {
                            model.enableSplitByDuration = false
                        }
                    }
                }

                if model.operation != .remuxOnly {
                    Picker("Mode", selection: $model.mode) {
                        Text("Stream Copy").tag(ExportMode.streamCopy)
                        Text("Convert Audio").tag(ExportMode.audioConvert)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                if model.mode == .audioConvert && model.operation != .remuxOnly {
                    VStack(alignment: .leading, spacing: 6) {
                        Picker("Format", selection: $model.audioConversion.format) {
                            ForEach(AudioOutputFormat.allCases) { fmt in
                                Text(fmt.displayName).tag(fmt)
                            }
                        }
                        .font(.system(size: 11))

                        if model.audioConversion.format.isLossy {
                            HStack(spacing: 6) {
                                Picker("Rate", selection: $model.audioConversion.bitrateMode) {
                                    ForEach(AudioBitrateMode.allCases) { m in
                                        Text(m.displayName).tag(m)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 72)

                                if model.audioConversion.bitrateMode == .cbr {
                                    Picker("Bitrate", selection: $model.audioConversion.bitrateKbps) {
                                        ForEach(AudioConversionSettings.bitratePresetsKbps, id: \.self) { kbps in
                                            Text("\(kbps) kbps").tag(kbps)
                                        }
                                    }
                                    .labelsHidden()
                                } else {
                                    Picker("Quality", selection: $model.audioConversion.vbrQuality) {
                                        ForEach(AudioVBRQuality.allCases) { q in
                                            Text(q.displayName).tag(q)
                                        }
                                    }
                                    .labelsHidden()
                                }
                            }
                        } else if model.audioConversion.format.isPCM {
                            Picker("Bit Depth", selection: $model.audioConversion.pcmBitDepth) {
                                ForEach(AudioPCMBitDepth.allCases) { d in
                                    if model.audioConversion.format == .aiff && d == .bit32Float {
                                        EmptyView()
                                    } else {
                                        Text(d.displayName).tag(d)
                                    }
                                }
                            }
                            .font(.system(size: 11))
                        } else if model.audioConversion.format == .flac {
                            Stepper(
                                "FLAC Level: \(model.audioConversion.flacCompressionLevel)",
                                value: $model.audioConversion.flacCompressionLevel,
                                in: 0...8
                            )
                            .font(.system(size: 11))
                        }

                        HStack(spacing: 6) {
                            Picker("Sample Rate", selection: $model.audioConversion.sampleRate) {
                                ForEach(AudioSampleRateOption.allCases) { sr in
                                    Text(sr.displayName).tag(sr)
                                }
                            }
                            .labelsHidden()
                            Picker("Channels", selection: $model.audioConversion.channels) {
                                ForEach(AudioChannelOption.allCases) { ch in
                                    Text(ch.displayName).tag(ch)
                                }
                            }
                            .labelsHidden()
                        }

                        Toggle("Normalize Loudness (-16 LUFS)", isOn: $model.audioConversion.loudnessNormalization.enabled)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 11))

                        HStack(spacing: 8) {
                            HStack(spacing: 3) {
                                Text("Fade In")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                TextField("0", value: $model.audioConversion.fadeInSeconds, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 46)
                            }
                            HStack(spacing: 3) {
                                Text("Out")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                TextField("0", value: $model.audioConversion.fadeOutSeconds, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 46)
                            }
                        }

                        if model.audioConversion.format.supportsCoverArt {
                            Toggle("Keep cover art", isOn: $model.audioConversion.preserveCoverArt)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 11))
                        }
                    }
                    .padding(8)
                    .background(Color.cyan.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                } else if model.operation != .extractAudio {
                    HStack {
                        Toggle("Match source container", isOn: $model.useSourceContainer)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 11))
                        Spacer()
                        if !model.useSourceContainer {
                            Picker("Container", selection: $model.container) {
                                ForEach(OutputContainer.allCases) { c in
                                    Text(c.displayName).tag(c)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 80)
                        }
                    }
                }

                if model.operation != .remuxOnly {
                    Divider()
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Trim Start (s)")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            TextField("0", value: $model.trimStartSeconds, format: .number)
                                .textFieldStyle(.roundedBorder)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Trim End (s)")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            TextField("0", value: $model.trimEndSeconds, format: .number)
                                .textFieldStyle(.roundedBorder)
                        }
                    }

                    Toggle("Trim leading & trailing black frames", isOn: $model.removeEdgeBlackFrames)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11))

                    HStack {
                        Toggle("Split every (s):", isOn: $model.enableSplitByDuration)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 11))
                        if model.enableSplitByDuration {
                            TextField("60", value: $model.splitChunkSeconds, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 64)
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Audio & Metadata")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Picker("Audio", selection: $model.audioMode) {
                        ForEach(BatchSheetModel.AudioMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if model.audioMode == .languages {
                        TextField("Languages (e.g. pol, eng)", text: $model.languagesText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11))
                        Picker("Missing language", selection: $model.missingPolicy) {
                            ForEach(MissingLanguagePolicy.allCases) { policy in
                                Text(policy.displayName).tag(policy)
                            }
                        }
                        .font(.system(size: 11))
                    }

                    Toggle("Strip container metadata", isOn: $model.stripMetadata)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11))

                    Toggle("Copy compatible subtitles", isOn: Binding(
                        get: { model.subtitleRule == .copyCompatible },
                        set: { model.subtitleRule = $0 ? .copyCompatible : .omitAll }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Destination & Naming")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    HStack {
                        TextField("Empty = source folder", text: $model.outputDirPath)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11))
                        Button("Browse…") {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = false
                            panel.canChooseDirectories = true
                            panel.canCreateDirectories = true
                            if panel.runModal() == .OK, let url = panel.url {
                                model.outputDirPath = url.path
                            }
                        }
                        .controlSize(.small)
                    }
                    TextField("{name}_cut", text: $model.filenameTemplate)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))
                }
            }
            .padding(10)
        }
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private var planPreviewColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Files (\(batch.sourceURLs.count))")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if batch.isPlanning {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Planning \(batch.planningProgress.completed)/\(batch.planningProgress.total)…")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else if let plan = batch.plan {
                    HStack(spacing: 8) {
                        Text("\(plan.readyCount) ready")
                            .foregroundStyle(Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0))
                        if plan.warningCount > 0 {
                            Text("\(plan.warningCount) warn")
                                .foregroundStyle(.orange)
                        }
                        if plan.blockedCount > 0 {
                            Text("\(plan.blockedCount) blocked")
                                .foregroundStyle(.red)
                        }
                    }
                    .font(.system(size: 11, weight: .medium))
                }
            }

            if batch.sourceURLs.isEmpty {
                Text("Click “Add Videos…” or drop multiple files onto the FastCut window to start a batch.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
            } else if let plan = batch.plan {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(plan.items) { item in
                            batchItemRow(item)
                        }
                    }
                    .padding(4)
                }
                .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(batch.sourceURLs, id: \.path) { url in
                            HStack {
                                Text(url.lastPathComponent)
                                    .font(.system(size: 11))
                                    .lineLimit(1)
                                Spacer()
                                Text("Pending plan")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                    .padding(4)
                }
                .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func batchItemRow(_ item: BatchPlanItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Toggle(
                    "",
                    isOn: Binding(
                        get: { item.isIncluded && item.status.isRunnable },
                        set: { batch.setItemIncluded(id: item.id, included: $0) }
                    )
                )
                .labelsHidden()
                .toggleStyle(.checkbox)
                .disabled(!item.status.isRunnable)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.sourceURL.lastPathComponent)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let firstOut = item.plannedOutputURLs.first {
                        let suffix = item.plannedOutputURLs.count > 1 ? " (+\(item.plannedOutputURLs.count - 1) parts)" : ""
                        Text("→ \(firstOut.lastPathComponent)\(suffix)")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                statusPill(item.status)
            }

            ForEach(item.errors, id: \.self) { err in
                Text("Error: \(err)")
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
            }
            ForEach(item.warnings, id: \.self) { warn in
                Text("Note: \(warn)")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
            }
        }
        .padding(8)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }

    private func statusPill(_ status: BatchItemStatus) -> some View {
        let label: String
        let color: Color
        switch status {
        case .ready:
            label = "Ready"
            color = Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0)
        case .readyWithWarnings:
            label = "Warning"
            color = .orange
        case .blocked:
            label = "Blocked"
            color = .red
        }
        return Text(label)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }

    private var footer: some View {
        let runnable = batch.plan?.selectedRunnableItems.count ?? 0
        let estBytes = batch.plan?.totalEstimatedBytes ?? 0
        let isPlanStale = !batch.sourceURLs.isEmpty && (batch.plan == nil || batch.plan?.config != model.toConfig())
        return HStack {
            Button("Close") {
                batch.dismissSheet()
            }
            .keyboardShortcut(.cancelAction)

            if isPlanStale && !batch.isPlanning {
                Text("Settings changed — click Plan Batch to update")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.orange)
            } else if runnable > 0, estBytes > 0 {
                Text("Estimated total: ~\(Self.byteFormatter.string(fromByteCount: estBytes))")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if isPlanStale {
                Button("Plan Batch") {
                    batch.config = model.toConfig()
                    batch.buildPlan()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(batch.sourceURLs.isEmpty || batch.isPlanning)

                Button("Queue \(runnable) Ready Job(s)") {
                    let queued = batch.enqueueSelected(into: appState.exportQueue)
                    if queued > 0 {
                        appState.showToast("Queued \(queued) batch job(s)")
                    }
                }
                .disabled(true)
            } else {
                Button("Plan Batch") {
                    batch.config = model.toConfig()
                    batch.buildPlan()
                }
                .disabled(batch.sourceURLs.isEmpty || batch.isPlanning)

                Button("Queue \(runnable) Ready Job(s)") {
                    let queued = batch.enqueueSelected(into: appState.exportQueue)
                    if queued > 0 {
                        appState.showToast("Queued \(queued) batch job(s)")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(batch.isPlanning || runnable == 0)
            }
        }
    }
}
