import AppKit
import CoreMedia
import Foundation
import Observation
import UniformTypeIdentifiers

@Observable
@MainActor
public final class ExportCoordinator {
    public var isShowingSheet: Bool = false
    public var operation: ExportOperation = .singleFile
    public var mode: ExportMode = .streamCopy
    public var selectedOutputContainer: OutputContainer = .mp4
    public private(set) var activePlan: ExportPlan?
    public private(set) var progress: ExportProgress?
    public private(set) var isExporting: Bool = false
    public private(set) var error: String?
    public private(set) var lastExportedURL: URL?

    private let exporter: StreamCopyExporter
    private let smartCutExporter: SmartCutExporter
    private let ffmpegAvailableProvider: @Sendable () -> Bool
    private var exportTask: Task<Void, Never>?

    public init(
        exporter: StreamCopyExporter = StreamCopyExporter(),
        smartCutExporter: SmartCutExporter = SmartCutExporter(),
        ffmpegAvailableProvider: @escaping @Sendable () -> Bool = { ToolLocator.locate("ffmpeg") != nil }
    ) {
        self.exporter = exporter
        self.smartCutExporter = smartCutExporter
        self.ffmpegAvailableProvider = ffmpegAvailableProvider
    }

    public func openSheet(
        session: EditSession,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        initialOperation: ExportOperation = .singleFile
    ) {
        error = nil
        progress = nil
        operation = initialOperation
        mode = .streamCopy
        selectedOutputContainer = mediaInfo.defaultOutputContainer
        refreshPlan(session: session, mediaInfo: mediaInfo, keyframeIndex: keyframeIndex)
        isShowingSheet = true
    }

    public func refreshPlan(
        session: EditSession?,
        mediaInfo: MediaInfo?,
        keyframeIndex: KeyframeIndex?
    ) {
        guard let session, let mediaInfo else {
            activePlan = nil
            return
        }

        let defaultOut: URL
        if operation == .extractAudio {
            let selectedAudio = mediaInfo.audioStreams.filter { session.isAudioStreamSelected($0.index) }
            let audioExt = AudioExtractContainer.preferred(for: selectedAudio)?.fileExtension ?? "m4a"
            defaultOut = Self.suggestedOutputURL(for: session.sourceURL, suffix: "_audio", containerExtension: audioExt)
        } else if operation == .remuxOnly {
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

        activePlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: defaultOut,
            ffmpegAvailable: ffmpegAvailableProvider(),
            operation: operation,
            mode: mode,
            outputContainer: selectedOutputContainer
        )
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
        onSuccess: @escaping @MainActor (String) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        guard !isExporting else { return }
        refreshPlan(session: session, mediaInfo: mediaInfo, keyframeIndex: keyframeIndex)

        guard let currentPlan = activePlan, currentPlan.canExport else {
            error = activePlan?.blockingIssues.first?.message
            return
        }

        let chosenURL: URL
        if operation == .separateSegments {
            let panel = NSOpenPanel()
            panel.directoryURL = session.sourceURL.deletingLastPathComponent()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Export Here"
            panel.message = "Choose destination folder for \(currentPlan.plannedSegments.count) segment files"
            guard panel.runModal() == .OK, let dirURL = panel.url else { return }
            chosenURL = URL(fileURLWithPath: dirURL.path, isDirectory: true)
        } else {
            let panel = NSSavePanel()
            panel.directoryURL = session.sourceURL.deletingLastPathComponent()
            panel.nameFieldStringValue = currentPlan.outputURL.lastPathComponent
            panel.canCreateDirectories = true
            if let utType = UTType(filenameExtension: currentPlan.containerExtension) {
                panel.allowedContentTypes = [utType]
            }
            panel.prompt = "Export"
            panel.message = mode == .smartCutExperimental
                ? "Choose destination for Smart Cut (Experimental) export"
                : "Choose destination for lossless \(operation.displayName)"
            guard panel.runModal() == .OK, let fileURL = panel.url else { return }
            chosenURL = fileURL
        }

        let finalPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: chosenURL,
            ffmpegAvailable: ffmpegAvailableProvider(),
            operation: operation,
            mode: mode,
            outputContainer: selectedOutputContainer
        )
        guard finalPlan.canExport else {
            error = finalPlan.blockingIssues.first?.message
            return
        }
        activePlan = finalPlan

        startExport(
            plan: finalPlan,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            sourceRange: session.sourceRange,
            onSuccess: onSuccess,
            onCancel: onCancel
        )
    }

    private func startExport(
        plan: ExportPlan,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        sourceRange: CMTimeRange,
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
                let result: ExportResult
                if plan.mode == .smartCutExperimental {
                    result = try await self.smartCutExporter.export(
                        plan: plan,
                        mediaInfo: mediaInfo,
                        keyframeIndex: keyframeIndex,
                        sourceRange: sourceRange
                    ) { [weak self] update in
                        Task { @MainActor [weak self] in
                            self?.progress = update
                        }
                    }
                } else {
                    result = try await self.exporter.export(
                        plan: plan,
                        sourceRange: sourceRange,
                        sourceMediaInfo: mediaInfo
                    ) { [weak self] update in
                        Task { @MainActor [weak self] in
                            self?.progress = update
                        }
                    }
                }
                self.isExporting = false
                self.progress = nil
                self.lastExportedURL = result.outputURL
                self.isShowingSheet = false
                if result.outputURLs.count > 1 {
                    onSuccess("Exported \(result.outputURLs.count) segments")
                } else {
                    onSuccess("Exported \(result.outputURL.lastPathComponent)")
                }
            } catch is CancellationError {
                self.isExporting = false
                self.progress = nil
                onCancel()
            } catch let procErr as ProcessError where isCancelledError(procErr) {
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

    public func recordMergedOutput(_ url: URL) {
        lastExportedURL = url
    }

    public func revealLastExportInFinder() {
        guard let url = lastExportedURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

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

    private func isCancelledError(_ error: ProcessError) -> Bool {
        if case .cancelled = error { return true }
        return false
    }
}
