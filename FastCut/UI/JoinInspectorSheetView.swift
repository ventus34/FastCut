import AppKit
import AVFoundation
import CoreMedia
import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class JoinInspectorModel: ObservableObject {
    @Published var selectedJoinIndex: Int = 0
    @Published var previewSource: JoinPreviewSource = .planSimulation
    @Published var encodedFileURL: URL?
    @Published var frames: JoinBoundaryFrames?
    @Published var isLoadingFrames: Bool = false
    @Published var activeBeforeStepOffset: Int = 0
    @Published var activeAfterStepOffset: Int = 0
    @Published var steppedBeforeImage: NSImage?
    @Published var steppedAfterImage: NSImage?
    @Published var isLoopingInEncodedPlayer: Bool = false
    @Published var errorText: String?

    var encodedPlayer: AVPlayer?
    private var encodedLoopObserver: Any?
    private var encodedLoopGeneration: Int = 0
    private var loadTask: Task<Void, Never>?
    private var stepBeforeTask: Task<Void, Never>?
    private var stepAfterTask: Task<Void, Never>?

    func cancelLoad() {
        loadTask?.cancel()
        loadTask = nil
        stepBeforeTask?.cancel()
        stepBeforeTask = nil
        stepAfterTask?.cancel()
        stepAfterTask = nil
    }

    func startStepFrame(isBefore: Bool, _ operation: @escaping @MainActor () async -> Void) {
        if isBefore {
            stepBeforeTask?.cancel()
            stepBeforeTask = Task { @MainActor in
                await operation()
            }
        } else {
            stepAfterTask?.cancel()
            stepAfterTask = Task { @MainActor in
                await operation()
            }
        }
    }

    func startLoad(_ operation: @escaping @Sendable () async -> Void) {
        loadTask?.cancel()
        loadTask = Task {
            await operation()
        }
    }

    func stopEncodedLoop() {
        encodedLoopGeneration += 1
        if let token = encodedLoopObserver, let player = encodedPlayer {
            player.removeTimeObserver(token)
            encodedLoopObserver = nil
        }
        encodedPlayer?.pause()
        encodedPlayer = nil
        isLoopingInEncodedPlayer = false
    }

    func startEncodedLoop(url: URL, around outputJoinTime: CMTime) {
        stopEncodedLoop()
        let generation = encodedLoopGeneration
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        encodedPlayer = player
        let start = max(.zero, CMTimeSubtract(outputJoinTime, CMTime(seconds: 2.0, preferredTimescale: 60_000)))
        let end = CMTimeAdd(outputJoinTime, CMTime(seconds: 2.0, preferredTimescale: 60_000))
        isLoopingInEncodedPlayer = true

        player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] _ in
            Task { @MainActor [weak self, weak player] in
                guard let self,
                      let player,
                      self.isLoopingInEncodedPlayer,
                      self.encodedLoopGeneration == generation,
                      self.encodedPlayer === player else { return }
                let interval = CMTime(value: 1, timescale: 30)
                self.encodedLoopObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak player] time in
                    guard let player else { return }
                    if CMTimeCompare(time, end) >= 0 {
                        player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                }
                player.play()
            }
        }
    }
}

struct JoinInspectorSheetView: View {
    let appState: AppState
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = JoinInspectorModel()

    private var joins: [JoinPoint] {
        appState.currentJoinPoints
    }

    private var currentJoin: JoinPoint? {
        guard !joins.isEmpty else { return nil }
        let idx = min(max(0, model.selectedJoinIndex), joins.count - 1)
        return joins[idx]
    }

    private var isLoopingSource: Bool {
        appState.playbackController.joinLoopWindow != nil && appState.playbackController.isPlaying
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            Divider()

            if let plan = appState.previewExportPlan, plan.operation == .separateSegments {
                separateFilesNotice(plan)
            } else if let join = currentJoin {
                modeAndNavigationBar(join)

                if join.hasRestoredMaterial {
                    restoredMaterialBanner(join)
                }

                if model.previewSource == .planSimulation && join.isOpenGOPBoundary {
                    openGOPNotice
                }

                sideBySideFrames(join)

                if let error = model.errorText {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }

                controlsBar(join)
            } else {
                emptyJoinsNotice
            }

            Divider()

            HStack {
                Text("Source frames are verified via ffprobe packet timestamps (VFR-safe).")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") {
                    stopAllLoops()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 760)
        .preferredColorScheme(.dark)
        .onAppear {
            if let last = appState.export.lastExportedURL,
               FileManager.default.fileExists(atPath: last.path) {
                model.encodedFileURL = last
            }
            loadCurrentJoinFrames()
        }
        .onDisappear {
            model.cancelLoad()
            stopAllLoops()
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Join Inspector")
                    .font(.system(size: 15, weight: .semibold))
                Text("Inspect the last kept frame before each cut and the first kept frame after it.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !joins.isEmpty {
                Text("\(joins.count) join\(joins.count == 1 ? "" : "s")")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.06), in: Capsule())
            }
        }
    }

    private func modeAndNavigationBar(_ join: JoinPoint) -> some View {
        HStack(spacing: 10) {
            Picker("Preview Source", selection: $model.previewSource) {
                ForEach(JoinPreviewSource.allCases) { source in
                    Text(source.displayName).tag(source)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 310)
            .onChange(of: model.previewSource) { _, _ in
                stopAllLoops()
                loadCurrentJoinFrames()
            }

            if model.previewSource == .encodedExport {
                Button(model.encodedFileURL?.lastPathComponent ?? "Choose Encoded File…") {
                    chooseEncodedFile()
                }
                .controlSize(.small)
                .help("Select an exported file to inspect actual decoded frames at the join")
            } else {
                Text("Predicted from source + plan")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
            }

            Spacer()

            HStack(spacing: 6) {
                Button {
                    selectJoin(at: model.selectedJoinIndex - 1)
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(model.selectedJoinIndex <= 0)
                .help("Previous Join")

                Text("Join \(join.index + 1) of \(joins.count)")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .frame(minWidth: 74)

                Button {
                    selectJoin(at: model.selectedJoinIndex + 1)
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(model.selectedJoinIndex >= joins.count - 1)
                .help("Next Join")
            }
        }
    }

    private func restoredMaterialBanner(_ join: JoinPoint) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(join.gapCollapsed ? .red : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(join.gapCollapsed
                     ? "Removed cut gap collapsed into a single GOP — cut material remains in Stream Copy output"
                     : "Keyframe snapping includes \(TimeFormatting.formatTimecode(join.totalRestoredDuration)) of removed material around this join")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(join.gapCollapsed ? .red : .orange)
                ForEach(join.restoredRanges) { item in
                    Text("Restored: \(TimeFormatting.formatTimecode(item.removedRange.start)) → \(TimeFormatting.formatTimecode(item.removedRange.end)) (\(TimeFormatting.formatTimecode(item.removedRange.duration)))")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            Spacer()
        }
        .padding(9)
        .background((join.gapCollapsed ? Color.red : Color.orange).opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }

    private var openGOPNotice: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .foregroundStyle(.yellow)
            Text("Open-GOP boundary: Plan Simulation seeks to source packets directly; players on the exported file may skip leading frames.")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.82))
        }
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.yellow.opacity(0.09), in: RoundedRectangle(cornerRadius: 5))
    }

    private func sideBySideFrames(_ join: JoinPoint) -> some View {
        HStack(spacing: 12) {
            frameCard(
                title: "Last Frame Before Cut",
                segmentLabel: join.leftLabel ?? "Segment #\(join.leftSegmentIndex + 1)",
                pts: model.frames?.beforeCutPTS,
                delta: join.leftEndDelta,
                image: model.steppedBeforeImage ?? model.frames?.beforeImage,
                nearbyPTS: model.frames?.beforeNearbyPTS ?? [],
                stepOffset: model.activeBeforeStepOffset,
                isBefore: true
            )

            frameCard(
                title: "First Frame After Cut",
                segmentLabel: join.rightLabel ?? "Segment #\(join.rightSegmentIndex + 1)",
                pts: model.frames?.afterCutPTS,
                delta: join.rightStartDelta,
                image: model.steppedAfterImage ?? model.frames?.afterImage,
                nearbyPTS: model.frames?.afterNearbyPTS ?? [],
                stepOffset: model.activeAfterStepOffset,
                isBefore: false
            )
        }
    }

    private func frameCard(
        title: String,
        segmentLabel: String,
        pts: CMTime?,
        delta: CMTime,
        image: NSImage?,
        nearbyPTS: [CMTime],
        stepOffset: Int,
        isBefore: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                Text(segmentLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.cyan)
                    .lineLimit(1)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.black.opacity(0.55))
                    .frame(height: 200)

                if let image {
                    let previewRotation = model.previewSource == .planSimulation
                        ? Double(-(appState.session?.rotationDeltaDegrees ?? 0))
                        : 0.0
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .rotationEffect(.degrees(previewRotation))
                        .frame(maxWidth: .infinity, maxHeight: 200)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                } else if model.isLoadingFrames {
                    ProgressView()
                } else {
                    Text(model.previewSource == .encodedExport && model.encodedFileURL == nil
                         ? "Select an exported file to inspect"
                         : "Frame unavailable")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
            )

            HStack {
                if let pts {
                    Text("PTS \(TimeFormatting.formatTimecode(pts))")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                } else {
                    Text("PTS —")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(delta.isApproximatelyEqual(to: .zero) ? "Exact" : "Shift \(TimeFormatting.formatSignedDelta(delta))")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(delta.isApproximatelyEqual(to: .zero)
                                     ? Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0)
                                     : .orange)
            }

            // Frame-step strip fallback when continuous playback is unavailable (or for precise inspection)
            if nearbyPTS.count > 1 {
                HStack(spacing: 4) {
                    Text("Frame step:")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                    ForEach(Array(nearbyPTS.enumerated()), id: \.offset) { idx, t in
                        let label: String = {
                            if isBefore {
                                let offset = idx - (nearbyPTS.count - 1)
                                return offset == 0 ? "Cut" : "\(offset)f"
                            } else {
                                return idx == 0 ? "Cut" : "+\(idx)f"
                            }
                        }()
                        let isSelected = (isBefore ? (idx == nearbyPTS.count - 1 + stepOffset) : (idx == stepOffset))
                        Button(label) {
                            stepFrame(to: t, idx: idx, count: nearbyPTS.count, isBefore: isBefore)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 9, weight: isSelected ? .bold : .medium).monospacedDigit())
                        .foregroundStyle(isSelected ? .black : .white.opacity(0.8))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(isSelected ? Color.cyan : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 3))
                    }
                }
            }
        }
        .padding(10)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private func controlsBar(_ join: JoinPoint) -> some View {
        let canLoopPlan = model.previewSource == .planSimulation && !appState.playbackController.isPreviewOnly
        let canLoopEncoded = model.previewSource == .encodedExport && model.encodedFileURL != nil

        return HStack(spacing: 10) {
            if canLoopPlan {
                Button {
                    if isLoopingSource {
                        appState.playbackController.stopJoinLoop()
                    } else if let range = appState.session?.sourceRange {
                        appState.playbackController.startJoinLoop(join.loopWindow(padSeconds: 2.0, sourceRange: range))
                    }
                } label: {
                    Label(isLoopingSource ? "Stop ±2s Loop" : "Loop ±2s in Player",
                          systemImage: isLoopingSource ? "stop.fill" : "repeat")
                }
            } else if canLoopEncoded, let encodedURL = model.encodedFileURL {
                Button {
                    if model.isLoopingInEncodedPlayer {
                        model.stopEncodedLoop()
                    } else {
                        model.startEncodedLoop(url: encodedURL, around: join.outputJoinTime)
                    }
                } label: {
                    Label(model.isLoopingInEncodedPlayer ? "Stop ±2s Encoded Loop" : "Loop ±2s Encoded Output",
                          systemImage: model.isLoopingInEncodedPlayer ? "stop.fill" : "repeat")
                }
            } else {
                Label("Continuous playback unavailable — use frame step buttons above", systemImage: "film.stack")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text("Output join @ \(TimeFormatting.formatTimecode(join.outputJoinTime))")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func separateFilesNotice(_ plan: ExportPlan) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Separate Segments Mode (\(plan.plannedSegments.count) Files)")
                .font(.system(size: 13, weight: .semibold))
            Text("Segments are exported into individual files without joining. Use the Export Preview file selector in the transport bar to inspect each file independently.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private var emptyJoinsNotice: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("No joins to inspect")
                .font(.system(size: 13, weight: .semibold))
            Text("Split a segment or remove a section so two or more kept segments meet at a cut boundary.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private func selectJoin(at index: Int) {
        guard !joins.isEmpty else { return }
        let clamped = min(max(0, index), joins.count - 1)
        model.selectedJoinIndex = clamped
        stopAllLoops()
        loadCurrentJoinFrames()
    }

    private func stopAllLoops() {
        appState.playbackController.stopJoinLoop()
        model.stopEncodedLoop()
    }

    private func chooseEncodedFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie, .movie, .audiovisualContent]
        panel.prompt = "Inspect File"
        if panel.runModal() == .OK, let url = panel.url {
            model.encodedFileURL = url
            loadCurrentJoinFrames()
        }
    }

    private func stepFrame(to pts: CMTime, idx: Int, count: Int, isBefore: Bool) {
        let targetURL: URL?
        let isPlayable: Bool
        if model.previewSource == .encodedExport {
            targetURL = model.encodedFileURL
            isPlayable = targetURL.map { MediaInfo.supportedAVPlayerExtensions.contains($0.pathExtension.lowercased()) } ?? false
        } else {
            targetURL = appState.sourceURL
            isPlayable = appState.mediaInfo?.isAVPlayerNativelyPlayable ?? false
        }
        guard let url = targetURL else { return }
        if isBefore {
            model.activeBeforeStepOffset = idx - (count - 1)
        } else {
            model.activeAfterStepOffset = idx
        }
        let extractor = appState.joinFrameExtractor
        model.startStepFrame(isBefore: isBefore) {
            let img = await extractor.extractExactFrame(url: url, at: pts, isAVPlayerPlayable: isPlayable)
            guard !Task.isCancelled else { return }
            if isBefore {
                model.steppedBeforeImage = img
            } else {
                model.steppedAfterImage = img
            }
        }
    }

    private func loadCurrentJoinFrames() {
        model.steppedBeforeImage = nil
        model.steppedAfterImage = nil
        model.activeBeforeStepOffset = 0
        model.activeAfterStepOffset = 0
        model.errorText = nil

        guard let join = currentJoin, let sourceURL = appState.sourceURL else {
            model.frames = nil
            return
        }

        let source = model.previewSource
        let encodedURL = model.encodedFileURL
        let mediaStart = appState.mediaInfo?.startTime ?? .zero
        let frameDur = appState.playbackController.nominalFrameDuration
        let isSourcePlayable = appState.mediaInfo?.isAVPlayerNativelyPlayable ?? false
        let extractor = appState.joinFrameExtractor

        if source == .encodedExport && encodedURL == nil {
            model.frames = nil
            model.isLoadingFrames = false
            return
        }

        model.isLoadingFrames = true
        model.startLoad {
            let pair: JoinBoundaryFrames
            if source == .encodedExport, let encodedURL {
                let encodedPlayable = MediaInfo.supportedAVPlayerExtensions.contains(encodedURL.pathExtension.lowercased())
                let endBound = CMTimeAdd(join.outputJoinTime, CMTime(seconds: 2.0, preferredTimescale: 60_000))
                pair = await extractor.extractJoinPair(
                    url: encodedURL,
                    mediaStartTime: .zero,
                    leftEnd: join.outputJoinTime,
                    rightStart: join.outputJoinTime,
                    leftRange: CMTimeRange(start: .zero, end: join.outputJoinTime),
                    rightRange: CMTimeRange(start: join.outputJoinTime, end: endBound),
                    nominalFrameDuration: frameDur,
                    isAVPlayerPlayable: encodedPlayable
                )
            } else {
                pair = await extractor.extractJoinPair(
                    url: sourceURL,
                    mediaStartTime: mediaStart,
                    leftEnd: join.actualLeftEnd,
                    rightStart: join.actualRightStart,
                    leftRange: join.leftRange,
                    rightRange: join.rightRange,
                    nominalFrameDuration: frameDur,
                    isAVPlayerPlayable: isSourcePlayable
                )
            }

            await MainActor.run {
                guard !Task.isCancelled else { return }
                model.frames = pair
                model.isLoadingFrames = false
            }
        }
    }
}
