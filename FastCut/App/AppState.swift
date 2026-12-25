import AppKit
import CoreMedia
import Foundation
import Observation
import UniformTypeIdentifiers

public struct ToastMessage: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let text: String
    public let isError: Bool

    public init(id: UUID = UUID(), text: String, isError: Bool = false) {
        self.id = id
        self.text = text
        self.isError = isError
    }
}

public enum CutListExportFormat: String, CaseIterable, Identifiable, Sendable {
    case json
    case csv
    case edl

    public var id: String { rawValue }
    public var fileExtension: String { rawValue }
    public var displayName: String { rawValue.uppercased() }
}

@Observable
@MainActor
public final class AppState {
    public static let supportedVideoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "webm", "ts", "mts"
    ]
    public static let supportedAudioExtensions: Set<String> = MediaInfo.supportedAudioExtensions
    public static let supportedMediaExtensions: Set<String> = MediaInfo.supportedMediaExtensions

    public let playbackController = PlaybackController()
    public let timeline: TimelineCoordinator
    public let export: ExportCoordinator
    public let merge: MergeCoordinator
    public let batch: BatchCoordinator
    public let compilation: CompilationCoordinator
    public let detection: DetectionCoordinator
    public let split: SplitCoordinator
    public let project: ProjectCoordinator
    public let settings: AppSettings
    public let exportQueue: ExportJobQueue
    public let presetStore: PresetStore

    public private(set) var sourceURL: URL?
    public private(set) var session: EditSession? {
        didSet {
            reconcileSelectedSegmentID()
            recomputePreviewExportPlan()
            if isShowingStoryboard {
                scheduleStoryboardThumbnailsIfNeeded()
            }
            if !isSwitchingCompilationClip, compilation.isActive, let activeID = compilation.activeClipID {
                compilation.syncClip(
                    id: activeID,
                    session: session,
                    history: history,
                    mediaInfo: mediaInfo,
                    keyframeIndex: keyframeIndex,
                    playheadTime: currentTime
                )
            }
        }
    }
    public private(set) var history = EditHistory(maxDepth: 100)
    public private(set) var mediaInfo: MediaInfo? {
        didSet {
            recomputePreviewExportPlan()
        }
    }
    public private(set) var keyframeIndex: KeyframeIndex? {
        didSet {
            recomputePreviewExportPlan()
        }
    }
    public private(set) var previewExportPlan: ExportPlan?
    public private(set) var coverArtImage: NSImage?
    public private(set) var ffmpegAvailable: Bool
    public private(set) var isProbing: Bool = false
    public private(set) var isIndexingKeyframes: Bool = false
    public private(set) var isRemuxingPreview: Bool = false
    public private(set) var probeError: String?

    public private(set) var resumeAvailability: SessionAvailability = .none
    public var isDropTargeted: Bool = false
    public private(set) var toast: ToastMessage?
    public var isShowingShortcutsSheet: Bool = false
    public var isShowingDetectionSheet: Bool {
        get { detection.isShowingSheet }
        set { detection.isShowingSheet = newValue }
    }
    public var isShowingSplitSheet: Bool {
        get { split.isShowingSheet }
        set { split.isShowingSheet = newValue }
    }
    public var isShowingJoinInspector: Bool = false
    public var isShowingPresetsSheet: Bool = false
    public var isShowingStoryboard: Bool = false
    public var isStoryboardFocused: Bool = false
    public var isShowingSegmentsPopover: Bool = false
    public var isShowingQueuePopover: Bool = false
    public var isCompilationPreviewActive: Bool = false
    public var isTimecodeJumpFocused: Bool = false
    public var timecodeJumpText: String = ""
    public var pendingMultiFileURLs: [URL]?
    public var selectedSegmentID: UUID?
    public var auditioningSegmentID: UUID?

    public var previewMode: PlaybackPreviewMode = .original {
        didSet {
            let shouldSkip = previewMode != .original
            if skipRemovedDuringPlayback != shouldSkip {
                skipRemovedDuringPlayback = shouldSkip
            }
            if playbackController.isPlaying && previewMode != oldValue {
                playbackController.pause()
            }
        }
    }
    public var selectedPreviewFileIndex: Int = 0
    public let joinFrameExtractor: JoinFrameExtractor

    public var isDetecting: Bool { detection.isDetecting }
    public var pendingDetectionResult: DetectionResult? { detection.pendingDetectionResult }
    public var detectionError: String? { detection.detectionError }
    public var silenceParameters: SilenceRemovalParameters {
        get { detection.silenceParameters }
        set { detection.silenceParameters = newValue }
    }
    public var silenceHits: [SilenceHit] { detection.silenceHits }
    public var silenceSavings: SilenceSavingsEvaluation? { detection.silenceSavings }
    public var auditioningHitID: UUID? {
        get { detection.auditioningHitID }
        set { detection.auditioningHitID = newValue }
    }
    public var exactSplitPlan: ExactSizeSplitPlan? { split.exactSplitPlan }
    public var exactSplitAtoms: [GOPByteBin] { split.exactSplitAtoms }
    public var isAnalyzingExactSplit: Bool { split.isAnalyzingExactSplit }
    public var isExportingExactSplit: Bool { split.isExportingExactSplit }
    public var exactSplitExportProgress: ExportProgress? { split.exactSplitExportProgress }
    public var exactSplitError: String? {
        get { split.exactSplitError }
        set { split.exactSplitError = newValue }
    }
    public private(set) var activeAudioStreamIndex: Int?
    public var lastCutListImportNotice: String? { project.lastCutListImportNotice }
    public var currentProjectURL: URL? { project.currentProjectURL }
    public var projectWarningBanner: String? {
        get { project.warningBanner }
        set { project.warningBanner = newValue }
    }

    public var snapToKeyframes: Bool {
        get { settings.snapToKeyframes }
        set { settings.snapToKeyframes = newValue }
    }

    public var skipRemovedDuringPlayback: Bool = false {
        didSet {
            playbackController.skipRemovedDuringPlayback = skipRemovedDuringPlayback
        }
    }

    public weak var attachedWindow: NSWindow? {
        didSet {
            keyboardMonitor?.targetWindow = attachedWindow
            updateWindowCloseObserver(for: attachedWindow)
        }
    }

    private let mediaProbe: MediaProbe
    private let sessionStore: SessionPersistenceStore
    private let previewRemuxer: PreviewRemuxer
    private let diskCache: MediaDiskCache?
    private let ffmpegAvailableProvider: @Sendable () -> Bool
    private let onSessionSaved: (@MainActor () -> Void)?

    private var sessionGeneration: Int = 0
    private var probeTask: Task<Void, Never>?
    private var keyframeTask: Task<Void, Never>?
    private var remuxTask: Task<Void, Never>?
    private var coverArtTask: Task<Void, Never>?
    private var audioPacketTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var compilationAutoPlayTask: Task<Void, Never>?
    private var isSwitchingCompilationClip: Bool = false
    private var shouldResumePlaybackAfterScrub: Bool = false
    private var tempPreviewURL: URL?
    private var keyboardMonitor: KeyboardMonitor?
    @ObservationIgnored private nonisolated(unsafe) var windowCloseObserver: NSObjectProtocol?

    public init(
        mediaProbe: MediaProbe = MediaProbe(),
        exporter: StreamCopyExporter = StreamCopyExporter(),
        smartCutExporter: SmartCutExporter = SmartCutExporter(),
        merger: StreamCopyMerger = StreamCopyMerger(),
        compilationExporter: CompilationExporter = CompilationExporter(),
        framePreviewExtractor: FramePreviewExtractor = FramePreviewExtractor(),
        joinFrameExtractor: JoinFrameExtractor = JoinFrameExtractor(),
        sessionStore: SessionPersistenceStore = SessionPersistenceStore(),
        settings: AppSettings? = nil,
        exportQueue: ExportJobQueue? = nil,
        presetStore: PresetStore? = nil,
        batchCoordinator: BatchCoordinator? = nil,
        mediaDetector: MediaDetector = MediaDetector(),
        snapshotExporter: SnapshotExporter = SnapshotExporter(),
        previewRemuxer: PreviewRemuxer = PreviewRemuxer(),
        diskCache: MediaDiskCache? = .shared,
        ffmpegAvailableProvider: @escaping @Sendable () -> Bool = { ToolLocator.locate("ffmpeg") != nil },
        onSessionSaved: (@MainActor () -> Void)? = nil
    ) {
        let resolvedSettings = settings ?? AppSettings()
        let resolvedQueue = exportQueue ?? ExportJobQueue(
            exporter: exporter,
            smartCutExporter: smartCutExporter,
            merger: merger,
            compilationExporter: compilationExporter
        )
        let resolvedPresets = presetStore ?? PresetStore(storageURL: nil, seedDefaultsIfEmpty: true)
        self.mediaProbe = mediaProbe
        self.joinFrameExtractor = joinFrameExtractor
        self.sessionStore = sessionStore
        self.settings = resolvedSettings
        self.exportQueue = resolvedQueue
        self.presetStore = resolvedPresets
        self.detection = DetectionCoordinator(mediaDetector: mediaDetector)
        self.split = SplitCoordinator()
        self.project = ProjectCoordinator(snapshotExporter: snapshotExporter)
        self.previewRemuxer = previewRemuxer
        self.diskCache = diskCache
        self.ffmpegAvailableProvider = ffmpegAvailableProvider
        self.onSessionSaved = onSessionSaved
        self.ffmpegAvailable = ffmpegAvailableProvider()
        self.timeline = TimelineCoordinator(framePreviewExtractor: framePreviewExtractor, diskCache: diskCache)
        self.export = ExportCoordinator(
            exporter: exporter,
            smartCutExporter: smartCutExporter,
            ffmpegAvailableProvider: ffmpegAvailableProvider
        )
        self.merge = MergeCoordinator(
            mediaProbe: mediaProbe,
            merger: merger,
            ffmpegAvailableProvider: ffmpegAvailableProvider
        )
        self.batch = batchCoordinator ?? BatchCoordinator(
            mediaProbe: mediaProbe,
            mediaDetector: mediaDetector,
            diskCache: diskCache,
            ffmpegAvailableProvider: ffmpegAvailableProvider
        )
        self.compilation = CompilationCoordinator(
            mediaProbe: mediaProbe,
            exporter: compilationExporter,
            diskCache: diskCache,
            ffmpegAvailableProvider: ffmpegAvailableProvider
        )

        self.resumeAvailability = sessionStore.loadAvailability()
        self.playbackController.keptSegmentsProvider = { [weak self] in
            self?.session?.segments ?? []
        }
        self.playbackController.previewProgramProvider = { [weak self] in
            self?.activePreviewProgram
        }
        self.playbackController.onPreviewTimeChanged = { [weak self] time in
            guard let self else { return }
            self.timeline.schedulePreviewFrame(
                for: self.sourceURL,
                at: time,
                isPreviewOnly: self.playbackController.isPreviewOnly
            )
        }
        self.playbackController.onAuditionEnded = { [weak self] in
            self?.detection.auditioningHitID = nil
            self?.auditioningSegmentID = nil
        }
        self.playbackController.onProgramEnded = { [weak self] in
            self?.handleCompilationClipPlaybackEnded()
        }
        self.playbackController.onDecodeWarning = { [weak self] message in
            self?.showToast(message, isError: true)
        }
    }

    deinit {
        if let windowCloseObserver {
            NotificationCenter.default.removeObserver(windowCloseObserver)
        }
    }

    public var windowTitle: String {
        if let projectURL = currentProjectURL {
            return "FastCut — \(projectURL.deletingPathExtension().lastPathComponent)"
        }
        if compilation.isActive {
            let base = compilation.sourceFolderURL?.lastPathComponent ?? "Compilation"
            if let sourceURL {
                let pos = compilation.activeClipIndex.map { "\($0 + 1)/\(compilation.clips.count) · " } ?? ""
                return "FastCut — \(base) (\(pos)\(sourceURL.lastPathComponent))"
            }
            return "FastCut — \(base)"
        }
        if let sourceURL {
            return "FastCut — \(sourceURL.lastPathComponent)"
        }
        return "FastCut"
    }

    public var currentTime: CMTime { playbackController.currentTime }

    public var duration: CMTime {
        if let session, session.duration > .zero { return session.duration }
        return playbackController.duration
    }

    public var canUndo: Bool { history.canUndo }
    public var canRedo: Bool { history.canRedo }
    public var canRemoveOrKeep: Bool { session?.selection != nil }

    private var hasForegroundExport: Bool {
        export.isExporting || merge.isMerging || compilation.isExporting || split.isExportingExactSplit
    }

    public var isModalOrBusy: Bool {
        hasForegroundExport || export.isShowingSheet || export.pendingQuickExport != nil
            || merge.isShowingSheet || compilation.isShowingExportSheet
            || batch.isShowingSheet || pendingMultiFileURLs != nil || isShowingPresetsSheet
            || isShowingShortcutsSheet || isShowingDetectionSheet
            || isShowingSplitSheet
            || isShowingJoinInspector || isTimecodeJumpFocused
    }

    public var activePreviewProgram: PreviewPlaybackProgram? {
        guard let session else { return nil }
        return PreviewPlaybackProgram.build(
            mode: previewMode,
            session: session,
            plan: previewExportPlan,
            selectedFileIndex: selectedPreviewFileIndex
        )
    }

    public var currentJoinPoints: [JoinPoint] {
        guard let session else { return [] }
        let joinMode: PlaybackPreviewMode = previewMode == .edited ? .edited : .exportPreview
        return JoinInspectorPlanner.joins(
            session: session,
            plan: previewExportPlan,
            keyframeIndex: keyframeIndex,
            mode: joinMode
        )
    }

    public func attachWindow(_ window: NSWindow?) {
        if attachedWindow !== window {
            attachedWindow = window
        }
    }

    public func refreshToolAvailability() {
        ffmpegAvailable = ffmpegAvailableProvider()
        recomputePreviewExportPlan()
    }

    public func refreshResumeAvailability() {
        resumeAvailability = sessionStore.loadAvailability()
    }

    private func recomputePreviewExportPlan() {
        guard let session, let mediaInfo else {
            previewExportPlan = nil
            return
        }
        // Use a synthetic non-colliding placeholder file URL so rendering never hits disk I/O.
        let container = export.selectedOutputContainer
        let ext: String
        if export.mode == .audioConvert {
            ext = export.audioConversion.format.fileExtension
        } else if export.operation == .extractAudio || mediaInfo.isAudioOnly {
            ext = AudioExtractContainer.preferred(for: mediaInfo.audioStreams.filter { session.isAudioStreamSelected($0.index) })?.fileExtension
                ?? (mediaInfo.isAudioOnly ? mediaInfo.containerExtension : "m4a")
        } else {
            ext = container.fileExtension
        }
        let placeholder = session.sourceURL
            .deletingPathExtension()
            .appendingPathExtension("fastcut_preview.\(ext)")
        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: placeholder,
            ffmpegAvailable: ffmpegAvailable,
            operation: export.operation,
            mode: export.mode,
            outputContainer: container,
            segmentFilenameTemplate: export.segmentFilenameTemplateOverride ?? settings.segmentFileTemplate,
            externalAudioInfo: export.externalAudioInfo,
            audioConversion: export.mode == .audioConvert ? export.audioConversion : nil
        )
        previewExportPlan = plan
        if selectedPreviewFileIndex >= plan.plannedSegments.count {
            selectedPreviewFileIndex = max(0, plan.plannedSegments.count - 1)
        }
    }

    // MARK: - Keyboard Monitoring

    public func startKeyboardMonitoring() {
        guard keyboardMonitor == nil else { return }
        let monitor = KeyboardMonitor(
            actions: KeyboardMonitor.Actions(
                togglePlayPause: { [weak self] in self?.playbackController.togglePlayPause() },
                toggleSkipRemoved: { [weak self] in self?.toggleSkipRemovedDuringPlayback() },
                previousFrame: { [weak self] in self?.playbackController.stepFrames(-1) },
                nextFrame: { [weak self] in self?.playbackController.stepFrames(1) },
                jumpBackward: { [weak self] in
                    guard let self else { return }
                    self.playbackController.jumpSeconds(-self.settings.jumpSecondsStep)
                },
                jumpForward: { [weak self] in
                    guard let self else { return }
                    self.playbackController.jumpSeconds(self.settings.jumpSecondsStep)
                },
                jumpShortBackward: { [weak self] in self?.playbackController.jumpSeconds(-1.0) },
                jumpShortForward: { [weak self] in self?.playbackController.jumpSeconds(1.0) },
                jumpLongBackward: { [weak self] in self?.playbackController.jumpSeconds(-30.0) },
                jumpLongForward: { [weak self] in self?.playbackController.jumpSeconds(30.0) },
                previousKeyframe: { [weak self] in self?.jumpToPreviousKeyframe() },
                nextKeyframe: { [weak self] in self?.jumpToNextKeyframe() },
                markA: { [weak self] in self?.setMarkA() },
                markB: { [weak self] in self?.setMarkB() },
                trimStartToPlayhead: { [weak self] in self?.trimStartToPlayhead() },
                trimEndToPlayhead: { [weak self] in self?.trimEndToPlayhead() },
                splitAtPlayhead: { [weak self] in self?.splitAtPlayhead() },
                toggleSegmentAtPlayhead: { [weak self] in self?.toggleSegmentAtPlayhead() },
                invertSelection: { [weak self] in self?.invertSelection() },
                removeSelection: { [weak self] in self?.removeSelection() },
                keepSelection: { [weak self] in self?.keepSelection() },
                clearSelection: { [weak self] in self?.clearSelection() },
                undo: { [weak self] in self?.undo() },
                redo: { [weak self] in self?.redo() },
                openExport: { [weak self] in self?.openExportSheet() },
                quickExport: { [weak self] in self?.quickExport() },
                openProject: { [weak self] in self?.openProjectPicker() },
                saveProject: { [weak self] in self?.saveProject() },
                saveProjectAs: { [weak self] in self?.saveProjectAs() },
                exportSnapshot: { [weak self] in self?.exportSnapshot() },
                openFile: { [weak self] in self?.openVideoPicker() },
                openFolder: { [weak self] in self?.openFolderPicker() },
                toggleClipsSidebar: { [weak self] in self?.toggleClipsSidebar() },
                previousClip: { [weak self] in self?.selectPreviousCompilationClip() },
                nextClip: { [weak self] in self?.selectNextCompilationClip() },
                toggleClipIncluded: { [weak self] in self?.toggleCurrentClipIncluded() },
                moveClipEarlier: { [weak self] in self?.moveCurrentCompilationClip(by: -1) },
                moveClipLater: { [weak self] in self?.moveCurrentCompilationClip(by: 1) },
                openMerge: { [weak self] in self?.openMergeSheet() },
                jumpStart: { [weak self] in self?.playbackController.jumpToStart() },
                jumpEnd: { [weak self] in self?.playbackController.jumpToEnd() },
                focusTimecodeJump: { [weak self] in self?.focusTimecodeJump() },
                zoomIn: { [weak self] in self?.zoomIn() },
                zoomOut: { [weak self] in self?.zoomOut() },
                resetZoom: { [weak self] in self?.resetZoom() },
                toggleMute: { [weak self] in self?.toggleMute() },
                toggleSnapToKeyframes: { [weak self] in self?.toggleSnapToKeyframes() },
                decreasePlaybackRate: { [weak self] in self?.decreasePlaybackRate() },
                increasePlaybackRate: { [weak self] in self?.increasePlaybackRate() },
                rotateClockwise: { [weak self] in self?.rotateClockwise() },
                rotateCounterClockwise: { [weak self] in self?.rotateCounterClockwise() },
                toggleStoryboard: { [weak self] in self?.toggleStoryboard() },
                moveSelectedSegmentEarlier: { [weak self] in self?.moveSelectedSegmentOrder(by: -1) },
                moveSelectedSegmentLater: { [weak self] in self?.moveSelectedSegmentOrder(by: 1) },
                openBatch: { [weak self] in self?.openBatchSheet() },
                toggleShortcuts: { [weak self] in self?.isShowingShortcutsSheet.toggle() },
                toggleFullScreen: { [weak self] in self?.toggleFullScreen() },
                shouldIgnoreEvents: { [weak self] in
                    self?.isModalOrBusy == true
                },
                shouldPassThroughStoryboardKeys: { [weak self] in
                    self?.isStoryboardFocused == true
                }
            )
        )
        monitor.targetWindow = attachedWindow
        monitor.start()
        keyboardMonitor = monitor
    }

    public func stopKeyboardMonitoring() {
        keyboardMonitor?.stop()
        keyboardMonitor = nil
    }

    // MARK: - File Opening, Resume & Drop

    public func openVideoPicker() {
        guard !hasForegroundExport else {
            showToast("Finish or cancel active export before opening another file", isError: true)
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.mpeg4Movie, .quickTimeMovie, .movie, .audiovisualContent, .audio, .mp3, .mpeg4Audio, .wav, .aiff]
        for ext in ["mkv", "webm", "ts", "mts", "flac", "ogg", "oga", "opus", "mka", "aac", "ac3", "eac3", "alac"] {
            if let ut = UTType(filenameExtension: ext) { types.append(ut) }
        }
        panel.allowedContentTypes = types
        panel.message = "Select a video or audio file to trim or convert"
        panel.prompt = "Open"

        if panel.runModal() == .OK, let url = panel.url {
            openVideo(url: url)
        }
    }

    public func openFolderPicker() {
        guard !hasForegroundExport else {
            showToast("Finish or cancel active export before opening a folder", isError: true)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Select a folder of clips to open as a Compilation"
        panel.prompt = "Open Folder"
        guard panel.runModal() == .OK, let folderURL = panel.url else { return }
        openCompilation(urls: [folderURL], folderURL: folderURL)
    }

    public func handleDroppedURLs(_ urls: [URL]) {
        if FolderScanner.containsDirectory(urls) {
            let folderURL = urls.first { url in
                var isDir: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
            }
            let scanned = FolderScanner.scanMediaURLs(from: urls, includeSubdirectories: false)
            if scanned.count >= 2 {
                openCompilation(urls: scanned, folderURL: folderURL)
            } else if let first = scanned.first {
                openVideo(url: first)
            } else {
                showToast("No supported video or audio files found in folder", isError: true)
            }
            return
        }
        let existingFiles = urls.filter { url in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
        }
        guard !existingFiles.isEmpty else {
            showToast("Drop media files or a folder", isError: true)
            return
        }
        if existingFiles.count >= 2 {
            pendingMultiFileURLs = existingFiles
        } else if let first = existingFiles.first {
            if first.pathExtension.lowercased() == "fastcut" {
                _ = openProject(url: first)
            } else {
                openVideo(url: first)
            }
        }
    }

    public func handleDroppedURL(_ url: URL) {
        handleDroppedURLs([url])
    }

    public func resumeLastSession() {
        let saved: SavedSession
        switch resumeAvailability {
        case .available(let s), .sourceModified(let s):
            saved = s
        case .none, .sourceMissing:
            return
        }
        openVideo(url: saved.sourceURL, restoring: saved)
    }

    public func resumeSavedSession(_ saved: SavedSession) {
        openVideo(url: saved.sourceURL, restoring: saved)
    }

    public func dismissResumePrompt() {
        sessionStore.clear()
        resumeAvailability = .none
    }

    public func openVideo(url: URL, restoring savedSession: SavedSession? = nil) {
        guard !hasForegroundExport else {
            showToast("Finish or cancel active operation before opening another file", isError: true)
            return
        }
        if compilation.isActive {
            isCompilationPreviewActive = false
            compilationAutoPlayTask?.cancel()
            compilation.close()
        }
        openVideo(
            url: url,
            restoredEditSession: savedSession?.toEditSession(),
            restoredPlayheadTime: savedSession?.playheadTime.cmTime,
            restoredActiveAudioStreamIndex: nil,
            preserveExportSettings: false,
            projectURL: nil,
            projectCreatedAt: nil,
            warningBanner: nil,
            toastOnLoad: savedSession != nil ? "Resumed session for \(url.lastPathComponent)" : nil
        )
    }

    private func openVideo(
        url: URL,
        restoredEditSession: EditSession?,
        restoredPlayheadTime: CMTime?,
        restoredActiveAudioStreamIndex: Int?,
        preserveExportSettings: Bool,
        projectURL: URL?,
        projectCreatedAt: Date?,
        warningBanner: String?,
        toastOnLoad: String?
    ) {
        guard !hasForegroundExport else {
            showToast("Finish or cancel active operation before switching videos", isError: true)
            return
        }

        let standardized = url.standardizedFileURL
        sessionGeneration += 1
        let generation = sessionGeneration

        probeTask?.cancel()
        keyframeTask?.cancel()
        remuxTask?.cancel()
        coverArtTask?.cancel()
        audioPacketTask?.cancel()
        audioPacketTask = nil
        coverArtImage = nil
        detection.reset()
        split.reset()
        cleanupTempPreview()
        finishInteractiveDragIfNeeded()
        timeline.reset()
        export.resetLastExportedURL()

        auditioningSegmentID = nil
        shouldResumePlaybackAfterScrub = false
        activeAudioStreamIndex = restoredActiveAudioStreamIndex
        isRemuxingPreview = false
        previewMode = .original
        selectedPreviewFileIndex = 0
        isShowingJoinInspector = false
        playbackController.stopJoinLoop()
        playbackController.stopAudition()
        project.reset(
            projectURL: projectURL,
            createdAt: projectCreatedAt,
            warningBanner: warningBanner
        )

        sourceURL = standardized
        session = restoredEditSession
        history.clear()
        mediaInfo = nil
        keyframeIndex = nil
        probeError = nil
        isProbing = true
        isIndexingKeyframes = false

        let restoredTime = restoredPlayheadTime.flatMap { time in
            session.map { time.clamped(to: $0.sourceRange) } ?? time
        }
        playbackController.load(url: standardized, initialTime: restoredTime)

        if let extAudioURL = restoredEditSession?.externalAudioURL {
            export.probeExternalAudio(url: extAudioURL, mediaProbe: mediaProbe) { [weak self] in
                self?.recomputePreviewExportPlan()
                self?.refreshActiveExportPlan()
            }
        } else {
            export.probeExternalAudio(url: nil, mediaProbe: mediaProbe) {}
        }

        probeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let info = try await self.mediaProbe.probe(url: standardized, includeAudioPackets: false)
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }

                self.mediaInfo = info
                self.isProbing = false
                if !preserveExportSettings {
                    self.export.resetSettings(for: info)
                }
                self.scheduleAudioPacketIndexIfNeeded()
                if info.audioStreams.isEmpty {
                    self.activeAudioStreamIndex = nil
                } else if let desiredIdx = restoredActiveAudioStreamIndex,
                          let relativeIdx = info.audioStreams.firstIndex(where: { $0.index == desiredIdx }) {
                    self.activeAudioStreamIndex = desiredIdx
                    self.playbackController.selectPreviewAudioTrack(at: relativeIdx)
                } else {
                    let trackIdx = min(max(0, self.playbackController.selectedPreviewAudioIndex), info.audioStreams.count - 1)
                    self.activeAudioStreamIndex = info.audioStreams[trackIdx].index
                }

                let effectiveDuration = info.duration > .zero ? info.duration : self.playbackController.duration
                if effectiveDuration > .zero {
                    self.session = self.session?.withSourceDuration(effectiveDuration)
                        ?? EditSession(sourceURL: standardized, duration: effectiveDuration)
                }
                if let toastOnLoad {
                    self.showToast(toastOnLoad)
                }

                let playhead = self.currentTime
                let clampedPlayhead = self.session.map { playhead.clamped(to: $0.sourceRange) } ?? playhead
                self.playbackController.updateSubtitleOptions(
                    mediaInfo: info,
                    externalSubtitleURL: self.session?.externalSubtitleURL
                )

                if info.isAudioOnly {
                    if let picStream = info.attachedPictureStream {
                        self.scheduleCoverArtExtraction(url: standardized, streamIndex: picStream.index, generation: generation)
                    }
                    if !info.isAVPlayerNativelyPlayable {
                        let ok = await self.playbackController.loadContinuousFFmpeg(
                            mediaInfo: info,
                            initialTime: clampedPlayhead,
                            audioStreamIndex: self.activeAudioStreamIndex
                        )
                        guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                        if !ok {
                            if case .failed(let reason) = self.playbackController.status {
                                self.showToast(reason, isError: true)
                            }
                            self.playbackController.configurePreviewOnly(
                                duration: effectiveDuration,
                                nominalFPS: 20,
                                initialTime: clampedPlayhead
                            )
                        }
                    } else if playhead != clampedPlayhead {
                        self.playbackController.seek(to: clampedPlayhead)
                    }
                } else if !info.isAVPlayerNativelyPlayable {
                    self.timeline.scheduleThumbnails(for: standardized, duration: effectiveDuration)
                    switch self.settings.nonNativePlaybackPreference {
                    case .continuousEngine:
                        let ok = await self.playbackController.loadContinuousFFmpeg(
                            mediaInfo: info,
                            initialTime: clampedPlayhead,
                            audioStreamIndex: self.activeAudioStreamIndex
                        )
                        guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                        if !ok {
                            if case .failed(let reason) = self.playbackController.status {
                                self.showToast(reason, isError: true)
                            }
                            self.playbackController.configurePreviewOnly(
                                duration: effectiveDuration,
                                nominalFPS: info.primaryVideo?.nominalFPS,
                                initialTime: clampedPlayhead
                            )
                            if PreviewRemuxer.canRemuxForNativePreview(info) {
                                self.startPreviewRemux(for: info, generation: generation)
                            }
                        }
                    case .temporaryMOVRemux:
                        self.playbackController.configurePreviewOnly(
                            duration: effectiveDuration,
                            nominalFPS: info.primaryVideo?.nominalFPS,
                            initialTime: clampedPlayhead
                        )
                        if PreviewRemuxer.canRemuxForNativePreview(info) {
                            self.startPreviewRemux(for: info, generation: generation)
                        }
                    case .framePreviewOnly:
                        self.playbackController.configurePreviewOnly(
                            duration: effectiveDuration,
                            nominalFPS: info.primaryVideo?.nominalFPS,
                            initialTime: clampedPlayhead
                        )
                    }
                } else {
                    self.timeline.scheduleThumbnails(for: standardized, duration: effectiveDuration)
                    if playhead != clampedPlayhead {
                        self.playbackController.seek(to: clampedPlayhead)
                    }
                }

                self.scheduleWaveformIfNeeded()
                self.recomputePreviewExportPlan()
                self.persistCurrentSession()
                self.startKeyframeIndexing(url: standardized, mediaInfo: info, generation: generation)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.isProbing = false
                self.probeError = error.localizedDescription
                self.showToast("Probe failed: \(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: - .fastcut Projects

    public func saveProject() {
        if compilation.isActive {
            if let url = currentProjectURL {
                do {
                    try saveProject(to: url)
                } catch {
                    showToast("Failed to save project: \(error.localizedDescription)", isError: true)
                }
            } else {
                saveProjectAs()
            }
            return
        }
        guard session != nil else {
            showToast("Open a video first", isError: true)
            return
        }
        if let url = currentProjectURL {
            do {
                try saveProject(to: url)
            } catch {
                showToast("Failed to save project: \(error.localizedDescription)", isError: true)
            }
        } else {
            saveProjectAs()
        }
    }

    public func saveProjectAs() {
        if compilation.isActive {
            syncCurrentClipToCompilation()
            guard let targetURL = project.pickSaveCompilationProjectURL(
                folderURL: compilation.sourceFolderURL,
                firstClipURL: compilation.clips.first?.url
            ) else { return }
            do {
                try saveProject(to: targetURL)
            } catch {
                showToast("Failed to save project: \(error.localizedDescription)", isError: true)
            }
            return
        }
        guard let session else {
            showToast("Open a video first", isError: true)
            return
        }
        guard let targetURL = project.pickSaveProjectURL(session: session) else { return }
        do {
            try saveProject(to: targetURL)
        } catch {
            showToast("Failed to save project: \(error.localizedDescription)", isError: true)
        }
    }

    public func saveProject(to url: URL) throws {
        ensureSessionReadyFromPlaybackIfNeeded()
        if compilation.isActive {
            syncCurrentClipToCompilation()
            let savedURL = try project.saveCompilationProject(
                clips: compilation.clips,
                activeClipID: compilation.activeClipID,
                sourceFolderURL: compilation.sourceFolderURL,
                sortMode: compilation.sortMode,
                exportMode: compilation.exportMode,
                chapterMode: compilation.chapterMode,
                outputContainer: compilation.outputContainer,
                normalization: compilation.normalization,
                to: url
            )
            showToast("Saved compilation: \(savedURL.lastPathComponent)")
            return
        }
        guard let session else {
            throw FastCutProjectError.invalidData("No active session to save.")
        }
        let savedURL = try project.saveProject(
            session: session,
            playheadTime: currentTime,
            activeAudioStreamIndex: activeAudioStreamIndex,
            exportOperation: export.operation,
            exportMode: export.mode,
            outputContainer: export.selectedOutputContainer,
            segmentFilenameTemplateOverride: export.segmentFilenameTemplateOverride,
            audioConversion: export.mode == .audioConvert ? export.audioConversion : nil,
            to: url
        )
        showToast("Saved project: \(savedURL.lastPathComponent)")
    }

    public func openProjectPicker() {
        guard !hasForegroundExport else {
            showToast("Finish or cancel active export before opening a project", isError: true)
            return
        }
        guard let url = project.pickOpenProjectURL() else { return }
        _ = openProject(url: url)
    }

    @discardableResult
    public func openProject(
        url: URL,
        relinkSource: ((String) -> URL?)? = nil,
        relinkExternalAudio: ((String) -> URL?)? = nil,
        relinkExternalSubtitle: ((String) -> URL?)? = nil
    ) -> Bool {
        guard !hasForegroundExport else {
            showToast("Finish or cancel active operation before opening a project", isError: true)
            return false
        }

        guard let outcome = project.loadProject(
            url: url,
            supportedVideoExtensions: Array(Self.supportedMediaExtensions),
            relinkSource: relinkSource,
            relinkExternalAudio: relinkExternalAudio,
            relinkExternalSubtitle: relinkExternalSubtitle,
            onErrorToast: { [weak self] msg in self?.showToast(msg, isError: true) }
        ) else {
            return false
        }

        if let compOutcome = outcome.loadedCompilation {
            isCompilationPreviewActive = false
            compilationAutoPlayTask?.cancel()
            if let activeID = compilation.restoreFromProject(
                clips: compOutcome.clips,
                activeClipIndex: compOutcome.activeClipIndex,
                folderURL: compOutcome.folderURL,
                sortMode: compOutcome.sortMode,
                exportMode: compOutcome.exportMode,
                chapterMode: compOutcome.chapterMode,
                outputContainer: compOutcome.outputContainer,
                normalization: compOutcome.normalization
            ) {
                loadCompilationClip(
                    id: activeID,
                    projectURL: outcome.projectURL,
                    projectCreatedAt: outcome.createdAt,
                    warningBanner: outcome.warningBanner,
                    toastOnLoad: outcome.toastMessage,
                    autoPlayFromFirstSegment: false
                )
            }
            return true
        }

        if compilation.isActive {
            compilation.close()
        }
        isCompilationPreviewActive = false
        compilationAutoPlayTask?.cancel()

        export.operation = outcome.operation
        export.mode = outcome.mode
        if let container = outcome.outputContainer {
            export.selectedOutputContainer = container
        }
        if let audioConv = outcome.audioConversion {
            export.audioConversion = audioConv
        }
        export.segmentFilenameTemplateOverride = outcome.segmentFilenameTemplateOverride

        openVideo(
            url: outcome.sourceURL,
            restoredEditSession: outcome.restoredSession,
            restoredPlayheadTime: outcome.playheadTime,
            restoredActiveAudioStreamIndex: outcome.activeAudioStreamIndex,
            preserveExportSettings: true,
            projectURL: outcome.projectURL,
            projectCreatedAt: outcome.createdAt,
            warningBanner: outcome.warningBanner,
            toastOnLoad: outcome.toastMessage
        )
        return true
    }

    private func startPreviewRemux(for info: MediaInfo, generation: Int) {
        remuxTask?.cancel()
        isRemuxingPreview = true
        remuxTask = Task { [weak self] in
            guard let self else { return }
            do {
                let previewURL = try await self.previewRemuxer.createPreviewMOV(for: info)
                guard !Task.isCancelled, self.sessionGeneration == generation else {
                    try? FileManager.default.removeItem(at: previewURL)
                    return
                }
                self.cleanupTempPreview()
                self.tempPreviewURL = previewURL
                self.isRemuxingPreview = false
                let resumeAt = self.currentTime
                self.playbackController.load(url: previewURL, initialTime: resumeAt)
            } catch {
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.isRemuxingPreview = false
                self.showToast("Preview remux failed: \(error.localizedDescription)", isError: true)
            }
        }
    }

    private func startKeyframeIndexing(url: URL, mediaInfo: MediaInfo, generation: Int) {
        guard mediaInfo.primaryVideo != nil else { return }
        isIndexingKeyframes = true
        keyframeTask = Task { [weak self] in
            guard let self else { return }
            do {
                if let diskCache = self.diskCache,
                   let cached = await diskCache.loadKeyframeIndex(for: url, mediaInfo: mediaInfo) {
                    guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                    self.keyframeIndex = cached
                    self.isIndexingKeyframes = false
                    if self.export.isShowingSheet {
                        self.refreshActiveExportPlan()
                    }
                    return
                }

                let index = try await KeyframeIndex.build(for: url, mediaInfo: mediaInfo)
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                if let diskCache = self.diskCache {
                    await diskCache.storeKeyframeIndex(index, for: url, mediaInfo: mediaInfo)
                }
                self.keyframeIndex = index
                self.isIndexingKeyframes = false
                if self.export.isShowingSheet {
                    self.refreshActiveExportPlan()
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.isIndexingKeyframes = false
                self.showToast("Keyframe scan failed: \(error.localizedDescription)", isError: true)
            }
        }
    }

    private func scheduleCoverArtExtraction(url: URL, streamIndex: Int, generation: Int) {
        coverArtTask?.cancel()
        coverArtTask = Task { [weak self] in
            guard let self, let ffmpeg = ToolLocator.locate("ffmpeg") else { return }
            let runner = ProcessRunner()
            do {
                let output = try await runner.run(
                    executableURL: ffmpeg,
                    arguments: [
                        "-nostdin", "-hide_banner", "-v", "error",
                        "-i", url.path,
                        "-map", "0:\(streamIndex)",
                        "-frames:v", "1",
                        "-f", "image2pipe",
                        "-vcodec", "png",
                        "pipe:1"
                    ],
                    timeout: 60
                )
                guard !Task.isCancelled, self.sessionGeneration == generation,
                      let image = NSImage(data: output.stdout) else { return }
                self.coverArtImage = image
            } catch {
                // Non-fatal: placeholder art remains displayed.
            }
        }
    }

    private func scheduleAudioPacketIndexIfNeeded() {
        guard audioPacketTask == nil, let info = mediaInfo, info.audioPacketIndex == nil,
              export.mode != .audioConvert,
              info.isAudioOnly || export.operation == .extractAudio,
              info.audioStreams.contains(where: { !$0.supportsLosslessSampleTrimming }) else { return }
        let generation = sessionGeneration
        audioPacketTask = Task { [weak self] in
            guard let self else { return }
            do {
                let index = try await self.mediaProbe.audioPacketIndex(for: info)
                guard !Task.isCancelled, self.sessionGeneration == generation, var updated = self.mediaInfo else { return }
                updated.applyAudioPacketIndex(index)
                self.mediaInfo = updated
                if self.detection.pendingDetectionResult?.kind == .silence {
                    self.recomputeSilenceSavings()
                }
                if self.export.isShowingSheet {
                    self.refreshActiveExportPlan()
                }
            } catch {
                // The planner reports an estimated duration until packet data is available.
                // The exporter independently verifies boundaries before writing.
            }
        }
    }

    public func scheduleWaveformIfNeeded() {
        guard let url = sourceURL,
              let info = mediaInfo,
              (settings.showWaveform || info.isAudioOnly),
              let streamIndex = resolvedActiveAudioStreamIndex(in: info) else {
            timeline.clearWaveform()
            return
        }
        let dur = duration > .zero ? duration : info.duration
        timeline.scheduleWaveform(for: url, audioStreamIndex: streamIndex, duration: dur)
    }

    private func resolvedActiveAudioStreamIndex(in info: MediaInfo) -> Int? {
        guard !info.audioStreams.isEmpty else { return nil }
        if let activeAudioStreamIndex,
           info.audioStreams.contains(where: { $0.index == activeAudioStreamIndex }) {
            return activeAudioStreamIndex
        }
        let trackIdx = min(max(0, playbackController.selectedPreviewAudioIndex), info.audioStreams.count - 1)
        return info.audioStreams[trackIdx].index
    }

    public func toggleShowWaveform() {
        settings.showWaveform.toggle()
        scheduleWaveformIfNeeded()
    }

    // MARK: - Transport, Audio & Zoom

    public func beginScrub(resumeIfPlaying: Bool = true) {
        shouldResumePlaybackAfterScrub = resumeIfPlaying && playbackController.isPlaying && !playbackController.isPreviewOnly
        playbackController.pause()
    }

    public func scrub(to time: CMTime, coalescing: Bool = false) {
        playbackController.pause()
        playbackController.seek(to: time, exact: true, coalescing: coalescing)
        if let matched = session?.segmentContaining(time) {
            selectedSegmentID = matched.id
        }
    }

    public func finishScrub() {
        playbackController.finishPendingScrub()
        let shouldResume = shouldResumePlaybackAfterScrub
        shouldResumePlaybackAfterScrub = false
        if shouldResume {
            let atEnd = duration.isValidNumeric && duration > .zero
                && CMTimeCompare(currentTime, CMTimeSubtract(duration, CMTime(value: 50, timescale: 1000))) >= 0
            if !atEnd {
                playbackController.play()
            }
        }
    }

    public func setPreviewMode(_ mode: PlaybackPreviewMode) {
        if mode != .original && playbackController.isPreviewOnly {
            showToast("Continuous \(mode.displayName) playback requires native playback; use Join Inspector for frame checks", isError: false)
        }
        previewMode = mode
        if mode != .original, let firstStart = activePreviewProgram?.items.first?.sourceRange.start {
            if activePreviewProgram?.itemIndex(containingSourceTime: currentTime, preferredIndex: nil) == nil {
                playbackController.seek(to: firstStart, exact: true)
            }
        }
    }

    public func selectPreviewFile(at index: Int) {
        guard let count = previewExportPlan?.plannedSegments.count, count > 0 else {
            selectedPreviewFileIndex = 0
            return
        }
        let clamped = min(max(0, index), count - 1)
        selectedPreviewFileIndex = clamped
        if previewMode == .exportPreview,
           let item = activePreviewProgram?.items.first {
            playbackController.pause()
            playbackController.seek(to: item.sourceRange.start, exact: true)
        }
    }

    public func openJoinInspector() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard session != nil else { return }
        playbackController.pause()
        playbackController.stopJoinLoop()
        isShowingJoinInspector = true
    }

    public func toggleSkipRemovedDuringPlayback() {
        guard !playbackController.isPreviewOnly else {
            showToast("Skip Cuts requires native playback (MP4/MOV)", isError: true)
            return
        }
        let nextMode: PlaybackPreviewMode = (previewMode == .edited) ? .original : .edited
        setPreviewMode(nextMode)
        showToast(nextMode == .edited ? "Preview: Edited" : "Preview: Original")
    }

    public func toggleMute() {
        playbackController.toggleMute()
        showToast(playbackController.isMuted ? "Muted" : "Unmuted")
    }

    public func toggleSnapToKeyframes() {
        snapToKeyframes.toggle()
        showToast(snapToKeyframes ? "Snap to Keyframes: On" : "Snap to Keyframes: Off")
    }

    public func increasePlaybackRate() {
        playbackController.increasePlaybackRate()
        showToast(String(format: "Speed: %g×", playbackController.playbackRate))
    }

    public func decreasePlaybackRate() {
        playbackController.decreasePlaybackRate()
        showToast(String(format: "Speed: %g×", playbackController.playbackRate))
    }

    public func setPlaybackRate(_ rate: Float) {
        playbackController.setPlaybackRate(rate)
        showToast(String(format: "Speed: %g×", playbackController.playbackRate))
    }

    public func selectPreviewAudioTrack(at index: Int) {
        if let streams = mediaInfo?.audioStreams, !streams.isEmpty {
            let clamped = min(max(0, index), streams.count - 1)
            selectAudioStream(streamIndex: streams[clamped].index)
            return
        }
        playbackController.selectPreviewAudioTrack(at: index)
        scheduleWaveformIfNeeded()
    }

    public func selectAudioStream(streamIndex: Int) {
        guard let streams = mediaInfo?.audioStreams,
              let relativeIndex = streams.firstIndex(where: { $0.index == streamIndex }) else {
            return
        }
        let changed = activeAudioStreamIndex != streamIndex
        activeAudioStreamIndex = streamIndex
        if !playbackController.isPreviewOnly {
            playbackController.selectPreviewAudioTrack(at: relativeIndex, streamIndex: streamIndex)
        }
        if changed {
            invalidateStaleSilenceDetection(forNewStreamIndex: streamIndex)
            scheduleWaveformIfNeeded()
        }
    }

    private func invalidateStaleSilenceDetection(forNewStreamIndex streamIndex: Int?) {
        detection.invalidateStaleSilenceDetection(forNewStreamIndex: streamIndex)
    }

    public func focusTimecodeJump() {
        guard session != nil else { return }
        playbackController.pause()
        timecodeJumpText = TimeFormatting.formatTimecode(currentTime)
        isTimecodeJumpFocused = true
    }

    @discardableResult
    public func jumpToTimecode(_ text: String) -> Bool {
        guard let target = TimeFormatting.parseTimecode(text) else {
            showToast("Invalid timecode (use HH:MM:SS.mmm or MM:SS)", isError: true)
            return false
        }
        let range = session?.sourceRange ?? CMTimeRange(start: .zero, duration: duration)
        let resolved = CMTimeAdd(range.start, target).clamped(to: range)
        playbackController.pause()
        playbackController.seek(to: resolved, exact: true)
        isTimecodeJumpFocused = false
        return true
    }

    public func jumpToPreviousKeyframe() {
        guard let keyframeIndex else {
            playbackController.jumpSeconds(-2.0)
            return
        }
        playbackController.pause()
        if let point = keyframeIndex.previous(before: currentTime) {
            playbackController.seek(to: point.pts, exact: true)
        } else {
            playbackController.jumpToStart()
        }
    }

    public func jumpToNextKeyframe() {
        guard let keyframeIndex else {
            playbackController.jumpSeconds(2.0)
            return
        }
        playbackController.pause()
        if let point = keyframeIndex.next(after: currentTime) {
            playbackController.seek(to: point.pts, exact: true)
        } else {
            playbackController.jumpToEnd()
        }
    }

    public func snappedTimeIfEnabled(_ time: CMTime, forceSnap: Bool = false) -> CMTime {
        guard (snapToKeyframes || forceSnap), let keyframeIndex, !keyframeIndex.isEmpty else {
            return time
        }
        let before = keyframeIndex.nearestAtOrBefore(time)
        let after = keyframeIndex.nearestAtOrAfter(time)
        switch (before, after) {
        case (let b?, let a?):
            let dB = abs(CMTimeSubtract(time, b.pts).seconds)
            let dA = abs(CMTimeSubtract(a.pts, time).seconds)
            return dB <= dA ? b.pts : a.pts
        case (let b?, nil):
            return b.pts
        case (nil, let a?):
            return a.pts
        case (nil, nil):
            return time
        }
    }

    public func zoomIn() {
        timeline.zoomIn(
            url: sourceURL,
            duration: duration,
            audioStreamIndex: mediaInfo.flatMap { resolvedActiveAudioStreamIndex(in: $0) },
            isNativelyPlayable: mediaInfo?.isAVPlayerNativelyPlayable != false
        )
    }

    public func zoomOut() {
        timeline.zoomOut(
            url: sourceURL,
            duration: duration,
            audioStreamIndex: mediaInfo.flatMap { resolvedActiveAudioStreamIndex(in: $0) },
            isNativelyPlayable: mediaInfo?.isAVPlayerNativelyPlayable != false
        )
    }

    public func resetZoom() {
        timeline.resetZoom(
            url: sourceURL,
            duration: duration,
            audioStreamIndex: mediaInfo.flatMap { resolvedActiveAudioStreamIndex(in: $0) },
            isNativelyPlayable: mediaInfo?.isAVPlayerNativelyPlayable != false
        )
    }

    public func setTimelineZoom(_ newZoom: Double) {
        timeline.setZoom(
            newZoom,
            url: sourceURL,
            duration: duration,
            audioStreamIndex: mediaInfo.flatMap { resolvedActiveAudioStreamIndex(in: $0) },
            isNativelyPlayable: mediaInfo?.isAVPlayerNativelyPlayable != false
        )
    }

    public func updateTimelineViewport(scrollOffsetX: CGFloat, viewportWidth: CGFloat, trackWidth: CGFloat) {
        let totalDur = duration
        guard totalDur.isValidNumeric, totalDur.seconds > 0, trackWidth > 0 else { return }
        let startFrac = max(0.0, min(1.0, Double(scrollOffsetX / trackWidth)))
        let visFrac = max(0.001, min(1.0 - startFrac, Double(viewportWidth / trackWidth)))
        let startOffset = session?.sourceRange.start ?? .zero
        let visStart = CMTimeAdd(startOffset, CMTime(seconds: startFrac * totalDur.seconds, preferredTimescale: 60_000))
        let visDur = CMTime(seconds: visFrac * totalDur.seconds, preferredTimescale: 60_000)
        timeline.updateViewport(
            visibleRange: CMTimeRange(start: visStart, duration: visDur),
            viewportWidth: viewportWidth,
            url: sourceURL,
            duration: totalDur,
            audioStreamIndex: mediaInfo.flatMap { resolvedActiveAudioStreamIndex(in: $0) },
            scrollOffsetX: scrollOffsetX
        )
    }

    // MARK: - Editing Decisions

    public func selectRange(from start: CMTime, to end: CMTime) {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session, start.isValidNumeric, end.isValidNumeric, start != end else { return }
        currentSession.setMarkA(min(start, end))
        currentSession.setMarkB(max(start, end))
        session = currentSession
        persistCurrentSession()
    }

    public func setMarkA() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let target = snappedTimeIfEnabled(currentTime.clamped(to: currentSession.sourceRange))
        currentSession.setMarkA(target)
        session = currentSession
        persistCurrentSession()
        showToast("Mark A: \(TimeFormatting.formatTimecode(target))")
    }

    public func setMarkB() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let target = snappedTimeIfEnabled(currentTime.clamped(to: currentSession.sourceRange))
        currentSession.setMarkB(target)
        session = currentSession
        persistCurrentSession()
        showToast("Mark B: \(TimeFormatting.formatTimecode(target))")
    }

    public func setMarkAInteractive(_ time: CMTime) {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        currentSession.setMarkA(time.clamped(to: currentSession.sourceRange))
        session = currentSession
    }

    public func setMarkBInteractive(_ time: CMTime) {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        currentSession.setMarkB(time.clamped(to: currentSession.sourceRange))
        session = currentSession
    }

    public func clearSelection() {
        guard var currentSession = session,
              currentSession.markA != nil || currentSession.markB != nil else { return }
        currentSession.clearSelection()
        session = currentSession
        persistCurrentSession()
        showToast("Cleared A/B selection")
    }

    public func trimStartToPlayhead() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let target = snappedTimeIfEnabled(currentTime.clamped(to: currentSession.sourceRange))
        guard currentSession.trimStart(to: target) else {
            showToast("Move playhead right of start to trim start", isError: true)
            return
        }
        commitEdit(currentSession, action: "Trim start", pausePlayback: true)
        showToast("Trimmed start to \(TimeFormatting.formatTimecode(target))")
    }

    public func trimEndToPlayhead() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let target = snappedTimeIfEnabled(currentTime.clamped(to: currentSession.sourceRange))
        guard currentSession.trimEnd(to: target) else {
            showToast("Move playhead left of end to trim end", isError: true)
            return
        }
        commitEdit(currentSession, action: "Trim end", pausePlayback: true)
        showToast("Trimmed end at \(TimeFormatting.formatTimecode(target))")
    }

    public func splitAtPlayhead() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let target = snappedTimeIfEnabled(currentTime.clamped(to: currentSession.sourceRange))
        guard currentSession.split(at: target) else {
            showToast("Place playhead inside a kept segment to split", isError: true)
            return
        }
        commitEdit(currentSession, action: "Split segment", pausePlayback: true)
        showToast("Split at \(TimeFormatting.formatTimecode(target))")
    }

    public func toggleSegmentAtPlayhead() {
        toggleSegment(at: currentTime)
    }

    public func toggleSegment(at time: CMTime) {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        guard currentSession.toggleSegment(at: time) else { return }
        commitEdit(currentSession, action: "Toggle segment", pausePlayback: true)
    }

    public func invertSelection() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        guard currentSession.invertSelection() else {
            showToast("Nothing to invert", isError: true)
            return
        }
        commitEdit(currentSession, action: "Invert selection", pausePlayback: true)
        showToast("Inverted kept/removed ranges")
    }

    public func removeSegment(id: UUID) {
        guard var currentSession = session else { return }
        guard currentSession.removeSegment(id: id) else { return }
        commitEdit(currentSession, action: "Remove segment")
        refreshActiveExportPlan()
    }

    public func setSegmentLabel(_ label: String?, for id: UUID) {
        guard var currentSession = session else { return }
        guard currentSession.setSegmentLabel(label, for: id) else { return }
        commitEdit(currentSession, action: "Rename segment")
        refreshActiveExportPlan()
    }

    public func updateSegmentRangeInteractive(id: UUID, start: CMTime, end: CMTime) {
        guard var currentSession = session else { return }
        guard currentSession.updateSegmentRange(id: id, start: start, end: end) else { return }
        session = currentSession
    }

    public func commitInteractiveEdit(previousSession: EditSession, actionDescription: String) {
        guard let currentSession = session, currentSession != previousSession else { return }
        history.record(previousSession: previousSession, actionDescription: actionDescription)
        persistCurrentSession()
        refreshActiveExportPlan()
    }

    public func finishInteractiveDragIfNeeded() {
        guard let mode = timeline.activeDragMode else {
            timeline.dragStartSession = nil
            return
        }
        let prev = timeline.dragStartSession
        timeline.activeDragMode = nil
        timeline.dragStartSession = nil
        finishScrub()
        guard let prev else { return }
        switch mode {
        case .markA, .markB:
            persistCurrentSession()
        case .segmentStart, .segmentEnd:
            commitInteractiveEdit(previousSession: prev, actionDescription: "Trim boundary")
        case .scrub:
            break
        }
    }

    public func moveSegmentOrder(id: UUID, by delta: Int) {
        guard var currentSession = session else { return }
        guard currentSession.moveSegmentOrder(id: id, by: delta) else { return }
        commitEdit(currentSession, action: "Reorder segments")
        refreshActiveExportPlan()
    }

    public func rotateClockwise() {
        guard mediaInfo?.isAudioOnly != true else {
            showToast("Rotation is only available for video files")
            return
        }
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        currentSession.rotateClockwise()
        commitEdit(currentSession, action: "Rotate 90° CW")
        refreshActiveExportPlan()
        showToast("Lossless Rotation: \(currentSession.rotationDeltaDegrees)°")
    }

    public func rotateCounterClockwise() {
        guard mediaInfo?.isAudioOnly != true else {
            showToast("Rotation is only available for video files")
            return
        }
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        currentSession.rotateCounterClockwise()
        commitEdit(currentSession, action: "Rotate 90° CCW")
        refreshActiveExportPlan()
        showToast("Lossless Rotation: \(currentSession.rotationDeltaDegrees)°")
    }

    public func setRotationDelta(_ degrees: Int) {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let normalized = EditSession.normalizeRotation(degrees)
        guard currentSession.rotationDeltaDegrees != normalized else { return }
        currentSession.rotationDeltaDegrees = normalized
        commitEdit(currentSession, action: "Change rotation")
        refreshActiveExportPlan()
    }

    public func setStripMetadata(_ strip: Bool) {
        guard var currentSession = session, currentSession.stripMetadata != strip else { return }
        currentSession.stripMetadata = strip
        commitEdit(currentSession, action: strip ? "Strip metadata" : "Keep metadata")
        refreshActiveExportPlan()
    }

    public func chooseExternalAudio() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.audio, .mpeg4Audio, .mp3, .wav, .aiff]
        for ext in ["m4a", "opus", "flac", "ac3", "eac3", "mka", "aac"] {
            if let ut = UTType(filenameExtension: ext) { types.append(ut) }
        }
        panel.allowedContentTypes = types
        panel.message = "Select an audio file to mux losslessly"
        panel.prompt = "Choose Audio"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setExternalAudio(url: url)
    }

    public func setExternalAudio(url: URL?) {
        guard var currentSession = session else { return }
        let standardized = url?.standardizedFileURL
        guard currentSession.externalAudioURL != standardized else { return }
        currentSession.externalAudioURL = standardized
        if standardized == nil {
            currentSession.replaceSourceAudioWithExternal = false
        }
        commitEdit(currentSession, action: standardized == nil ? "Remove external audio" : "Attach external audio")
        export.probeExternalAudio(url: standardized, mediaProbe: mediaProbe) { [weak self] in
            self?.recomputePreviewExportPlan()
            self?.refreshActiveExportPlan()
        }
    }

    public func setReplaceSourceAudioWithExternal(_ replace: Bool) {
        guard var currentSession = session, currentSession.replaceSourceAudioWithExternal != replace else { return }
        currentSession.replaceSourceAudioWithExternal = replace
        commitEdit(currentSession, action: replace ? "Replace source audio" : "Mix external audio")
        refreshActiveExportPlan()
    }

    public func chooseExternalSubtitle() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.plainText]
        for ext in ["srt", "vtt", "ass", "ssa"] {
            if let ut = UTType(filenameExtension: ext) { types.append(ut) }
        }
        panel.allowedContentTypes = types
        panel.message = "Select an external subtitle file (.srt, .vtt, .ass, .ssa)"
        panel.prompt = "Choose Subtitles"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setExternalSubtitle(url: url)
    }

    public func setExternalSubtitle(url: URL?) {
        guard var currentSession = session else { return }
        let standardized = url?.standardizedFileURL
        guard currentSession.externalSubtitleURL != standardized else { return }
        currentSession.externalSubtitleURL = standardized
        playbackController.updateSubtitleOptions(mediaInfo: mediaInfo, externalSubtitleURL: currentSession.externalSubtitleURL)
        commitEdit(currentSession, action: standardized == nil ? "Remove external subtitles" : "Attach external subtitles")
        refreshActiveExportPlan()
    }

    public func removeSelection() {
        guard var currentSession = session,
              let selection = currentSession.selection else {
            showToast("Set both A and B markers first", isError: true)
            return
        }
        let durText = TimeFormatting.formatTimecode(selection.duration)
        guard currentSession.removeSelection() else {
            showToast("That range is already removed", isError: true)
            return
        }
        commitEdit(currentSession, action: "Remove \(durText)", pausePlayback: true)
        showToast("Removed \(durText)")
    }

    public func keepSelection() {
        guard var currentSession = session, currentSession.selection != nil else {
            showToast("Select a range with A/B or Shift-drag", isError: true)
            return
        }
        let previous = currentSession
        let isAdding = previous.hasEdits && !previous.segments.isEmpty
        let changed = currentSession.keepSelection()
        if changed {
            history.record(previousSession: previous, actionDescription: isAdding ? "Add segment" : "Keep segment")
            playbackController.pause()
        }
        session = currentSession
        persistCurrentSession()
        showToast(changed ? (isAdding ? "Added segment" : "Kept segment") : "That range is already kept")
    }

    public func keepOnlySelection() {
        guard var currentSession = session,
              let selection = currentSession.selection else {
            showToast("Set both A and B markers first", isError: true)
            return
        }
        let durText = TimeFormatting.formatTimecode(selection.duration)
        guard currentSession.keepOnlySelection() else { return }
        guard !currentSession.segments.isEmpty else {
            showToast("Use Keep / Add Segment for this range", isError: true)
            return
        }
        commitEdit(currentSession, action: "Keep only \(durText)", pausePlayback: true)
        showToast("Kept \(durText)")
    }

    public func resetEdits() {
        guard var currentSession = session, currentSession.hasEdits else { return }
        guard currentSession.resetEdits() else { return }
        commitEdit(currentSession, action: "Reset edits")
        showToast("Reset all cuts")
    }

    public func undo() {
        guard var currentSession = session,
              let desc = history.undo(currentSession: &currentSession) else { return }
        session = currentSession
        persistCurrentSession()
        refreshActiveExportPlan()
        showToast("Undo: \(desc)")
    }

    public func redo() {
        guard var currentSession = session,
              let desc = history.redo(currentSession: &currentSession) else { return }
        session = currentSession
        persistCurrentSession()
        refreshActiveExportPlan()
        showToast("Redo: \(desc)")
    }

    public func toggleAudioStream(_ streamIndex: Int) {
        guard var currentSession = session, let mediaInfo else { return }
        var selected = currentSession.selectedAudioStreamIndices
            ?? Set(mediaInfo.audioStreams.map(\.index))
        if selected.contains(streamIndex) {
            selected.remove(streamIndex)
        } else {
            selected.insert(streamIndex)
        }
        currentSession.selectedAudioStreamIndices = selected
        commitEdit(currentSession, action: "Toggle audio track")
        refreshActiveExportPlan()
    }

    public func setIncludeCompatibleSubtitles(_ include: Bool) {
        guard var currentSession = session, currentSession.includeCompatibleSubtitles != include else { return }
        currentSession.includeCompatibleSubtitles = include
        commitEdit(currentSession, action: include ? "Include subtitles" : "Omit subtitles")
        refreshActiveExportPlan()
    }

    private func commitEdit(_ editedSession: EditSession, action: String, pausePlayback: Bool = false) {
        guard let previous = session else { return }
        history.record(previousSession: previous, actionDescription: action)
        if pausePlayback {
            playbackController.pause()
        }
        session = editedSession
        persistCurrentSession()
    }

    // MARK: - Detection, Splitting, Snapshots & Cut Lists

    public func runDetection(
        kind: DetectionKind,
        noiseDB: Double = -35.0,
        minDuration: Double = 0.8,
        pixelThreshold: Double = 0.10,
        sceneThreshold: Double = 12.0
    ) {
        guard let url = sourceURL else { return }
        let mediaDuration = duration
        let generation = sessionGeneration
        let targetAudioStreamIndex: Int? = (kind == .silence)
            ? (mediaInfo.flatMap { resolvedActiveAudioStreamIndex(in: $0) } ?? activeAudioStreamIndex)
            : nil

        detection.runDetection(
            url: url,
            duration: mediaDuration,
            kind: kind,
            audioStreamIndex: targetAudioStreamIndex,
            noiseDB: noiseDB,
            minDuration: minDuration,
            pixelThreshold: pixelThreshold,
            sceneThreshold: sceneThreshold,
            isSameContext: { [weak self] in self?.sessionGeneration == generation },
            currentActiveAudioStreamIndex: { [weak self] in self?.activeAudioStreamIndex },
            onSilenceBuilt: { [weak self] in self?.rebuildSilenceHitsAndSavings() }
        )
    }

    public func cancelDetection() {
        detection.cancelTaskOnly()
    }

    public func clearDetection() {
        playbackController.stopAudition()
        detection.clearDetection()
    }

    public func updateSilenceParameters(_ params: SilenceRemovalParameters) {
        detection.silenceParameters = params
        rebuildSilenceHitsAndSavings()
    }

    public func setSilenceHitSelected(id: UUID, selected: Bool) {
        detection.setHitSelected(id: id, selected: selected)
        recomputeSilenceSavings()
    }

    public func setAllSilenceHitsSelected(_ selected: Bool) {
        detection.setAllHitsSelected(selected)
        recomputeSilenceSavings()
    }

    public func auditionSilenceHit(id: UUID) {
        guard let sourceRange = session?.sourceRange else { return }
        if detection.auditioningHitID == id && playbackController.isPlaying {
            playbackController.stopAudition()
            detection.auditioningHitID = nil
            return
        }
        guard let range = detection.auditionRange(forHitID: id, in: sourceRange) else { return }
        auditioningSegmentID = nil
        detection.auditioningHitID = id
        playbackController.startAudition(range: range)
    }

    public func applySelectedSilenceRemoval() {
        guard var currentSession = session,
              let result = detection.pendingDetectionResult,
              result.kind == .silence else { return }
        if let detectedIdx = result.audioStreamIndex, detectedIdx != activeAudioStreamIndex {
            detection.clearPendingResult()
            showToast("Audio track changed — please re-run silence detection", isError: true)
            return
        }
        let selected = detection.silenceHits.filter(\.isSelected)
        guard !selected.isEmpty else {
            showToast("Select at least one silence interval to remove", isError: true)
            return
        }
        playbackController.stopAudition()
        detection.auditioningHitID = nil
        let previous = currentSession
        var anyChanged = false
        for hit in selected {
            if currentSession.removeRange(hit.cutRange) {
                anyChanged = true
            }
        }
        guard anyChanged else {
            showToast("Selected silence intervals are already removed", isError: true)
            return
        }
        history.record(previousSession: previous, actionDescription: "Remove \(selected.count) silence(s)")
        session = currentSession
        detection.markAppliedAndDismiss()
        persistCurrentSession()
        showToast("Removed \(selected.count) silence section(s)")
    }

    private func rebuildSilenceHitsAndSavings() {
        detection.rebuildSilenceHitsAndSavings(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            operation: export.operation,
            mode: export.mode,
            outputContainer: export.selectedOutputContainer,
            ffmpegAvailable: ffmpegAvailable,
            audioConversion: export.mode == .audioConvert ? export.audioConversion : nil
        )
    }

    private func recomputeSilenceSavings() {
        detection.recomputeSilenceSavings(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            operation: export.operation,
            mode: export.mode,
            outputContainer: export.selectedOutputContainer,
            ffmpegAvailable: ffmpegAvailable,
            audioConversion: export.mode == .audioConvert ? export.audioConversion : nil
        )
    }

    public func applyDetectionAsRemove() {
        guard var currentSession = session,
              let result = detection.pendingDetectionResult,
              !result.ranges.isEmpty else { return }
        if result.kind == .silence, let detectedIdx = result.audioStreamIndex, detectedIdx != activeAudioStreamIndex {
            detection.clearPendingResult()
            showToast("Audio track changed — please re-run silence detection", isError: true)
            return
        }
        let previous = currentSession
        var anyChanged = false
        for range in result.ranges {
            if currentSession.removeRange(range) {
                anyChanged = true
            }
        }
        guard anyChanged else {
            showToast("Detected ranges are already removed", isError: true)
            return
        }
        history.record(previousSession: previous, actionDescription: "Remove \(result.kind.displayName.lowercased())")
        session = currentSession
        detection.markAppliedAndDismiss()
        persistCurrentSession()
        showToast("Removed \(result.ranges.count) detected section(s)")
    }

    public func applyDetectionAsSplits() {
        guard var currentSession = session, let result = detection.pendingDetectionResult else { return }
        if result.kind == .silence, let detectedIdx = result.audioStreamIndex, detectedIdx != activeAudioStreamIndex {
            detection.clearPendingResult()
            showToast("Audio track changed — please re-run silence detection", isError: true)
            return
        }
        let boundaries: [(time: CMTime, label: String?)]
        if !result.splitPoints.isEmpty {
            boundaries = result.splitPoints.map { ($0, nil) }
        } else {
            boundaries = result.ranges.flatMap { [($0.start, nil), ($0.end, nil)] }
        }
        guard !boundaries.isEmpty else { return }
        let previous = currentSession
        guard currentSession.applySplits(at: boundaries) else {
            showToast("No valid split boundaries found", isError: true)
            return
        }
        history.record(previousSession: previous, actionDescription: "Split by \(result.kind.displayName.lowercased())")
        session = currentSession
        detection.markAppliedAndDismiss()
        persistCurrentSession()
        showToast("Created \(currentSession.segments.count) segments")
    }

    public func applyChapterSplit() {
        guard var currentSession = session, let info = mediaInfo, !info.chapters.isEmpty else {
            showToast("No embedded chapters found in this file", isError: true)
            return
        }
        let boundaries = SplitCalculator.splitByChapters(info.chapters, sourceRange: currentSession.sourceRange)
        guard !boundaries.isEmpty else { return }
        let previous = currentSession
        guard currentSession.applySplits(at: boundaries) else { return }
        history.record(previousSession: previous, actionDescription: "Split by chapters")
        session = currentSession
        split.isShowingSheet = false
        persistCurrentSession()
        showToast("Split into \(currentSession.segments.count) chapter segments")
    }

    public func applyDurationSplit(chunkSeconds: Double) {
        guard var currentSession = session else { return }
        let points = SplitCalculator.splitByDuration(
            sourceRange: currentSession.sourceRange,
            chunkSeconds: chunkSeconds,
            keyframeIndex: keyframeIndex
        )
        guard !points.isEmpty else {
            showToast("Duration chunk is larger than total media duration", isError: true)
            return
        }
        let previous = currentSession
        guard currentSession.applySplits(at: points.map { ($0, nil) }) else { return }
        history.record(previousSession: previous, actionDescription: "Split by duration")
        session = currentSession
        split.isShowingSheet = false
        persistCurrentSession()
        showToast("Split into \(currentSession.segments.count) segments")
    }

    public func applyTargetSizeSplit(targetBytes: Int64) {
        guard var currentSession = session, let fileSize = mediaInfo?.fileSize, fileSize > 0 else {
            showToast("Source file size unavailable for size-based split", isError: true)
            return
        }
        let points = SplitCalculator.splitByTargetSize(
            sourceRange: currentSession.sourceRange,
            fileSize: fileSize,
            targetBytes: targetBytes,
            keyframeIndex: keyframeIndex
        )
        guard !points.isEmpty else {
            showToast("File is already smaller than the target chunk size", isError: true)
            return
        }
        let previous = currentSession
        guard currentSession.applySplits(at: points.map { ($0, nil) }) else { return }
        history.record(previousSession: previous, actionDescription: "Split by target size")
        session = currentSession
        split.isShowingSheet = false
        persistCurrentSession()
        showToast("Split into \(currentSession.segments.count) segments")
    }

    public func clearExactSizeSplitState() {
        split.clearExactSizeSplitState()
    }

    public func cancelExactSizeSplit() {
        _ = split.cancelExactSizeSplit()
    }

    public func analyzeExactSizeSplit(targetBytes: Int64) {
        guard let session, let mediaInfo else { return }
        split.analyzeExactSizeSplit(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            targetBytes: targetBytes,
            container: export.selectedOutputContainer
        )
    }

    public func applyExactSizeSplitPlan(_ plan: ExactSizeSplitPlan) {
        guard var currentSession = session else { return }
        let points = plan.splitBoundaries
        guard !points.isEmpty else {
            showToast("Media fits within a single part under this size limit", isError: true)
            return
        }
        let previous = currentSession
        guard currentSession.applySplits(at: points.map { ($0, nil) }) else { return }
        history.record(previousSession: previous, actionDescription: "Split by exact size")
        session = currentSession
        split.isShowingSheet = false
        persistCurrentSession()
        showToast("Split into \(currentSession.segments.count) size-verified segments")
    }

    public func chooseDirectoryAndExportExactSizeSplit(runInBackground: Bool = false) {
        guard let session, let mediaInfo else { return }
        let template = export.segmentFilenameTemplateOverride ?? settings.segmentFileTemplate
        split.chooseDirectoryAndExportExactSizeSplit(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            container: export.selectedOutputContainer,
            filenameTemplate: template,
            defaultOutputDirectoryURL: settings.defaultOutputDirectoryURL,
            exportQueue: exportQueue,
            runInBackground: runInBackground
        ) { [weak self] message, firstURL in
            if let firstURL {
                self?.export.recordLastExportedURL(firstURL)
            }
            self?.showToast(message)
        }
    }

    // MARK: - Presets, Batch & Storyboard

    @discardableResult
    public func applyPreset(_ preset: OperationPreset) -> PresetApplicationOutcome {
        guard var currentSession = session, let info = mediaInfo else {
            return PresetApplicationOutcome(
                preset: preset,
                audioResolution: AudioTrackResolution(
                    selectedIndices: [],
                    matchedLanguages: [],
                    missingLanguages: [],
                    warningMessage: "No media is currently open.",
                    isBlocking: true
                ),
                warnings: [],
                blockingReason: "Open a video first before applying a preset."
            )
        }

        let audioResolution = preset.audioRule.resolve(in: info, missingPolicy: preset.missingLanguagePolicy)
        var warnings: [String] = []
        if let msg = audioResolution.warningMessage, !audioResolution.isBlocking {
            warnings.append(msg)
        }

        var trimError: String? = nil
        let range = currentSession.sourceRange
        if preset.operation != .remuxOnly && (preset.trimStartSeconds > 0 || preset.trimEndSeconds > 0) {
            let totalSec = range.duration.seconds
            let trimTotal = preset.trimStartSeconds + preset.trimEndSeconds
            if trimTotal >= totalSec - 0.05 {
                trimError = String(
                    format: "Video duration (%.2fs) is shorter than preset trim (%.2fs).",
                    totalSec,
                    trimTotal
                )
            }
        }

        if let blockingReason = audioResolution.isBlocking
            ? (audioResolution.warningMessage ?? "Requested audio track missing.")
            : trimError {
            showToast(blockingReason, isError: true)
            return PresetApplicationOutcome(
                preset: preset,
                audioResolution: audioResolution,
                warnings: warnings,
                blockingReason: blockingReason
            )
        }

        let previous = currentSession
        currentSession.selectedAudioStreamIndices = audioResolution.selectedIndices
        currentSession.includeCompatibleSubtitles = (preset.subtitleRule == .copyCompatible)
        currentSession.stripMetadata = preset.stripMetadata
        currentSession.rotationDeltaDegrees = preset.rotationDeltaDegrees

        if preset.operation != .remuxOnly && (preset.trimStartSeconds > 0 || preset.trimEndSeconds > 0) {
            if preset.trimStartSeconds > 0 {
                let startTarget = CMTimeAdd(range.start, CMTime(seconds: preset.trimStartSeconds, preferredTimescale: 60_000))
                _ = currentSession.trimStart(to: startTarget)
            }
            if preset.trimEndSeconds > 0 {
                let endTarget = CMTimeSubtract(range.end, CMTime(seconds: preset.trimEndSeconds, preferredTimescale: 60_000))
                _ = currentSession.trimEnd(to: endTarget)
            }
        }

        if let chunkSec = preset.splitChunkSeconds, chunkSec >= 0.5 {
            let points = SplitCalculator.splitByDuration(
                sourceRange: currentSession.sourceRange,
                chunkSeconds: chunkSec,
                keyframeIndex: keyframeIndex
            )
            if !points.isEmpty {
                _ = currentSession.applySplits(at: points.map { ($0, nil) })
            }
        }

        if currentSession != previous {
            history.record(previousSession: previous, actionDescription: "Apply preset \(preset.name)")
        }
        session = currentSession

        export.operation = preset.splitChunkSeconds != nil ? .separateSegments : preset.operation
        export.mode = (export.operation == .remuxOnly) ? .streamCopy : preset.mode
        if let audioConv = preset.audioConversion {
            export.audioConversion = audioConv
        }
        if let container = preset.outputContainer {
            export.selectedOutputContainer = container
        } else {
            export.selectedOutputContainer = info.defaultOutputContainer
        }
        if !preset.filenameTemplate.isEmpty {
            export.segmentFilenameTemplateOverride = preset.filenameTemplate
        }

        persistCurrentSession()
        refreshActiveExportPlan()

        if let firstWarn = warnings.first {
            showToast(firstWarn, isError: false)
        } else {
            showToast("Applied preset: \(preset.name)")
        }

        return PresetApplicationOutcome(
            preset: preset,
            audioResolution: audioResolution,
            warnings: warnings,
            blockingReason: nil
        )
    }

    public func runPreset(_ preset: OperationPreset) {
        let outcome = applyPreset(preset)
        guard outcome.canRun else { return }
        guard let session, let mediaInfo else { return }

        let targetDir = preset.outputDirectoryURL
            ?? settings.defaultOutputDirectoryURL
            ?? session.sourceURL.deletingLastPathComponent()
        let stem = session.sourceURL.deletingPathExtension().lastPathComponent
        let targetContainer = preset.outputContainer ?? mediaInfo.defaultOutputContainer
        let effectiveOp: ExportOperation = preset.splitChunkSeconds != nil ? .separateSegments : preset.operation

        let effectiveMode: ExportMode = (effectiveOp == .remuxOnly) ? .streamCopy : preset.mode
        let effectiveAudioConv = effectiveMode == .audioConvert ? (preset.audioConversion ?? export.audioConversion) : nil
        let outputURL: URL
        if effectiveOp == .separateSegments {
            outputURL = URL(fileURLWithPath: targetDir.path, isDirectory: true)
        } else {
            let ext: String
            if let effectiveAudioConv {
                ext = effectiveAudioConv.format.fileExtension
            } else if effectiveOp == .extractAudio || mediaInfo.isAudioOnly {
                let selectedAudio = mediaInfo.audioStreams.filter { session.isAudioStreamSelected($0.index) }
                ext = AudioExtractContainer.preferred(for: selectedAudio)?.fileExtension
                    ?? (mediaInfo.isAudioOnly ? mediaInfo.containerExtension : "m4a")
            } else {
                ext = targetContainer.fileExtension
            }
            let rendered = AppSettings.renderFilename(
                template: preset.filenameTemplate,
                sourceStem: stem,
                index: nil,
                label: session.orderedSegments.first?.label,
                start: session.orderedSegments.first?.start,
                end: session.orderedSegments.last?.end,
                ext: ext
            )
            outputURL = ExportCoordinator.uniqueURL(targetDir.appendingPathComponent(rendered))
        }

        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: outputURL,
            ffmpegAvailable: ffmpegAvailable,
            operation: effectiveOp,
            mode: effectiveMode,
            outputContainer: targetContainer,
            segmentFilenameTemplate: preset.filenameTemplate,
            externalAudioInfo: export.externalAudioInfo,
            audioConversion: effectiveAudioConv
        )
        guard plan.canExport else {
            showToast(plan.blockingIssues.first?.message ?? "Preset export blocked.", isError: true)
            return
        }

        exportQueue.enqueueExport(
            plan: plan,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            sourceRange: session.sourceRange,
            session: session,
            segmentFilenameTemplate: preset.filenameTemplate,
            protectExistingDestination: true
        )
        showToast("Queued preset “\(preset.name)”")
    }

    @discardableResult
    public func saveCurrentExportAsPreset(name: String) -> OperationPreset {
        let audioRule: AudioTrackSelectionRule
        if let mediaInfo, let selected = session?.selectedAudioStreamIndices {
            let allIndices = Set(mediaInfo.audioStreams.map(\.index))
            if selected.isEmpty {
                audioRule = .none
            } else if selected == allIndices {
                audioRule = .all
            } else {
                let langs = mediaInfo.audioStreams
                    .filter { selected.contains($0.index) }
                    .compactMap { $0.language }
                    .filter { !$0.isEmpty && $0 != "und" }
                audioRule = langs.isEmpty ? .first : .languages(langs)
            }
        } else {
            audioRule = .all
        }

        let preset = OperationPreset(
            name: name,
            operation: export.operation,
            mode: export.mode,
            outputContainer: export.selectedOutputContainer,
            audioRule: audioRule,
            missingLanguagePolicy: .blockExport,
            subtitleRule: (session?.includeCompatibleSubtitles ?? true) ? .copyCompatible : .omitAll,
            stripMetadata: session?.stripMetadata ?? false,
            rotationDeltaDegrees: session?.rotationDeltaDegrees ?? 0,
            outputDirectoryPath: settings.defaultOutputDirectoryPath,
            filenameTemplate: export.segmentFilenameTemplateOverride ?? settings.singleFileTemplate,
            audioConversion: export.mode == .audioConvert ? export.audioConversion : nil
        )
        let saved = presetStore.create(preset)
        showToast("Saved preset: \(saved.name)")
        return saved
    }

    public func openBatchSheet(with urls: [URL] = []) {
        guard !export.isExporting && !merge.isMerging && !split.isExportingExactSplit else { return }
        batch.openSheet(with: urls, defaultOutputDirectory: settings.defaultOutputDirectoryURL)
    }

    public func toggleStoryboard() {
        guard session != nil else { return }
        guard mediaInfo?.isAudioOnly != true else {
            showToast("Storyboard is only available for video files")
            return
        }
        isShowingStoryboard.toggle()
        if isShowingStoryboard {
            scheduleStoryboardThumbnailsIfNeeded()
        }
    }

    public func scheduleStoryboardThumbnailsIfNeeded() {
        guard let url = sourceURL, let session else { return }
        let dur = duration > .zero ? duration : session.duration
        timeline.scheduleSegmentThumbnails(for: url, segments: session.orderedSegments, duration: dur)
    }

    public func selectSegment(id: UUID, scrubToStart: Bool = true) {
        guard let seg = session?.segments.first(where: { $0.id == id }) else { return }
        selectedSegmentID = id
        if scrubToStart {
            scrub(to: seg.start)
        }
    }

    public func selectAdjacentSegment(delta: Int) {
        guard let ordered = session?.orderedSegments, !ordered.isEmpty else { return }
        let currentIdx = selectedSegmentID.flatMap { id in ordered.firstIndex(where: { $0.id == id }) } ?? 0
        let targetIdx = min(max(0, currentIdx + delta), ordered.count - 1)
        selectSegment(id: ordered[targetIdx].id, scrubToStart: true)
    }

    public func moveSelectedSegmentOrder(by delta: Int) {
        guard let selectedID = selectedSegmentID ?? session?.orderedSegments.first?.id else { return }
        moveSegmentOrder(id: selectedID, by: delta)
    }

    public func reorderSegment(id: UUID, toIndex targetIndex: Int) {
        guard var currentSession = session else { return }
        var order = currentSession.orderedSegments.map(\.id)
        guard let fromIndex = order.firstIndex(of: id),
              targetIndex >= 0, targetIndex < order.count,
              fromIndex != targetIndex else { return }
        let moved = order.remove(at: fromIndex)
        order.insert(moved, at: targetIndex)
        currentSession.reorderSegments(ids: order)
        commitEdit(currentSession, action: "Reorder segments")
        selectedSegmentID = id
        refreshActiveExportPlan()
    }

    public func reorderSegmentInteractive(id: UUID, toIndex targetIndex: Int) {
        guard var currentSession = session else { return }
        var order = currentSession.orderedSegments.map(\.id)
        guard let fromIndex = order.firstIndex(of: id),
              targetIndex >= 0, targetIndex < order.count,
              fromIndex != targetIndex else { return }
        let moved = order.remove(at: fromIndex)
        order.insert(moved, at: targetIndex)
        currentSession.reorderSegments(ids: order)
        session = currentSession
        selectedSegmentID = id
    }

    public func resetSegmentOrder() {
        guard var currentSession = session, currentSession.hasCustomOrder else { return }
        currentSession.segmentOrder = nil
        commitEdit(currentSession, action: "Reset segment order")
        refreshActiveExportPlan()
        showToast("Restored chronological segment order")
    }

    public func auditionSegment(id: UUID) {
        guard let seg = session?.segments.first(where: { $0.id == id }) else { return }
        if auditioningSegmentID == id && playbackController.isPlaying {
            playbackController.stopAudition()
            auditioningSegmentID = nil
            return
        }
        selectedSegmentID = id
        auditioningHitID = nil
        auditioningSegmentID = id
        playbackController.startAudition(range: seg.sourceRange)
    }

    public func removeSelectedSegment() {
        guard let selectedID = selectedSegmentID else { return }
        removeSegment(id: selectedID)
    }

    private func reconcileSelectedSegmentID() {
        guard let ordered = session?.orderedSegments, !ordered.isEmpty else {
            selectedSegmentID = nil
            return
        }
        if let selectedSegmentID, ordered.contains(where: { $0.id == selectedSegmentID }) {
            return
        }
        selectedSegmentID = ordered.first?.id
    }

    public func exportSnapshot(format: SnapshotFormat = .png) {
        guard let url = sourceURL else {
            showToast("Open a video or audio file first", isError: true)
            return
        }
        guard mediaInfo?.isAudioOnly != true else {
            showToast("Frame snapshots are only available for video files")
            return
        }
        playbackController.pause()
        let isPlayable = mediaInfo?.isAVPlayerNativelyPlayable ?? !playbackController.isPreviewOnly
        let rotDelta = session?.rotationDeltaDegrees ?? 0
        project.exportSnapshot(
            sourceURL: url,
            at: currentTime,
            format: format,
            defaultOutputDirectoryURL: settings.defaultOutputDirectoryURL,
            isAVPlayerPlayable: isPlayable,
            rotationDeltaDegrees: rotDelta
        ) { [weak self] msg, isError in
            self?.showToast(msg, isError: isError)
        }
    }

    public func copyYouTubeChapters() {
        guard let session, !session.orderedSegments.isEmpty else {
            showToast("No segments to copy as chapters", isError: true)
            return
        }
        showToast(project.copyYouTubeChapters(session: session))
    }

    public func exportCutList(format: CutListExportFormat) {
        guard let session else { return }
        let fps = mediaInfo?.primaryVideo?.nominalFPS ?? 30.0
        if let outcome = project.exportCutList(session: session, format: format, fps: fps) {
            showToast(outcome.toast, isError: outcome.isError)
        }
    }

    @discardableResult
    public func applyImportedCutListData(_ data: Data, fileExtension: String) throws -> CutListImportResult {
        guard var currentSession = session else {
            throw CutListCodecError.invalidFormat("No video is currently open.")
        }
        let result = try project.parseCutListData(data, fileExtension: fileExtension, sourceRange: currentSession.sourceRange)
        let previous = currentSession
        currentSession.applyImportedCutList(result)
        history.record(previousSession: previous, actionDescription: "Import cut list")
        session = currentSession
        persistCurrentSession()
        refreshActiveExportPlan()

        let orderNote = result.hasCustomOrder ? " (custom assembly order preserved)" : ""
        let summaryNote = result.summaryDescription.isEmpty ? "" : " · \(result.summaryDescription)"
        showToast("Imported \(result.segments.count) segment(s)\(orderNote)\(summaryNote)")
        return result
    }

    public func importCutList() {
        guard session != nil else { return }
        if let outcome = project.pickAndImportCutList(applyResult: { data, ext in
            try applyImportedCutListData(data, fileExtension: ext)
        }) {
            showToast(outcome.toast, isError: outcome.isError)
        }
    }

    // MARK: - Compilation Workspace

    public func openCompilation(urls: [URL], folderURL: URL? = nil, preserveOrder: Bool = false) {
        guard !hasForegroundExport else {
            showToast("Finish or cancel active operation before opening a compilation", isError: true)
            return
        }
        isCompilationPreviewActive = false
        compilationAutoPlayTask?.cancel()
        let scanned = FolderScanner.scanMediaURLs(
            from: urls,
            includeSubdirectories: false,
            preserveInputOrder: preserveOrder
        )
        guard !scanned.isEmpty else {
            showToast("No supported video or audio files found", isError: true)
            return
        }
        guard let firstID = compilation.start(urls: scanned, folderURL: folderURL, preserveOrder: preserveOrder) else { return }
        loadCompilationClip(
            id: firstID,
            projectURL: nil,
            projectCreatedAt: nil,
            warningBanner: nil,
            toastOnLoad: "Compilation loaded: \(scanned.count) clip(s)",
            autoPlayFromFirstSegment: false
        )
    }

    public func toggleClipsSidebar() {
        if compilation.isActive {
            compilation.isSidebarVisible.toggle()
            return
        }
        guard let sourceURL else {
            openFolderPicker()
            return
        }
        let folderURL = sourceURL.deletingLastPathComponent()
        let scanned = FolderScanner.scanMediaURLs(from: [folderURL], includeSubdirectories: false)
        guard !scanned.isEmpty else { return }
        if let activeID = compilation.start(
            urls: scanned,
            folderURL: folderURL,
            initialActiveURL: sourceURL,
            initialSession: session,
            initialHistory: history,
            initialMediaInfo: mediaInfo,
            initialKeyframeIndex: keyframeIndex
        ) {
            compilation.activeClipID = activeID
            showToast("Showing folder clips (\(scanned.count))")
        }
    }

    public func closeCompilationWorkspace() {
        guard !compilation.isExporting else { return }
        isCompilationPreviewActive = false
        compilationAutoPlayTask?.cancel()
        compilation.close()
        // Detach compilation .fastcut URL so a subsequent Save Project cannot overwrite the compilation with a single clip.
        project.reset(projectURL: nil, createdAt: nil, warningBanner: nil)
        if previewMode == .edited {
            previewMode = .original
        }
        showToast("Exited compilation mode")
    }

    public func syncCurrentClipToCompilation() {
        guard compilation.isActive, !isSwitchingCompilationClip, let activeID = compilation.activeClipID else { return }
        compilation.syncClip(
            id: activeID,
            session: session,
            history: history,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            playheadTime: currentTime
        )
    }

    public func selectCompilationClip(id: UUID, autoPlayFromFirstSegment: Bool = false) {
        guard compilation.isActive else { return }
        guard !hasForegroundExport else {
            showToast("Finish or cancel active operation before switching clips", isError: true)
            return
        }
        if compilation.activeClipID == id && !autoPlayFromFirstSegment,
           sourceURL == compilation.activeClip?.url {
            return
        }
        syncCurrentClipToCompilation()
        if !autoPlayFromFirstSegment {
            isCompilationPreviewActive = false
            compilationAutoPlayTask?.cancel()
        }
        loadCompilationClip(
            id: id,
            projectURL: currentProjectURL,
            projectCreatedAt: project.currentProjectCreatedAt,
            warningBanner: projectWarningBanner,
            toastOnLoad: nil,
            autoPlayFromFirstSegment: autoPlayFromFirstSegment
        )
    }

    public func selectNextCompilationClip() {
        guard compilation.isActive, let activeID = compilation.activeClipID,
              let nextID = compilation.adjacentClipID(from: activeID, delta: 1) else { return }
        selectCompilationClip(id: nextID)
    }

    public func selectPreviousCompilationClip() {
        guard compilation.isActive, let activeID = compilation.activeClipID,
              let prevID = compilation.adjacentClipID(from: activeID, delta: -1) else { return }
        selectCompilationClip(id: prevID)
    }

    public func toggleCurrentClipIncluded() {
        guard compilation.isActive, let activeID = compilation.activeClipID else { return }
        compilation.toggleIncluded(id: activeID)
        if let clip = compilation.activeClip {
            showToast(clip.isIncluded ? "Included: \(clip.url.lastPathComponent)" : "Excluded: \(clip.url.lastPathComponent)")
        }
    }

    public func moveCurrentCompilationClip(by delta: Int) {
        guard compilation.isActive, let activeID = compilation.activeClipID else { return }
        compilation.moveClip(id: activeID, by: delta)
    }

    public func removeCompilationClip(id: UUID) {
        guard !compilation.isExporting else { return }
        let wasActive = compilation.activeClipID == id
        let nextID = compilation.removeClip(id: id)
        if wasActive, let nextID {
            stopCompilationPreview()
            loadCompilationClip(
                id: nextID,
                projectURL: currentProjectURL,
                projectCreatedAt: project.currentProjectCreatedAt,
                warningBanner: projectWarningBanner,
                toastOnLoad: nil,
                autoPlayFromFirstSegment: false
            )
        } else if compilation.clips.isEmpty {
            closeCompilationWorkspace()
        }
    }

    @discardableResult
    public func relinkCompilationClip(id: UUID, to url: URL? = nil) -> Bool {
        syncCurrentClipToCompilation()
        guard compilation.relinkMissingClip(id: id, to: url) else { return false }
        refreshRelinkedCompilationClip(id: id)
        return true
    }

    @discardableResult
    public func relinkCompilationExternalTrack(id: UUID, isAudio: Bool, to url: URL? = nil) -> Bool {
        syncCurrentClipToCompilation()
        guard compilation.relinkExternalTrack(id: id, isAudio: isAudio, to: url) else { return false }
        refreshRelinkedCompilationClip(id: id)
        return true
    }

    public func removeCompilationExternalTrack(id: UUID, isAudio: Bool) {
        guard !compilation.isExporting else { return }
        syncCurrentClipToCompilation()
        compilation.removeExternalTrack(id: id, isAudio: isAudio)
        refreshRelinkedCompilationClip(id: id)
    }

    private func refreshRelinkedCompilationClip(id: UUID) {
        guard compilation.activeClipID == id else { return }
        stopCompilationPreview()
        loadCompilationClip(
            id: id, projectURL: currentProjectURL, projectCreatedAt: project.currentProjectCreatedAt,
            warningBanner: projectWarningBanner, toastOnLoad: nil, autoPlayFromFirstSegment: false
        )
    }

    public func resetCompilationClipEdits(id: UUID) {
        compilation.resetClipEdits(id: id)
        if compilation.activeClipID == id, let clip = compilation.activeClip {
            isSwitchingCompilationClip = true
            session = clip.session
            history = compilation.history(for: id)
            isSwitchingCompilationClip = false
            playbackController.seek(to: clip.session?.sourceRange.start ?? .zero)
            showToast("Reset edits for \(clip.url.lastPathComponent)")
        }
    }

    public func toggleCompilationPreview() {
        guard compilation.isActive else { return }
        if isCompilationPreviewActive {
            stopCompilationPreview()
            showToast("Compilation preview stopped")
            return
        }
        syncCurrentClipToCompilation()
        if let unavailable = compilation.includedClips.first(where: { $0.isMissing || $0.probeError != nil }) {
            showToast("Compilation preview cannot play “\(unavailable.url.lastPathComponent)” — locate or exclude it.", isError: true)
            return
        }
        let startID: UUID?
        if let active = compilation.activeClip, active.isIncluded,
           active.mediaInfo == nil || active.keptSegmentCount > 0 {
            startID = active.id
        } else {
            startID = compilation.includedClips.first(where: { $0.mediaInfo == nil || $0.keptSegmentCount > 0 })?.id
        }
        guard let targetID = startID else {
            showToast("Include at least one clip to preview compilation", isError: true)
            return
        }
        isCompilationPreviewActive = true
        playbackController.pause()
        previewMode = .edited
        if targetID != compilation.activeClipID {
            loadCompilationClip(
                id: targetID,
                projectURL: currentProjectURL,
                projectCreatedAt: project.currentProjectCreatedAt,
                warningBanner: projectWarningBanner,
                toastOnLoad: nil,
                autoPlayFromFirstSegment: true
            )
        } else {
            startCompilationPlaybackWhenReady()
        }
        showToast("Compilation preview")
    }

    private func handleCompilationClipPlaybackEnded() {
        guard isCompilationPreviewActive, compilation.isActive, let activeID = compilation.activeClipID else { return }
        syncCurrentClipToCompilation()
        guard let nextID = compilation.nextIncludedClipID(after: activeID) else {
            stopCompilationPreview()
            showToast("Compilation preview finished")
            return
        }
        if let next = compilation.clips.first(where: { $0.id == nextID }), next.isMissing || next.probeError != nil {
            stopCompilationPreview()
            showToast("Compilation preview stopped: “\(next.url.lastPathComponent)” is unavailable.", isError: true)
            return
        }
        loadCompilationClip(
            id: nextID,
            projectURL: currentProjectURL,
            projectCreatedAt: project.currentProjectCreatedAt,
            warningBanner: projectWarningBanner,
            toastOnLoad: nil,
            autoPlayFromFirstSegment: true
        )
    }

    private func loadCompilationClip(
        id: UUID,
        projectURL: URL?,
        projectCreatedAt: Date?,
        warningBanner: String?,
        toastOnLoad: String?,
        autoPlayFromFirstSegment: Bool
    ) {
        guard let clip = compilation.clips.first(where: { $0.id == id }) else { return }
        isSwitchingCompilationClip = true
        compilation.activeClipID = id
        let savedHistory = compilation.history(for: id)
        let targetPlayhead: CMTime
        if autoPlayFromFirstSegment, let firstStart = clip.keptSegments.first?.start {
            targetPlayhead = firstStart
        } else {
            targetPlayhead = clip.playheadTime
        }
        let targetPreviewMode: PlaybackPreviewMode = autoPlayFromFirstSegment ? .edited : .original

        openVideo(
            url: clip.url,
            restoredEditSession: clip.session,
            restoredPlayheadTime: targetPlayhead,
            restoredActiveAudioStreamIndex: nil,
            preserveExportSettings: false,
            projectURL: projectURL,
            projectCreatedAt: projectCreatedAt,
            warningBanner: warningBanner,
            toastOnLoad: toastOnLoad
        )
        history = savedHistory
        previewMode = targetPreviewMode
        isSwitchingCompilationClip = false

        if autoPlayFromFirstSegment {
            startCompilationPlaybackWhenReady()
        }
    }

    private func stopCompilationPreview() {
        isCompilationPreviewActive = false
        compilationAutoPlayTask?.cancel()
        compilationAutoPlayTask = nil
        playbackController.pause()
    }

    /// The initial clip and every automatic transition share the same readiness
    /// check. Calling play() on a loading AVPlayer simply does nothing.
    private func startCompilationPlaybackWhenReady() {
        compilationAutoPlayTask?.cancel()
        let gen = sessionGeneration
        compilationAutoPlayTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for _ in 0..<160 {
                guard !Task.isCancelled, self.sessionGeneration == gen, self.isCompilationPreviewActive else { return }
                if let clip = self.compilation.activeClip, clip.isMissing {
                    self.stopCompilationPreview()
                    self.showToast("Compilation preview stopped: clip is offline", isError: true)
                    return
                }
                if let error = self.probeError {
                    self.stopCompilationPreview()
                    self.showToast("Compilation preview stopped: \(error)", isError: true)
                    return
                }
                // Allow metadata loading and native-to-FFmpeg playback fallback
                // to finish before treating a transient status as an error.
                if !self.isProbing && !self.isRemuxingPreview {
                    if self.playbackController.isPreviewOnly {
                        self.stopCompilationPreview()
                        self.showToast("Compilation preview stopped: clip requires preview-only mode", isError: true)
                        return
                    }
                    if case .failed(let reason) = self.playbackController.status,
                       self.mediaInfo?.isAVPlayerNativelyPlayable != false {
                        self.stopCompilationPreview()
                        self.showToast("Compilation preview stopped: \(reason)", isError: true)
                        return
                    }
                    if self.playbackController.status == .ready, let session = self.session {
                        guard let start = session.orderedSegments.first?.start else {
                            self.handleCompilationClipPlaybackEnded()
                            return
                        }
                        self.playbackController.seek(to: start)
                        self.playbackController.play()
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
            guard !Task.isCancelled, self.sessionGeneration == gen, self.isCompilationPreviewActive else { return }
            self.stopCompilationPreview()
            self.showToast("Compilation preview stopped: clip took too long to load", isError: true)
        }
    }

    public func openCompilationExportSheet() {
        syncCurrentClipToCompilation()
        playbackController.pause()
        isCompilationPreviewActive = false
        compilationAutoPlayTask?.cancel()
        compilation.openExportSheet()
    }

    public func chooseDestinationAndExportCompilation(runInBackground: Bool = false) {
        syncCurrentClipToCompilation()
        compilation.chooseDestinationAndExport(
            exportQueue: exportQueue,
            runInBackground: runInBackground,
            onSuccess: { [weak self] outURL in
                let msg = runInBackground
                    ? "Queued compilation: \(outURL.lastPathComponent)"
                    : "Exported compilation: \(outURL.lastPathComponent)"
                self?.showToast(msg)
            },
            onCancel: { [weak self] in
                self?.showToast("Compilation export cancelled")
            }
        )
    }

    // MARK: - Export & Merge Delegation

    public func openExportSheet(initialOperation: ExportOperation? = nil) {
        if initialOperation == nil && compilation.isActive {
            openCompilationExportSheet()
            return
        }
        openSingleClipExportSheet(initialOperation: initialOperation)
    }

    public func openSingleClipExportSheet(initialOperation: ExportOperation? = nil) {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard let session else {
            showToast("Open a video first", isError: true)
            return
        }
        guard let mediaInfo else {
            showToast(probeError ?? "Media metadata is still loading", isError: true)
            return
        }
        playbackController.pause()
        export.openSheet(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            initialOperation: initialOperation,
            settings: settings
        )
        scheduleAudioPacketIndexIfNeeded()
    }

    public func refreshActiveExportPlan() {
        scheduleAudioPacketIndexIfNeeded()
        export.refreshPlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            settings: settings
        )
        recomputePreviewExportPlan()
    }

    public func chooseDestinationAndExport(runInBackground: Bool = false) {
        guard let session, let mediaInfo else { return }
        export.chooseDestinationAndExport(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            settings: settings,
            exportQueue: exportQueue,
            runInBackground: runInBackground,
            onSuccess: { [weak self] msg in self?.showToast(msg) },
            onCancel: { [weak self] in self?.showToast("Export cancelled") }
        )
    }

    public func quickExport() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard let session, let mediaInfo else {
            showToast("Open a video first", isError: true)
            return
        }
        export.quickExport(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            settings: settings,
            exportQueue: exportQueue,
            onQueued: { [weak self] msg in self?.showToast(msg) },
            onError: { [weak self] err in self?.showToast(err, isError: true) }
        )
    }

    public func confirmPendingQuickExport() {
        export.confirmPendingQuickExport(exportQueue: exportQueue)
    }

    public func cancelPendingQuickExport() {
        export.cancelPendingQuickExport()
    }

    public func reviewPendingQuickExportInSheet() {
        export.cancelPendingQuickExport()
        openExportSheet(initialOperation: export.operation)
    }

    public func openMergeSheet() {
        guard !export.isExporting && !merge.isMerging && !split.isExportingExactSplit else { return }
        merge.openSheet(initialURL: sourceURL, initialMediaInfo: mediaInfo)
    }

    public func openMergeSheet(with urls: [URL]) {
        guard !export.isExporting && !merge.isMerging && !split.isExportingExactSplit else { return }
        merge.openSheet(with: urls)
    }

    public func chooseDestinationAndMerge(runInBackground: Bool = false) {
        merge.chooseDestinationAndMerge(
            exportQueue: exportQueue,
            runInBackground: runInBackground,
            onSuccess: { [weak self] outputURL in
                self?.export.recordMergedOutput(outputURL)
                self?.showToast(runInBackground ? "Queued merge: \(outputURL.lastPathComponent)" : "Merged \(outputURL.lastPathComponent)")
            },
            onCancel: { [weak self] in
                self?.showToast("Merge cancelled")
            }
        )
    }

    // MARK: - Window & Termination

    public func toggleFullScreen() {
        (attachedWindow ?? NSApp.keyWindow)?.toggleFullScreen(nil)
    }

    private func updateWindowCloseObserver(for window: NSWindow?) {
        if let windowCloseObserver {
            NotificationCenter.default.removeObserver(windowCloseObserver)
            self.windowCloseObserver = nil
        }
        guard let window else { return }
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.persistCurrentSession()
                self.shutdownResources()
            }
        }
    }

    public func shutdownResources() {
        if let windowCloseObserver {
            NotificationCenter.default.removeObserver(windowCloseObserver)
            self.windowCloseObserver = nil
        }
        probeTask?.cancel()
        keyframeTask?.cancel()
        remuxTask?.cancel()
        coverArtTask?.cancel()
        audioPacketTask?.cancel()
        toastTask?.cancel()
        toastTask = nil
        compilationAutoPlayTask?.cancel()
        finishInteractiveDragIfNeeded()
        compilation.shutdown()
        coverArtImage = nil
        detection.reset()
        split.reset()
        stopKeyboardMonitoring()
        playbackController.shutdown()
        cleanupTempPreview()
    }

    public func persistCurrentSession() {
        guard let session else { return }
        sessionStore.save(session: session, playheadTime: currentTime)
        onSessionSaved?()
    }

    private func cleanupTempPreview() {
        if let tempPreviewURL {
            try? FileManager.default.removeItem(at: tempPreviewURL)
            self.tempPreviewURL = nil
        }
    }

    private func ensureSessionReadyFromPlaybackIfNeeded() {
        if session == nil, let sourceURL, playbackController.duration > .zero {
            session = EditSession(sourceURL: sourceURL, duration: playbackController.duration)
        }
    }

    public func showToast(_ text: String, isError: Bool = false) {
        toastTask?.cancel()
        toast = ToastMessage(text: text, isError: isError)
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
}
