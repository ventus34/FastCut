import CoreMedia
import Foundation

public enum PersistedJobFailureReason: String, Codable, Equatable, Sendable {
    case sourceModified
    case destinationExists
    case missingVolume
    case insufficientSpace
    case other
}

public enum PersistedJobState: Codable, Equatable, Sendable {
    case queued
    case running
    case interrupted(String)
    case completed(outputPaths: [String], fileSize: Int64)
    case cancelled
    case failed(String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case message
        case outputPaths
        case fileSize
    }

    private enum Kind: String, Codable {
        case queued
        case running
        case interrupted
        case completed
        case cancelled
        case failed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        switch kind {
        case .queued:
            self = .queued
        case .running:
            self = .running
        case .interrupted:
            self = .interrupted(try container.decode(String.self, forKey: .message))
        case .completed:
            let paths = try container.decode([String].self, forKey: .outputPaths)
            let size = try container.decode(Int64.self, forKey: .fileSize)
            self = .completed(outputPaths: paths, fileSize: size)
        case .cancelled:
            self = .cancelled
        case .failed:
            self = .failed(try container.decode(String.self, forKey: .message))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .queued:
            try container.encode(Kind.queued, forKey: .kind)
        case .running:
            try container.encode(Kind.running, forKey: .kind)
        case .interrupted(let message):
            try container.encode(Kind.interrupted, forKey: .kind)
            try container.encode(message, forKey: .message)
        case .completed(let paths, let fileSize):
            try container.encode(Kind.completed, forKey: .kind)
            try container.encode(paths, forKey: .outputPaths)
            try container.encode(fileSize, forKey: .fileSize)
        case .cancelled:
            try container.encode(Kind.cancelled, forKey: .kind)
        case .failed(let message):
            try container.encode(Kind.failed, forKey: .kind)
            try container.encode(message, forKey: .message)
        }
    }
}

public struct PersistedExportJobDescriptor: Codable, Equatable, Sendable {
    public let sourcePath: String
    public let sourceIdentity: CacheFileIdentity?
    public let sourceStart: RationalCMTimeDTO
    public let sourceDuration: RationalCMTimeDTO
    public let segments: [SavedSegmentDTO]
    public let segmentOrderIndices: [Int]?
    public let selectedAudioStreamIndices: [Int]?
    public let includeCompatibleSubtitles: Bool
    public let rotationDeltaDegrees: Int
    public let stripMetadata: Bool
    public let externalAudioPath: String?
    public let externalAudioIdentity: CacheFileIdentity?
    public let replaceSourceAudioWithExternal: Bool
    public let externalSubtitlePath: String?
    public let externalSubtitleIdentity: CacheFileIdentity?
    public let operation: String
    public let mode: String
    public let outputContainer: String
    public var outputPath: String
    public var expectedOutputPaths: [String]
    public let segmentFilenameTemplate: String?
    public var protectExistingDestination: Bool
    public let maxPartBytes: Int64?
    public let audioConversion: AudioConversionSettings?

    public init(
        sourcePath: String,
        sourceIdentity: CacheFileIdentity?,
        sourceStart: RationalCMTimeDTO,
        sourceDuration: RationalCMTimeDTO,
        segments: [SavedSegmentDTO],
        segmentOrderIndices: [Int]?,
        selectedAudioStreamIndices: [Int]?,
        includeCompatibleSubtitles: Bool,
        rotationDeltaDegrees: Int,
        stripMetadata: Bool,
        externalAudioPath: String?,
        externalAudioIdentity: CacheFileIdentity?,
        replaceSourceAudioWithExternal: Bool,
        externalSubtitlePath: String?,
        externalSubtitleIdentity: CacheFileIdentity?,
        operation: String,
        mode: String,
        outputContainer: String,
        outputPath: String,
        expectedOutputPaths: [String],
        segmentFilenameTemplate: String?,
        protectExistingDestination: Bool,
        maxPartBytes: Int64? = nil,
        audioConversion: AudioConversionSettings? = nil
    ) {
        self.sourcePath = sourcePath
        self.sourceIdentity = sourceIdentity
        self.sourceStart = sourceStart
        self.sourceDuration = sourceDuration
        self.segments = segments
        self.segmentOrderIndices = segmentOrderIndices
        self.selectedAudioStreamIndices = selectedAudioStreamIndices
        self.includeCompatibleSubtitles = includeCompatibleSubtitles
        self.rotationDeltaDegrees = rotationDeltaDegrees
        self.stripMetadata = stripMetadata
        self.externalAudioPath = externalAudioPath
        self.externalAudioIdentity = externalAudioIdentity
        self.replaceSourceAudioWithExternal = replaceSourceAudioWithExternal
        self.externalSubtitlePath = externalSubtitlePath
        self.externalSubtitleIdentity = externalSubtitleIdentity
        self.operation = operation
        self.mode = mode
        self.outputContainer = outputContainer
        self.outputPath = outputPath
        self.expectedOutputPaths = expectedOutputPaths
        self.segmentFilenameTemplate = segmentFilenameTemplate
        self.protectExistingDestination = protectExistingDestination
        self.maxPartBytes = maxPartBytes
        self.audioConversion = audioConversion
    }

    public static func make(
        plan: ExportPlan,
        mediaInfo: MediaInfo,
        sourceRange: CMTimeRange,
        session: EditSession?,
        protectExistingDestination: Bool,
        segmentFilenameTemplate: String? = nil,
        maxPartBytes: Int64? = nil
    ) -> PersistedExportJobDescriptor {
        let sourceURL = plan.sourceURL.standardizedFileURL
        let segments: [SavedSegmentDTO]
        let orderIndices: [Int]?
        let selectedAudio: [Int]?
        let includeSubs: Bool
        let rotationDelta: Int

        if let session {
            segments = session.segments.map(SavedSegmentDTO.init)
            if session.hasCustomOrder {
                let indexMap = Dictionary(uniqueKeysWithValues: session.segments.enumerated().map { ($0.element.id, $0.offset) })
                orderIndices = session.orderedSegments.compactMap { indexMap[$0.id] }
            } else {
                orderIndices = nil
            }
            selectedAudio = session.selectedAudioStreamIndices.map { Array($0).sorted() }
            includeSubs = session.includeCompatibleSubtitles
            rotationDelta = session.rotationDeltaDegrees
        } else {
            segments = plan.plannedSegments.enumerated().map { idx, seg in
                let label = idx < plan.segmentLabels.count ? plan.segmentLabels[idx] : nil
                return SavedSegmentDTO(
                    start: RationalCMTimeDTO(seg.requestedRange.start),
                    duration: RationalCMTimeDTO(seg.requestedRange.duration),
                    label: label
                )
            }
            orderIndices = nil
            let audioDecisions = plan.streamDecisions.filter { $0.codecType == "audio" && $0.streamIndex < 10_000 }
            if audioDecisions.isEmpty {
                selectedAudio = nil
            } else {
                let included = audioDecisions.filter(\.included).map(\.streamIndex).sorted()
                selectedAudio = included.count == audioDecisions.count ? nil : included
            }
            includeSubs = plan.streamDecisions.contains { $0.codecType == "subtitle" && $0.included }
            if let override = plan.rotationDegreesOverride, let baseRot = mediaInfo.primaryVideo?.rotationDegrees {
                rotationDelta = EditSession.normalizeRotation(override - baseRot)
            } else {
                rotationDelta = 0
            }
        }

        return PersistedExportJobDescriptor(
            sourcePath: sourceURL.path,
            sourceIdentity: mediaInfo.fileIdentity ?? CacheFileIdentity.compute(for: sourceURL),
            sourceStart: RationalCMTimeDTO(sourceRange.start),
            sourceDuration: RationalCMTimeDTO(sourceRange.duration),
            segments: segments,
            segmentOrderIndices: orderIndices,
            selectedAudioStreamIndices: selectedAudio,
            includeCompatibleSubtitles: includeSubs,
            rotationDeltaDegrees: rotationDelta,
            stripMetadata: plan.stripMetadata,
            externalAudioPath: plan.externalAudioURL?.standardizedFileURL.path,
            externalAudioIdentity: plan.externalAudioURL.flatMap { CacheFileIdentity.compute(for: $0) },
            replaceSourceAudioWithExternal: plan.replaceSourceAudioWithExternal,
            externalSubtitlePath: plan.externalSubtitleURL?.standardizedFileURL.path,
            externalSubtitleIdentity: plan.externalSubtitleURL.flatMap { CacheFileIdentity.compute(for: $0) },
            operation: plan.operation.rawValue,
            mode: plan.mode.rawValue,
            outputContainer: plan.containerExtension,
            outputPath: plan.outputURL.standardizedFileURL.path,
            expectedOutputPaths: plan.outputFileURLs.map { $0.standardizedFileURL.path },
            segmentFilenameTemplate: segmentFilenameTemplate,
            protectExistingDestination: protectExistingDestination,
            maxPartBytes: maxPartBytes,
            audioConversion: plan.audioConversion
        )
    }

    public func toEditSession() -> EditSession {
        let sourceURL = URL(fileURLWithPath: sourcePath)
        var session = EditSession(
            sourceURL: sourceURL,
            duration: sourceDuration.cmTime,
            startTime: sourceStart.cmTime
        )
        let restoredSegments = segments.map { VideoSegment(sourceRange: $0.cmTimeRange, label: $0.label) }
        session.segments = EditSession.normalize(restoredSegments, within: session.sourceRange, mergeAdjacent: false)
        if let segmentOrderIndices, !segmentOrderIndices.isEmpty, session.segments.count > 1 {
            let reorderedIds = segmentOrderIndices.compactMap { idx in
                (idx >= 0 && idx < session.segments.count) ? session.segments[idx].id : nil
            }
            if !reorderedIds.isEmpty {
                session.reorderSegments(ids: reorderedIds)
            }
        }
        session.selectedAudioStreamIndices = selectedAudioStreamIndices.map(Set.init)
        session.includeCompatibleSubtitles = includeCompatibleSubtitles
        session.rotationDeltaDegrees = EditSession.normalizeRotation(rotationDeltaDegrees)
        session.stripMetadata = stripMetadata
        session.externalAudioURL = externalAudioPath.map { URL(fileURLWithPath: $0) }
        session.replaceSourceAudioWithExternal = externalAudioPath != nil && replaceSourceAudioWithExternal
        session.externalSubtitleURL = externalSubtitlePath.map { URL(fileURLWithPath: $0) }
        return session
    }
}

public struct PersistedMergeJobDescriptor: Codable, Equatable, Sendable {
    public let clipPaths: [String]
    public let clipIdentities: [CacheFileIdentity?]
    public var outputPath: String
    public let containerExtension: String
    public var protectExistingDestination: Bool

    public init(
        clipPaths: [String],
        clipIdentities: [CacheFileIdentity?],
        outputPath: String,
        containerExtension: String,
        protectExistingDestination: Bool
    ) {
        self.clipPaths = clipPaths
        self.clipIdentities = clipIdentities
        self.outputPath = outputPath
        self.containerExtension = containerExtension
        self.protectExistingDestination = protectExistingDestination
    }

    public static func make(plan: MergePlan, protectExistingDestination: Bool) -> PersistedMergeJobDescriptor {
        PersistedMergeJobDescriptor(
            clipPaths: plan.clips.map { $0.url.standardizedFileURL.path },
            clipIdentities: plan.clips.map { $0.mediaInfo?.fileIdentity ?? CacheFileIdentity.compute(for: $0.url) },
            outputPath: plan.outputURL.standardizedFileURL.path,
            containerExtension: plan.containerExtension,
            protectExistingDestination: protectExistingDestination
        )
    }
}

public struct PersistedCompilationClipDescriptor: Codable, Equatable, Sendable {
    public let sourcePath: String
    public let sourceIdentity: CacheFileIdentity?
    public let sourceStart: RationalCMTimeDTO
    public let sourceDuration: RationalCMTimeDTO
    public let segments: [SavedSegmentDTO]
    public let segmentOrderIndices: [Int]?
    public let hasExplicitSegments: Bool
    public let selectedAudioStreamIndices: [Int]?
    public let includeCompatibleSubtitles: Bool
    public let rotationDeltaDegrees: Int
    public let stripMetadata: Bool
    public let externalAudioPath: String?
    public let externalAudioIdentity: CacheFileIdentity?
    public let replaceSourceAudioWithExternal: Bool
    public let externalSubtitlePath: String?
    public let recordedDate: Date?

    public init(
        sourcePath: String,
        sourceIdentity: CacheFileIdentity?,
        sourceStart: RationalCMTimeDTO,
        sourceDuration: RationalCMTimeDTO,
        segments: [SavedSegmentDTO],
        segmentOrderIndices: [Int]?,
        hasExplicitSegments: Bool,
        selectedAudioStreamIndices: [Int]?,
        includeCompatibleSubtitles: Bool,
        rotationDeltaDegrees: Int,
        stripMetadata: Bool,
        externalAudioPath: String?,
        replaceSourceAudioWithExternal: Bool,
        externalSubtitlePath: String?,
        recordedDate: Date?,
        externalAudioIdentity: CacheFileIdentity? = nil
    ) {
        self.sourcePath = sourcePath
        self.sourceIdentity = sourceIdentity
        self.sourceStart = sourceStart
        self.sourceDuration = sourceDuration
        self.segments = segments
        self.segmentOrderIndices = segmentOrderIndices
        self.hasExplicitSegments = hasExplicitSegments
        self.selectedAudioStreamIndices = selectedAudioStreamIndices
        self.includeCompatibleSubtitles = includeCompatibleSubtitles
        self.rotationDeltaDegrees = rotationDeltaDegrees
        self.stripMetadata = stripMetadata
        self.externalAudioPath = externalAudioPath
        self.externalAudioIdentity = externalAudioIdentity
        self.replaceSourceAudioWithExternal = replaceSourceAudioWithExternal
        self.externalSubtitlePath = externalSubtitlePath
        self.recordedDate = recordedDate
    }

    public func toEditSession(resolvedURL: URL, fallbackDuration: CMTime) -> EditSession {
        let start = sourceStart.cmTime.isValidNumeric ? sourceStart.cmTime : .zero
        let duration = (sourceDuration.cmTime.isValidNumeric && sourceDuration.cmTime > .zero)
            ? sourceDuration.cmTime
            : fallbackDuration
        var session = EditSession(sourceURL: resolvedURL, duration: duration, startTime: start)
        if hasExplicitSegments {
            let restoredSegments = segments.map { VideoSegment(sourceRange: $0.cmTimeRange, label: $0.label) }
            session.segments = EditSession.normalize(restoredSegments, within: session.sourceRange, mergeAdjacent: false)
            if let orderIndices = segmentOrderIndices, !orderIndices.isEmpty, session.segments.count > 1 {
                let reorderedIds = orderIndices.compactMap { idx in
                    (idx >= 0 && idx < session.segments.count) ? session.segments[idx].id : nil
                }
                if !reorderedIds.isEmpty {
                    session.reorderSegments(ids: reorderedIds)
                }
            }
        }
        session.selectedAudioStreamIndices = selectedAudioStreamIndices.map(Set.init)
        session.includeCompatibleSubtitles = includeCompatibleSubtitles
        session.rotationDeltaDegrees = EditSession.normalizeRotation(rotationDeltaDegrees)
        session.stripMetadata = stripMetadata
        session.externalAudioURL = externalAudioPath.map { URL(fileURLWithPath: $0).standardizedFileURL }
        session.replaceSourceAudioWithExternal = externalAudioPath != nil && replaceSourceAudioWithExternal
        session.externalSubtitleURL = externalSubtitlePath.map { URL(fileURLWithPath: $0).standardizedFileURL }
        return session
    }
}

public struct PersistedCompilationJobDescriptor: Codable, Equatable, Sendable {
    public let clips: [PersistedCompilationClipDescriptor]
    public var outputPath: String
    public let containerExtension: String
    public let exportMode: CompilationExportMode
    public let chapterMode: CompilationChapterMode
    public let normalization: CompilationNormalizationSettings
    public var protectExistingDestination: Bool
    // Optional for compatibility with jobs written before protecting excluded inputs.
    public let protectedInputPaths: [String]?

    public init(
        clips: [PersistedCompilationClipDescriptor],
        outputPath: String,
        containerExtension: String,
        exportMode: CompilationExportMode,
        chapterMode: CompilationChapterMode,
        normalization: CompilationNormalizationSettings,
        protectExistingDestination: Bool,
        protectedInputPaths: [String]? = nil
    ) {
        self.clips = clips
        self.outputPath = outputPath
        self.containerExtension = containerExtension
        self.exportMode = exportMode
        self.chapterMode = chapterMode
        self.normalization = normalization
        self.protectExistingDestination = protectExistingDestination
        self.protectedInputPaths = protectedInputPaths
    }

    public static func make(
        plan: CompilationExportPlan,
        protectExistingDestination: Bool
    ) -> PersistedCompilationJobDescriptor {
        let clipDescs: [PersistedCompilationClipDescriptor] = plan.clips.map { clip in
            let url = clip.url.standardizedFileURL
            let session = clip.session
            let orderIndices: [Int]?
            if let session, session.hasCustomOrder {
                let indexMap = Dictionary(uniqueKeysWithValues: session.segments.enumerated().map { ($0.element.id, $0.offset) })
                orderIndices = session.orderedSegments.compactMap { indexMap[$0.id] }
            } else {
                orderIndices = nil
            }
            return PersistedCompilationClipDescriptor(
                sourcePath: url.path,
                sourceIdentity: plan.inputIdentities[url] ?? clip.mediaInfo?.fileIdentity ?? CacheFileIdentity.compute(for: url),
                sourceStart: RationalCMTimeDTO(session?.sourceRange.start ?? .zero),
                sourceDuration: RationalCMTimeDTO(session?.sourceRange.duration ?? clip.originalDuration),
                segments: (session?.segments ?? clip.keptSegments).map(SavedSegmentDTO.init),
                segmentOrderIndices: orderIndices,
                hasExplicitSegments: session != nil,
                selectedAudioStreamIndices: session?.selectedAudioStreamIndices.map { Array($0).sorted() },
                includeCompatibleSubtitles: session?.includeCompatibleSubtitles ?? true,
                rotationDeltaDegrees: session?.rotationDeltaDegrees ?? 0,
                stripMetadata: session?.stripMetadata ?? false,
                externalAudioPath: session?.externalAudioURL?.standardizedFileURL.path,
                replaceSourceAudioWithExternal: session?.replaceSourceAudioWithExternal ?? false,
                externalSubtitlePath: session?.externalSubtitleURL?.standardizedFileURL.path,
                recordedDate: clip.displayDate,
                externalAudioIdentity: session?.externalAudioURL.flatMap { plan.inputIdentities[$0.standardizedFileURL] }
            )
        }
        return PersistedCompilationJobDescriptor(
            clips: clipDescs,
            outputPath: plan.outputURL.standardizedFileURL.path,
            containerExtension: plan.containerExtension,
            exportMode: plan.exportMode,
            chapterMode: plan.chapterMode,
            normalization: plan.normalization,
            protectExistingDestination: protectExistingDestination,
            protectedInputPaths: plan.allInputURLs.map(\.path)
        )
    }
}

public enum PersistedJobDescriptor: Codable, Equatable, Sendable {
    case export(PersistedExportJobDescriptor)
    case merge(PersistedMergeJobDescriptor)
    case compilation(PersistedCompilationJobDescriptor)

    private enum CodingKeys: String, CodingKey {
        case kind
        case exportDescriptor
        case mergeDescriptor
        case compilationDescriptor
    }

    private enum Kind: String, Codable {
        case export
        case merge
        case compilation
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        switch kind {
        case .export:
            self = .export(try container.decode(PersistedExportJobDescriptor.self, forKey: .exportDescriptor))
        case .merge:
            self = .merge(try container.decode(PersistedMergeJobDescriptor.self, forKey: .mergeDescriptor))
        case .compilation:
            self = .compilation(try container.decode(PersistedCompilationJobDescriptor.self, forKey: .compilationDescriptor))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .export(let descriptor):
            try container.encode(Kind.export, forKey: .kind)
            try container.encode(descriptor, forKey: .exportDescriptor)
        case .merge(let descriptor):
            try container.encode(Kind.merge, forKey: .kind)
            try container.encode(descriptor, forKey: .mergeDescriptor)
        case .compilation(let descriptor):
            try container.encode(Kind.compilation, forKey: .kind)
            try container.encode(descriptor, forKey: .compilationDescriptor)
        }
    }
}

public struct PersistedQueueJob: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let title: String
    public let createdAt: Date
    public var attemptCount: Int
    public var state: PersistedJobState
    public var failureReason: PersistedJobFailureReason?
    public var descriptor: PersistedJobDescriptor

    public init(
        id: UUID,
        title: String,
        createdAt: Date,
        attemptCount: Int = 1,
        state: PersistedJobState,
        failureReason: PersistedJobFailureReason? = nil,
        descriptor: PersistedJobDescriptor
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.attemptCount = attemptCount
        self.state = state
        self.failureReason = failureReason
        self.descriptor = descriptor
    }
}

public struct PersistedQueueSnapshot: Codable, Equatable, Sendable {
    public static let currentFormatVersion = 1

    public let formatVersion: Int
    public let savedAt: Date
    public let jobs: [PersistedQueueJob]

    public init(
        formatVersion: Int = PersistedQueueSnapshot.currentFormatVersion,
        savedAt: Date = Date(),
        jobs: [PersistedQueueJob]
    ) {
        self.formatVersion = formatVersion
        self.savedAt = savedAt
        self.jobs = jobs
    }
}

public final class PersistentQueueStore: Sendable {
    public static var defaultStorageURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("FastCut", isDirectory: true)
            .appendingPathComponent("export-queue.json")
    }

    public let storageURL: URL?
    private let ioQueue = DispatchQueue(label: "FastCut.exportQueue.persistence", qos: .utility)

    public init(storageURL: URL? = PersistentQueueStore.defaultStorageURL) {
        self.storageURL = storageURL
    }

    public func load() -> PersistedQueueSnapshot? {
        guard let storageURL,
              FileManager.default.fileExists(atPath: storageURL.path),
              let data = try? Data(contentsOf: storageURL) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(PersistedQueueSnapshot.self, from: data),
              snapshot.formatVersion >= 1,
              snapshot.formatVersion <= PersistedQueueSnapshot.currentFormatVersion else {
            return nil
        }
        return snapshot
    }

    @discardableResult
    public func save(_ snapshot: PersistedQueueSnapshot) -> String? {
        ioQueue.sync { write(snapshot) }
    }

    func saveInBackground(_ snapshot: PersistedQueueSnapshot, completion: @escaping @Sendable (String?) -> Void) {
        ioQueue.async { completion(self.write(snapshot)) }
    }

    private func write(_ snapshot: PersistedQueueSnapshot) -> String? {
        guard let storageURL else { return nil }
        do {
            let dir = storageURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try data.write(to: storageURL, options: .atomic)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
