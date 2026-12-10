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
        "mp4", "mov", "m4v", "mkv", "avi", "webm", "ts", "mts"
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

    public var isDropTargeted: Bool = false
    public private(set) var toast: ToastMessage?
    public var timelineZoom: Double = 1.0

    public var isShowingExportSheet: Bool = false
    public private(set) var activeExportPlan: ExportPlan?
    public private(set) var exportProgress: ExportProgress?
    public private(set) var isExporting: Bool = false
    public private(set) var exportError: String?
    public private(set) var lastExportedURL: URL?

    private let mediaProbe: MediaProbe
    private let exporter: StreamCopyExporter
    private let ffmpegAvailableProvider: @Sendable () -> Bool

    private var sessionGeneration: Int = 0
    private var probeTask: Task<Void, Never>?
    private var keyframeTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var keyboardMonitor: KeyboardMonitor?

    public init(
        mediaProbe: MediaProbe = MediaProbe(),
        exporter: StreamCopyExporter = StreamCopyExporter(),
        ffmpegAvailableProvider: @escaping @Sendable () -> Bool = { ToolLocator.locate("ffmpeg") != nil }
    ) {
        self.mediaProbe = mediaProbe
        self.exporter = exporter
        self.ffmpegAvailableProvider = ffmpegAvailableProvider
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
            outputURL: Self.suggestedOutputURL(for: session.sourceURL),
            ffmpegAvailable: ffmpegAvailable
        )
    }

    // MARK: - Keyboard Monitoring

    public func startKeyboardMonitoring() {
        guard keyboardMonitor == nil else { return }
        let monitor = KeyboardMonitor(
            actions: KeyboardMonitor.Actions(
                togglePlayPause: { [weak self] in self?.playbackController.togglePlayPause() },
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
                jumpStart: { [weak self] in self?.playbackController.jumpToStart() },
                jumpEnd: { [weak self] in self?.playbackController.jumpToEnd() },
                toggleFullScreen: { [weak self] in self?.toggleFullScreen() },
                shouldIgnoreEvents: { [weak self] in
                    guard let self else { return false }
                    return self.isShowingExportSheet || self.isExporting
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

    // MARK: - File Opening & Drop

    public func openVideoPicker() {
        guard !isExporting else {
            showToast("Finish or cancel export before opening another file", isError: true)
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie, .movie, .audiovisualContent]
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

    public func openVideo(url: URL) {
        guard !isExporting else {
            showToast("Finish or cancel export before switching videos", isError: true)
            return
        }

        let standardized = url.standardizedFileURL
        sessionGeneration += 1
        let generation = sessionGeneration

        probeTask?.cancel()
        keyframeTask?.cancel()

        sourceURL = standardized
        session = nil
        history.clear()
        mediaInfo = nil
        keyframeIndex = nil
        probeError = nil
        isProbing = true
        isIndexingKeyframes = false
        timelineZoom = 1.0
        lastExportedURL = nil

        playbackController.load(url: standardized)

        probeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let info = try await self.mediaProbe.probe(url: standardized)
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }

                self.mediaInfo = info
                self.isProbing = false

                let effectiveDuration = info.duration > .zero ? info.duration : self.playbackController.duration
                if effectiveDuration > .zero {
                    self.session = EditSession(sourceURL: standardized, duration: effectiveDuration)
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
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.isIndexingKeyframes = false
                self.showToast("Keyframe scan failed: \(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: - Transport Helpers

    public func seek(to time: CMTime) {
        playbackController.seek(to: time, exact: true)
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
        showToast("Mark A: \(TimeFormatting.formatTimecode(target))")
    }

    public func setMarkB() {
        ensureSessionReadyFromPlaybackIfNeeded()
        guard var currentSession = session else { return }
        let target = currentTime.clamped(to: currentSession.sourceRange)
        currentSession.setMarkB(target)
        session = currentSession
        showToast("Mark B: \(TimeFormatting.formatTimecode(target))")
    }

    public func clearSelection() {
        guard var currentSession = session,
              currentSession.markA != nil || currentSession.markB != nil else { return }
        currentSession.clearSelection()
        session = currentSession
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
        showToast("Kept \(durText)")
    }

    public func resetEdits() {
        guard var currentSession = session, currentSession.hasEdits else { return }
        let previous = currentSession
        guard currentSession.resetEdits() else { return }
        history.record(previousSession: previous, actionDescription: "Reset edits")
        session = currentSession
        showToast("Reset all cuts")
    }

    public func undo() {
        guard var currentSession = session,
              let desc = history.undo(currentSession: &currentSession) else { return }
        session = currentSession
        showToast("Undo: \(desc)")
    }

    public func redo() {
        guard var currentSession = session,
              let desc = history.redo(currentSession: &currentSession) else { return }
        session = currentSession
        showToast("Redo: \(desc)")
    }

    // MARK: - Timeline Zoom

    public func zoomIn() {
        timelineZoom = min(32.0, timelineZoom * 1.5)
    }

    public func zoomOut() {
        timelineZoom = max(1.0, timelineZoom / 1.5)
    }

    public func resetZoom() {
        timelineZoom = 1.0
    }

    // MARK: - Export Flow

    public func openExportSheet() {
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

        let defaultOut = Self.suggestedOutputURL(for: session.sourceURL)
        activeExportPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: defaultOut,
            ffmpegAvailable: ffmpegAvailable
        )
        isShowingExportSheet = true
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

        let initialPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: Self.suggestedOutputURL(for: session.sourceURL),
            ffmpegAvailable: ffmpegAvailable
        )
        guard initialPlan.canExport else {
            activeExportPlan = initialPlan
            exportError = initialPlan.blockingIssues.first?.message
            return
        }

        let panel = NSSavePanel()
        panel.directoryURL = session.sourceURL.deletingLastPathComponent()
        panel.nameFieldStringValue = Self.suggestedOutputURL(for: session.sourceURL).lastPathComponent
        panel.canCreateDirectories = true
        if let utType = UTType(filenameExtension: initialPlan.containerExtension) {
            panel.allowedContentTypes = [utType]
        }
        panel.prompt = "Export"
        panel.message = "Choose destination for lossless Stream Copy export"

        guard panel.runModal() == .OK, let chosenURL = panel.url else {
            return
        }

        let finalPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: chosenURL,
            ffmpegAvailable: ffmpegAvailable
        )
        activeExportPlan = finalPlan

        guard finalPlan.canExport else {
            exportError = finalPlan.blockingIssues.first?.message
            return
        }

        startExport(plan: finalPlan, sourceRange: session.sourceRange)
    }

    private func startExport(plan: ExportPlan, sourceRange: CMTimeRange) {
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
                let result = try await self.exporter.export(plan: plan, sourceRange: sourceRange) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.exportProgress = progress
                    }
                }
                guard !Task.isCancelled else { return }
                self.isExporting = false
                self.exportProgress = nil
                self.lastExportedURL = result.outputURL
                self.isShowingExportSheet = false
                self.showToast("Exported \(result.outputURL.lastPathComponent)")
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
        guard isExporting else {
            playbackController.shutdown()
            completion()
            return
        }

        let alert = NSAlert()
        alert.messageText = "Export in Progress"
        alert.informativeText = "FastCut is currently exporting a video. Quitting now will cancel the export and remove temporary files."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel Export & Quit")
        alert.addButton(withTitle: "Keep Exporting")

        if alert.runModal() == .alertFirstButtonReturn {
            exportTask?.cancel()
            playbackController.shutdown()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(250))
                completion()
            }
        }
    }

    // MARK: - Helpers

    public static func suggestedOutputURL(for sourceURL: URL) -> URL {
        let dir = sourceURL.deletingLastPathComponent()
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        let ext = sourceURL.pathExtension.isEmpty ? "mp4" : sourceURL.pathExtension
        var candidate = dir.appendingPathComponent("\(stem)_cut.\(ext)")
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(stem)_cut_\(counter).\(ext)")
            counter += 1
        }
        return candidate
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
