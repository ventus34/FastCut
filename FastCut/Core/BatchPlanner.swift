import CoreMedia
import Foundation

public struct BatchOperationConfig: Equatable, Sendable {
    public var operation: ExportOperation
    public var mode: ExportMode
    public var outputContainer: OutputContainer?
    public var trimStartSeconds: Double
    public var trimEndSeconds: Double
    public var removeEdgeBlackFrames: Bool
    public var blackMinDuration: Double
    public var blackPixelThreshold: Double
    public var splitChunkSeconds: Double?
    public var audioRule: AudioTrackSelectionRule
    public var missingLanguagePolicy: MissingLanguagePolicy
    public var subtitleRule: SubtitleSelectionRule
    public var stripMetadata: Bool
    public var outputDirectoryURL: URL?
    public var filenameTemplate: String
    public var audioConversion: AudioConversionSettings?

    public init(
        operation: ExportOperation = .singleFile,
        mode: ExportMode = .streamCopy,
        outputContainer: OutputContainer? = nil,
        trimStartSeconds: Double = 0,
        trimEndSeconds: Double = 0,
        removeEdgeBlackFrames: Bool = false,
        blackMinDuration: Double = 0.25,
        blackPixelThreshold: Double = 0.10,
        splitChunkSeconds: Double? = nil,
        audioRule: AudioTrackSelectionRule = .all,
        missingLanguagePolicy: MissingLanguagePolicy = .blockExport,
        subtitleRule: SubtitleSelectionRule = .copyCompatible,
        stripMetadata: Bool = false,
        outputDirectoryURL: URL? = nil,
        filenameTemplate: String = "{name}_cut",
        audioConversion: AudioConversionSettings? = nil
    ) {
        self.operation = splitChunkSeconds != nil ? .separateSegments : operation
        self.mode = (operation == .remuxOnly) ? .streamCopy : mode
        self.outputContainer = outputContainer
        self.trimStartSeconds = max(0, trimStartSeconds)
        self.trimEndSeconds = max(0, trimEndSeconds)
        self.removeEdgeBlackFrames = removeEdgeBlackFrames
        self.blackMinDuration = max(0.04, blackMinDuration)
        self.blackPixelThreshold = min(1.0, max(0.01, blackPixelThreshold))
        self.splitChunkSeconds = splitChunkSeconds
        self.audioRule = audioRule
        self.missingLanguagePolicy = missingLanguagePolicy
        self.subtitleRule = subtitleRule
        self.stripMetadata = stripMetadata
        self.outputDirectoryURL = outputDirectoryURL
        self.filenameTemplate = filenameTemplate
        self.audioConversion = audioConversion
    }

    public static func from(preset: OperationPreset) -> BatchOperationConfig {
        BatchOperationConfig(
            operation: preset.operation,
            mode: preset.mode,
            outputContainer: preset.outputContainer,
            trimStartSeconds: preset.trimStartSeconds,
            trimEndSeconds: preset.trimEndSeconds,
            removeEdgeBlackFrames: preset.removeEdgeBlackFrames,
            splitChunkSeconds: preset.splitChunkSeconds,
            audioRule: preset.audioRule,
            missingLanguagePolicy: preset.missingLanguagePolicy,
            subtitleRule: preset.subtitleRule,
            stripMetadata: preset.stripMetadata,
            outputDirectoryURL: preset.outputDirectoryURL,
            filenameTemplate: preset.filenameTemplate,
            audioConversion: preset.audioConversion
        )
    }
}

public enum BatchItemStatus: Equatable, Sendable {
    case ready
    case readyWithWarnings
    case blocked

    public var isRunnable: Bool {
        self != .blocked
    }
}

public struct BatchPlanItem: Identifiable, Sendable {
    public let id: UUID
    public let sourceURL: URL
    public let mediaInfo: MediaInfo?
    public let keyframeIndex: KeyframeIndex?
    public let session: EditSession?
    public let exportPlan: ExportPlan?
    public let plannedOutputURLs: [URL]
    public let segmentFilenameTemplate: String?
    public let warnings: [String]
    public let errors: [String]
    public let status: BatchItemStatus
    public var isIncluded: Bool

    public init(
        id: UUID = UUID(),
        sourceURL: URL,
        mediaInfo: MediaInfo?,
        keyframeIndex: KeyframeIndex?,
        session: EditSession?,
        exportPlan: ExportPlan?,
        plannedOutputURLs: [URL],
        segmentFilenameTemplate: String? = nil,
        warnings: [String],
        errors: [String],
        status: BatchItemStatus,
        isIncluded: Bool? = nil
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.mediaInfo = mediaInfo
        self.keyframeIndex = keyframeIndex
        self.session = session
        self.exportPlan = exportPlan
        self.plannedOutputURLs = plannedOutputURLs
        self.segmentFilenameTemplate = segmentFilenameTemplate
        self.warnings = warnings
        self.errors = errors
        self.status = status
        self.isIncluded = isIncluded ?? status.isRunnable
    }
}

public struct BatchPlan: Sendable {
    public let items: [BatchPlanItem]
    public let config: BatchOperationConfig

    public init(items: [BatchPlanItem], config: BatchOperationConfig) {
        self.items = items
        self.config = config
    }

    public var totalCount: Int { items.count }
    public var readyCount: Int { items.filter { $0.status == .ready }.count }
    public var warningCount: Int { items.filter { $0.status == .readyWithWarnings }.count }
    public var blockedCount: Int { items.filter { $0.status == .blocked }.count }
    public var runnableCount: Int { items.filter { $0.status.isRunnable }.count }

    public var selectedRunnableItems: [BatchPlanItem] {
        items.filter { $0.isIncluded && $0.status.isRunnable && $0.exportPlan?.canExport == true }
    }

    public var totalEstimatedBytes: Int64 {
        selectedRunnableItems.compactMap { $0.exportPlan?.estimatedOutputBytes }.reduce(0, +)
    }
}

public struct BatchPlanner: Sendable {
    private struct AnalyzedInput: Sendable {
        let index: Int
        let url: URL
        let mediaInfo: MediaInfo?
        let probeError: String?
        let blackRanges: [CMTimeRange]
        let blackError: String?
        let keyframeIndex: KeyframeIndex?
        let keyframeError: String?
    }

    public static func planBatch(
        urls: [URL],
        config: BatchOperationConfig,
        mediaProbe: MediaProbe = MediaProbe(),
        mediaDetector: MediaDetector = MediaDetector(),
        diskCache: MediaDiskCache? = .shared,
        ffmpegAvailable: Bool = ToolLocator.locate("ffmpeg") != nil,
        maxConcurrent: Int = 4,
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async -> BatchPlan {
        let standardizedURLs = urls.map(\.standardizedFileURL)
        let total = standardizedURLs.count
        guard total > 0 else {
            return BatchPlan(items: [], config: config)
        }

        let effectiveOperation: ExportOperation = config.splitChunkSeconds != nil ? .separateSegments : config.operation
        let effectiveMode: ExportMode = (effectiveOperation == .remuxOnly)
            ? .streamCopy
            : config.mode
        let needsInteriorKeyframes = effectiveOperation != .remuxOnly && effectiveOperation != .extractAudio && effectiveMode != .audioConvert && (
            config.trimStartSeconds > 0
                || config.trimEndSeconds > 0
                || config.removeEdgeBlackFrames
                || config.splitChunkSeconds != nil
                || effectiveMode == .smartCutExperimental
        )
        let needsAudioCuts = effectiveMode != .audioConvert && effectiveOperation != .remuxOnly && (
            config.trimStartSeconds > 0 || config.trimEndSeconds > 0
                || config.splitChunkSeconds != nil || config.removeEdgeBlackFrames
        )

        var analyzedByIndex = Array<AnalyzedInput?>(repeating: nil, count: total)
        let concurrency = max(1, min(8, maxConcurrent))
        var nextSubmit = 0
        var completedCount = 0

        await withTaskGroup(of: AnalyzedInput.self) { group in
            func submitNext() {
                guard nextSubmit < total, !Task.isCancelled else { return }
                let idx = nextSubmit
                let url = standardizedURLs[idx]
                nextSubmit += 1
                group.addTask {
                    await analyzeSingleURL(
                        index: idx,
                        url: url,
                        needsBlackDetect: config.removeEdgeBlackFrames && effectiveOperation != .remuxOnly,
                        blackMinDuration: config.blackMinDuration,
                        blackPixelThreshold: config.blackPixelThreshold,
                        needsKeyframes: needsInteriorKeyframes,
                        includeAudioPackets: needsAudioCuts ? (effectiveOperation == .extractAudio ? true : nil) : false,
                        mediaProbe: mediaProbe,
                        mediaDetector: mediaDetector,
                        diskCache: diskCache
                    )
                }
            }

            for _ in 0..<min(concurrency, total) {
                submitNext()
            }

            for await result in group {
                analyzedByIndex[result.index] = result
                completedCount += 1
                onProgress?(completedCount, total)
                submitNext()
            }
        }

        var reservedPaths = Set<String>()
        var items: [BatchPlanItem] = []
        items.reserveCapacity(total)

        for entry in analyzedByIndex.compactMap({ $0 }) {
            let item = buildPlanItem(
                analyzed: entry,
                config: config,
                effectiveOperation: effectiveOperation,
                effectiveMode: effectiveMode,
                ffmpegAvailable: ffmpegAvailable,
                reservedPaths: &reservedPaths
            )
            items.append(item)
        }

        return BatchPlan(items: items, config: config)
    }

    private static func analyzeSingleURL(
        index: Int,
        url: URL,
        needsBlackDetect: Bool,
        blackMinDuration: Double,
        blackPixelThreshold: Double,
        needsKeyframes: Bool,
        includeAudioPackets: Bool?,
        mediaProbe: MediaProbe,
        mediaDetector: MediaDetector,
        diskCache: MediaDiskCache?
    ) async -> AnalyzedInput {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return AnalyzedInput(
                index: index,
                url: url,
                mediaInfo: nil,
                probeError: "Source file was not found.",
                blackRanges: [],
                blackError: nil,
                keyframeIndex: nil,
                keyframeError: nil
            )
        }

        let info: MediaInfo
        do {
            info = try await mediaProbe.probe(url: url, includeAudioPackets: includeAudioPackets)
        } catch {
            return AnalyzedInput(
                index: index,
                url: url,
                mediaInfo: nil,
                probeError: error.localizedDescription,
                blackRanges: [],
                blackError: nil,
                keyframeIndex: nil,
                keyframeError: nil
            )
        }

        var blackRanges: [CMTimeRange] = []
        var blackError: String? = nil
        if needsBlackDetect && info.primaryVideo != nil {
            do {
                let res = try await mediaDetector.detectBlackFrames(
                    url: url,
                    duration: info.duration,
                    minDuration: blackMinDuration,
                    pixelThreshold: blackPixelThreshold
                )
                blackRanges = res.ranges
            } catch {
                blackError = error.localizedDescription
            }
        }

        var kfIndex: KeyframeIndex? = nil
        var kfError: String? = nil
        if needsKeyframes && info.primaryVideo != nil {
            if let diskCache, let cached = await diskCache.loadKeyframeIndex(for: url, mediaInfo: info) {
                kfIndex = cached
            } else {
                do {
                    let built = try await KeyframeIndex.build(for: url, mediaInfo: info)
                    if let diskCache {
                        await diskCache.storeKeyframeIndex(built, for: url, mediaInfo: info)
                    }
                    kfIndex = built
                } catch {
                    kfError = error.localizedDescription
                }
            }
        }

        return AnalyzedInput(
            index: index,
            url: url,
            mediaInfo: info,
            probeError: nil,
            blackRanges: blackRanges,
            blackError: blackError,
            keyframeIndex: kfIndex,
            keyframeError: kfError
        )
    }

    private static func buildPlanItem(
        analyzed: AnalyzedInput,
        config: BatchOperationConfig,
        effectiveOperation: ExportOperation,
        effectiveMode: ExportMode,
        ffmpegAvailable: Bool,
        reservedPaths: inout Set<String>
    ) -> BatchPlanItem {
        if let probeError = analyzed.probeError {
            return BatchPlanItem(
                sourceURL: analyzed.url,
                mediaInfo: nil,
                keyframeIndex: nil,
                session: nil,
                exportPlan: nil,
                plannedOutputURLs: [],
                warnings: [],
                errors: [probeError],
                status: .blocked
            )
        }
        guard let info = analyzed.mediaInfo else {
            return BatchPlanItem(
                sourceURL: analyzed.url,
                mediaInfo: nil,
                keyframeIndex: nil,
                session: nil,
                exportPlan: nil,
                plannedOutputURLs: [],
                warnings: [],
                errors: ["Metadata unavailable."],
                status: .blocked
            )
        }

        var warnings: [String] = []
        var errors: [String] = []

        if let blackError = analyzed.blackError {
            warnings.append("Black-frame detection skipped: \(blackError)")
        }
        if let kfError = analyzed.keyframeError {
            errors.append("Keyframe scan failed: \(kfError)")
        }

        var session = EditSession(sourceURL: analyzed.url, duration: info.duration, startTime: .zero)
        session.stripMetadata = config.stripMetadata
        session.includeCompatibleSubtitles = (config.subtitleRule == .copyCompatible)

        // Apply audio rule (language matching works independently of stream indices)
        let audioResolution = config.audioRule.resolve(in: info, missingPolicy: config.missingLanguagePolicy)
        session.selectedAudioStreamIndices = audioResolution.selectedIndices
        if let audioMsg = audioResolution.warningMessage {
            if audioResolution.isBlocking {
                errors.append(audioMsg)
            } else {
                warnings.append(audioMsg)
            }
        }

        // Apply trim start / end + edge black frame removal
        if effectiveOperation != .remuxOnly {
            let totalSec = info.duration.seconds
            let requestedTrimTotal = config.trimStartSeconds + config.trimEndSeconds
            if totalSec <= 0.05 {
                errors.append("Source duration is too short or unreadable.")
            } else if requestedTrimTotal >= totalSec - 0.05 {
                errors.append(
                    String(
                        format: "Video duration (%.2fs) is shorter than requested trim (%.2fs).",
                        totalSec,
                        requestedTrimTotal
                    )
                )
            } else {
                if config.trimStartSeconds > 0 {
                    let startCut = CMTime(seconds: config.trimStartSeconds, preferredTimescale: 60_000)
                    _ = session.trimStart(to: startCut)
                }
                if config.trimEndSeconds > 0 {
                    let endCut = CMTime(seconds: totalSec - config.trimEndSeconds, preferredTimescale: 60_000)
                    _ = session.trimEnd(to: endCut)
                }
            }

            if errors.isEmpty && config.removeEdgeBlackFrames && !analyzed.blackRanges.isEmpty {
                let edgeTol = 0.18
                let currentRange = session.segments.first?.sourceRange ?? session.sourceRange
                var newStart = currentRange.start
                var newEnd = currentRange.end

                if let leading = analyzed.blackRanges.first,
                   abs(leading.start.seconds - session.sourceRange.start.seconds) <= edgeTol,
                   leading.end > newStart {
                    newStart = min(newEnd, leading.end)
                }
                if let trailing = analyzed.blackRanges.last,
                   abs(trailing.end.seconds - session.sourceRange.end.seconds) <= edgeTol,
                   trailing.start < newEnd {
                    newEnd = max(newStart, trailing.start)
                }
                if CMTimeSubtract(newEnd, newStart).seconds <= 0.05 {
                    errors.append("Entire clip consists of black frames after edge trimming.")
                } else {
                    if newStart > session.sourceRange.start {
                        _ = session.trimStart(to: newStart)
                    }
                    if newEnd < session.sourceRange.end {
                        _ = session.trimEnd(to: newEnd)
                    }
                }
            }

            if errors.isEmpty, let chunkSec = config.splitChunkSeconds, chunkSec >= 0.5 {
                let effectiveRange = session.segments.count == 1 ? session.segments[0].sourceRange : session.sourceRange
                let splits = SplitCalculator.splitByDuration(
                    sourceRange: effectiveRange,
                    chunkSeconds: chunkSec,
                    keyframeIndex: analyzed.keyframeIndex
                )
                if !splits.isEmpty {
                    _ = session.applySplits(at: splits.map { ($0, nil) })
                }
            }
        }

        // Resolve output container & directory
        let isAudioOutput = (effectiveOperation == .extractAudio || effectiveMode == .audioConvert || info.isAudioOnly)
        let targetContainer: OutputContainer? = isAudioOutput
            ? nil
            : (config.outputContainer ?? info.defaultOutputContainer)
        let outputDir = config.outputDirectoryURL ?? analyzed.url.deletingLastPathComponent()
        let stem = analyzed.url.deletingPathExtension().lastPathComponent

        let resolvedExt: String
        if effectiveMode == .audioConvert {
            resolvedExt = (config.audioConversion ?? AudioConversionSettings()).format.fileExtension
        } else if effectiveOperation == .extractAudio || info.isAudioOnly {
            let selectedStreams = info.audioStreams.filter { session.isAudioStreamSelected($0.index) }
            resolvedExt = AudioExtractContainer.preferred(for: selectedStreams)?.fileExtension
                ?? (info.isAudioOnly ? info.containerExtension : "m4a")
        } else {
            resolvedExt = targetContainer?.fileExtension ?? info.defaultOutputContainer.fileExtension
        }

        let effectiveTemplate = effectiveFilenameTemplate(
            configured: config.filenameTemplate,
            operation: effectiveOperation
        )

        var segmentTemplateForPlan: String? = nil
        let targetOutputURL: URL
        var disambiguated = false

        if effectiveOperation == .separateSegments {
            targetOutputURL = URL(fileURLWithPath: outputDir.path, isDirectory: true)
            let initialPlan = ExportPlanner.makePlan(
                session: session,
                mediaInfo: info,
                keyframeIndex: analyzed.keyframeIndex,
                outputURL: targetOutputURL,
                ffmpegAvailable: ffmpegAvailable,
                operation: effectiveOperation,
                mode: effectiveMode,
                outputContainer: targetContainer,
                segmentFilenameTemplate: effectiveTemplate,
                audioConversion: effectiveMode == .audioConvert ? (config.audioConversion ?? AudioConversionSettings()) : nil
            )
            let candidatePaths = initialPlan.outputFileURLs.map { normalizePath($0) }
            let hasCollision = candidatePaths.contains { reservedPaths.contains($0) }
                || OutputFiles.firstExisting(initialPlan.outputFileURLs) != nil

            if hasCollision {
                var counter = 2
                while true {
                    let disambigTemplate = effectiveTemplate.contains("{name}")
                        ? effectiveTemplate.replacingOccurrences(of: "{name}", with: "\(stem)_\(counter)")
                        : "\(effectiveTemplate)_\(counter)"
                    let probePlan = ExportPlanner.makePlan(
                        session: session,
                        mediaInfo: info,
                        keyframeIndex: analyzed.keyframeIndex,
                        outputURL: targetOutputURL,
                        ffmpegAvailable: ffmpegAvailable,
                        operation: effectiveOperation,
                        mode: effectiveMode,
                        outputContainer: targetContainer,
                        segmentFilenameTemplate: disambigTemplate,
                        audioConversion: effectiveMode == .audioConvert ? (config.audioConversion ?? AudioConversionSettings()) : nil
                    )
                    let probePaths = probePlan.outputFileURLs.map { normalizePath($0) }
                    let collides = probePaths.contains { reservedPaths.contains($0) }
                        || OutputFiles.firstExisting(probePlan.outputFileURLs) != nil
                    if !collides || counter > 10_000 {
                        segmentTemplateForPlan = disambigTemplate
                        disambiguated = true
                        break
                    }
                    counter += 1
                }
            } else {
                segmentTemplateForPlan = effectiveTemplate
            }
        } else {
            let renderedName = AppSettings.renderFilename(
                template: effectiveTemplate,
                sourceStem: stem,
                index: nil,
                label: session.orderedSegments.first?.label,
                start: session.orderedSegments.first?.start,
                end: session.orderedSegments.last?.end,
                ext: resolvedExt
            )
            let initialCandidate = outputDir.appendingPathComponent(renderedName)
            let allocated = allocateUniqueBatchURL(
                candidate: initialCandidate,
                reservedPaths: reservedPaths,
                disambiguated: &disambiguated
            )
            targetOutputURL = allocated
        }

        if disambiguated {
            warnings.append("Output name collided with an existing or earlier batch file; renamed automatically.")
        }

        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: analyzed.keyframeIndex,
            outputURL: targetOutputURL,
            ffmpegAvailable: ffmpegAvailable,
            operation: effectiveOperation,
            mode: effectiveMode,
            outputContainer: targetContainer,
            segmentFilenameTemplate: segmentTemplateForPlan,
            audioConversion: effectiveMode == .audioConvert ? (config.audioConversion ?? AudioConversionSettings()) : nil
        )

        for issue in plan.blockingIssues {
            errors.append(issue.message)
        }
        for warn in plan.warnings where warn.code != "keyframe_snap" && warn.code != "strip_metadata" {
            warnings.append(warn.message)
        }

        if errors.isEmpty {
            for outURL in plan.outputFileURLs {
                reservedPaths.insert(normalizePath(outURL))
            }
        }

        let status: BatchItemStatus
        if !errors.isEmpty {
            status = .blocked
        } else if !warnings.isEmpty {
            status = .readyWithWarnings
        } else {
            status = .ready
        }

        return BatchPlanItem(
            sourceURL: analyzed.url,
            mediaInfo: info,
            keyframeIndex: analyzed.keyframeIndex,
            session: session,
            exportPlan: plan,
            plannedOutputURLs: plan.outputFileURLs,
            segmentFilenameTemplate: segmentTemplateForPlan,
            warnings: warnings,
            errors: errors,
            status: status
        )
    }

    private static func effectiveFilenameTemplate(configured: String, operation: ExportOperation) -> String {
        let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && trimmed != "{name}_cut" {
            return trimmed
        }
        switch operation {
        case .singleFile:
            return trimmed.isEmpty ? "{name}_cut" : trimmed
        case .separateSegments:
            return "{name}_part{index}"
        case .extractAudio:
            return "{name}_audio"
        case .remuxOnly:
            return "{name}_remux"
        }
    }

    private static func allocateUniqueBatchURL(
        candidate: URL,
        reservedPaths: Set<String>,
        disambiguated: inout Bool
    ) -> URL {
        let fm = FileManager.default
        let dir = candidate.deletingLastPathComponent()
        let stem = candidate.deletingPathExtension().lastPathComponent
        let ext = candidate.pathExtension
        var resolved = candidate
        var counter = 2
        while reservedPaths.contains(normalizePath(resolved)) || fm.fileExists(atPath: resolved.path) {
            disambiguated = true
            let name = ext.isEmpty ? "\(stem)_\(counter)" : "\(stem)_\(counter).\(ext)"
            resolved = dir.appendingPathComponent(name)
            counter += 1
        }
        return resolved
    }

    private static func normalizePath(_ url: URL) -> String {
        url.standardizedFileURL.path.lowercased()
    }
}
