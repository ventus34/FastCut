import AppKit
import CoreMedia
import Foundation
import Observation

@Observable
@MainActor
public final class SplitCoordinator {
    public var isShowingSheet: Bool = false
    public private(set) var exactSplitPlan: ExactSizeSplitPlan?
    public private(set) var exactSplitAtoms: [GOPByteBin] = []
    public private(set) var isAnalyzingExactSplit: Bool = false
    public private(set) var isExportingExactSplit: Bool = false
    public private(set) var exactSplitExportProgress: ExportProgress?
    public var exactSplitError: String?

    private var exactSplitTask: Task<Void, Never>?

    public init() {}

    public func reset() {
        exactSplitTask?.cancel()
        exactSplitTask = nil
        exactSplitPlan = nil
        exactSplitAtoms = []
        isAnalyzingExactSplit = false
        isExportingExactSplit = false
        exactSplitExportProgress = nil
        exactSplitError = nil
    }

    public func clearExactSizeSplitState() {
        exactSplitTask?.cancel()
        exactSplitTask = nil
        isAnalyzingExactSplit = false
        exactSplitPlan = nil
        exactSplitAtoms = []
        exactSplitError = nil
    }

    @discardableResult
    public func cancelExactSizeSplit() -> Task<Void, Never>? {
        let task = exactSplitTask
        task?.cancel()
        isAnalyzingExactSplit = false
        isExportingExactSplit = false
        exactSplitExportProgress = nil
        return task
    }

    public static func includedStreamIndices(
        session: EditSession,
        mediaInfo: MediaInfo,
        container: OutputContainer
    ) -> [Int] {
        var included: [Int] = []
        if let v = mediaInfo.primaryVideo {
            included.append(v.index)
        }
        for audio in mediaInfo.audioStreams where session.isAudioStreamSelected(audio.index) {
            included.append(audio.index)
        }
        if session.includeCompatibleSubtitles {
            for aux in mediaInfo.auxiliaryStreams where aux.codecType == "subtitle" {
                let codec = (aux.codecName ?? "").lowercased()
                if container.supportedSubtitleCodecs.contains(codec) {
                    included.append(aux.index)
                }
            }
        }
        return included
    }

    public func analyzeExactSizeSplit(
        session: EditSession,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        targetBytes: Int64,
        container: OutputContainer
    ) {
        guard let kfIndex = keyframeIndex, !kfIndex.isEmpty else {
            exactSplitError = ExactSizeSplitError.missingKeyframeIndex.localizedDescription
            return
        }
        guard targetBytes > 0 else {
            exactSplitError = ExactSizeSplitError.invalidTargetLimit.localizedDescription
            return
        }

        exactSplitTask?.cancel()
        isAnalyzingExactSplit = true
        exactSplitPlan = nil
        exactSplitAtoms = []
        exactSplitError = nil

        let includedStreams = Set(Self.includedStreamIndices(session: session, mediaInfo: mediaInfo, container: container))
        let containerExt = container.fileExtension
        let url = session.sourceURL
        let sourceRange = session.sourceRange

        exactSplitTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let analyzer = PacketSizeAnalyzer()
                let atoms = try await analyzer.buildGOPBins(
                    for: url,
                    mediaInfo: mediaInfo,
                    sourceRange: sourceRange,
                    includedStreamIndices: includedStreams,
                    keyframeIndex: kfIndex
                )
                guard !Task.isCancelled else { return }
                self.exactSplitAtoms = atoms
                switch SplitCalculator.planExactSizeSplit(
                    atoms: atoms,
                    targetBytes: targetBytes,
                    containerExtension: containerExt
                ) {
                case .success(let plan):
                    self.exactSplitPlan = plan
                    self.exactSplitError = nil
                case .failure(let err):
                    self.exactSplitPlan = nil
                    self.exactSplitError = err.localizedDescription
                }
                self.isAnalyzingExactSplit = false
            } catch is CancellationError, ProcessError.cancelled {
                self.isAnalyzingExactSplit = false
            } catch {
                guard !Task.isCancelled else { return }
                self.isAnalyzingExactSplit = false
                self.exactSplitError = error.localizedDescription
            }
        }
    }

    public func chooseDirectoryAndExportExactSizeSplit(
        session: EditSession,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        container: OutputContainer,
        filenameTemplate: String,
        defaultOutputDirectoryURL: URL?,
        exportQueue: ExportJobQueue?,
        runInBackground: Bool = false,
        onQueuedOrExported: @escaping @MainActor (String, URL?) -> Void
    ) {
        guard let plan = exactSplitPlan, !exactSplitAtoms.isEmpty, !isExportingExactSplit else { return }
        let panel = NSOpenPanel()
        panel.directoryURL = defaultOutputDirectoryURL ?? session.sourceURL.deletingLastPathComponent()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = runInBackground ? "Queue Parts Here" : "Export Parts Here"
        panel.message = "Choose destination folder for \(plan.parts.count) size-verified part(s)"
        guard panel.runModal() == .OK, let destDir = panel.url else { return }

        let included = Self.includedStreamIndices(session: session, mediaInfo: mediaInfo, container: container)
        let containerExt = container.fileExtension
        let stripMeta = session.stripMetadata
        let atoms = exactSplitAtoms
        let targetBytes = plan.targetBytes
        let sourceURL = session.sourceURL
        let sourceRange = session.sourceRange

        if runInBackground, let exportQueue {
            exportQueue.enqueueExactSizeSplit(
                sourceURL: sourceURL,
                mediaInfo: mediaInfo,
                keyframeIndex: keyframeIndex,
                sourceRange: sourceRange,
                session: session,
                atoms: atoms,
                targetBytes: targetBytes,
                outputDirectory: destDir,
                containerExtension: containerExt,
                includedStreamIndices: included,
                filenameTemplate: filenameTemplate,
                protectExistingDestination: true
            )
            isShowingSheet = false
            onQueuedOrExported("Queued exact size-limited export (\(plan.parts.count) part(s))", nil)
            return
        }

        isExportingExactSplit = true
        exactSplitError = nil
        exactSplitExportProgress = ExportProgress(
            fractionCompleted: 0,
            stageDescription: "Starting size-verified export…",
            currentSegment: 1,
            totalSegments: plan.parts.count
        )

        exactSplitTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let exporter = ExactSizeSplitExporter()
                let result = try await exporter.export(
                    sourceURL: sourceURL,
                    mediaInfo: mediaInfo,
                    sourceRange: sourceRange,
                    atoms: atoms,
                    targetBytes: targetBytes,
                    outputDirectory: destDir,
                    containerExtension: containerExt,
                    includedStreamIndices: included,
                    stripMetadata: stripMeta,
                    filenameTemplate: filenameTemplate
                ) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.exactSplitExportProgress = progress
                    }
                }
                self.isExportingExactSplit = false
                self.exactSplitExportProgress = nil
                self.isShowingSheet = false
                let rollbackNote = result.rollbackCount > 0 ? " (\(result.rollbackCount) rollback(s))" : ""
                onQueuedOrExported(
                    "Exported \(result.outputURLs.count) size-verified part(s)\(rollbackNote)",
                    result.outputURLs.first
                )
            } catch is CancellationError, ProcessError.cancelled {
                self.isExportingExactSplit = false
                self.exactSplitExportProgress = nil
                onQueuedOrExported("Exact size-limited export cancelled", nil)
            } catch {
                self.isExportingExactSplit = false
                self.exactSplitExportProgress = nil
                self.exactSplitError = error.localizedDescription
            }
        }
    }
}
