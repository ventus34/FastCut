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

@Observable
@MainActor
public final class AppState {
    public static let supportedVideoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "webm", "ts", "mts", "avi"
    ]

    public let playbackController = PlaybackController()

    public private(set) var sourceURL: URL?
    public private(set) var session: EditSession?
    public private(set) var history = EditHistory(maxDepth: 100)
    public private(set) var mediaInfo: MediaInfo?
    public private(set) var keyframeIndex: KeyframeIndex?
    public private(set) var isProbing: Bool = false
    public private(set) var isIndexingKeyframes: Bool = false
    public private(set) var probeError: String?

    public private(set) var resumeAvailability: SessionAvailability = .none
    public private(set) var timelineThumbnails: [TimelineThumbnail] = []
    public private(set) var previewFrameImage: NSImage?
    public private(set) var isLoadingPreviewFrame: Bool = false

    public var isDropTargeted: Bool = false
    public private(set) var toast: ToastMessage?
    public var timelineZoom: Double = 1.0
    public var timelineHoverX: CGFloat?
    public var timelineHoverTime: CMTime?
    public var timelineMagnifyBaseZoom: Double = 1.0
    public var skipRemovedDuringPlayback: Bool = false {
        didSet {
            playbackController.skipRemovedDuringPlayback = skipRemovedDuringPlayback
        }
    }

    // Export options & state
    public var isShowingExportSheet: Bool = false
    public var exportOperation: ExportOperation = .singleFile
    public var exportMode: ExportMode = .streamCopy
    public var selectedOutputContainer: OutputContainer = .mp4
    public private(set) var activeExportPlan: ExportPlan?
    public private(set) var exportProgress: ExportProgress?
    public private(set) var isExporting: Bool = false
    public private(set) var exportError: String?
    public private(set) var lastExportedURL: URL?

    // Merge workflow state
    public var isShowingMergeSheet: Bool = false
    public private(set) var mergeClips: [MergeClip] = []
    public private(set) var mergePlan: MergePlan?
    public private(set) var isMerging: Bool = false
    public private(set) var mergeProgress: ExportProgress?
    public private(set) var mergeError: String?
    public private(set) var lastMergedURL: URL?

    // Shortcuts overlay
    public var isShowingShortcutsSheet: Bool = false

    private let mediaProbe: MediaProbe
    private let exporter: StreamCopyExporter
    private let smartCutExporter: SmartCutExporter
    private let merger: StreamCopyMerger
    private let thumbnailGenerator = ThumbnailGenerator()
    private let framePreviewExtractor: FramePreviewExtractor
    private let sessionStore: SessionPersistenceStore
    private let ffmpegAvailableProvider: @Sendable () -> Bool

    private var sessionGeneration: Int = 0
    private var probeTask: Task<Void, Never>?
    private var keyframeTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var previewFrameTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var mergeTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var keyboardMonitor: KeyboardMonitor?

    public init(
        mediaProbe: MediaProbe = MediaProbe(),
        exporter: StreamCopyExporter = StreamCopyExporter(),
        smartCutExporter: SmartCutExporter = SmartCutExporter(),
        merger: StreamCopyMerger = StreamCopyMerger(),
        framePreviewExtractor: FramePreviewExtractor = FramePreviewExtractor(),
        sessionStore: SessionPersistenceStore = SessionPersistenceStore(),
        ffmpegAvailableProvider: @escaping @Sendable () -> Bool = { ToolLocator.locate("ffmpeg") != nil }
    ) {
        self.mediaProbe = mediaProbe
        self.exporter = exporter
        self.smartCutExporter = smartCutExporter
        self.merger = merger
        self.framePreviewExtractor = framePreviewExtractor
        self.sessionStore = sessionStore
        self.ffmpegAvailableProvider = ffmpegAvailableProvider

        self.resumeAvailability = sessionStore.loadAvailability()
        self.playbackController.keptSegmentsProvider = { [weak self] in
            self?.session?.segments ?? []
        }
        self.playbackController.onPreviewTimeChanged = { [weak self] time in
            self?.schedulePreviewFrameExtraction(at: time)
        }
    }

    public var windowTitle: String {
        if let sourceURL {
            return "FastCut — \(sourceURL.lastPathComponent)"
        }
        return "FastCut"
    }

    public var currentTime: CMTime {
        playbackController.currentTime
    }

    public var duration: CMTime {
        if let session, session.duration > .zero {
            return session.duration
        }
        return playbackController.duration
    }

    public var canUndo: Bool { history.canUndo }
    public var canRedo: Bool { history.canRedo }
    public var canRemoveOrKeep: Bool { session?.selection != nil }

    public var ffmpegAvailable: Bool {
        ffmpegAvailableProvider()
    }

    public var previewExportPlan: ExportPlan? {
        guard let session, let mediaInfo else { return nil }
        return ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: Self.suggestedOutputURL(for: session.sourceURL, containerExtension: mediaInfo.defaultOutputContainer.fileExtension),
            ffmpegAvailable: ffmpegAvailable,
            operation: .singleFile,
            mode: .streamCopy,
            outputContainer: mediaInfo.defaultOutputContainer
        )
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
                jumpBackward: { [weak self] in self?.playbackController.jumpSeconds(-5.0) },
                jumpForward: { [weak self] in self?.playbackController.jumpSeconds(5.0) },
                previousKeyframe: { [weak self] in self?.jumpToPreviousKeyframe() },
                nextKeyframe: { [weak self] in self?.jumpToNextKeyframe() },
                markA: { [weak self] in self?.setMarkA() },
                markB: { [weak self] in self?.setMarkB() },
                removeSelection: { [weak self] in self?.removeSelection() },
                keepOnlySelection: { [weak self] in self?.keepOnlySelection() },
                clearSelection: { [weak self] in self?.clearSelection() },
                undo: { [weak self] in self?.undo() },
                redo: { [weak self] in self?.redo() },
                openExport: { [weak self] in self?.openExportSheet() },
                openFile: { [weak self] in self?.openVideoPicker() },
                openMerge: { [weak self] in self?.openMergeSheet() },
                jumpStart: { [weak self] in self?.playbackController.jumpToStart() },
                jumpEnd: { [weak self] in self?.playbackController.jumpToEnd() },
                zoomIn: { [weak self] in self?.zoomIn() },
                zoomOut: { [weak self] in self?.zoomOut() },
                resetZoom: { [weak self] in self?.resetZoom() },
                toggleShortcuts: { [weak self] in self?.isShowingShortcutsSheet.toggle() },
                toggleFullScreen: { [weak self] in self?.toggleFullScreen() },
                shouldIgnoreEvents: { [weak self] in
                    guard let self else { return false }
                    return self.isShowingExportSheet || self.isExporting || self.isShowingMergeSheet || self.isMerging || self.isShowingShortcutsSheet
                }
            )
        )
        monitor.start()
        keyboardMonitor = monitor
    }

    public func stopKeyboardMonitoring() {
        keyboardMonitor?.stop()
        keyboardMonitor = nil
    }

    // MARK: - File Opening, Resume & Drop

    public func openVideoPicker() {
        guard !isExporting && !isMerging else {
            showToast("Finish or cancel active export before opening another file", isError: true)
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.mpeg4Movie, .quickTimeMovie, .movie, .audiovisualContent]
        if let mkv = UTType(filenameExtension: "mkv") { types.append(mkv) }
        if let webm = UTType(filenameExtension: "webm") { types.append(webm) }
        panel.allowedContentTypes = types
        panel.message = "Select a video file to trim losslessly"
        panel.prompt = "Open"

        if panel.runModal() == .OK, let url = panel.url {
            openVideo(url: url)
        }
    }

    public func handleDroppedURL(_ url: URL) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            showToast("Dropped file does not exist", isError: true)
            return
        }
        if isDirectory.boolValue {
            showToast("Drop a video file rather than a folder", isError: true)
            return
        }
        openVideo(url: url)
    }

    public func resumeLastSession() {
        let saved: SavedSession
        switch resumeAvailability {
        case .available(let s):
            saved = s
        case .sourceModified(let s):
            saved = s
        case .none, .sourceMissing:
            return
        }
        openVideo(url: saved.sourceURL, restoring: saved)
    }

    public func dismissResumePrompt() {
        sessionStore.clear()
        resumeAvailability = .none
    }

    public func openVideo(url: URL, restoring savedSession: SavedSession? = nil) {
        guard !isExporting else {
            showToast("Finish or cancel export before switching videos", isError: true)
            return
        }

        let standardized = url.standardizedFileURL
        sessionGeneration += 1
        let generation = sessionGeneration

        probeTask?.cancel()
        keyframeTask?.cancel()
        thumbnailTask?.cancel()
        previewFrameTask?.cancel()

        sourceURL = standardized
        session = nil
        history.clear()
        mediaInfo = nil
        keyframeIndex = nil
        probeError = nil
        isProbing = true
        isIndexingKeyframes = false
        timelineZoom = 1.0
        timelineThumbnails = []
        previewFrameImage = nil
        isLoadingPreviewFrame = false
        lastExportedURL = nil

        Task {
            await thumbnailGenerator.clearCache()
        }

        playbackController.load(url: standardized)

        probeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let info = try await self.mediaProbe.probe(url: standardized)
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }

                self.mediaInfo = info
                self.isProbing = false
                self.selectedOutputContainer = info.defaultOutputContainer

                let effectiveDuration = info.duration > .zero ? info.duration : self.playbackController.duration
                if effectiveDuration > .zero {
                    if let savedSession {
                        self.session = savedSession.toEditSession()
                        self.showToast("Resumed session for \(standardized.lastPathComponent)")
                    } else {
                        self.session = EditSession(sourceURL: standardized, duration: effectiveDuration)
                    }
                    self.persistCurrentSession()
                }

                // Switch to on-demand FFmpeg frame preview if AVPlayer cannot play this container natively (e.g. MKV/WebM)
                if !info.isAVPlayerNativelyPlayable {
                    self.playbackController.configurePreviewOnly(
                        duration: effectiveDuration,
                        nominalFPS: info.primaryVideo?.nominalFPS
                    )
                    if let savedSession {
                        self.playbackController.seek(to: savedSession.playheadTime.cmTime, exact: true)
                    }
                } else {
                    if let savedSession {
                        self.playbackController.seek(to: savedSession.playheadTime.cmTime, exact: true)
                    }
                    self.scheduleThumbnailGeneration(for: standardized, duration: effectiveDuration, generation: generation)
                }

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

    private func startKeyframeIndexing(url: URL, mediaInfo: MediaInfo, generation: Int) {
        guard mediaInfo.primaryVideo != nil else { return }
        isIndexingKeyframes = true
        keyframeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let index = try await KeyframeIndex.build(for: url, mediaInfo: mediaInfo)
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.keyframeIndex = index
                self.isIndexingKeyframes = false
                if self.isShowingExportSheet {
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

    private func scheduleThumbnailGeneration(for url: URL, duration: CMTime, generation: Int) {
        thumbnailTask?.cancel()
        let desiredCount = max(12, min(48, Int((14.0 * min(timelineZoom, 4.0)).rounded())))
        thumbnailTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.thumbnailGenerator.generateStrip(for: url, duration: duration, count: desiredCount) { [weak self] batch in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionGeneration == generation else { return }
                    self.timelineThumbnails = batch
                }
            }
        }
    }

    private func schedulePreviewFrameExtraction(at time: CMTime) {
        guard let url = sourceURL, mediaInfo?.isAVPlayerNativelyPlayable == false else { return }
        let generation = sessionGeneration
        previewFrameTask?.cancel()
        isLoadingPreviewFrame = true

        previewFrameTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(70))
            guard let self, !Task.isCancelled, self.sessionGeneration == generation else { return }
            do {
                let image = try await self.framePreviewExtractor.extractNSImage(url: url, at: time)
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.previewFrameImage = image
                self.isLoadingPreviewFrame = false
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.isLoadingPreviewFrame = false
            }
        }
    }

    // MARK: - Transport Helpers

    public func seek(to time: CMTime) {
        playbackController.seek(to: time, exact: true)
    }

    public func toggleSkipRemovedDuringPlayback() {
        guard !playbackController.isPreviewOnly else {
            showToast("Skip Cuts requires native playback (MP4/MOV)", isError: true)
            return
        }
        skipRemovedDuringPlayback.toggle()
        showToast(skipRemovedDuringPlayback ? "Skip Removed Sections: On" : "Skip Removed Sections: Off")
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

    // MARK: - Editing Decisions

    public func setMarkA() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let target = currentTime.clamped(to: currentSession.sourceRange)
        currentSession.setMarkA(target)
        session = currentSession
        persistCurrentSession()
        showToast("Mark A: \(TimeFormatting.formatTimecode(target))")
    }

    public func setMarkB() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let target = currentTime.clamped(to: currentSession.sourceRange)
        currentSession.setMarkB(target)
        session = currentSession
        persistCurrentSession()
        showToast("Mark B: \(TimeFormatting.formatTimecode(target))")
    }

    public func clearSelection() {
        guard var currentSession = session,
              currentSession.markA != nil || currentSession.markB != nil else { return }
        currentSession.clearSelection()
        session = currentSession
        persistCurrentSession()
        showToast("Cleared A/B selection")
    }

    public func removeSelection() {
        guard var currentSession = session,
              let selection = currentSession.selection else {
            showToast("Set both A and B markers first", isError: true)
            return
        }

        let previous = currentSession
        let durText = TimeFormatting.formatTimecode(selection.duration)
        guard currentSession.removeSelection() else { return }

        history.record(previousSession: previous, actionDescription: "Remove \(durText)")
        session = currentSession
        persistCurrentSession()
        showToast("Removed \(durText)")
    }

    public func keepOnlySelection() {
        guard var currentSession = session,
              let selection = currentSession.selection else {
            showToast("Set both A and B markers first", isError: true)
            return
        }

        let previous = currentSession
        let durText = TimeFormatting.formatTimecode(selection.duration)
        guard currentSession.keepOnlySelection() else { return }

        history.record(previousSession: previous, actionDescription: "Keep only \(durText)")
        session = currentSession
        persistCurrentSession()
        showToast("Kept \(durText)")
    }

    public func resetEdits() {
        guard var currentSession = session, currentSession.hasEdits else { return }
        let previous = currentSession
        guard currentSession.resetEdits() else { return }
        history.record(previousSession: previous, actionDescription: "Reset edits")
        session = currentSession
        persistCurrentSession()
        showToast("Reset all cuts")
    }

    public func undo() {
        guard var currentSession = session,
              let desc = history.undo(currentSession: &currentSession) else { return }
        session = currentSession
        persistCurrentSession()
        showToast("Undo: \(desc)")
    }

    public func redo() {
        guard var currentSession = session,
              let desc = history.redo(currentSession: &currentSession) else { return }
        session = currentSession
        persistCurrentSession()
        showToast("Redo: \(desc)")
    }

    // MARK: - Stream Selection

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
        session = currentSession
        persistCurrentSession()
        refreshActiveExportPlan()
    }

    public func setIncludeCompatibleSubtitles(_ include: Bool) {
        guard var currentSession = session else { return }
        currentSession.includeCompatibleSubtitles = include
        session = currentSession
        persistCurrentSession()
        refreshActiveExportPlan()
    }

    // MARK: - Timeline Zoom

    public func zoomIn() {
        setTimelineZoom(timelineZoom * 1.5)
    }

    public func zoomOut() {
        setTimelineZoom(timelineZoom / 1.5)
    }

    public func resetZoom() {
        setTimelineZoom(1.0)
    }

    public func setTimelineZoom(_ newZoom: Double) {
        let clamped = min(32.0, max(1.0, newZoom))
        guard abs(clamped - timelineZoom) > 0.01 else { return }
        timelineZoom = clamped
        if let url = sourceURL, mediaInfo?.isAVPlayerNativelyPlayable != false, duration > .zero {
            scheduleThumbnailGeneration(for: url, duration: duration, generation: sessionGeneration)
        }
    }

    // MARK: - Export Flow

    public func openExportSheet(initialOperation: ExportOperation = .singleFile) {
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
        exportError = nil
        exportProgress = nil
        exportOperation = initialOperation
        exportMode = .streamCopy
        selectedOutputContainer = mediaInfo.defaultOutputContainer

        refreshActiveExportPlan(for: session, mediaInfo: mediaInfo)
        isShowingExportSheet = true
    }

    public func refreshActiveExportPlan() {
        guard let session, let mediaInfo else { return }
        refreshActiveExportPlan(for: session, mediaInfo: mediaInfo)
    }

    private func refreshActiveExportPlan(for session: EditSession, mediaInfo: MediaInfo) {
        let defaultOut: URL
        if exportOperation == .extractAudio {
            let selectedAudio = mediaInfo.audioStreams.filter { session.isAudioStreamSelected($0.index) }
            let audioExt = AudioExtractContainer.preferred(for: selectedAudio)?.fileExtension ?? "m4a"
            defaultOut = Self.suggestedOutputURL(for: session.sourceURL, suffix: "_audio", containerExtension: audioExt)
        } else if exportOperation == .remuxOnly {
            defaultOut = Self.suggestedOutputURL(
                for: session.sourceURL,
                suffix: "_remux",
                containerExtension: selectedOutputContainer.fileExtension
            )
        } else {
            defaultOut = Self.suggestedOutputURL(
                for: session.sourceURL,
                containerExtension: selectedOutputContainer.fileExtension
            )
        }

        activeExportPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: defaultOut,
            ffmpegAvailable: ffmpegAvailable,
            operation: exportOperation,
            mode: exportMode,
            outputContainer: selectedOutputContainer
        )
    }

    public func dismissExportSheet() {
        guard !isExporting else { return }
        isShowingExportSheet = false
        exportError = nil
    }

    public func chooseDestinationAndExport() {
        guard !isExporting,
              let session,
              let mediaInfo else { return }

        refreshActiveExportPlan()
        guard let currentPlan = activeExportPlan, currentPlan.canExport else {
            exportError = activeExportPlan?.blockingIssues.first?.message
            return
        }

        let chosenURL: URL
        if exportOperation == .separateSegments {
            let panel = NSOpenPanel()
            panel.directoryURL = session.sourceURL.deletingLastPathComponent()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Export Here"
            panel.message = "Choose destination folder for \(currentPlan.plannedSegments.count) segment files"
            guard panel.runModal() == .OK, let dirURL = panel.url else { return }
            chosenURL = dirURL
        } else {
            let panel = NSSavePanel()
            panel.directoryURL = session.sourceURL.deletingLastPathComponent()
            panel.nameFieldStringValue = currentPlan.outputURL.lastPathComponent
            panel.canCreateDirectories = true
            if let utType = UTType(filenameExtension: currentPlan.containerExtension) {
                panel.allowedContentTypes = [utType]
            }
            panel.prompt = "Export"
            panel.message = exportMode == .smartCutExperimental
                ? "Choose destination for Smart Cut (Experimental) export"
                : "Choose destination for lossless \(exportOperation.displayName)"
            guard panel.runModal() == .OK, let fileURL = panel.url else { return }
            chosenURL = fileURL
        }

        let finalPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: chosenURL,
            ffmpegAvailable: ffmpegAvailable,
            operation: exportOperation,
            mode: exportMode,
            outputContainer: selectedOutputContainer
        )
        activeExportPlan = finalPlan

        guard finalPlan.canExport else {
            exportError = finalPlan.blockingIssues.first?.message
            return
        }

        startExport(plan: finalPlan, mediaInfo: mediaInfo, sourceRange: session.sourceRange)
    }

    private func startExport(plan: ExportPlan, mediaInfo: MediaInfo, sourceRange: CMTimeRange) {
        exportError = nil
        isExporting = true
        exportProgress = ExportProgress(
            fractionCompleted: 0,
            stageDescription: "Preparing export…",
            currentSegment: 1,
            totalSegments: max(1, plan.plannedSegments.count)
        )

        exportTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result: ExportResult
                if plan.mode == .smartCutExperimental {
                    result = try await self.smartCutExporter.export(
                        plan: plan,
                        mediaInfo: mediaInfo,
                        keyframeIndex: self.keyframeIndex,
                        sourceRange: sourceRange
                    ) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            self?.exportProgress = progress
                        }
                    }
                } else {
                    result = try await self.exporter.export(plan: plan, sourceRange: sourceRange) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            self?.exportProgress = progress
                        }
                    }
                }
                guard !Task.isCancelled else { return }
                self.isExporting = false
                self.exportProgress = nil
                self.lastExportedURL = result.outputURL
                self.isShowingExportSheet = false
                if result.outputURLs.count > 1 {
                    self.showToast("Exported \(result.outputURLs.count) segments")
                } else {
                    self.showToast("Exported \(result.outputURL.lastPathComponent)")
                }
            } catch is CancellationError {
                self.isExporting = false
                self.exportProgress = nil
                self.showToast("Export cancelled")
            } catch let procErr as ProcessError where isCancelledError(procErr) {
                self.isExporting = false
                self.exportProgress = nil
                self.showToast("Export cancelled")
            } catch {
                self.isExporting = false
                self.exportProgress = nil
                self.exportError = error.localizedDescription
            }
        }
    }

    public func cancelExport() {
        exportTask?.cancel()
    }

    // MARK: - Merge Clips Flow

    public func openMergeSheet() {
        guard !isExporting && !isMerging else { return }
        mergeError = nil
        mergeProgress = nil
        if mergeClips.isEmpty, let url = sourceURL {
            mergeClips = [MergeClip(url: url, mediaInfo: mediaInfo)]
        }
        refreshMergePlan()
        isShowingMergeSheet = true
    }

    public func dismissMergeSheet() {
        guard !isMerging else { return }
        isShowingMergeSheet = false
        mergeError = nil
    }

    public func addMergeClips() {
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
            mergeClips.append(clip)
            probeMergeClip(id: clip.id, url: clip.url)
        }
        refreshMergePlan()
    }

    public func removeMergeClip(id: UUID) {
        mergeClips.removeAll { $0.id == id }
        refreshMergePlan()
    }

    public func moveMergeClipUp(id: UUID) {
        guard let idx = mergeClips.firstIndex(where: { $0.id == id }), idx > 0 else { return }
        mergeClips.swapAt(idx, idx - 1)
        refreshMergePlan()
    }

    public func moveMergeClipDown(id: UUID) {
        guard let idx = mergeClips.firstIndex(where: { $0.id == id }), idx < mergeClips.count - 1 else { return }
        mergeClips.swapAt(idx, idx + 1)
        refreshMergePlan()
    }

    private func probeMergeClip(id: UUID, url: URL) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let info = try await self.mediaProbe.probe(url: url)
                if let idx = self.mergeClips.firstIndex(where: { $0.id == id }) {
                    self.mergeClips[idx] = MergeClip(id: id, url: url, mediaInfo: info)
                    self.refreshMergePlan()
                }
            } catch {
                if let idx = self.mergeClips.firstIndex(where: { $0.id == id }) {
                    self.mergeClips[idx] = MergeClip(id: id, url: url, probeError: error.localizedDescription)
                    self.refreshMergePlan()
                }
            }
        }
    }

    public func refreshMergePlan() {
        let defaultOut: URL
        if let first = mergeClips.first {
            defaultOut = Self.suggestedOutputURL(
                for: first.url,
                suffix: "_merged",
                containerExtension: first.mediaInfo?.containerExtension ?? first.url.pathExtension
            )
        } else {
            defaultOut = FileManager.default.temporaryDirectory.appendingPathComponent("merged.mp4")
        }
        mergePlan = MergePlanner.makePlan(
            clips: mergeClips,
            outputURL: defaultOut,
            ffmpegAvailable: ffmpegAvailable
        )
    }

    public func chooseDestinationAndMerge() {
        refreshMergePlan()
        guard let initialPlan = mergePlan, initialPlan.canMerge, let first = mergeClips.first else {
            mergeError = mergePlan?.blockingIssues.first?.message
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
            clips: mergeClips,
            outputURL: outURL,
            ffmpegAvailable: ffmpegAvailable
        )
        mergePlan = finalPlan
        guard finalPlan.canMerge else {
            mergeError = finalPlan.blockingIssues.first?.message
            return
        }

        mergeError = nil
        isMerging = true
        mergeProgress = ExportProgress(
            fractionCompleted: 0,
            stageDescription: "Preparing merge…",
            currentSegment: 1,
            totalSegments: finalPlan.clips.count
        )

        mergeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.merger.merge(plan: finalPlan) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.mergeProgress = progress
                    }
                }
                guard !Task.isCancelled else { return }
                self.isMerging = false
                self.mergeProgress = nil
                self.lastMergedURL = result.outputURL
                self.lastExportedURL = result.outputURL
                self.isShowingMergeSheet = false
                self.showToast("Merged \(result.outputURL.lastPathComponent)")
            } catch is CancellationError {
                self.isMerging = false
                self.mergeProgress = nil
                self.showToast("Merge cancelled")
            } catch {
                self.isMerging = false
                self.mergeProgress = nil
                self.mergeError = error.localizedDescription
            }
        }
    }

    public func cancelMerge() {
        mergeTask?.cancel()
    }

    public func revealLastExportInFinder() {
        guard let url = lastExportedURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func revealSourceInFinder() {
        guard let url = sourceURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Window & Termination

    public func toggleFullScreen() {
        NSApp.keyWindow?.toggleFullScreen(nil)
    }

    public func prepareToTerminate(completion: @escaping @MainActor () -> Void) {
        persistCurrentSession()

        guard isExporting || isMerging else {
            playbackController.shutdown()
            completion()
            return
        }

        let alert = NSAlert()
        alert.messageText = isMerging ? "Merge in Progress" : "Export in Progress"
        alert.informativeText = "FastCut is currently running a lossless FFmpeg operation. Quitting now will cancel it and clean up temporary files."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel & Quit")
        alert.addButton(withTitle: "Continue")

        if alert.runModal() == .alertFirstButtonReturn {
            exportTask?.cancel()
            mergeTask?.cancel()
            playbackController.shutdown()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                completion()
            }
        }
    }

    // MARK: - Helpers

    public static func suggestedOutputURL(
        for sourceURL: URL,
        suffix: String = "_cut",
        containerExtension: String? = nil
    ) -> URL {
        let dir = sourceURL.deletingLastPathComponent()
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        let ext = (containerExtension?.isEmpty == false ? containerExtension! : nil)
            ?? (sourceURL.pathExtension.isEmpty ? "mp4" : sourceURL.pathExtension)
        var candidate = dir.appendingPathComponent("\(stem)\(suffix).\(ext)")
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(stem)\(suffix)_\(counter).\(ext)")
            counter += 1
        }
        return candidate
    }

    private func persistCurrentSession() {
        guard let session else { return }
        sessionStore.save(session: session, playheadTime: currentTime)
    }

    private func ensureSessionReadyFromPlaybackIfNeeded() {
        if session == nil, let sourceURL, playbackController.duration > .zero {
            session = EditSession(sourceURL: sourceURL, duration: playbackController.duration)
        }
    }

    private func isCancelledError(_ error: ProcessError) -> Bool {
        if case .cancelled = error { return true }
        return false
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
