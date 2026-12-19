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
    @Published var targetMBText: String = "25"
    @Published var exactSplitMode: ExactSplitMode = .exactPacketBased

    var targetBytes: Int64 {
        let mb = Double(targetMBText.replacingOccurrences(of: ",", with: ".")) ?? 0
        guard mb > 0 else { return 0 }
        return Int64((mb * 1_048_576.0).rounded())
    }
}

struct SplitSheetView: View {
    let appState: AppState
    @StateObject private var model = SplitSheetModel()

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useKB, .useMB, .useGB]
        f.countStyle = .file
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Split Video into Segments")
                    .font(.system(size: 15, weight: .semibold))
                if appState.mediaInfo?.isAudioOnly == true {
                    Text("Splits audio into discrete lossless segments. Use “Segments” in Export to write individual files.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    Text("Creates discrete lossless segments aligned to keyframes. Export individually with “Segments” or verified size-limited export.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            Picker("Split Mode", selection: $model.mode) {
                ForEach(SplitSheetModel.Mode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .disabled(appState.isAnalyzingExactSplit || appState.isExportingExactSplit)

            modeBody

            Divider()

            HStack {
                if appState.isExportingExactSplit {
                    Button("Cancel Export", role: .destructive) {
                        appState.cancelExactSizeSplit()
                    }
                } else {
                    Button("Cancel") {
                        appState.clearExactSizeSplitState()
                        appState.isShowingSplitSheet = false
                    }
                    .keyboardShortcut(.cancelAction)
                }

                Spacer()

                if model.mode == .targetSize && model.exactSplitMode == .exactPacketBased {
                    if appState.isAnalyzingExactSplit {
                        Button("Stop Scan") {
                            appState.cancelExactSizeSplit()
                        }
                    } else if let plan = appState.exactSplitPlan {
                        if !appState.isExportingExactSplit {
                            Button("Apply Split") {
                                appState.applyExactSizeSplitPlan(plan)
                            }
                            .disabled(plan.parts.count <= 1)

                            Button("Queue in Background") {
                                appState.chooseDirectoryAndExportExactSizeSplit(runInBackground: true)
                            }
                            .disabled(!appState.ffmpegAvailable)
                        }

                        Button("Export Verified Parts…") {
                            appState.chooseDirectoryAndExportExactSizeSplit(runInBackground: false)
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(appState.isExportingExactSplit || !appState.ffmpegAvailable)
                    } else {
                        Button("Analyze Exact Split") {
                            appState.analyzeExactSizeSplit(targetBytes: model.targetBytes)
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(
                            model.targetBytes <= 0
                                || appState.isAnalyzingExactSplit
                                || appState.keyframeIndex == nil
                        )
                    }
                } else {
                    Button("Apply Split") {
                        apply()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canApply)
                }
            }
        }
        .padding(20)
        .frame(width: 560)
        .preferredColorScheme(.dark)
        .onAppear {
            if let chapters = appState.mediaInfo?.chapters, !chapters.isEmpty {
                model.mode = .chapters
            }
            if appState.mediaInfo?.isAudioOnly == true {
                model.exactSplitMode = .estimatedFast
            }
        }
        .onDisappear {
            if appState.isAnalyzingExactSplit {
                appState.clearExactSizeSplitState()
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
            let targetBytes = model.targetBytes
            VStack(alignment: .leading, spacing: 10) {
                if appState.mediaInfo?.isAudioOnly != true {
                    Picker("Algorithm", selection: $model.exactSplitMode) {
                        ForEach(ExactSplitMode.allCases) { m in
                            Text(m.displayName).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: model.exactSplitMode) { _, _ in
                        appState.clearExactSizeSplitState()
                    }
                }

                HStack {
                    Text("Max File Size (MB):")
                        .font(.system(size: 12))
                    TextField("25", text: $model.targetMBText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 85)
                        .onChange(of: model.targetMBText) { _, _ in
                            appState.clearExactSizeSplitState()
                        }
                    if targetBytes > 0 {
                        Text("(\(Self.byteFormatter.string(fromByteCount: targetBytes)))")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                HStack(spacing: 6) {
                    ForEach([1, 5, 10, 25, 50, 100, 250], id: \.self) { mb in
                        Button("\(mb) MB") {
                            model.targetMBText = "\(mb)"
                            appState.clearExactSizeSplitState()
                        }
                        .controlSize(.small)
                    }
                }

                if model.exactSplitMode == .estimatedFast {
                    let previewCount = previewSizeCount(targetBytes: targetBytes)
                    Text(previewCount > 1
                         ? "Estimated ~\(previewCount) keyframe-aligned chunks (time-proportional heuristic)."
                         : "Source file is smaller than \(model.targetMBText) MB (or size unavailable).")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    exactSizeModeSection(targetBytes: targetBytes)
                }
            }
            .padding(10)
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    @ViewBuilder
    private func exactSizeModeSection(targetBytes: Int64) -> some View {
        if appState.isAnalyzingExactSplit {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Scanning packet sizes across GOP boundaries…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        } else if appState.isExportingExactSplit, let prog = appState.exactSplitExportProgress {
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: prog.fractionCompleted)
                Text(prog.stageDescription)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        } else if let err = appState.exactSplitError {
            Text(err)
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        } else if let plan = appState.exactSplitPlan {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Planned \(plan.parts.count) part(s) within \(Self.byteFormatter.string(fromByteCount: plan.targetBytes))")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0))
                    Spacer()
                    Button("Re-analyze") {
                        appState.analyzeExactSizeSplit(targetBytes: targetBytes)
                    }
                    .controlSize(.mini)
                }

                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(plan.parts) { part in
                            HStack {
                                Text("Part \(part.index + 1)")
                                    .font(.system(size: 10, weight: .semibold))
                                    .frame(width: 48, alignment: .leading)
                                Text("\(TimeFormatting.formatTimecode(part.range.start)) → \(TimeFormatting.formatTimecode(part.range.end))")
                                    .font(.system(size: 10).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("~\(Self.byteFormatter.string(fromByteCount: part.estimatedBytes))")
                                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
                }
                .frame(maxHeight: 130)
            }
        } else if appState.keyframeIndex == nil {
            Text("Waiting for keyframe index to finish before exact packet-size analysis.")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
        } else {
            Text("Sums actual stream packet sizes per GOP, accounts for container overhead, and verifies every exported part size on disk (rolling back boundaries if needed).")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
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
        guard targetBytes > 0,
              let range = appState.session?.sourceRange,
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
            if model.exactSplitMode == .exactPacketBased {
                return (appState.exactSplitPlan?.parts.count ?? 0) > 1
            }
            return previewSizeCount(targetBytes: model.targetBytes) > 1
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
            if model.exactSplitMode == .exactPacketBased, let plan = appState.exactSplitPlan {
                appState.applyExactSizeSplitPlan(plan)
            } else {
                appState.applyTargetSizeSplit(targetBytes: model.targetBytes)
            }
        }
    }
}
