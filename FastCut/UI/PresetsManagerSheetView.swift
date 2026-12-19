import AppKit
import SwiftUI

@MainActor
private final class PresetsManagerModel: ObservableObject {
    @Published var selectedID: UUID?
    @Published var draftName: String = ""
    @Published var draftOperation: ExportOperation = .singleFile
    @Published var draftMode: ExportMode = .streamCopy
    @Published var draftAudioConversion = AudioConversionSettings()
    @Published var draftUseSourceContainer: Bool = true
    @Published var draftContainer: OutputContainer = .mp4
    @Published var draftAudioMode: AudioMode = .all
    @Published var draftLanguagesText: String = "eng"
    @Published var draftMissingPolicy: MissingLanguagePolicy = .blockExport
    @Published var draftSubtitleRule: SubtitleSelectionRule = .copyCompatible
    @Published var draftStripMetadata: Bool = false
    @Published var draftRotation: Int = 0
    @Published var draftOutputDir: String = ""
    @Published var draftTemplate: String = "{name}_cut"
    @Published var draftTrimStart: Double = 0
    @Published var draftTrimEnd: Double = 0
    @Published var draftEnableSplit: Bool = false
    @Published var draftSplitSeconds: Double = 60
    @Published var draftRemoveBlackEdges: Bool = false
    @Published var lastOutcomeMessage: String?
    @Published var lastOutcomeIsError: Bool = false

    enum AudioMode: String, CaseIterable, Identifiable {
        case all = "All Tracks"
        case first = "First Track"
        case none = "No Audio"
        case languages = "By Language"
        var id: String { rawValue }
    }

    func load(from preset: OperationPreset) {
        selectedID = preset.id
        draftName = preset.name
        draftOperation = preset.operation
        draftMode = preset.mode
        draftAudioConversion = preset.audioConversion ?? AudioConversionSettings()
        draftUseSourceContainer = preset.outputContainer == nil
        draftContainer = preset.outputContainer ?? .mp4
        switch preset.audioRule {
        case .all:
            draftAudioMode = .all
        case .first:
            draftAudioMode = .first
        case .none:
            draftAudioMode = .none
        case .languages(let langs):
            draftAudioMode = .languages
            draftLanguagesText = langs.joined(separator: ", ")
        }
        draftMissingPolicy = preset.missingLanguagePolicy
        draftSubtitleRule = preset.subtitleRule
        draftStripMetadata = preset.stripMetadata
        draftRotation = preset.rotationDeltaDegrees
        draftOutputDir = preset.outputDirectoryPath
        draftTemplate = preset.filenameTemplate
        draftTrimStart = preset.trimStartSeconds
        draftTrimEnd = preset.trimEndSeconds
        if let split = preset.splitChunkSeconds, split >= 0.5 {
            draftEnableSplit = true
            draftSplitSeconds = split
        } else {
            draftEnableSplit = false
        }
        draftRemoveBlackEdges = preset.removeEdgeBlackFrames
    }

    func buildPreset(id: UUID) -> OperationPreset {
        let audioRule: AudioTrackSelectionRule
        switch draftAudioMode {
        case .all:
            audioRule = .all
        case .first:
            audioRule = .first
        case .none:
            audioRule = .none
        case .languages:
            let langs = draftLanguagesText
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            audioRule = .languages(langs)
        }

        let effectiveMode: ExportMode = (draftOperation == .remuxOnly) ? .streamCopy : draftMode
        return OperationPreset(
            id: id,
            name: draftName,
            operation: draftEnableSplit ? .separateSegments : draftOperation,
            mode: effectiveMode,
            outputContainer: draftUseSourceContainer ? nil : draftContainer,
            audioRule: audioRule,
            missingLanguagePolicy: draftMissingPolicy,
            subtitleRule: draftSubtitleRule,
            stripMetadata: draftStripMetadata,
            rotationDeltaDegrees: draftRotation,
            outputDirectoryPath: draftOutputDir,
            filenameTemplate: draftTemplate,
            trimStartSeconds: draftTrimStart,
            trimEndSeconds: draftTrimEnd,
            splitChunkSeconds: draftEnableSplit ? max(0.5, draftSplitSeconds) : nil,
            removeEdgeBlackFrames: draftRemoveBlackEdges,
            audioConversion: effectiveMode == .audioConvert ? draftAudioConversion : nil
        )
    }
}

struct PresetsManagerSheetView: View {
    let appState: AppState
    @StateObject private var model = PresetsManagerModel()

    private var presets: [OperationPreset] {
        appState.presetStore.presets
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Operation Presets")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Reusable lossless export, language audio selection, metadata, and naming rules.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("New Preset") {
                    let created = appState.presetStore.create(OperationPreset(name: "Custom Preset"))
                    model.load(from: created)
                }
            }

            Divider()

            HStack(alignment: .top, spacing: 14) {
                presetSidebar
                editorPane
            }
            .frame(height: 390)

            if let msg = model.lastOutcomeMessage {
                Text(msg)
                    .font(.system(size: 11))
                    .foregroundStyle(model.lastOutcomeIsError ? .orange : Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0))
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            }

            Divider()

            HStack {
                Button("Close") {
                    appState.isShowingPresetsSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if let selectedID = model.selectedID {
                    Button("Save Changes") {
                        let updated = model.buildPreset(id: selectedID)
                        appState.presetStore.update(updated)
                        model.lastOutcomeMessage = "Saved preset “\(updated.name)”."
                        model.lastOutcomeIsError = false
                    }

                    if appState.session != nil {
                        Button("Apply to Current") {
                            let updated = model.buildPreset(id: selectedID)
                            appState.presetStore.update(updated)
                            let outcome = appState.applyPreset(updated)
                            if let blocking = outcome.blockingReason {
                                model.lastOutcomeMessage = blocking
                                model.lastOutcomeIsError = true
                            } else if let warn = outcome.warnings.first {
                                model.lastOutcomeMessage = warn
                                model.lastOutcomeIsError = true
                            } else {
                                model.lastOutcomeMessage = "Applied “\(updated.name)” to current session."
                                model.lastOutcomeIsError = false
                            }
                        }

                        Button("Run Now (Queue)") {
                            let updated = model.buildPreset(id: selectedID)
                            appState.presetStore.update(updated)
                            appState.runPreset(updated)
                        }
                        .keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 740)
        .preferredColorScheme(.dark)
        .onAppear {
            if model.selectedID == nil, let first = presets.first {
                model.load(from: first)
            }
        }
    }

    private var presetSidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(presets) { preset in
                        let selected = model.selectedID == preset.id
                        Button {
                            model.load(from: preset)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.name)
                                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                                    .lineLimit(1)
                                Text("\(preset.operation.displayName) · \(preset.audioRule.displaySummary)")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(
                                selected ? Color.accentColor.opacity(0.24) : Color.white.opacity(0.04),
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack(spacing: 6) {
                Button("Duplicate") {
                    if let id = model.selectedID, let copy = appState.presetStore.duplicate(id: id) {
                        model.load(from: copy)
                    }
                }
                .controlSize(.small)
                .disabled(model.selectedID == nil)

                Spacer()

                Button("Delete", role: .destructive) {
                    if let id = model.selectedID {
                        appState.presetStore.delete(id: id)
                        if let first = appState.presetStore.presets.first {
                            model.load(from: first)
                        } else {
                            model.selectedID = nil
                        }
                    }
                }
                .controlSize(.small)
                .disabled(model.selectedID == nil)
            }
        }
        .frame(width: 220)
    }

    @ViewBuilder
    private var editorPane: some View {
        if model.selectedID == nil {
            Text("Select or create a preset to edit its rules.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Name")
                            .font(.system(size: 11, weight: .medium))
                            .frame(width: 130, alignment: .leading)
                        TextField("Preset name", text: $model.draftName)
                            .textFieldStyle(.roundedBorder)
                    }

                    HStack {
                        Text("Operation")
                            .font(.system(size: 11, weight: .medium))
                            .frame(width: 130, alignment: .leading)
                        Picker("Operation", selection: $model.draftOperation) {
                            ForEach(ExportOperation.allCases) { op in
                                Text(op.displayName).tag(op)
                            }
                        }
                        .labelsHidden()
                        .disabled(model.draftEnableSplit)
                    }

                    if model.draftOperation != .remuxOnly {
                        HStack {
                            Text("Mode")
                                .font(.system(size: 11, weight: .medium))
                                .frame(width: 130, alignment: .leading)
                            Picker("Mode", selection: $model.draftMode) {
                                ForEach(ExportMode.allCases) { m in
                                    Text(m.displayName).tag(m)
                                }
                            }
                            .labelsHidden()
                        }
                    }

                    if model.draftMode == .audioConvert && model.draftOperation != .remuxOnly {
                        HStack {
                            Text("Audio Format")
                                .font(.system(size: 11, weight: .medium))
                                .frame(width: 130, alignment: .leading)
                            Picker("Format", selection: $model.draftAudioConversion.format) {
                                ForEach(AudioOutputFormat.allCases) { fmt in
                                    Text(fmt.displayName).tag(fmt)
                                }
                            }
                            .labelsHidden()
                            if model.draftAudioConversion.format.isLossy && model.draftAudioConversion.bitrateMode == .cbr {
                                Picker("Bitrate", selection: $model.draftAudioConversion.bitrateKbps) {
                                    ForEach(AudioConversionSettings.bitratePresetsKbps, id: \.self) { kbps in
                                        Text("\(kbps) kbps").tag(kbps)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 96)
                            }
                        }
                        HStack {
                            Text("Normalize")
                                .font(.system(size: 11, weight: .medium))
                                .frame(width: 130, alignment: .leading)
                            Toggle("EBU R128 Loudness (-16 LUFS)", isOn: $model.draftAudioConversion.loudnessNormalization.enabled)
                                .toggleStyle(.checkbox)
                        }
                    }

                    if model.draftOperation != .extractAudio && model.draftMode != .audioConvert {
                        HStack {
                            Text("Container")
                                .font(.system(size: 11, weight: .medium))
                                .frame(width: 130, alignment: .leading)
                            Toggle("Match source", isOn: $model.draftUseSourceContainer)
                                .toggleStyle(.checkbox)
                            if !model.draftUseSourceContainer {
                                Picker("Container", selection: $model.draftContainer) {
                                    ForEach(OutputContainer.allCases) { c in
                                        Text(c.displayName).tag(c)
                                    }
                                }
                                .labelsHidden()
                                .frame(width: 90)
                            }
                        }
                    }

                    Divider()

                    HStack {
                        Text("Audio Selection")
                            .font(.system(size: 11, weight: .medium))
                            .frame(width: 130, alignment: .leading)
                        Picker("Audio", selection: $model.draftAudioMode) {
                            ForEach(PresetsManagerModel.AudioMode.allCases) { am in
                                Text(am.rawValue).tag(am)
                            }
                        }
                        .labelsHidden()
                    }

                    if model.draftAudioMode == .languages {
                        HStack {
                            Text("Language Codes")
                                .font(.system(size: 11, weight: .medium))
                                .frame(width: 130, alignment: .leading)
                            TextField("e.g. pol, eng, deu", text: $model.draftLanguagesText)
                                .textFieldStyle(.roundedBorder)
                        }
                        HStack {
                            Text("If Track Missing")
                                .font(.system(size: 11, weight: .medium))
                                .frame(width: 130, alignment: .leading)
                            Picker("Missing Policy", selection: $model.draftMissingPolicy) {
                                ForEach(MissingLanguagePolicy.allCases) { p in
                                    Text(p.displayName).tag(p)
                                }
                            }
                            .labelsHidden()
                        }
                    }

                    HStack {
                        Text("Subtitles")
                            .font(.system(size: 11, weight: .medium))
                            .frame(width: 130, alignment: .leading)
                        Picker("Subtitles", selection: $model.draftSubtitleRule) {
                            ForEach(SubtitleSelectionRule.allCases) { r in
                                Text(r.displayName).tag(r)
                            }
                        }
                        .labelsHidden()
                    }

                    Toggle("Strip container metadata (GPS, camera tags)", isOn: $model.draftStripMetadata)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11))

                    Divider()

                    HStack {
                        Text("Output Folder")
                            .font(.system(size: 11, weight: .medium))
                            .frame(width: 130, alignment: .leading)
                        TextField("Empty = source folder", text: $model.draftOutputDir)
                            .textFieldStyle(.roundedBorder)
                        Button("Browse…") {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = false
                            panel.canChooseDirectories = true
                            panel.canCreateDirectories = true
                            if panel.runModal() == .OK, let url = panel.url {
                                model.draftOutputDir = url.path
                            }
                        }
                        .controlSize(.small)
                    }

                    HStack {
                        Text("Filename Template")
                            .font(.system(size: 11, weight: .medium))
                            .frame(width: 130, alignment: .leading)
                        TextField("{name}_cut", text: $model.draftTemplate)
                            .textFieldStyle(.roundedBorder)
                    }

                    Divider()

                    HStack {
                        Text("Trim Edges (s)")
                            .font(.system(size: 11, weight: .medium))
                            .frame(width: 130, alignment: .leading)
                        Text("Start:")
                            .font(.system(size: 11))
                        TextField("0", value: $model.draftTrimStart, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 64)
                        Text("End:")
                            .font(.system(size: 11))
                        TextField("0", value: $model.draftTrimEnd, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 64)
                    }

                    HStack {
                        Toggle("Split by duration (s)", isOn: $model.draftEnableSplit)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 11))
                        if model.draftEnableSplit {
                            TextField("60", value: $model.draftSplitSeconds, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 70)
                        }
                        Spacer()
                        Toggle("Trim edge black frames", isOn: $model.draftRemoveBlackEdges)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 11))
                    }
                }
                .padding(12)
            }
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}
