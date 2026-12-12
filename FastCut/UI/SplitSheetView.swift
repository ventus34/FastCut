import CoreMedia
import SwiftUI

@MainActor
private final class SplitSheetModel: ObservableObject {
    enum Mode: String, CaseIterable, Identifiable {
        case chapters = "Chapters"
        case duration = "Duration"
        case targetSize = "Target Size"
        var id: String { rawValue }
    }

    @Published var mode: Mode = .duration
    @Published var chunkSecondsText: String = "60"
    @Published var targetMB: Double = 25
}

struct SplitSheetView: View {
    let appState: AppState
    @StateObject private var model = SplitSheetModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Split Video into Segments")
                    .font(.system(size: 15, weight: .semibold))
                Text("Creates discrete lossless segments aligned to keyframes. Export individually with “Segments” mode.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Divider()

            Picker("Split Mode", selection: $model.mode) {
                ForEach(SplitSheetModel.Mode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)

            modeBody

            Divider()

            HStack {
                Button("Cancel") {
                    appState.isShowingSplitSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Apply Split") {
                    apply()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canApply)
            }
        }
        .padding(20)
        .frame(width: 460)
        .preferredColorScheme(.dark)
        .onAppear {
            if let chapters = appState.mediaInfo?.chapters, !chapters.isEmpty {
                model.mode = .chapters
            }
        }
    }

    @ViewBuilder
    private var modeBody: some View {
        switch model.mode {
        case .chapters:
            let chapters = appState.mediaInfo?.chapters ?? []
            VStack(alignment: .leading, spacing: 6) {
                if chapters.isEmpty {
                    Text("No embedded chapters found in this media file.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 12)
                } else {
                    Text("Found \(chapters.count) embedded chapter(s):")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(chapters) { ch in
                                HStack {
                                    Text(ch.title ?? "Chapter \(ch.id + 1)")
                                        .font(.system(size: 11, weight: .medium))
                                    Spacer()
                                    Text("\(TimeFormatting.formatTimecode(ch.start)) → \(TimeFormatting.formatTimecode(ch.end))")
                                        .font(.system(size: 10).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
                            }
                        }
                    }
                    .frame(maxHeight: 140)
                }
            }

        case .duration:
            let chunkSec = Double(model.chunkSecondsText) ?? 0
            let previewCount = previewDurationCount(chunkSeconds: chunkSec)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Chunk duration (seconds):")
                        .font(.system(size: 12))
                    TextField("60", text: $model.chunkSecondsText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                    Spacer()
                }

                HStack(spacing: 6) {
                    ForEach([15, 30, 60, 120, 300], id: \.self) { sec in
                        Button("\(sec)s") {
                            model.chunkSecondsText = "\(sec)"
                        }
                        .controlSize(.small)
                    }
                }

                Text(previewCount > 1
                     ? "Will create ~\(previewCount) segments (snapped to keyframes)."
                     : "Enter a duration shorter than \(TimeFormatting.formatTimecode(appState.duration)).")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(10)
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))

        case .targetSize:
            let targetBytes = Int64(model.targetMB * 1_048_576)
            let previewCount = previewSizeCount(targetBytes: targetBytes)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Max File Size:")
                        .font(.system(size: 12))
                    Text("\(Int(model.targetMB)) MB")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    Spacer()
                }

                Slider(value: $model.targetMB, in: 5...500, step: 5)

                HStack(spacing: 6) {
                    ForEach([10, 25, 50, 100, 250], id: \.self) { mb in
                        Button("\(mb) MB") {
                            model.targetMB = Double(mb)
                        }
                        .controlSize(.small)
                    }
                }

                Text(previewCount > 1
                     ? "Estimated ~\(previewCount) keyframe-aligned chunks."
                     : "Source file is smaller than \(Int(model.targetMB)) MB (or size unavailable).")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(10)
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func previewDurationCount(chunkSeconds: Double) -> Int {
        guard let range = appState.session?.sourceRange, chunkSeconds >= 0.5 else { return 0 }
        return SplitCalculator.splitByDuration(
            sourceRange: range,
            chunkSeconds: chunkSeconds,
            keyframeIndex: appState.keyframeIndex
        ).count + 1
    }

    private func previewSizeCount(targetBytes: Int64) -> Int {
        guard let range = appState.session?.sourceRange,
              let fileSize = appState.mediaInfo?.fileSize, fileSize > targetBytes else { return 0 }
        return SplitCalculator.splitByTargetSize(
            sourceRange: range,
            fileSize: fileSize,
            targetBytes: targetBytes,
            keyframeIndex: appState.keyframeIndex
        ).count + 1
    }

    private var canApply: Bool {
        switch model.mode {
        case .chapters:
            return (appState.mediaInfo?.chapters.isEmpty == false)
        case .duration:
            let sec = Double(model.chunkSecondsText) ?? 0
            return previewDurationCount(chunkSeconds: sec) > 1
        case .targetSize:
            return previewSizeCount(targetBytes: Int64(model.targetMB * 1_048_576)) > 1
        }
    }

    private func apply() {
        switch model.mode {
        case .chapters:
            appState.applyChapterSplit()
        case .duration:
            if let sec = Double(model.chunkSecondsText) {
                appState.applyDurationSplit(chunkSeconds: sec)
            }
        case .targetSize:
            appState.applyTargetSizeSplit(targetBytes: Int64(model.targetMB * 1_048_576))
        }
    }
}
