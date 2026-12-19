import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

@Observable
@MainActor
public final class CompilationCoordinator {
    public var isActive: Bool = false
    public var isSidebarVisible: Bool = true
    public var isDropTargeted: Bool = false

    public private(set) var clips: [CompilationClip] = []
    public var activeClipID: UUID?
    public private(set) var sourceFolderURL: URL?
    public var sortMode: CompilationSortMode = .recordedDateAscending
    public var filter: CompilationFilter = .all

    public private(set) var thumbnails: [UUID: CGImage] = [:]
    public private(set) var compatibilityIssuesByClipID: [UUID: [CompilationCompatibilityIssue]] = [:]
    public private(set) var histories: [UUID: EditHistory] = [:]

    // Export sheet state
    public var isShowingExportSheet: Bool = false
    public var exportMode: CompilationExportMode = .streamCopy {
        didSet {
            guard exportMode != oldValue else { return }
            if exportMode == .normalizeEncode && outputContainer == .webm {
                outputContainer = .mp4
            } else {
                refreshPlan()
            }
        }
    }
    public var chapterMode: CompilationChapterMode = .none {
        didSet { if chapterMode != oldValue { refreshPlan() } }
    }
    public var outputContainer: OutputContainer = .mp4 {
        didSet { if outputContainer != oldValue { refreshPlan() } }
    }
    public var normalization = CompilationNormalizationSettings() {
        didSet { if normalization != oldValue { refreshPlan() } }
    }
    public private(set) var plan: CompilationExportPlan?
    public private(set) var isExporting: Bool = false
    public private(set) var progress: ExportProgress?
    public private(set) var error: String?
    public private(set) var lastExportedURL: URL?

    private let mediaProbe: MediaProbe
    private let exporter: CompilationExporter
    private let runner: ProcessRunner
    private let diskCache: MediaDiskCache?
    private let ffmpegAvailableProvider: @Sendable () -> Bool

    private var probeQueueTask: Task<Void, Never>?
    private var thumbnailTasks: [UUID: Task<Void, Never>] = [:]
    private var keyframeTasks: [UUID: Task<Void, Never>] = [:]
    private var lastThumbnailTimes: [UUID: Double] = [:]
    private var exportTask: Task<Void, Never>?
    private var hasAutoPickedContainer = false
    private var generation: Int = 0

    public init(
        mediaProbe: MediaProbe = MediaProbe(),
        exporter: CompilationExporter = CompilationExporter(),
        runner: ProcessRunner = ProcessRunner(),
        diskCache: MediaDiskCache? = .shared,
        ffmpegAvailableProvider: @escaping @Sendable () -> Bool = { ToolLocator.locate("ffmpeg") != nil }
    ) {
        self.mediaProbe = mediaProbe
        self.exporter = exporter
        self.runner = runner
        self.diskCache = diskCache
        self.ffmpegAvailableProvider = ffmpegAvailableProvider
    }

    // MARK: - Computed Properties

    public var includedClips: [CompilationClip] {
        clips.filter(\.isIncluded)
    }

    public var filteredClips: [CompilationClip] {
        switch filter {
        case .all:
            return clips
        case .included:
            return clips.filter(\.isIncluded)
        case .edited:
            return clips.filter(\.isEdited)
        case .incompatible:
            let badIDs = incompatibleClipIDs
            return clips.filter { badIDs.contains($0.id) }
        }
    }

    public var activeClip: CompilationClip? {
        guard let activeClipID else { return nil }
        return clips.first(where: { $0.id == activeClipID })
    }

    public var activeClipIndex: Int? {
        guard let activeClipID else { return nil }
        return clips.firstIndex(where: { $0.id == activeClipID })
    }

    public var incompatibleClipIDs: Set<UUID> {
        Set(compatibilityIssuesByClipID.compactMap { clipID, issues in
            issues.contains(where: \.isBlockingForStreamCopy) ? clipID : nil
        })
    }

    public var incompatibleCount: Int {
        incompatibleClipIDs.count
    }

    public var editedCount: Int {
        clips.filter(\.isEdited).count
    }

    public var totalOutputDuration: CMTime {
        includedClips.reduce(.zero) { acc, clip in
            let eff = clip.effectiveDuration
            return eff.isValidNumeric && eff > .zero ? CMTimeAdd(acc, eff) : acc
        }
    }

    public var isProbingAny: Bool {
        clips.contains { $0.mediaInfo == nil && $0.probeError == nil }
    }

    public func includedNumber(for id: UUID) -> Int? {
        var counter = 0
        for clip in clips where clip.isIncluded {
            counter += 1
            if clip.id == id {
                return counter
            }
        }
        return nil
    }

    public func blockingIssues(for id: UUID) -> [CompilationCompatibilityIssue] {
        (compatibilityIssuesByClipID[id] ?? []).filter(\.isBlockingForStreamCopy)
    }

    public func nextIncludedClipID(after id: UUID) -> UUID? {
        guard let idx = clips.firstIndex(where: { $0.id == id }) else { return nil }
        for i in (idx + 1)..<clips.count {
            let clip = clips[i]
            guard clip.isIncluded else { continue }
            if clip.isMissing || clip.probeError != nil || clip.mediaInfo == nil || clip.keptSegmentCount > 0 {
                return clip.id
            }
        }
        return nil
    }

    public func adjacentClipID(from id: UUID, delta: Int) -> UUID? {
        let list = filteredClips.isEmpty ? clips : filteredClips
        guard let idx = list.firstIndex(where: { $0.id == id }) else { return list.first?.id }
        let target = idx + delta
        guard target >= 0 && target < list.count else { return nil }
        return list[target].id
    }

    // MARK: - Lifecycle & Loading

    @discardableResult
    public func start(
        urls: [URL],
        folderURL: URL?,
        preserveOrder: Bool = false,
        initialActiveURL: URL? = nil,
        initialSession: EditSession? = nil,
        initialHistory: EditHistory? = nil,
        initialMediaInfo: MediaInfo? = nil,
        initialKeyframeIndex: KeyframeIndex? = nil
    ) -> UUID? {
        cancelBackgroundTasks()
        generation += 1
        let activeGen = generation

        let scanned = FolderScanner.scanMediaURLs(
            from: urls,
            includeSubdirectories: false,
            preserveInputOrder: preserveOrder
        )
        guard !scanned.isEmpty else { return nil }

        thumbnails.removeAll()
        histories.removeAll()
        lastThumbnailTimes.removeAll()
        compatibilityIssuesByClipID.removeAll()
        hasAutoPickedContainer = false
        error = nil
        progress = nil
        lastExportedURL = nil
        exportMode = .streamCopy
        chapterMode = .none
        filter = .all
        sourceFolderURL = folderURL?.standardizedFileURL ?? scanned.first?.deletingLastPathComponent()

        let normalizedActiveURL = initialActiveURL?.standardizedFileURL
        var newClips: [CompilationClip] = []
        var preferredID: UUID?

        for url in scanned {
            let isInitial = normalizedActiveURL != nil && url == normalizedActiveURL
            let clip = CompilationClip(
                url: url,
                isIncluded: true,
                mediaInfo: isInitial ? initialMediaInfo : nil,
                keyframeIndex: isInitial ? initialKeyframeIndex : nil,
                session: isInitial ? initialSession : nil,
                playheadTime: .zero,
                recordedDate: FolderScanner.fallbackFileDate(for: url)
            )
            if isInitial {
                preferredID = clip.id
                if let initialHistory {
                    histories[clip.id] = initialHistory
                }
            }
            newClips.append(clip)
        }

        clips = newClips
        sortMode = preserveOrder ? .manual : .nameAscending
        activeClipID = preferredID ?? newClips.first?.id
        isActive = true
        isSidebarVisible = true
        refreshPlan()

        let toProbe = newClips.filter { $0.mediaInfo == nil }
        startProbingAndThumbnails(for: toProbe, generation: activeGen)
        for clip in newClips where clip.mediaInfo != nil {
            scheduleThumbnail(for: clip, generation: activeGen)
        }
        return activeClipID
    }

    @discardableResult
    public func restoreFromProject(
        clips restoredClips: [CompilationClip],
        activeClipIndex: Int,
        folderURL: URL?,
        sortMode: CompilationSortMode,
        exportMode: CompilationExportMode,
        chapterMode: CompilationChapterMode,
        outputContainer: OutputContainer,
        normalization: CompilationNormalizationSettings
    ) -> UUID? {
        cancelBackgroundTasks()
        generation += 1
        let activeGen = generation

        guard !restoredClips.isEmpty else { return nil }
        thumbnails.removeAll()
        histories.removeAll()
        lastThumbnailTimes.removeAll()
        compatibilityIssuesByClipID.removeAll()
        hasAutoPickedContainer = true

        self.clips = restoredClips
        self.sourceFolderURL = folderURL
        self.sortMode = sortMode
        self.exportMode = exportMode
        self.chapterMode = chapterMode
        self.outputContainer = exportMode == .normalizeEncode && outputContainer == .webm ? .mp4 : outputContainer
        self.normalization = normalization
        self.filter = .all
        self.error = nil
        self.progress = nil

        let clampedIdx = min(max(0, activeClipIndex), restoredClips.count - 1)
        self.activeClipID = restoredClips[clampedIdx].id
        self.isActive = true
        self.isSidebarVisible = true
        refreshPlan()
        let availableToProbe = restoredClips.filter { !$0.isMissing }
        startProbingAndThumbnails(for: availableToProbe, generation: activeGen)
        return self.activeClipID
    }

    public func append(urls: [URL]) -> Int {
        guard !isExporting else { return 0 }
        let scanned = FolderScanner.scanMediaURLs(from: urls, includeSubdirectories: false)
        let existingPaths = Set(clips.map(\.url.path))
        var added: [CompilationClip] = []
        for url in scanned where !existingPaths.contains(url.path) {
            let clip = CompilationClip(
                url: url,
                isIncluded: true,
                recordedDate: FolderScanner.fallbackFileDate(for: url)
            )
            clips.append(clip)
            added.append(clip)
        }
        guard !added.isEmpty else { return 0 }
        if !isActive {
            isActive = true
            isSidebarVisible = true
        }
        if activeClipID == nil {
            activeClipID = added.first?.id
        }
        refreshPlan()
        startProbingAndThumbnails(for: added, generation: generation)
        return added.count
    }

    public func addClipsWithPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        var types: [UTType] = [.mpeg4Movie, .quickTimeMovie, .movie, .audiovisualContent, .audio, .mp3, .mpeg4Audio, .wav, .aiff]
        for ext in ["mkv", "webm", "ts", "mts", "flac", "ogg", "oga", "opus", "mka", "aac", "ac3", "eac3", "alac"] {
            if let ut = UTType(filenameExtension: ext) { types.append(ut) }
        }
        panel.allowedContentTypes = types
        panel.message = "Add video or audio clips to this compilation"
        panel.prompt = "Add Clips"
        guard panel.runModal() == .OK else { return }
        _ = append(urls: panel.urls)
    }

    public func addFolderWithPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Add all media files from a folder to this compilation"
        panel.prompt = "Add Folder"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        _ = append(urls: [folder])
    }

    public func close() {
        guard !isExporting else { return }
        cancelBackgroundTasks()
        generation += 1
        isActive = false
        isShowingExportSheet = false
        clips.removeAll()
        thumbnails.removeAll()
        histories.removeAll()
        lastThumbnailTimes.removeAll()
        compatibilityIssuesByClipID.removeAll()
        activeClipID = nil
        sourceFolderURL = nil
        plan = nil
        error = nil
        progress = nil
    }

    public func shutdown() {
        exportTask?.cancel()
        cancelBackgroundTasks()
    }

    // MARK: - Syncing & Editing Clips

    public func syncClip(
        id: UUID,
        session: EditSession?,
        history: EditHistory?,
        mediaInfo: MediaInfo?,
        keyframeIndex: KeyframeIndex?,
        playheadTime: CMTime
    ) {
        guard let idx = clips.firstIndex(where: { $0.id == id }) else { return }
        let expectedURL = clips[idx].url.standardizedFileURL
        if let session, session.sourceURL.standardizedFileURL != expectedURL {
            return
        }
        if let mediaInfo, mediaInfo.url.standardizedFileURL != expectedURL {
            return
        }
        if let session {
            if session.externalAudioURL != clips[idx].session?.externalAudioURL {
                clips[idx].offlineExternalAudioReference = nil
            }
            if session.externalSubtitleURL != clips[idx].session?.externalSubtitleURL {
                clips[idx].offlineExternalSubtitleReference = nil
            }
            clips[idx].session = session
        }
        clips[idx].playheadTime = playheadTime
        if let mediaInfo {
            clips[idx].mediaInfo = mediaInfo
            clips[idx].probeError = nil
        }
        if let keyframeIndex {
            clips[idx].keyframeIndex = keyframeIndex
            clips[idx].keyframeIndexError = nil
        }
        if let history {
            histories[id] = history
        }

        // Refresh thumbnail if start of first kept segment shifted meaningfully (> 0.25s)
        let targetThumbSec = clips[idx].keptSegments.first?.start.seconds ?? 0
        if let prevSec = lastThumbnailTimes[id], abs(targetThumbSec - prevSec) > 0.25 {
            scheduleThumbnail(for: clips[idx], generation: generation)
        }
        if clips[idx].requiresKeyframeIndex && !clips[idx].hasVerifiedKeyframeIndex && clips[idx].keyframeIndexError == nil {
            scheduleKeyframeIndexIfNeeded(for: id)
        }
        refreshPlan()
    }

    public func relinkMissingClip(id: UUID, to newURL: URL? = nil) -> Bool {
        guard !isExporting, let idx = clips.firstIndex(where: { $0.id == id && $0.isMissing }) else { return false }
        let resolvedURL: URL
        if let newURL {
            resolvedURL = newURL.standardizedFileURL
        } else {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.message = "Locate missing clip “\(clips[idx].url.lastPathComponent)”"
            panel.prompt = "Relink"
            guard panel.runModal() == .OK, let picked = panel.url else { return false }
            resolvedURL = picked.standardizedFileURL
        }
        guard FileManager.default.isReadableFile(atPath: resolvedURL.path) else { return false }
        thumbnailTasks.removeValue(forKey: id)?.cancel()
        keyframeTasks.removeValue(forKey: id)?.cancel()
        thumbnails.removeValue(forKey: id)
        clips[idx].url = resolvedURL
        clips[idx].isMissing = false
        clips[idx].offlineSourceReference = nil
        clips[idx].mediaInfo = nil
        clips[idx].keyframeIndex = nil
        clips[idx].keyframeIndexError = nil
        clips[idx].probeError = nil
        if var existing = clips[idx].session {
            var updated = EditSession(sourceURL: resolvedURL, duration: existing.sourceRange.duration, startTime: existing.sourceRange.start)
            updated.segments = existing.segments
            updated.segmentOrder = existing.segmentOrder
            updated.markA = existing.markA
            updated.markB = existing.markB
            updated.selectedAudioStreamIndices = existing.selectedAudioStreamIndices
            updated.includeCompatibleSubtitles = existing.includeCompatibleSubtitles
            updated.rotationDeltaDegrees = existing.rotationDeltaDegrees
            updated.stripMetadata = existing.stripMetadata
            updated.externalAudioURL = existing.externalAudioURL
            updated.replaceSourceAudioWithExternal = existing.replaceSourceAudioWithExternal
            updated.externalSubtitleURL = existing.externalSubtitleURL
            existing = updated
            clips[idx].session = existing
        }
        refreshPlan()
        startProbingAndThumbnails(for: [clips[idx]], generation: generation)
        return true
    }

    @discardableResult
    public func relinkExternalTrack(id: UUID, isAudio: Bool, to newURL: URL? = nil) -> Bool {
        guard !isExporting, let idx = clips.firstIndex(where: { $0.id == id }),
              var session = clips[idx].session else { return false }
        let currentURL = isAudio ? session.externalAudioURL : session.externalSubtitleURL
        guard let currentURL else { return false }
        let resolvedURL: URL
        if let newURL {
            resolvedURL = newURL.standardizedFileURL
        } else {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.message = "Locate “\(currentURL.lastPathComponent)”"
            panel.prompt = "Relink"
            if isAudio {
                panel.allowedContentTypes = [.audio, .audiovisualContent]
                    + MediaInfo.supportedAudioExtensions.compactMap { UTType(filenameExtension: $0) }
            } else {
                panel.allowedContentTypes = ["srt", "vtt", "ass", "ssa"].compactMap { UTType(filenameExtension: $0) }
            }
            guard panel.runModal() == .OK, let picked = panel.url else { return false }
            resolvedURL = picked.standardizedFileURL
        }
        guard FileManager.default.isReadableFile(atPath: resolvedURL.path) else { return false }
        if isAudio {
            session.externalAudioURL = resolvedURL
            clips[idx].offlineExternalAudioReference = nil
        } else {
            session.externalSubtitleURL = resolvedURL
            clips[idx].offlineExternalSubtitleReference = nil
        }
        clips[idx].session = session
        refreshPlan()
        return true
    }

    public func removeExternalTrack(id: UUID, isAudio: Bool) {
        guard !isExporting, let idx = clips.firstIndex(where: { $0.id == id }),
              var session = clips[idx].session else { return }
        if isAudio {
            session.externalAudioURL = nil
            session.replaceSourceAudioWithExternal = false
            clips[idx].offlineExternalAudioReference = nil
        } else {
            session.externalSubtitleURL = nil
            clips[idx].offlineExternalSubtitleReference = nil
        }
        clips[idx].session = session
        refreshPlan()
    }

    public func history(for id: UUID) -> EditHistory {
        histories[id] ?? EditHistory(maxDepth: 100)
    }

    public func toggleIncluded(id: UUID) {
        guard let idx = clips.firstIndex(where: { $0.id == id }) else { return }
        clips[idx].isIncluded.toggle()
        refreshPlan()
    }

    public func setIncluded(_ included: Bool, id: UUID) {
        guard let idx = clips.firstIndex(where: { $0.id == id }) else { return }
        clips[idx].isIncluded = included
        refreshPlan()
    }

    public func excludeIncompatibleClips() {
        let bad = incompatibleClipIDs
        guard !bad.isEmpty else { return }
        let firstIncludedID = includedClips.first?.id
        for idx in clips.indices {
            if bad.contains(clips[idx].id) && clips[idx].id != firstIncludedID {
                clips[idx].isIncluded = false
            }
        }
        refreshPlan()
    }

    public func removeClip(id: UUID) -> UUID? {
        guard !isExporting, let idx = clips.firstIndex(where: { $0.id == id }) else { return activeClipID }
        thumbnailTasks.removeValue(forKey: id)?.cancel()
        keyframeTasks.removeValue(forKey: id)?.cancel()
        thumbnails.removeValue(forKey: id)
        histories.removeValue(forKey: id)
        lastThumbnailTimes.removeValue(forKey: id)
        clips.remove(at: idx)
        if activeClipID == id {
            if clips.isEmpty {
                activeClipID = nil
            } else {
                activeClipID = clips[min(idx, clips.count - 1)].id
            }
        }
        refreshPlan()
        return activeClipID
    }

    public func resetClipEdits(id: UUID) {
        guard let idx = clips.firstIndex(where: { $0.id == id }), let info = clips[idx].mediaInfo else { return }
        clips[idx].session = EditSession(sourceURL: clips[idx].url, duration: info.duration, startTime: .zero)
        clips[idx].offlineExternalAudioReference = nil
        clips[idx].offlineExternalSubtitleReference = nil
        clips[idx].playheadTime = .zero
        histories[id] = EditHistory(maxDepth: 100)
        scheduleThumbnail(for: clips[idx], generation: generation)
        refreshPlan()
    }

    public func setAsReference(id: UUID) {
        guard let idx = clips.firstIndex(where: { $0.id == id }) else { return }
        clips[idx].isIncluded = true
        if idx > 0 {
            let clip = clips.remove(at: idx)
            clips.insert(clip, at: 0)
        }
        sortMode = .manual
        refreshPlan()
    }

    public func moveClip(id: UUID, by delta: Int) {
        guard !isExporting, let idx = clips.firstIndex(where: { $0.id == id }) else { return }
        let target = idx + delta
        guard target >= 0 && target < clips.count else { return }
        clips.swapAt(idx, target)
        sortMode = .manual
        refreshPlan()
    }

    public func moveClips(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !isExporting else { return }
        clips.move(fromOffsets: source, toOffset: destination)
        sortMode = .manual
        refreshPlan()
    }

    public func reorderClipInteractive(id: UUID, toIndex targetIndex: Int) {
        guard !isExporting, let currentIndex = clips.firstIndex(where: { $0.id == id }) else { return }
        let clamped = min(max(0, targetIndex), clips.count - 1)
        guard currentIndex != clamped else { return }
        let item = clips.remove(at: currentIndex)
        clips.insert(item, at: clamped)
        sortMode = .manual
        refreshPlan()
    }

    public func applySort(_ mode: CompilationSortMode) {
        guard !isExporting else { return }
        sortMode = mode
        guard mode != .manual else { return }
        clips.sort { lhs, rhs in
            switch mode {
            case .recordedDateAscending:
                let ld = lhs.displayDate ?? .distantFuture
                let rd = rhs.displayDate ?? .distantFuture
                if ld != rd { return ld < rd }
                return lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent) == .orderedAscending
            case .recordedDateDescending:
                let ld = lhs.displayDate ?? .distantPast
                let rd = rhs.displayDate ?? .distantPast
                if ld != rd { return ld > rd }
                return lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent) == .orderedAscending
            case .nameAscending:
                return lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent) == .orderedAscending
            case .durationDescending:
                let lDur = lhs.effectiveDuration.seconds
                let rDur = rhs.effectiveDuration.seconds
                if abs(lDur - rDur) > 0.01 { return lDur > rDur }
                return lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent) == .orderedAscending
            case .manual:
                return false
            }
        }
        refreshPlan()
    }

    // MARK: - Export Sheet & Execution

    public func openExportSheet() {
        guard !isExporting else { return }
        error = nil
        progress = nil
        prepareStreamCopyIndexes()
        refreshPlan()
        isShowingExportSheet = true
    }

    public func dismissExportSheet() {
        guard !isExporting else { return }
        isShowingExportSheet = false
        error = nil
    }

    public func suggestedOutputURL() -> URL {
        let baseDir = sourceFolderURL ?? includedClips.first?.url.deletingLastPathComponent() ?? FileManager.default.temporaryDirectory
        let stem: String
        if let folder = sourceFolderURL?.lastPathComponent, !folder.isEmpty {
            stem = folder
        } else if let first = includedClips.first {
            stem = first.url.deletingPathExtension().lastPathComponent
        } else {
            stem = "FastCut"
        }
        let ext = outputContainer.fileExtension
        let candidate = baseDir.appendingPathComponent("\(stem)_compilation.\(ext)")
        if !FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        var counter = 2
        while counter < 500 {
            let next = baseDir.appendingPathComponent("\(stem)_compilation_\(counter).\(ext)")
            if !FileManager.default.fileExists(atPath: next.path) {
                return next
            }
            counter += 1
        }
        return candidate
    }

    public func refreshPlan() {
        guard !clips.isEmpty else {
            plan = nil
            compatibilityIssuesByClipID = [:]
            return
        }
        if !hasAutoPickedContainer, let firstInfo = includedClips.first?.mediaInfo, !firstInfo.isAudioOnly {
            hasAutoPickedContainer = true
            let preferred = exportMode == .normalizeEncode && firstInfo.defaultOutputContainer == .webm
                ? .mp4 : firstInfo.defaultOutputContainer
            if outputContainer != preferred {
                outputContainer = preferred
                return
            }
        }
        let computed = CompilationPlanner.makePlan(
            clips: clips,
            outputURL: suggestedOutputURL(),
            exportMode: exportMode,
            chapterMode: chapterMode,
            normalization: normalization,
            ffmpegAvailable: ffmpegAvailableProvider()
        )
        plan = computed
        var byID: [UUID: [CompilationCompatibilityIssue]] = [:]
        for issue in computed.issues {
            byID[issue.clipID, default: []].append(issue)
        }
        compatibilityIssuesByClipID = byID
    }

    public func chooseDestinationAndExport(
        exportQueue: ExportJobQueue? = nil,
        runInBackground: Bool = false,
        onSuccess: @escaping @MainActor (URL) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        guard !isExporting else { return }
        prepareStreamCopyIndexes()
        refreshPlan()
        guard let initialPlan = plan, initialPlan.canExport else {
            error = plan?.generalBlockingIssues.first ?? plan?.blockingStreamCopyIssues.first?.message
            return
        }

        let panel = NSSavePanel()
        panel.directoryURL = initialPlan.outputURL.deletingLastPathComponent()
        panel.nameFieldStringValue = initialPlan.outputURL.lastPathComponent
        panel.canCreateDirectories = true
        if let ut = UTType(filenameExtension: initialPlan.containerExtension) {
            panel.allowedContentTypes = [ut]
        }
        panel.prompt = "Export"
        panel.message = exportMode == .streamCopy
            ? "Choose destination for lossless Stream Copy compilation"
            : "Choose destination for normalized compilation"

        guard panel.runModal() == .OK, let outURL = panel.url else { return }

        let finalPlan = CompilationPlanner.makePlan(
            clips: clips,
            outputURL: outURL,
            exportMode: exportMode,
            chapterMode: chapterMode,
            normalization: normalization,
            ffmpegAvailable: ffmpegAvailableProvider()
        )
        guard finalPlan.canExport else {
            error = finalPlan.generalBlockingIssues.first ?? finalPlan.blockingStreamCopyIssues.first?.message
            return
        }
        plan = finalPlan

        if runInBackground, let exportQueue {
            exportQueue.enqueueCompilation(plan: finalPlan)
            isShowingExportSheet = false
            onSuccess(outURL)
            return
        }

        error = nil
        isExporting = true
        progress = ExportProgress(
            fractionCompleted: 0,
            stageDescription: "Preparing compilation…",
            currentSegment: 1,
            totalSegments: finalPlan.clips.count
        )

        exportTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.exporter.export(plan: finalPlan) { [weak self] update in
                    Task { @MainActor [weak self] in
                        self?.progress = update
                    }
                }
                self.isExporting = false
                self.progress = nil
                self.lastExportedURL = result.outputURL
                self.isShowingExportSheet = false
                onSuccess(result.outputURL)
            } catch is CancellationError, ProcessError.cancelled {
                self.isExporting = false
                self.progress = nil
                onCancel()
            } catch {
                self.isExporting = false
                self.progress = nil
                self.error = error.localizedDescription
            }
        }
    }

    @discardableResult
    public func cancelExport() -> Task<Void, Never>? {
        exportTask?.cancel()
        return exportTask
    }

    // MARK: - Background Probing & Thumbnails

    private func cancelBackgroundTasks() {
        probeQueueTask?.cancel()
        probeQueueTask = nil
        for (_, task) in thumbnailTasks {
            task.cancel()
        }
        thumbnailTasks.removeAll()
        for (_, task) in keyframeTasks {
            task.cancel()
        }
        keyframeTasks.removeAll()
    }

    public func scheduleKeyframeIndexIfNeeded(for id: UUID) {
        guard keyframeTasks[id] == nil,
              let clip = clips.first(where: { $0.id == id }),
              !clip.isMissing,
              clip.requiresKeyframeIndex,
              !clip.hasVerifiedKeyframeIndex,
              let info = clip.mediaInfo else {
            return
        }
        let activeGen = generation
        let url = clip.url
        if let idx = clips.firstIndex(where: { $0.id == id }) {
            clips[idx].keyframeIndexError = nil
        }
        keyframeTasks[id] = Task { [weak self, diskCache = self.diskCache] in
            let result: Result<KeyframeIndex, Error>
            do {
                let kf: KeyframeIndex
                if let diskCache, let cached = await diskCache.loadKeyframeIndex(for: url, mediaInfo: info),
                   cached.isComplete, cached.isVerifiedForExport, !cached.isEmpty {
                    kf = cached
                } else {
                    kf = try await KeyframeIndex.build(for: url, mediaInfo: info)
                    if let diskCache, kf.isComplete, kf.isVerifiedForExport {
                        await diskCache.storeKeyframeIndex(kf, for: url, mediaInfo: info)
                    }
                }
                result = .success(kf)
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, let self, self.generation == activeGen,
                  let idx = self.clips.firstIndex(where: { $0.id == id && $0.url == url }) else { return }
            self.keyframeTasks.removeValue(forKey: id)
            switch result {
            case .success(let kf):
                self.clips[idx].keyframeIndex = kf
                if !self.clips[idx].hasVerifiedKeyframeIndex {
                    self.clips[idx].keyframeIndexError = "No complete, verified access points are available"
                }
            case .failure(let error):
                self.clips[idx].keyframeIndexError = error.localizedDescription
            }
            self.refreshPlan()
        }
    }

    public func prepareStreamCopyIndexes() {
        guard exportMode == .streamCopy else { return }
        for clip in includedClips where clip.requiresKeyframeIndex && !clip.hasVerifiedKeyframeIndex {
            scheduleKeyframeIndexIfNeeded(for: clip.id)
        }
    }

    private func startProbingAndThumbnails(for targetClips: [CompilationClip], generation activeGen: Int) {
        guard !targetClips.isEmpty else { return }
        let previousTask = probeQueueTask
        probeQueueTask = Task { [weak self] in
            await previousTask?.value
            guard let self, !Task.isCancelled, self.generation == activeGen else { return }

            let maxConcurrent = 4
            var nextIdx = 0
            await withTaskGroup(of: (UUID, MediaInfo?, String?).self) { group in
                func enqueue() {
                    guard nextIdx < targetClips.count, !Task.isCancelled else { return }
                    let clip = targetClips[nextIdx]
                    nextIdx += 1
                    group.addTask { [mediaProbe = self.mediaProbe] in
                        do {
                            let info = try await mediaProbe.probe(url: clip.url, includeAudioPackets: false)
                            return (clip.id, info, nil)
                        } catch {
                            return (clip.id, nil, error.localizedDescription)
                        }
                    }
                }

                for _ in 0..<min(maxConcurrent, targetClips.count) {
                    enqueue()
                }

                for await (id, info, errMsg) in group {
                    guard !Task.isCancelled, self.generation == activeGen else {
                        group.cancelAll()
                        return
                    }
                    if let idx = self.clips.firstIndex(where: { $0.id == id }) {
                        if let info {
                            self.clips[idx].mediaInfo = info
                            self.clips[idx].probeError = nil
                            if self.clips[idx].session == nil && info.duration > .zero {
                                self.clips[idx].session = EditSession(
                                    sourceURL: self.clips[idx].url,
                                    duration: info.duration,
                                    startTime: .zero
                                )
                            } else if let existing = self.clips[idx].session, info.duration > .zero {
                                self.clips[idx].session = existing.withSourceDuration(info.duration)
                            }
                            if let created = info.metadata.creationDate {
                                self.clips[idx].recordedDate = created
                            }
                            if self.clips[idx].requiresKeyframeIndex && !self.clips[idx].hasVerifiedKeyframeIndex {
                                self.scheduleKeyframeIndexIfNeeded(for: id)
                            }
                            self.scheduleThumbnail(for: self.clips[idx], generation: activeGen)
                        } else if let errMsg {
                            self.clips[idx].probeError = errMsg
                        }
                        self.refreshPlan()
                    }
                    enqueue()
                }
            }
            if !Task.isCancelled, self.generation == activeGen, self.sortMode != .manual, !self.isExporting {
                self.applySort(self.sortMode)
            }
        }
    }

    private func scheduleThumbnail(for clip: CompilationClip, generation activeGen: Int) {
        guard !clip.isAudioOnly else { return }
        thumbnailTasks[clip.id]?.cancel()
        let startSec = max(0, clip.keptSegments.first?.start.seconds ?? 0)
        lastThumbnailTimes[clip.id] = startSec
        let targetTime = CMTime(seconds: startSec + (clip.originalDuration.seconds > 1.0 && startSec == 0 ? 0.25 : 0.0), preferredTimescale: 600)
        let bucketMs = Int64((targetTime.seconds * 1000.0).rounded())

        thumbnailTasks[clip.id] = Task { [weak self, diskCache = self.diskCache, runner = self.runner] in
            if let diskCache,
               let cached = await diskCache.loadThumbnail(for: clip.url, streamIndex: 0, timeBucketMs: bucketMs, maxDimension: 240) {
                guard !Task.isCancelled, let self, self.generation == activeGen else { return }
                self.thumbnails[clip.id] = cached
                return
            }

            let cgImage = await Self.extractThumbnail(url: clip.url, at: targetTime, runner: runner)
            guard !Task.isCancelled, let self, self.generation == activeGen, let cgImage else { return }
            self.thumbnails[clip.id] = cgImage
            if let diskCache {
                await diskCache.storeThumbnail(cgImage, for: clip.url, streamIndex: 0, timeBucketMs: bucketMs, maxDimension: 240)
            }
        }
    }

    private static func extractThumbnail(url: URL, at time: CMTime, runner: ProcessRunner) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 100)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        if let cg = try? await generator.image(at: time).image {
            return cg
        }
        guard let ffmpeg = ToolLocator.locate("ffmpeg") else { return nil }
        let clamped = time.isValidNumeric && time > .zero ? time : .zero
        let args = [
            "-nostdin", "-hide_banner", "-v", "error",
            "-ss", TimeFormatting.formatFFmpegSeconds(clamped),
            "-i", url.path,
            "-frames:v", "1",
            "-vf", "scale=160:-2",
            "-f", "image2pipe",
            "-vcodec", "mjpeg",
            "pipe:1"
        ]
        guard let output = try? await runner.run(executableURL: ffmpeg, arguments: args),
              !output.stdout.isEmpty,
              let src = CGImageSourceCreateWithData(output.stdout as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }
        return cg
    }
}
