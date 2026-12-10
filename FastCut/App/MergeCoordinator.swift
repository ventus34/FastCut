import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

@Observable
@MainActor
public final class MergeCoordinator {
    public var isShowingSheet: Bool = false
    public private(set) var clips: [MergeClip] = []
    public private(set) var plan: MergePlan?
    public private(set) var isMerging: Bool = false
    public private(set) var progress: ExportProgress?
    public private(set) var error: String?
    public private(set) var lastMergedURL: URL?

    private let mediaProbe: MediaProbe
    private let merger: StreamCopyMerger
    private let ffmpegAvailableProvider: @Sendable () -> Bool
    private var mergeTask: Task<Void, Never>?

    public init(
        mediaProbe: MediaProbe = MediaProbe(),
        merger: StreamCopyMerger = StreamCopyMerger(),
        ffmpegAvailableProvider: @escaping @Sendable () -> Bool = { ToolLocator.locate("ffmpeg") != nil }
    ) {
        self.mediaProbe = mediaProbe
        self.merger = merger
        self.ffmpegAvailableProvider = ffmpegAvailableProvider
    }

    public func openSheet(initialURL: URL?, initialMediaInfo: MediaInfo?) {
        guard !isMerging else { return }
        error = nil
        progress = nil
        if clips.isEmpty, let initialURL {
            clips = [MergeClip(url: initialURL, mediaInfo: initialMediaInfo)]
        }
        refreshPlan()
        isShowingSheet = true
    }

    public func dismissSheet() {
        guard !isMerging else { return }
        isShowingSheet = false
        error = nil
    }

    public func addClips() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        var types: [UTType] = [.mpeg4Movie, .quickTimeMovie, .movie, .audiovisualContent]
        if let mkv = UTType(filenameExtension: "mkv") { types.append(mkv) }
        panel.allowedContentTypes = types
        panel.message = "Select compatible video clips to join losslessly"
        panel.prompt = "Add Clips"

        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let clip = MergeClip(url: url.standardizedFileURL)
            clips.append(clip)
            probeClip(id: clip.id, url: clip.url)
        }
        refreshPlan()
    }

    public func removeClip(id: UUID) {
        clips.removeAll { $0.id == id }
        refreshPlan()
    }

    public func moveClipUp(id: UUID) {
        guard let idx = clips.firstIndex(where: { $0.id == id }), idx > 0 else { return }
        clips.swapAt(idx, idx - 1)
        refreshPlan()
    }

    public func moveClipDown(id: UUID) {
        guard let idx = clips.firstIndex(where: { $0.id == id }), idx < clips.count - 1 else { return }
        clips.swapAt(idx, idx + 1)
        refreshPlan()
    }

    private func probeClip(id: UUID, url: URL) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let info = try await self.mediaProbe.probe(url: url)
                if let idx = self.clips.firstIndex(where: { $0.id == id }) {
                    self.clips[idx] = MergeClip(id: id, url: url, mediaInfo: info)
                    self.refreshPlan()
                }
            } catch {
                if let idx = self.clips.firstIndex(where: { $0.id == id }) {
                    self.clips[idx] = MergeClip(id: id, url: url, probeError: error.localizedDescription)
                    self.refreshPlan()
                }
            }
        }
    }

    public func refreshPlan() {
        let defaultOut: URL
        if let first = clips.first {
            defaultOut = ExportCoordinator.suggestedOutputURL(
                for: first.url,
                suffix: "_merged",
                containerExtension: first.mediaInfo?.containerExtension ?? first.url.pathExtension
            )
        } else {
            defaultOut = FileManager.default.temporaryDirectory.appendingPathComponent("merged.mp4")
        }
        plan = MergePlanner.makePlan(
            clips: clips,
            outputURL: defaultOut,
            ffmpegAvailable: ffmpegAvailableProvider()
        )
    }

    public func chooseDestinationAndMerge(
        onSuccess: @escaping @MainActor (URL) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        refreshPlan()
        guard let initialPlan = plan, initialPlan.canMerge, let first = clips.first else {
            error = plan?.blockingIssues.first?.message
            return
        }

        let panel = NSSavePanel()
        panel.directoryURL = first.url.deletingLastPathComponent()
        panel.nameFieldStringValue = initialPlan.outputURL.lastPathComponent
        panel.canCreateDirectories = true
        if let utType = UTType(filenameExtension: initialPlan.containerExtension) {
            panel.allowedContentTypes = [utType]
        }
        panel.prompt = "Merge"
        panel.message = "Choose destination for lossless Stream Copy merge"

        guard panel.runModal() == .OK, let outURL = panel.url else { return }

        let finalPlan = MergePlanner.makePlan(
            clips: clips,
            outputURL: outURL,
            ffmpegAvailable: ffmpegAvailableProvider()
        )
        guard finalPlan.canMerge else {
            error = finalPlan.blockingIssues.first?.message
            return
        }
        plan = finalPlan

        error = nil
        isMerging = true
        progress = ExportProgress(
            fractionCompleted: 0,
            stageDescription: "Preparing merge…",
            currentSegment: 1,
            totalSegments: finalPlan.clips.count
        )

        mergeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.merger.merge(plan: finalPlan) { [weak self] update in
                    Task { @MainActor [weak self] in
                        self?.progress = update
                    }
                }
                self.isMerging = false
                self.progress = nil
                self.lastMergedURL = result.outputURL
                self.isShowingSheet = false
                onSuccess(result.outputURL)
            } catch is CancellationError {
                self.isMerging = false
                self.progress = nil
                onCancel()
            } catch let procErr as ProcessError where isCancelledError(procErr) {
                self.isMerging = false
                self.progress = nil
                onCancel()
            } catch {
                self.isMerging = false
                self.progress = nil
                self.error = error.localizedDescription
            }
        }
    }

    @discardableResult
    public func cancelMerge() -> Task<Void, Never>? {
        mergeTask?.cancel()
        return mergeTask
    }

    private func isCancelledError(_ error: ProcessError) -> Bool {
        if case .cancelled = error { return true }
        return false
    }
}
