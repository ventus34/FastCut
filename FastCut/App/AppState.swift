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
    public let timeline: TimelineCoordinator
    public let export: ExportCoordinator
    public let merge: MergeCoordinator

    public private(set) var sourceURL: URL?
    public private(set) var session: EditSession?
    public private(set) var history = EditHistory(maxDepth: 100)
    public private(set) var mediaInfo: MediaInfo?
    public private(set) var keyframeIndex: KeyframeIndex?
    public private(set) var isProbing: Bool = false
    public private(set) var isIndexingKeyframes: Bool = false
    public private(set) var probeError: String?

    public private(set) var resumeAvailability: SessionAvailability = .none
    public var isDropTargeted: Bool = false
    public private(set) var toast: ToastMessage?
    public var isShowingShortcutsSheet: Bool = false
    public var skipRemovedDuringPlayback: Bool = false {
        didSet {
            playbackController.skipRemovedDuringPlayback = skipRemovedDuringPlayback
        }
    }

    private let mediaProbe: MediaProbe
    private let sessionStore: SessionPersistenceStore
    private let ffmpegAvailableProvider: @Sendable () -> Bool

    private var sessionGeneration: Int = 0
    private var probeTask: Task<Void, Never>?
    private var keyframeTask: Task<Void, Never>?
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
        self.sessionStore = sessionStore
        self.ffmpegAvailableProvider = ffmpegAvailableProvider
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
    public var ffmpegAvailable: Bool { ffmpegAvailableProvider() }

    public var previewExportPlan: ExportPlan? {
        guard let session, let mediaInfo else { return nil }
        return ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: ExportCoordinator.suggestedOutputURL(
                for: session.sourceURL,
                containerExtension: mediaInfo.defaultOutputContainer.fileExtension
            ),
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
                keepSelection: { [weak self] in self?.keepSelection() },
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
                    return self.export.isShowingSheet || self.export.isExporting
                        || self.merge.isShowingSheet || self.merge.isMerging
                        || self.isShowingShortcutsSheet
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
        guard !export.isExporting && !merge.isMerging else {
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
        case .available(let s), .sourceModified(let s):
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
        guard !export.isExporting else {
            showToast("Finish or cancel export before switching videos", isError: true)
            return
        }

        let standardized = url.standardizedFileURL
        sessionGeneration += 1
        let generation = sessionGeneration

        probeTask?.cancel()
        keyframeTask?.cancel()
        timeline.reset()
        export.resetLastExportedURL()

        sourceURL = standardized
        session = savedSession?.toEditSession()
        history.clear()
        mediaInfo = nil
        keyframeIndex = nil
        probeError = nil
        isProbing = true
        isIndexingKeyframes = false

        playbackController.load(url: standardized)
        if let savedSession, let session {
            playbackController.seek(to: savedSession.playheadTime.cmTime.clamped(to: session.sourceRange))
        }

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
                        nominalFPS: info.primaryVideo?.nominalFPS
                    )
                    if clampedPlayhead > .zero {
                        self.playbackController.seek(to: clampedPlayhead)
                    }
                } else {
                    self.timeline.scheduleThumbnails(for: standardized, duration: effectiveDuration)
                    if playhead != clampedPlayhead {
                        self.playbackController.seek(to: clampedPlayhead)
                    }
                }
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

    // MARK: - Transport & Zoom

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
        showToast("Undo: \(desc)")
    }

    public func redo() {
        guard var currentSession = session,
              let desc = history.redo(currentSession: &currentSession) else { return }
        session = currentSession
        persistCurrentSession()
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
            initialOperation: initialOperation
        )
    }

    public func refreshActiveExportPlan() {
        export.refreshPlan(session: session, mediaInfo: mediaInfo, keyframeIndex: keyframeIndex)
    }

    public func chooseDestinationAndExport() {
        guard let session, let mediaInfo else { return }
        export.chooseDestinationAndExport(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            onSuccess: { [weak self] msg in self?.showToast(msg) },
            onCancel: { [weak self] in self?.showToast("Export cancelled") }
        )
    }

    public func openMergeSheet() {
        guard !export.isExporting && !merge.isMerging else { return }
        merge.openSheet(initialURL: sourceURL, initialMediaInfo: mediaInfo)
    }

    public func chooseDestinationAndMerge() {
        merge.chooseDestinationAndMerge(
            onSuccess: { [weak self] outputURL in
                self?.export.recordMergedOutput(outputURL)
                self?.showToast("Merged \(outputURL.lastPathComponent)")
            },
            onCancel: { [weak self] in
                self?.showToast("Merge cancelled")
            }
        )
    }

    // MARK: - Window & Termination

    public func toggleFullScreen() {
        NSApp.keyWindow?.toggleFullScreen(nil)
    }

    public func prepareToTerminate(completion: @escaping @MainActor () -> Void) -> NSApplication.TerminateReply {
        persistCurrentSession()

        guard export.isExporting || merge.isMerging else {
            playbackController.shutdown()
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
            playbackController.shutdown()
            completion()
        }
        return .terminateLater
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
