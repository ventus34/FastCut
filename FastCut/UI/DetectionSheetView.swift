import SwiftUI

@MainActor
private final class DetectionSheetModel: ObservableObject {
    @Published var kind: DetectionKind = .silence
    @Published var noiseDB: Double = -35.0
    @Published var minDuration: Double = 0.8
    @Published var pixelThreshold: Double = 0.10
    @Published var sceneThreshold: Double = 12.0
}

struct DetectionSheetView: View {
    let appState: AppState
    @StateObject private var model = DetectionSheetModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Auto-Detect Cuts & Scenes")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Scan audio/video with FFmpeg to highlight or remove silence, black frames, or scene transitions.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            Picker("Detection Type", selection: $model.kind) {
                ForEach(DetectionKind.allCases) { item in
                    Text(item.displayName).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .disabled(appState.isDetecting)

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
                resultsBox(result)
            }

            Divider()

            HStack {
                Button("Close") {
                    appState.isShowingDetectionSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if let result = appState.pendingDetectionResult, result.kind == model.kind, result.count > 0 {
                    if !result.ranges.isEmpty {
                        Button("Remove Detected") {
                            appState.applyDetectionAsRemove()
                        }
                    }
                    Button("Split at Boundaries") {
                        appState.applyDetectionAsSplits()
                    }
                }

                Button("Scan") {
                    appState.runDetection(
                        kind: model.kind,
                        noiseDB: model.noiseDB,
                        minDuration: model.minDuration,
                        pixelThreshold: model.pixelThreshold,
                        sceneThreshold: model.sceneThreshold
                    )
                }
                .keyboardShortcut(.defaultAction)
                .disabled(appState.isDetecting || !appState.ffmpegAvailable)
            }
        }
        .padding(20)
        .frame(width: 500)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var parametersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.kind {
            case .silence:
                HStack {
                    Text("Noise Threshold: \(Int(model.noiseDB.rounded())) dB")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .frame(width: 170, alignment: .leading)
                    Slider(value: $model.noiseDB, in: -60...(-15), step: 1)
                }
                HStack {
                    Text(String(format: "Min Silence: %.1f s", model.minDuration))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .frame(width: 170, alignment: .leading)
                    Slider(value: $model.minDuration, in: 0.2...5.0, step: 0.1)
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
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(result.ranges.prefix(40).enumerated()), id: \.offset) { idx, range in
                            Text("#\(idx + 1)  \(TimeFormatting.formatTimecode(range.start)) → \(TimeFormatting.formatTimecode(range.end))  (\(TimeFormatting.formatTimecode(range.duration)))")
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 110)
            } else if !result.splitPoints.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(result.splitPoints.prefix(40).enumerated()), id: \.offset) { idx, point in
                            Text("Scene #\(idx + 1) at \(TimeFormatting.formatTimecode(point))")
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 110)
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }
}
