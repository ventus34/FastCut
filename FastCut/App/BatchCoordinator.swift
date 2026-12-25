import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

@Observable
@MainActor
public final class BatchCoordinator {
    public var isShowingSheet: Bool = false
    public var sourceURLs: [URL] = []
    public var config = BatchOperationConfig()
    public private(set) var plan: BatchPlan?
    public private(set) var isPlanning: Bool = false
    public private(set) var planningProgress: (completed: Int, total: Int) = (0, 0)
    public var error: String?

    private let mediaProbe: MediaProbe
    private let mediaDetector: MediaDetector
    private let diskCache: MediaDiskCache?
    private let ffmpegAvailableProvider: @Sendable () -> Bool
    private var planningTask: Task<Void, Never>?

    public init(
        mediaProbe: MediaProbe = MediaProbe(),
        mediaDetector: MediaDetector = MediaDetector(),
        diskCache: MediaDiskCache? = .shared,
        ffmpegAvailableProvider: @escaping @Sendable () -> Bool = { ToolLocator.locate("ffmpeg") != nil }
    ) {
        self.mediaProbe = mediaProbe
        self.mediaDetector = mediaDetector
        self.diskCache = diskCache
        self.ffmpegAvailableProvider = ffmpegAvailableProvider
    }

    public func openSheet(with urls: [URL] = [], defaultOutputDirectory: URL? = nil) {
        error = nil
        if let defaultOutputDirectory, config.outputDirectoryURL == nil {
            config.outputDirectoryURL = defaultOutputDirectory
        }
        if !urls.isEmpty {
            addFiles(urls: urls)
        }
        isShowingSheet = true
        if !sourceURLs.isEmpty {
            buildPlan()
        }
    }

    public func dismissSheet() {
        planningTask?.cancel()
        isPlanning = false
        isShowingSheet = false
    }

    public func addFilesPicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        var types: [UTType] = [.mpeg4Movie, .quickTimeMovie, .movie, .audiovisualContent, .audio, .mp3, .mpeg4Audio, .wav, .aiff]
        for ext in ["mkv", "webm", "ts", "mts", "flac", "ogg", "oga", "opus", "mka", "aac", "ac3", "eac3", "alac"] {
            if let ut = UTType(filenameExtension: ext) { types.append(ut) }
        }
        panel.allowedContentTypes = types
        panel.prompt = "Add Files"
        panel.message = "Select video or audio files to process as a batch"
        guard panel.runModal() == .OK else { return }
        addFiles(urls: panel.urls)
        buildPlan()
    }

    public func addFiles(urls: [URL]) {
        planningTask?.cancel()
        planningTask = nil
        isPlanning = false
        var existing = Set(sourceURLs.map { $0.standardizedFileURL.path })
        for url in urls {
            let std = url.standardizedFileURL
            if existing.insert(std.path).inserted {
                sourceURLs.append(std)
            }
        }
        plan = nil
    }

    public func clearFiles() {
        planningTask?.cancel()
        planningTask = nil
        isPlanning = false
        sourceURLs.removeAll()
        plan = nil
        error = nil
    }

    public func removeFile(at url: URL) {
        planningTask?.cancel()
        planningTask = nil
        isPlanning = false
        let std = url.standardizedFileURL.path
        sourceURLs.removeAll { $0.standardizedFileURL.path == std }
        plan = nil
    }

    public func applyPreset(_ preset: OperationPreset) {
        config = BatchOperationConfig.from(preset: preset)
        if !sourceURLs.isEmpty {
            buildPlan()
        }
    }

    public func setItemIncluded(id: UUID, included: Bool) {
        guard let currentPlan = plan,
              let idx = currentPlan.items.firstIndex(where: { $0.id == id }) else { return }
        var updatedItems = currentPlan.items
        updatedItems[idx].isIncluded = included
        plan = BatchPlan(items: updatedItems, config: currentPlan.config)
    }

    public func buildPlan() {
        planningTask?.cancel()
        guard !sourceURLs.isEmpty else {
            plan = nil
            return
        }
        isPlanning = true
        error = nil
        let urls = sourceURLs
        let snapshotConfig = config
        planningProgress = (0, urls.count)

        planningTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await BatchPlanner.planBatch(
                urls: urls,
                config: snapshotConfig,
                mediaProbe: self.mediaProbe,
                mediaDetector: self.mediaDetector,
                diskCache: self.diskCache,
                ffmpegAvailable: self.ffmpegAvailableProvider(),
                onProgress: { [weak self] done, total in
                    Task { @MainActor [weak self] in
                        self?.planningProgress = (done, total)
                    }
                }
            )
            guard !Task.isCancelled else { return }
            self.plan = result
            self.isPlanning = false
        }
    }

    @discardableResult
    public func enqueueSelected(into exportQueue: ExportJobQueue) -> Int {
        guard let currentPlan = plan else { return 0 }
        let items = currentPlan.selectedRunnableItems
        guard !items.isEmpty else { return 0 }

        var count = 0
        for item in items {
            guard let exportPlan = item.exportPlan,
                  let mediaInfo = item.mediaInfo,
                  let session = item.session else {
                continue
            }
            exportQueue.enqueueExport(
                plan: exportPlan,
                mediaInfo: mediaInfo,
                keyframeIndex: item.keyframeIndex,
                sourceRange: session.sourceRange,
                session: session,
                segmentFilenameTemplate: item.segmentFilenameTemplate,
                protectExistingDestination: true
            )
            count += 1
        }
        isShowingSheet = false
        return count
    }
}
