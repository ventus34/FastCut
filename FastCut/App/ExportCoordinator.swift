import AppKit
import CoreMedia
import Foundation
import Observation
import UniformTypeIdentifiers

@Observable
@MainActor
public final class ExportCoordinator {
    public struct PendingQuickExport: Identifiable, Sendable {
        public let id = UUID()
        public let plan: ExportPlan
        public let session: EditSession
        public let mediaInfo: MediaInfo
        public let keyframeIndex: KeyframeIndex?
        public let sourceRange: CMTimeRange
        public let segmentFilenameTemplate: String?
        let onQueued: @MainActor @Sendable (String) -> Void
    }

    public var isShowingSheet: Bool = false
    public var operation: ExportOperation = .singleFile
    public var mode: ExportMode = .streamCopy
    public var selectedOutputContainer: OutputContainer = .mp4
    public var audioConversion = AudioConversionSettings()
    public var showAdvancedOptions: Bool = false
    public var segmentFilenameTemplateOverride: String? = nil
    public private(set) var activePlan: ExportPlan?
    public private(set) var pendingQuickExport: PendingQuickExport?
    public private(set) var progress: ExportProgress?
    public private(set) var isExporting: Bool = false
    public private(set) var error: String?
    public private(set) var lastExportedURL: URL?
    public private(set) var externalAudioInfo: MediaInfo?
    public private(set) var isProbingExternalAudio: Bool = false

    private let videoExporter: VideoExporter
    private let ffmpegAvailableProvider: @Sendable () -> Bool
    private var exportTask: Task<Void, Never>?
    private var externalAudioProbeTask: Task<Void, Never>?

    public init(
        exporter: StreamCopyExporter = StreamCopyExporter(),
        smartCutExporter: SmartCutExporter = SmartCutExporter(),
        ffmpegAvailableProvider: @escaping @Sendable () -> Bool = { ToolLocator.locate("ffmpeg") != nil }
    ) {
        self.videoExporter = VideoExporter(streamCopy: exporter, smartCut: smartCutExporter)
        self.ffmpegAvailableProvider = ffmpegAvailableProvider
    }

    public func resetSettings(for mediaInfo: MediaInfo) {
        operation = .singleFile
        mode = .streamCopy
        selectedOutputContainer = mediaInfo.defaultOutputContainer
        segmentFilenameTemplateOverride = nil
    }

    public func openSheet(
        session: EditSession,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        initialOperation: ExportOperation? = nil,
        settings: AppSettings? = nil
    ) {
        guard !isExporting else { return }
        error = nil
        progress = nil
        if let initialOperation {
            operation = initialOperation
            if initialOperation == .remuxOnly {
                mode = .streamCopy
            } else if initialOperation == .extractAudio && mode == .smartCutExperimental {
                mode = .streamCopy
            }
        }
        if segmentFilenameTemplateOverride == nil, let tmpl = settings?.segmentFileTemplate, !tmpl.isEmpty {
            segmentFilenameTemplateOverride = tmpl
        }
        refreshPlan(session: session, mediaInfo: mediaInfo, keyframeIndex: keyframeIndex, settings: settings)
        isShowingSheet = true
    }

    public func refreshPlan(
        session: EditSession?,
        mediaInfo: MediaInfo?,
        keyframeIndex: KeyframeIndex?,
        settings: AppSettings? = nil
    ) {
        guard let session, let mediaInfo else {
            activePlan = nil
            return
        }

        let defaultOut = suggestedDestinationURL(
            session: session,
            mediaInfo: mediaInfo,
            settings: settings
        )

        activePlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: defaultOut,
            ffmpegAvailable: ffmpegAvailableProvider(),
            operation: operation,
            mode: mode,
            outputContainer: selectedOutputContainer,
            segmentFilenameTemplate: segmentFilenameTemplateOverride ?? settings?.segmentFileTemplate,
            externalAudioInfo: externalAudioInfo,
            audioConversion: mode == .audioConvert ? audioConversion : nil
        )
    }

    public func probeExternalAudio(
        url: URL?,
        mediaProbe: MediaProbe,
        onComplete: @escaping @MainActor () -> Void
    ) {
        externalAudioProbeTask?.cancel()
        externalAudioInfo = nil
        guard let url else {
            isProbingExternalAudio = false
            onComplete()
            return
        }
        isProbingExternalAudio = true
        externalAudioProbeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isProbingExternalAudio = false }
            do {
                let info = try await mediaProbe.probe(url: url, includeAudioPackets: false)
                guard !Task.isCancelled else { return }
                self.externalAudioInfo = info
            } catch {
                self.externalAudioInfo = MediaInfo(
                    url: url,
                    formatName: url.pathExtension.lowercased(),
                    duration: .zero,
                    videoStreams: [],
                    audioStreams: []
                )
            }
            onComplete()
        }
    }

    public func dismissSheet() {
        guard !isExporting else { return }
        isShowingSheet = false
        error = nil
    }

    public func chooseDestinationAndExport(
        session: EditSession,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        settings: AppSettings? = nil,
        exportQueue: ExportJobQueue? = nil,
        runInBackground: Bool = false,
        onSuccess: @escaping @MainActor (String) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        guard !isExporting else { return }
        refreshPlan(session: session, mediaInfo: mediaInfo, keyframeIndex: keyframeIndex, settings: settings)

        guard let currentPlan = activePlan, currentPlan.canExport else {
            error = activePlan?.blockingIssues.first?.message
            return
        }

        guard let chosenURL = promptForDestination(
            session: session,
            currentPlan: currentPlan,
            settings: settings
        ) else {
            return
        }

        let finalPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: chosenURL,
            ffmpegAvailable: ffmpegAvailableProvider(),
            operation: operation,
            mode: mode,
            outputContainer: selectedOutputContainer,
            segmentFilenameTemplate: segmentFilenameTemplateOverride ?? settings?.segmentFileTemplate,
            externalAudioInfo: externalAudioInfo,
            audioConversion: mode == .audioConvert ? audioConversion : nil
        )
        guard finalPlan.canExport else {
            error = finalPlan.blockingIssues.first?.message
            return
        }
        activePlan = finalPlan

        if runInBackground, let exportQueue {
            exportQueue.enqueueExport(
                plan: finalPlan,
                mediaInfo: mediaInfo,
                keyframeIndex: keyframeIndex,
                sourceRange: session.sourceRange,
                session: session,
                segmentFilenameTemplate: segmentFilenameTemplateOverride ?? settings?.segmentFileTemplate,
                protectExistingDestination: false
            )
            isShowingSheet = false
            onSuccess("Queued export: \(finalPlan.outputURL.lastPathComponent)")
            return
        }

        startExport(
            plan: finalPlan,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            sourceRange: session.sourceRange,
            settings: settings,
            onSuccess: onSuccess,
            onCancel: onCancel
        )
    }

    public func quickExport(
        session: EditSession,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        settings: AppSettings?,
        exportQueue: ExportJobQueue,
        onQueued: @escaping @MainActor @Sendable (String) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        refreshPlan(session: session, mediaInfo: mediaInfo, keyframeIndex: keyframeIndex, settings: settings)
        guard let plan = activePlan else { return }
        guard plan.canExport else {
            onError(plan.blockingIssues.first?.message ?? "Export plan is blocked.")
            return
        }
        let resolvedTemplate = segmentFilenameTemplateOverride ?? settings?.segmentFileTemplate
        if plan.impact.requiresQuickExportConfirmation {
            pendingQuickExport = PendingQuickExport(
                plan: plan,
                session: session,
                mediaInfo: mediaInfo,
                keyframeIndex: keyframeIndex,
                sourceRange: session.sourceRange,
                segmentFilenameTemplate: resolvedTemplate,
                onQueued: onQueued
            )
            return
        }
        exportQueue.enqueueExport(
            plan: plan,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            sourceRange: session.sourceRange,
            session: session,
            segmentFilenameTemplate: resolvedTemplate,
            protectExistingDestination: true
        )
        onQueued("Queued quick export: \(plan.outputURL.lastPathComponent)")
    }

    public func confirmPendingQuickExport(exportQueue: ExportJobQueue) {
        guard let pending = pendingQuickExport else { return }
        pendingQuickExport = nil
        exportQueue.enqueueExport(
            plan: pending.plan,
            mediaInfo: pending.mediaInfo,
            keyframeIndex: pending.keyframeIndex,
            sourceRange: pending.sourceRange,
            session: pending.session,
            segmentFilenameTemplate: pending.segmentFilenameTemplate,
            protectExistingDestination: true
        )
        pending.onQueued("Queued quick export: \(pending.plan.outputURL.lastPathComponent)")
    }

    public func cancelPendingQuickExport() {
        pendingQuickExport = nil
    }

    private func suggestedDestinationURL(
        session: EditSession,
        mediaInfo: MediaInfo,
        settings: AppSettings?
    ) -> URL {
        let baseDir = settings?.defaultOutputDirectoryURL ?? session.sourceURL.deletingLastPathComponent()
        if mode == .audioConvert {
            let suffix = operation == .extractAudio ? "_audio" : "_converted"
            return Self.suggestedOutputURL(
                for: session.sourceURL,
                inDirectory: baseDir,
                suffix: suffix,
                containerExtension: audioConversion.format.fileExtension
            )
        }
        if operation == .extractAudio || mediaInfo.isAudioOnly {
            let selectedAudio = mediaInfo.audioStreams.filter { session.isAudioStreamSelected($0.index) }
            let audioExt = AudioExtractContainer.preferred(for: selectedAudio)?.fileExtension
                ?? (mediaInfo.isAudioOnly ? mediaInfo.containerExtension : "m4a")
            let suffix = operation == .extractAudio ? "_audio" : (operation == .remuxOnly ? "_remux" : "_cut")
            return Self.suggestedOutputURL(
                for: session.sourceURL,
                inDirectory: baseDir,
                suffix: suffix,
                containerExtension: audioExt
            )
        }
        if operation == .remuxOnly {
            return Self.suggestedOutputURL(
                for: session.sourceURL,
                inDirectory: baseDir,
                suffix: "_remux",
                containerExtension: selectedOutputContainer.fileExtension
            )
        }
        if let template = settings?.singleFileTemplate, !template.isEmpty {
            let stem = session.sourceURL.deletingPathExtension().lastPathComponent
            let ext = selectedOutputContainer.fileExtension
            let rendered = AppSettings.renderFilename(
                template: template,
                sourceStem: stem,
                index: nil,
                label: session.orderedSegments.first?.label,
                start: session.orderedSegments.first?.start,
                end: session.orderedSegments.last?.end,
                ext: ext
            )
            return Self.uniqueURL(baseDir.appendingPathComponent(rendered))
        }
        return Self.suggestedOutputURL(
            for: session.sourceURL,
            inDirectory: baseDir,
            containerExtension: selectedOutputContainer.fileExtension
        )
    }

    private func promptForDestination(
        session: EditSession,
        currentPlan: ExportPlan,
        settings: AppSettings?
    ) -> URL? {
        let startDir = settings?.defaultOutputDirectoryURL ?? session.sourceURL.deletingLastPathComponent()
        if operation == .separateSegments {
            let panel = NSOpenPanel()
            panel.directoryURL = startDir
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Export Here"
            panel.message = "Choose destination folder for \(currentPlan.plannedSegments.count) segment files"
            guard panel.runModal() == .OK, let dirURL = panel.url else { return nil }
            return URL(fileURLWithPath: dirURL.path, isDirectory: true)
        }

        let panel = NSSavePanel()
        panel.directoryURL = startDir
        panel.nameFieldStringValue = currentPlan.outputURL.lastPathComponent
        panel.canCreateDirectories = true
        if let utType = UTType(filenameExtension: currentPlan.containerExtension) {
            panel.allowedContentTypes = [utType]
        }
        panel.prompt = "Export"
        panel.message = mode == .smartCutExperimental
            ? "Choose destination for Smart Cut (Experimental) export"
            : (mode == .audioConvert
               ? "Choose destination for converted audio export"
               : "Choose destination for lossless \(operation.displayName)")
        guard panel.runModal() == .OK, let fileURL = panel.url else { return nil }
        return fileURL
    }

    private func startExport(
        plan: ExportPlan,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        sourceRange: CMTimeRange,
        settings: AppSettings?,
        onSuccess: @escaping @MainActor (String) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        error = nil
        isExporting = true
        progress = ExportProgress(
            fractionCompleted: 0,
            stageDescription: "Preparing export…",
            currentSegment: 1,
            totalSegments: max(1, plan.plannedSegments.count)
        )

        exportTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.videoExporter.export(
                    plan: plan,
                    mediaInfo: mediaInfo,
                    keyframeIndex: keyframeIndex,
                    sourceRange: sourceRange
                ) { [weak self] update in
                    Task { @MainActor [weak self] in
                        self?.progress = update
                    }
                }
                self.isExporting = false
                self.progress = nil
                self.lastExportedURL = result.outputURL
                self.isShowingSheet = false
                if settings?.revealInFinderAfterExport == true {
                    NSWorkspace.shared.activateFileViewerSelecting([result.outputURL])
                }
                if result.outputURLs.count > 1 {
                    onSuccess("Exported \(result.outputURLs.count) segments")
                } else {
                    onSuccess("Exported \(result.outputURL.lastPathComponent)")
                }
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

    public func resetLastExportedURL() {
        lastExportedURL = nil
    }

    public func recordLastExportedURL(_ url: URL) {
        lastExportedURL = url
    }

    public func recordMergedOutput(_ url: URL) {
        lastExportedURL = url
    }

    public func revealLastExportInFinder() {
        guard let url = lastExportedURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public static func suggestedOutputURL(
        for sourceURL: URL,
        inDirectory directory: URL? = nil,
        suffix: String = "_cut",
        containerExtension: String? = nil
    ) -> URL {
        let dir = directory ?? sourceURL.deletingLastPathComponent()
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        let ext = (containerExtension?.isEmpty == false ? containerExtension! : nil)
            ?? (sourceURL.pathExtension.isEmpty ? "mp4" : sourceURL.pathExtension)
        return uniqueURL(dir.appendingPathComponent("\(stem)\(suffix).\(ext)"))
    }

    public nonisolated static func uniqueURL(_ candidate: URL) -> URL {
        let dir = candidate.deletingLastPathComponent()
        let stem = candidate.deletingPathExtension().lastPathComponent
        let ext = candidate.pathExtension
        var resolved = candidate
        var counter = 2
        while OutputFiles.firstExisting([resolved]) != nil {
            let name = ext.isEmpty ? "\(stem)_\(counter)" : "\(stem)_\(counter).\(ext)"
            resolved = dir.appendingPathComponent(name)
            counter += 1
        }
        return resolved
    }
}
