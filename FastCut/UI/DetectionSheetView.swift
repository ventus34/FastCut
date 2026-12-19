import CoreMedia
import SwiftUI

@MainActor
private final class DetectionSheetModel: ObservableObject {
    @Published var kind: DetectionKind = .silence
    @Published var silencePreset: SilencePreset = .interview
    @Published var noiseDB: Double = -35.0
    @Published var minDuration: Double = 0.8
    @Published var preSpeechMargin: Double = 0.20
    @Published var postSpeechMargin: Double = 0.25
    @Published var minKeptFragmentDuration: Double = 0.50
    @Published var pixelThreshold: Double = 0.10
    @Published var sceneThreshold: Double = 12.0

    func applyPreset(_ preset: SilencePreset) {
        silencePreset = preset
        if let p = preset.defaultParameters {
            noiseDB = p.noiseDB
            minDuration = p.minSilenceDuration
            preSpeechMargin = p.preSpeechMargin
            postSpeechMargin = p.postSpeechMargin
            minKeptFragmentDuration = p.minKeptFragmentDuration
        }
    }

    var currentSilenceParameters: SilenceRemovalParameters {
        SilenceRemovalParameters(
            noiseDB: noiseDB,
            minSilenceDuration: minDuration,
            preSpeechMargin: preSpeechMargin,
            postSpeechMargin: postSpeechMargin,
            minKeptFragmentDuration: minKeptFragmentDuration
        )
    }
}

struct DetectionSheetView: View {
    let appState: AppState
    @StateObject private var model = DetectionSheetModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Auto-Detect Cuts & Scenes")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Scan audio/video with FFmpeg to highlight, audition, and selectively remove silence, black frames, or scenes.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            Picker("Detection Type", selection: $model.kind) {
                ForEach(appState.mediaInfo?.isAudioOnly == true ? [.silence] : DetectionKind.allCases) { item in
                    Text(item.displayName).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .disabled(appState.isDetecting)
            .onAppear {
                if appState.mediaInfo?.isAudioOnly == true {
                    model.kind = .silence
                }
            }

            parametersSection

            if appState.isDetecting {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Scanning media with FFmpeg…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop") {
                        appState.cancelDetection()
                    }
                }
                .padding(10)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            }

            if let error = appState.detectionError {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            if let result = appState.pendingDetectionResult, result.kind == model.kind {
                if model.kind == .silence {
                    silenceResultsBox(result)
                } else {
                    resultsBox(result)
                }
            }

            Divider()

            HStack {
                Button("Close") {
                    appState.playbackController.stopAudition()
                    appState.isShowingDetectionSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if let result = appState.pendingDetectionResult, result.kind == model.kind, result.count > 0 {
                    if model.kind == .silence {
                        let selectedCount = appState.silenceHits.filter(\.isSelected).count
                        Button("Remove Selected (\(selectedCount))") {
                            appState.applySelectedSilenceRemoval()
                        }
                        .disabled(selectedCount == 0)
                    } else if !result.ranges.isEmpty {
                        Button("Remove Detected") {
                            appState.applyDetectionAsRemove()
                        }
                    }
                    Button("Split at Boundaries") {
                        appState.applyDetectionAsSplits()
                    }
                }

                Button("Scan") {
                    if model.kind == .silence {
                        appState.silenceParameters = model.currentSilenceParameters
                    }
                    appState.runDetection(
                        kind: model.kind,
                        noiseDB: model.noiseDB,
                        minDuration: model.minDuration,
                        pixelThreshold: model.pixelThreshold,
                        sceneThreshold: model.sceneThreshold
                    )
                }
                .keyboardShortcut(.defaultAction)
                .disabled(
                    appState.isDetecting
                        || !appState.ffmpegAvailable
                        || (model.kind == .silence && appState.activeAudioStreamIndex == nil)
                )
            }
        }
        .padding(20)
        .frame(width: 580)
        .preferredColorScheme(.dark)
        .onAppear {
            model.noiseDB = appState.silenceParameters.noiseDB
            model.minDuration = appState.silenceParameters.minSilenceDuration
            model.preSpeechMargin = appState.silenceParameters.preSpeechMargin
            model.postSpeechMargin = appState.silenceParameters.postSpeechMargin
            model.minKeptFragmentDuration = appState.silenceParameters.minKeptFragmentDuration
        }
        .onDisappear {
            appState.playbackController.stopAudition()
        }
    }

    @ViewBuilder
    private var parametersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch model.kind {
            case .silence:
                HStack {
                    Text("Profile Preset")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 170, alignment: .leading)
                    Picker(
                        "Preset",
                        selection: Binding(
                            get: { model.silencePreset },
                            set: { preset in
                                model.applyPreset(preset)
                                appState.updateSilenceParameters(model.currentSilenceParameters)
                            }
                        )
                    ) {
                        ForEach(SilencePreset.allCases) { preset in
                            Text(preset.displayName).tag(preset)
                        }
                    }
                    .labelsHidden()
                }

                if let streams = appState.mediaInfo?.audioStreams, !streams.isEmpty {
                    HStack {
                        Text("Audio Track")
                            .font(.system(size: 11, weight: .medium))
                            .frame(width: 170, alignment: .leading)
                        if streams.count == 1, let only = streams.first {
                            Text("#\(only.index) \(only.detailDescription)")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        } else {
                            Picker(
                                "Audio Track",
                                selection: Binding(
                                    get: { appState.activeAudioStreamIndex ?? streams[0].index },
                                    set: { appState.selectAudioStream(streamIndex: $0) }
                                )
                            ) {
                                ForEach(streams, id: \.index) { stream in
                                    Text("#\(stream.index) \(stream.detailDescription)").tag(stream.index)
                                }
                            }
                            .labelsHidden()
                        }
                    }
                } else {
                    Text("No audio stream in this file. Silence detection is unavailable.")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }

                HStack {
                    Text("Noise Threshold: \(Int(model.noiseDB.rounded())) dB")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .frame(width: 170, alignment: .leading)
                    Slider(value: $model.noiseDB, in: -60...(-15), step: 1)
                        .onChange(of: model.noiseDB) { _, _ in model.silencePreset = .custom }
                }

                HStack {
                    Text(String(format: "Min Silence: %.2f s", model.minDuration))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .frame(width: 170, alignment: .leading)
                    Slider(value: $model.minDuration, in: 0.15...5.0, step: 0.05)
                        .onChange(of: model.minDuration) { _, _ in model.silencePreset = .custom }
                }

                HStack {
                    Text(String(format: "Pre-Speech Margin: %.2f s", model.preSpeechMargin))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .frame(width: 170, alignment: .leading)
                    Slider(value: $model.preSpeechMargin, in: 0.0...1.0, step: 0.05)
                        .onChange(of: model.preSpeechMargin) { _, _ in
                            model.silencePreset = .custom
                            appState.updateSilenceParameters(model.currentSilenceParameters)
                        }
                }

                HStack {
                    Text(String(format: "Post-Speech Margin: %.2f s", model.postSpeechMargin))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .frame(width: 170, alignment: .leading)
                    Slider(value: $model.postSpeechMargin, in: 0.0...1.0, step: 0.05)
                        .onChange(of: model.postSpeechMargin) { _, _ in
                            model.silencePreset = .custom
                            appState.updateSilenceParameters(model.currentSilenceParameters)
                        }
                }

                HStack {
                    Text(String(format: "Min Kept Speech: %.2f s", model.minKeptFragmentDuration))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .frame(width: 170, alignment: .leading)
                    Slider(value: $model.minKeptFragmentDuration, in: 0.0...2.0, step: 0.05)
                        .onChange(of: model.minKeptFragmentDuration) { _, _ in
                            model.silencePreset = .custom
                            appState.updateSilenceParameters(model.currentSilenceParameters)
                        }
                }

            case .blackFrames:
                HStack {
                    Text(String(format: "Min Black: %.1f s", model.minDuration))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .frame(width: 170, alignment: .leading)
                    Slider(value: $model.minDuration, in: 0.1...5.0, step: 0.1)
                }
                HStack {
                    Text(String(format: "Pixel Threshold: %.2f", model.pixelThreshold))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .frame(width: 170, alignment: .leading)
                    Slider(value: $model.pixelThreshold, in: 0.02...0.35, step: 0.01)
                }
            case .sceneChanges:
                HStack {
                    Text(String(format: "Scene Score: %.0f", model.sceneThreshold))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .frame(width: 170, alignment: .leading)
                    Slider(value: $model.sceneThreshold, in: 5...45, step: 1)
                }
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
        .disabled(appState.isDetecting)
    }

    private func silenceResultsBox(_ result: DetectionResult) -> some View {
        let hits = appState.silenceHits
        let savings = appState.silenceSavings
        let selectedCount = hits.filter(\.isSelected).count

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Detected \(result.ranges.count) silence pause(s) · \(hits.count) removable after margins")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(hits.isEmpty ? .secondary : Color.purple.opacity(0.95))
                Spacer()
                if !hits.isEmpty {
                    Button("Select All") {
                        appState.setAllSilenceHitsSelected(true)
                    }
                    .controlSize(.mini)
                    Button("Deselect All") {
                        appState.setAllSilenceHitsSelected(false)
                    }
                    .controlSize(.mini)
                }
            }

            if let savings {
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("Selected: \(selectedCount)/\(hits.count)")
                            .font(.system(size: 11, weight: .medium))
                        Spacer()
                        Text("Requested savings: \(TimeFormatting.formatTimecode(savings.requestedSavings))")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text("Actual export savings (\(appState.export.mode.displayName)): \(TimeFormatting.formatTimecode(savings.actualExportSavings))")
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0))
                    }
                    if savings.collapsedGapCount > 0 {
                        Text("\(savings.collapsedGapCount) short pause(s) are shorter than one GOP and will be absorbed in Stream Copy mode.")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                    }
                }
                .padding(7)
                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 5))
            }

            if !hits.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(hits) { hit in
                            HStack(spacing: 8) {
                                Toggle(
                                    "",
                                    isOn: Binding(
                                        get: { hit.isSelected },
                                        set: { appState.setSilenceHitSelected(id: hit.id, selected: $0) }
                                    )
                                )
                                .labelsHidden()
                                .toggleStyle(.checkbox)

                                VStack(alignment: .leading, spacing: 1) {
                                    Text("#\(hit.index + 1)  Cut \(TimeFormatting.formatTimecode(hit.cutRange.start)) → \(TimeFormatting.formatTimecode(hit.cutRange.end)) (\(TimeFormatting.formatTimecode(hit.cutRange.duration)))")
                                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                                    if let note = hit.note {
                                        Text(note)
                                            .font(.system(size: 9))
                                            .foregroundStyle(.secondary)
                                    }
                                }

                                Spacer()

                                let isAuditioning = appState.auditioningHitID == hit.id && appState.playbackController.isPlaying
                                Button {
                                    appState.auditionSilenceHit(id: hit.id)
                                } label: {
                                    Image(systemName: isAuditioning ? "stop.fill" : "play.fill")
                                        .font(.system(size: 10))
                                }
                                .buttonStyle(.borderless)
                                .disabled(appState.playbackController.isPreviewOnly)
                                .help("Audition pause with surrounding speech context")
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
                }
                .frame(maxHeight: 190)
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }

    private func resultsBox(_ result: DetectionResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Found \(result.count) \(result.kind.displayName.lowercased()) match(es)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(result.count > 0 ? Color.purple.opacity(0.95) : .secondary)
                Spacer()
                if result.count > 0 {
                    Text("Highlighted on timeline")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }

            if !result.ranges.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(result.ranges.enumerated()), id: \.offset) { idx, range in
                            Text("#\(idx + 1)  \(TimeFormatting.formatTimecode(range.start)) → \(TimeFormatting.formatTimecode(range.end))  (\(TimeFormatting.formatTimecode(range.duration)))")
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
            } else if !result.splitPoints.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(result.splitPoints.enumerated()), id: \.offset) { idx, point in
                            Text("Scene #\(idx + 1) at \(TimeFormatting.formatTimecode(point))")
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }
}
