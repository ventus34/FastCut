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

    public let playbackController = PlaybackController()
    public let timeline: TimelineCoordinator
    public let export: ExportCoordinator
    public let merge: MergeCoordinator
    public let settings: AppSettings
    public let exportQueue: ExportJobQueue

    public private(set) var sourceURL: URL?
    public private(set) var session: EditSession? {
        didSet {
            recomputePreviewExportPlan()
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
    public private(set) var ffmpegAvailable: Bool
    public private(set) var isProbing: Bool = false
    public private(set) var isIndexingKeyframes: Bool = false
    public private(set) var isRemuxingPreview: Bool = false
    public private(set) var probeError: String?

    public private(set) var resumeAvailability: SessionAvailability = .none
    public var isDropTargeted: Bool = false
    public private(set) var toast: ToastMessage?
    public var isShowingShortcutsSheet: Bool = false
    public var isShowingDetectionSheet: Bool = false
    public var isShowingSplitSheet: Bool = false
    public var isShowingSegmentsPopover: Bool = false
    public var isShowingQueuePopover: Bool = false
    public var isTimecodeJumpFocused: Bool = false
    public var timecodeJumpText: String = ""

    public private(set) var isDetecting: Bool = false
    public private(set) var pendingDetectionResult: DetectionResult?
    public private(set) var detectionError: String?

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
        }
    }

    private let mediaProbe: MediaProbe
    private let sessionStore: SessionPersistenceStore
    private let mediaDetector: MediaDetector
    private let snapshotExporter: SnapshotExporter
    private let previewRemuxer: PreviewRemuxer
    private let ffmpegAvailableProvider: @Sendable () -> Bool
    private let onSessionSaved: (@MainActor () -> Void)?

    private var sessionGeneration: Int = 0
    private var probeTask: Task<Void, Never>?
    private var keyframeTask: Task<Void, Never>?
    private var remuxTask: Task<Void, Never>?
    private var detectionTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var tempPreviewURL: URL?
    private var keyboardMonitor: KeyboardMonitor?

    public init(
        mediaProbe: MediaProbe = MediaProbe(),
        exporter: StreamCopyExporter = StreamCopyExporter(),
        smartCutExporter: SmartCutExporter = SmartCutExporter(),
        merger: StreamCopyMerger = StreamCopyMerger(),
        framePreviewExtractor: FramePreviewExtractor = FramePreviewExtractor(),
        sessionStore: SessionPersistenceStore = SessionPersistenceStore(),
        settings: AppSettings? = nil,
        exportQueue: ExportJobQueue? = nil,
        mediaDetector: MediaDetector = MediaDetector(),
        snapshotExporter: SnapshotExporter = SnapshotExporter(),
        previewRemuxer: PreviewRemuxer = PreviewRemuxer(),
        ffmpegAvailableProvider: @escaping @Sendable () -> Bool = { ToolLocator.locate("ffmpeg") != nil },
        onSessionSaved: (@MainActor () -> Void)? = nil
    ) {
        let resolvedSettings = settings ?? AppSettings()
        let resolvedQueue = exportQueue ?? ExportJobQueue(
            exporter: exporter,
            smartCutExporter: smartCutExporter,
            merger: merger
        )
        self.mediaProbe = mediaProbe
        self.sessionStore = sessionStore
        self.settings = resolvedSettings
        self.exportQueue = resolvedQueue
        self.mediaDetector = mediaDetector
        self.snapshotExporter = snapshotExporter
        self.previewRemuxer = previewRemuxer
        self.ffmpegAvailableProvider = ffmpegAvailableProvider
        self.onSessionSaved = onSessionSaved
        self.ffmpegAvailable = ffmpegAvailableProvider()
        self.timeline = TimelineCoordinator(framePreviewExtractor: framePreviewExtractor)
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

        self.resumeAvailability = sessionStore.loadAvailability()
        self.playbackController.keptSegmentsProvider = { [weak self] in
            self?.session?.segments ?? []
        }
        self.playbackController.onPreviewTimeChanged = { [weak self] time in
            guard let self else { return }
            self.timeline.schedulePreviewFrame(
                for: self.sourceURL,
                at: time,
                isPreviewOnly: self.playbackController.isPreviewOnly
            )
        }
    }

    public var windowTitle: String {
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

    public var isModalOrBusy: Bool {
        export.isShowingSheet || export.isExporting
            || merge.isShowingSheet || merge.isMerging
            || isShowingShortcutsSheet || isShowingDetectionSheet
            || isShowingSplitSheet || isTimecodeJumpFocused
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
        // Use a synthetic non-colliding placeholder URL so rendering never hits disk I/O.
        let ext = mediaInfo.defaultOutputContainer.fileExtension
        let placeholder = session.sourceURL
            .deletingPathExtension()
            .appendingPathExtension("fastcut_preview.\(ext)")
        previewExportPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: placeholder,
            ffmpegAvailable: ffmpegAvailable,
            operation: .singleFile,
            mode: .streamCopy,
            outputContainer: mediaInfo.defaultOutputContainer,
            externalAudioInfo: export.externalAudioInfo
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
                exportSnapshot: { [weak self] in self?.exportSnapshot() },
                openFile: { [weak self] in self?.openVideoPicker() },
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
                toggleShortcuts: { [weak self] in self?.isShowingShortcutsSheet.toggle() },
                toggleFullScreen: { [weak self] in self?.toggleFullScreen() },
                shouldIgnoreEvents: { [weak self] in
                    self?.isModalOrBusy == true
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
        guard !export.isExporting && !merge.isMerging else {
            showToast("Finish or cancel active export before opening another file", isError: true)
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.mpeg4Movie, .quickTimeMovie, .movie, .audiovisualContent]
        for ext in ["mkv", "webm", "ts", "mts"] {
            if let ut = UTType(filenameExtension: ext) { types.append(ut) }
        }
        panel.allowedContentTypes = types
        panel.message = "Select a video file to trim losslessly"
        panel.prompt = "Open"

        if panel.runModal() == .OK, let url = panel.url {
            openVideo(url: url)
        }
    }

    public func handleDroppedURLs(_ urls: [URL]) {
        let existingFiles = urls.filter { url in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
        }
        guard !existingFiles.isEmpty else {
            showToast("Drop video files rather than folders", isError: true)
            return
        }
        if existingFiles.count >= 2 {
            openMergeSheet(with: existingFiles)
        } else if let first = existingFiles.first {
            openVideo(url: first)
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
        guard !export.isExporting && !merge.isMerging else {
            showToast("Finish or cancel active operation before switching videos", isError: true)
            return
        }

        let standardized = url.standardizedFileURL
        sessionGeneration += 1
        let generation = sessionGeneration

        probeTask?.cancel()
        keyframeTask?.cancel()
        remuxTask?.cancel()
        detectionTask?.cancel()
        cleanupTempPreview()
        timeline.reset()
        export.resetLastExportedURL()

        pendingDetectionResult = nil
        detectionError = nil
        isDetecting = false
        isRemuxingPreview = false

        sourceURL = standardized
        session = savedSession?.toEditSession()
        history.clear()
        mediaInfo = nil
        keyframeIndex = nil
        probeError = nil
        isProbing = true
        isIndexingKeyframes = false

        let restoredTime = savedSession.flatMap { saved in
            session.map { saved.playheadTime.cmTime.clamped(to: $0.sourceRange) }
        }
        playbackController.load(url: standardized, initialTime: restoredTime)

        probeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let info = try await self.mediaProbe.probe(url: standardized)
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }

                self.mediaInfo = info
                self.isProbing = false
                self.export.selectedOutputContainer = info.defaultOutputContainer

                let effectiveDuration = info.duration > .zero ? info.duration : self.playbackController.duration
                if effectiveDuration > .zero {
                    self.session = self.session?.withSourceDuration(effectiveDuration)
                        ?? EditSession(sourceURL: standardized, duration: effectiveDuration)
                    if savedSession != nil {
                        self.showToast("Resumed session for \(standardized.lastPathComponent)")
                    }
                }

                let playhead = self.currentTime
                let clampedPlayhead = self.session.map { playhead.clamped(to: $0.sourceRange) } ?? playhead

                if !info.isAVPlayerNativelyPlayable {
                    self.playbackController.configurePreviewOnly(
                        duration: effectiveDuration,
                        nominalFPS: info.primaryVideo?.nominalFPS,
                        initialTime: clampedPlayhead
                    )
                    self.timeline.scheduleThumbnails(for: standardized, duration: effectiveDuration)
                    if self.settings.autoRemuxPreviewForMKV, PreviewRemuxer.canRemuxForNativePreview(info) {
                        self.startPreviewRemux(for: info, generation: generation)
                    }
                } else {
                    self.timeline.scheduleThumbnails(for: standardized, duration: effectiveDuration)
                    if playhead != clampedPlayhead {
                        self.playbackController.seek(to: clampedPlayhead)
                    }
                }

                self.scheduleWaveformIfNeeded()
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

    public func scheduleWaveformIfNeeded() {
        guard settings.showWaveform,
              let url = sourceURL,
              let info = mediaInfo,
              !info.audioStreams.isEmpty else {
            timeline.clearWaveform()
            return
        }
        let trackIdx = min(playbackController.selectedPreviewAudioIndex, info.audioStreams.count - 1)
        let streamIndex = info.audioStreams[max(0, trackIdx)].index
        let dur = duration > .zero ? duration : info.duration
        timeline.scheduleWaveform(for: url, audioStreamIndex: streamIndex, duration: dur)
    }

    public func toggleShowWaveform() {
        settings.showWaveform.toggle()
        scheduleWaveformIfNeeded()
    }

    // MARK: - Transport, Audio & Zoom

    public func scrub(to time: CMTime) {
        playbackController.pause()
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
        playbackController.selectPreviewAudioTrack(at: index)
        scheduleWaveformIfNeeded()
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
            isNativelyPlayable: mediaInfo?.isAVPlayerNativelyPlayable != false
        )
    }

    public func zoomOut() {
        timeline.zoomOut(
            url: sourceURL,
            duration: duration,
            isNativelyPlayable: mediaInfo?.isAVPlayerNativelyPlayable != false
        )
    }

    public func resetZoom() {
        timeline.resetZoom(
            url: sourceURL,
            duration: duration,
            isNativelyPlayable: mediaInfo?.isAVPlayerNativelyPlayable != false
        )
    }

    public func setTimelineZoom(_ newZoom: Double) {
        timeline.setZoom(
            newZoom,
            url: sourceURL,
            duration: duration,
            isNativelyPlayable: mediaInfo?.isAVPlayerNativelyPlayable != false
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
        let previous = currentSession
        let target = snappedTimeIfEnabled(currentTime.clamped(to: currentSession.sourceRange))
        guard currentSession.trimStart(to: target) else {
            showToast("Move playhead right of start to trim start", isError: true)
            return
        }
        history.record(previousSession: previous, actionDescription: "Trim start")
        playbackController.pause()
        session = currentSession
        persistCurrentSession()
        showToast("Trimmed start to \(TimeFormatting.formatTimecode(target))")
    }

    public func trimEndToPlayhead() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let previous = currentSession
        let target = snappedTimeIfEnabled(currentTime.clamped(to: currentSession.sourceRange))
        guard currentSession.trimEnd(to: target) else {
            showToast("Move playhead left of end to trim end", isError: true)
            return
        }
        history.record(previousSession: previous, actionDescription: "Trim end")
        playbackController.pause()
        session = currentSession
        persistCurrentSession()
        showToast("Trimmed end at \(TimeFormatting.formatTimecode(target))")
    }

    public func splitAtPlayhead() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let previous = currentSession
        let target = snappedTimeIfEnabled(currentTime.clamped(to: currentSession.sourceRange))
        guard currentSession.split(at: target) else {
            showToast("Place playhead inside a kept segment to split", isError: true)
            return
        }
        history.record(previousSession: previous, actionDescription: "Split segment")
        playbackController.pause()
        session = currentSession
        persistCurrentSession()
        showToast("Split at \(TimeFormatting.formatTimecode(target))")
    }

    public func toggleSegmentAtPlayhead() {
        toggleSegment(at: currentTime)
    }

    public func toggleSegment(at time: CMTime) {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let previous = currentSession
        guard currentSession.toggleSegment(at: time) else { return }
        history.record(previousSession: previous, actionDescription: "Toggle segment")
        playbackController.pause()
        session = currentSession
        persistCurrentSession()
    }

    public func invertSelection() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let previous = currentSession
        guard currentSession.invertSelection() else {
            showToast("Nothing to invert", isError: true)
            return
        }
        history.record(previousSession: previous, actionDescription: "Invert selection")
        playbackController.pause()
        session = currentSession
        persistCurrentSession()
        showToast("Inverted kept/removed ranges")
    }

    public func removeSegment(id: UUID) {
        guard var currentSession = session else { return }
        let previous = currentSession
        guard currentSession.removeSegment(id: id) else { return }
        history.record(previousSession: previous, actionDescription: "Remove segment")
        session = currentSession
        persistCurrentSession()
        refreshActiveExportPlan()
    }

    public func setSegmentLabel(_ label: String?, for id: UUID) {
        guard var currentSession = session else { return }
        let previous = currentSession
        guard currentSession.setSegmentLabel(label, for: id) else { return }
        history.record(previousSession: previous, actionDescription: "Rename segment")
        session = currentSession
        persistCurrentSession()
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

    public func moveSegmentOrder(id: UUID, by delta: Int) {
        guard var currentSession = session else { return }
        let previous = currentSession
        guard currentSession.moveSegmentOrder(id: id, by: delta) else { return }
        history.record(previousSession: previous, actionDescription: "Reorder segments")
        session = currentSession
        persistCurrentSession()
        refreshActiveExportPlan()
    }

    public func rotateClockwise() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let previous = currentSession
        currentSession.rotateClockwise()
        history.record(previousSession: previous, actionDescription: "Rotate 90° CW")
        session = currentSession
        persistCurrentSession()
        refreshActiveExportPlan()
        showToast("Lossless Rotation: \(currentSession.rotationDeltaDegrees)°")
    }

    public func rotateCounterClockwise() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let previous = currentSession
        currentSession.rotateCounterClockwise()
        history.record(previousSession: previous, actionDescription: "Rotate 90° CCW")
        session = currentSession
        persistCurrentSession()
        refreshActiveExportPlan()
        showToast("Lossless Rotation: \(currentSession.rotationDeltaDegrees)°")
    }

    public func setRotationDelta(_ degrees: Int) {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let normalized = EditSession.normalizeRotation(degrees)
        guard currentSession.rotationDeltaDegrees != normalized else { return }
        let previous = currentSession
        currentSession.rotationDeltaDegrees = normalized
        history.record(previousSession: previous, actionDescription: "Change rotation")
        session = currentSession
        persistCurrentSession()
        refreshActiveExportPlan()
    }

    public func setStripMetadata(_ strip: Bool) {
        guard var currentSession = session, currentSession.stripMetadata != strip else { return }
        currentSession.stripMetadata = strip
        session = currentSession
        persistCurrentSession()
        refreshActiveExportPlan()
    }

    public func chooseExternalAudio() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.audio, .mpeg4Audio, .mp3, .wav, .aiff]
        for ext in ["m4a", "opus", "flac", "ac3", "mka", "aac"] {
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
        currentSession.externalAudioURL = url?.standardizedFileURL
        if url == nil {
            currentSession.replaceSourceAudioWithExternal = false
        }
        session = currentSession
        persistCurrentSession()
        export.probeExternalAudio(url: url, mediaProbe: mediaProbe) { [weak self] in
            self?.recomputePreviewExportPlan()
            self?.refreshActiveExportPlan()
        }
    }

    public func setReplaceSourceAudioWithExternal(_ replace: Bool) {
        guard var currentSession = session else { return }
        currentSession.replaceSourceAudioWithExternal = replace
        session = currentSession
        persistCurrentSession()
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
        currentSession.externalSubtitleURL = url?.standardizedFileURL
        session = currentSession
        persistCurrentSession()
        refreshActiveExportPlan()
    }

    public func removeSelection() {
        guard var currentSession = session,
              let selection = currentSession.selection else {
            showToast("Set both A and B markers first", isError: true)
            return
        }
        let previous = currentSession
        let durText = TimeFormatting.formatTimecode(selection.duration)
        guard currentSession.removeSelection() else {
            showToast("That range is already removed", isError: true)
            return
        }
        history.record(previousSession: previous, actionDescription: "Remove \(durText)")
        playbackController.pause()
        session = currentSession
        persistCurrentSession()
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
        let previous = currentSession
        let durText = TimeFormatting.formatTimecode(selection.duration)
        guard currentSession.keepOnlySelection() else { return }
        guard !currentSession.segments.isEmpty else {
            showToast("Use Keep / Add Segment for this range", isError: true)
            return
        }
        history.record(previousSession: previous, actionDescription: "Keep only \(durText)")
        playbackController.pause()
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
        detectionTask?.cancel()
        isDetecting = true
        detectionError = nil

        detectionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result: DetectionResult
                switch kind {
                case .silence:
                    result = try await self.mediaDetector.detectSilence(
                        url: url,
                        duration: mediaDuration,
                        noiseDB: noiseDB,
                        minDuration: minDuration
                    )
                case .blackFrames:
                    result = try await self.mediaDetector.detectBlackFrames(
                        url: url,
                        duration: mediaDuration,
                        minDuration: minDuration,
                        pixelThreshold: pixelThreshold
                    )
                case .sceneChanges:
                    result = try await self.mediaDetector.detectSceneChanges(
                        url: url,
                        duration: mediaDuration,
                        threshold: sceneThreshold
                    )
                }
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.pendingDetectionResult = result
                self.isDetecting = false
            } catch is CancellationError {
                self.isDetecting = false
            } catch let procErr as ProcessError where {
                if case .cancelled = procErr { return true }
                return false
            }() {
                self.isDetecting = false
            } catch {
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.isDetecting = false
                self.detectionError = error.localizedDescription
            }
        }
    }

    public func cancelDetection() {
        detectionTask?.cancel()
        isDetecting = false
    }

    public func clearDetection() {
        detectionTask?.cancel()
        isDetecting = false
        pendingDetectionResult = nil
        detectionError = nil
    }

    public func applyDetectionAsRemove() {
        guard var currentSession = session,
              let result = pendingDetectionResult,
              !result.ranges.isEmpty else { return }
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
        pendingDetectionResult = nil
        isShowingDetectionSheet = false
        persistCurrentSession()
        showToast("Removed \(result.ranges.count) detected section(s)")
    }

    public func applyDetectionAsSplits() {
        guard var currentSession = session, let result = pendingDetectionResult else { return }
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
        pendingDetectionResult = nil
        isShowingDetectionSheet = false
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
        isShowingSplitSheet = false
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
        isShowingSplitSheet = false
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
        isShowingSplitSheet = false
        persistCurrentSession()
        showToast("Split into \(currentSession.segments.count) segments")
    }

    public func exportSnapshot(format: SnapshotFormat = .png) {
        guard let url = sourceURL else {
            showToast("Open a video first", isError: true)
            return
        }
        playbackController.pause()
        let time = currentTime
        let stem = url.deletingPathExtension().lastPathComponent
        let defaultName = "\(stem)_frame.\(format.fileExtension)"

        let panel = NSSavePanel()
        panel.directoryURL = settings.defaultOutputDirectoryURL ?? url.deletingLastPathComponent()
        panel.nameFieldStringValue = defaultName
        panel.allowedContentTypes = [format.utType]
        panel.canCreateDirectories = true
        panel.prompt = "Save Snapshot"
        panel.message = "Save current frame as \(format.displayName)"

        guard panel.runModal() == .OK, let destURL = panel.url else { return }
        let isPlayable = mediaInfo?.isAVPlayerNativelyPlayable ?? !playbackController.isPreviewOnly
        let rotDelta = session?.rotationDeltaDegrees ?? 0

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.snapshotExporter.exportSnapshot(
                    from: url,
                    at: time,
                    to: destURL,
                    format: format,
                    isAVPlayerPlayable: isPlayable,
                    rotationDeltaDegrees: rotDelta
                )
                self.showToast("Saved snapshot: \(destURL.lastPathComponent)")
            } catch {
                self.showToast("Snapshot failed: \(error.localizedDescription)", isError: true)
            }
        }
    }

    public func copyYouTubeChapters() {
        guard let session, !session.orderedSegments.isEmpty else {
            showToast("No segments to copy as chapters", isError: true)
            return
        }
        let text = CutListCodec.exportYouTubeChapters(segments: session.orderedSegments)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showToast("Copied YouTube chapters (\(session.orderedSegments.count) entries)")
    }

    public func exportCutList(format: CutListExportFormat) {
        guard let session else { return }
        let stem = session.sourceURL.deletingPathExtension().lastPathComponent
        let panel = NSSavePanel()
        panel.directoryURL = session.sourceURL.deletingLastPathComponent()
        panel.nameFieldStringValue = "\(stem)_cuts.\(format.fileExtension)"
        if let ut = UTType(filenameExtension: format.fileExtension) {
            panel.allowedContentTypes = [ut]
        }
        panel.prompt = "Export Cut List"
        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        do {
            let data: Data
            switch format {
            case .json:
                data = try CutListCodec.exportJSON(session: session)
            case .csv:
                data = Data(CutListCodec.exportCSV(segments: session.orderedSegments).utf8)
            case .edl:
                let fps = mediaInfo?.primaryVideo?.nominalFPS ?? 30.0
                data = Data(CutListCodec.exportEDL(segments: session.orderedSegments, title: stem, fps: fps).utf8)
            }
            try data.write(to: destURL, options: .atomic)
            showToast("Exported \(destURL.lastPathComponent)")
        } catch {
            showToast("Export failed: \(error.localizedDescription)", isError: true)
        }
    }

    public func importCutList() {
        guard var currentSession = session else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.json, .commaSeparatedText, .plainText]
        if let csv = UTType(filenameExtension: "csv") { types.append(csv) }
        panel.allowedContentTypes = types
        panel.prompt = "Import Cut List"
        guard panel.runModal() == .OK, let fileURL = panel.url else { return }

        do {
            let data = try Data(contentsOf: fileURL)
            let imported: [VideoSegment]
            if fileURL.pathExtension.lowercased() == "json" {
                imported = try CutListCodec.importJSON(data, sourceRange: currentSession.sourceRange)
            } else {
                let text = String(decoding: data, as: UTF8.self)
                imported = try CutListCodec.importCSV(text, sourceRange: currentSession.sourceRange)
            }
            let previous = currentSession
            currentSession.segments = imported
            currentSession.segmentOrder = nil
            currentSession.clearSelection()
            history.record(previousSession: previous, actionDescription: "Import cut list")
            session = currentSession
            persistCurrentSession()
            showToast("Imported \(imported.count) segment(s)")
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    // MARK: - Export & Merge Delegation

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
        export.openSheet(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            initialOperation: initialOperation,
            settings: settings
        )
    }

    public func refreshActiveExportPlan() {
        export.refreshPlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            settings: settings
        )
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

    public func openMergeSheet() {
        guard !export.isExporting && !merge.isMerging else { return }
        merge.openSheet(initialURL: sourceURL, initialMediaInfo: mediaInfo)
    }

    public func openMergeSheet(with urls: [URL]) {
        guard !export.isExporting && !merge.isMerging else { return }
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

    public func shutdownResources() {
        probeTask?.cancel()
        keyframeTask?.cancel()
        remuxTask?.cancel()
        detectionTask?.cancel()
        stopKeyboardMonitoring()
        playbackController.shutdown()
        cleanupTempPreview()
    }

    public func prepareToTerminate(completion: @escaping @MainActor () -> Void) -> NSApplication.TerminateReply {
        persistCurrentSession()

        guard export.isExporting || merge.isMerging || exportQueue.hasActiveJobs else {
            shutdownResources()
            return .terminateNow
        }

        let alert = NSAlert()
        alert.messageText = merge.isMerging ? "Merge in Progress" : "Export in Progress"
        alert.informativeText = "FastCut is currently running a lossless FFmpeg operation. Quitting now will cancel it and clean up temporary files."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel & Quit")
        alert.addButton(withTitle: "Continue")

        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }

        let exportTask = export.cancelExport()
        let mergeTask = merge.cancelMerge()
        Task { @MainActor in
            await exportTask?.value
            await mergeTask?.value
            await exportQueue.cancelAllAndWait()
            shutdownResources()
            completion()
        }
        return .terminateLater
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
