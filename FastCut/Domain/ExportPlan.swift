import CoreMedia
import Foundation

public enum ExportOperation: String, CaseIterable, Identifiable, Codable, Sendable {
    case singleFile
    case separateSegments
    case extractAudio
    case remuxOnly

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .singleFile: return "Single File"
        case .separateSegments: return "Segments"
        case .extractAudio: return "Audio Only"
        case .remuxOnly: return "Remux"
        }
    }
}

public enum ExportMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case streamCopy
    case smartCutExperimental
    case audioConvert

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .streamCopy: return "Stream Copy"
        case .smartCutExperimental: return "Smart Cut (Experimental)"
        case .audioConvert: return "Convert Audio"
        }
    }
}

public struct SmartCutSummary: Equatable, Sendable {
    public let streamCopiedDuration: CMTime
    public let reencodedBoundaryDuration: CMTime
    public let reencodedBoundaryCount: Int

    public init(
        streamCopiedDuration: CMTime,
        reencodedBoundaryDuration: CMTime,
        reencodedBoundaryCount: Int
    ) {
        self.streamCopiedDuration = streamCopiedDuration
        self.reencodedBoundaryDuration = reencodedBoundaryDuration
        self.reencodedBoundaryCount = reencodedBoundaryCount
    }

    public var streamCopyPercentage: Double {
        let total = streamCopiedDuration.seconds + reencodedBoundaryDuration.seconds
        guard total > 0 else { return 100 }
        return min(100, max(0, (streamCopiedDuration.seconds / total) * 100.0))
    }
}

public struct PlannedSegment: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let index: Int
    public let requestedRange: CMTimeRange
    public let actualRange: CMTimeRange

    public init(
        id: UUID = UUID(),
        index: Int,
        requestedRange: CMTimeRange,
        actualRange: CMTimeRange
    ) {
        self.id = id
        self.index = index
        self.requestedRange = requestedRange
        self.actualRange = actualRange
    }

    public var startDelta: CMTime {
        CMTimeSubtract(actualRange.start, requestedRange.start)
    }

    public var endDelta: CMTime {
        CMTimeSubtract(actualRange.end, requestedRange.end)
    }

    public var isExact: Bool {
        startDelta.isApproximatelyEqual(to: .zero) && endDelta.isApproximatelyEqual(to: .zero)
    }

    public static func == (lhs: PlannedSegment, rhs: PlannedSegment) -> Bool {
        lhs.id == rhs.id
            && lhs.index == rhs.index
            && CMTimeRangeEqual(lhs.requestedRange, rhs.requestedRange)
            && CMTimeRangeEqual(lhs.actualRange, rhs.actualRange)
    }
}

public struct StreamMappingDecision: Identifiable, Equatable, Sendable {
    public var id: Int { streamIndex }
    public let streamIndex: Int
    public let codecType: String
    public let codecName: String
    public let included: Bool
    public let reason: String

    public init(
        streamIndex: Int,
        codecType: String,
        codecName: String,
        included: Bool,
        reason: String
    ) {
        self.streamIndex = streamIndex
        self.codecType = codecType
        self.codecName = codecName
        self.included = included
        self.reason = reason
    }
}

public struct ExportWarning: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let code: String
    public let message: String

    public init(id: UUID = UUID(), code: String, message: String) {
        self.id = id
        self.code = code
        self.message = message
    }
}

public struct RestoredRemovedRange: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let removedRange: CMTimeRange
    public let causedGapCollapse: Bool
    public let coveringActualRange: CMTimeRange

    public init(
        id: UUID = UUID(),
        removedRange: CMTimeRange,
        causedGapCollapse: Bool,
        coveringActualRange: CMTimeRange
    ) {
        self.id = id
        self.removedRange = removedRange
        self.causedGapCollapse = causedGapCollapse
        self.coveringActualRange = coveringActualRange
    }

    public static func == (lhs: RestoredRemovedRange, rhs: RestoredRemovedRange) -> Bool {
        lhs.id == rhs.id
            && CMTimeRangeEqual(lhs.removedRange, rhs.removedRange)
            && lhs.causedGapCollapse == rhs.causedGapCollapse
            && CMTimeRangeEqual(lhs.coveringActualRange, rhs.coveringActualRange)
    }
}

public struct BoundaryShiftDetail: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let segmentIndex: Int
    public let requestedRange: CMTimeRange
    public let actualRange: CMTimeRange
    public let startDelta: CMTime
    public let endDelta: CMTime
    public let label: String?

    public init(
        id: UUID = UUID(),
        segmentIndex: Int,
        requestedRange: CMTimeRange,
        actualRange: CMTimeRange,
        startDelta: CMTime,
        endDelta: CMTime,
        label: String? = nil
    ) {
        self.id = id
        self.segmentIndex = segmentIndex
        self.requestedRange = requestedRange
        self.actualRange = actualRange
        self.startDelta = startDelta
        self.endDelta = endDelta
        self.label = label
    }

    public static func == (lhs: BoundaryShiftDetail, rhs: BoundaryShiftDetail) -> Bool {
        lhs.id == rhs.id
            && lhs.segmentIndex == rhs.segmentIndex
            && CMTimeRangeEqual(lhs.requestedRange, rhs.requestedRange)
            && CMTimeRangeEqual(lhs.actualRange, rhs.actualRange)
            && CMTimeCompare(lhs.startDelta, rhs.startDelta) == 0
            && CMTimeCompare(lhs.endDelta, rhs.endDelta) == 0
            && lhs.label == rhs.label
    }
}

public struct ExportPlanImpact: Equatable, Sendable {
    public static let empty = ExportPlanImpact(
        restoredRemovedRanges: [],
        boundaryShifts: [],
        collapsedGapCount: 0,
        totalRestoredDuration: .zero,
        maxBoundaryShift: .zero
    )

    public let restoredRemovedRanges: [RestoredRemovedRange]
    public let boundaryShifts: [BoundaryShiftDetail]
    public let collapsedGapCount: Int
    public let totalRestoredDuration: CMTime
    public let maxBoundaryShift: CMTime

    public init(
        restoredRemovedRanges: [RestoredRemovedRange],
        boundaryShifts: [BoundaryShiftDetail],
        collapsedGapCount: Int,
        totalRestoredDuration: CMTime,
        maxBoundaryShift: CMTime
    ) {
        self.restoredRemovedRanges = restoredRemovedRanges
        self.boundaryShifts = boundaryShifts
        self.collapsedGapCount = collapsedGapCount
        self.totalRestoredDuration = totalRestoredDuration
        self.maxBoundaryShift = maxBoundaryShift
    }

    public var restoresRemovedMaterial: Bool {
        !restoredRemovedRanges.isEmpty && totalRestoredDuration > .fastCutTolerance
    }

    public var hasCollapsedGaps: Bool {
        collapsedGapCount > 0 || restoredRemovedRanges.contains(where: \.causedGapCollapse)
    }

    public var hasSignificantBoundaryShifts: Bool {
        maxBoundaryShift > .fastCutTolerance
    }

    public var requiresQuickExportConfirmation: Bool {
        restoresRemovedMaterial || hasCollapsedGaps || hasSignificantBoundaryShifts
    }

    public static func == (lhs: ExportPlanImpact, rhs: ExportPlanImpact) -> Bool {
        lhs.restoredRemovedRanges == rhs.restoredRemovedRanges
            && lhs.boundaryShifts == rhs.boundaryShifts
            && lhs.collapsedGapCount == rhs.collapsedGapCount
            && CMTimeCompare(lhs.totalRestoredDuration, rhs.totalRestoredDuration) == 0
            && CMTimeCompare(lhs.maxBoundaryShift, rhs.maxBoundaryShift) == 0
    }
}

public enum ExportBlockingIssue: Equatable, Sendable {
    case noKeptSegments
    case missingFFmpeg
    case unsupportedContainer(String)
    case noVideoStream
    case missingKeyframeIndex
    case noAccessPointForCut(CMTime)
    case outputMatchesSource
    case destinationExists(URL)
    case unsupportedCodec(String)
    case incompatibleStreamForContainer(streamType: String, codec: String, container: String)
    case noAudioStreamsSelected
    case audioSettingsUnsupported(String)
    case audioCutUnavailable(String)
    case smartCutUnsupported(String)
    case externalTrackUnsupported(String)

    public var message: String {
        switch self {
        case .noKeptSegments:
            return "No kept video segments remain to export."
        case .missingFFmpeg:
            return "FFmpeg executable was not found."
        case .unsupportedContainer(let ext):
            return "Container “\(ext.isEmpty ? "unknown" : ext)” is not supported for this export."
        case .noVideoStream:
            return "Source file has no readable video stream."
        case .missingKeyframeIndex:
            return "Keyframe index is still loading or unavailable for interior cuts."
        case .noAccessPointForCut(let time):
            return "No verified access point found before \(TimeFormatting.formatTimecode(time))."
        case .outputMatchesSource:
            return "Output path cannot overwrite the source file."
        case .destinationExists(let url):
            return "“\(url.lastPathComponent)” already exists in the destination folder."
        case .unsupportedCodec(let codec):
            return "Video codec “\(codec)” is not supported for this operation."
        case .incompatibleStreamForContainer(let streamType, let codec, let container):
            return "\(streamType.capitalized) codec “\(codec)” cannot be stream-copied into \(container.uppercased())."
        case .noAudioStreamsSelected:
            return "No audio streams are available or selected for audio extraction."
        case .audioSettingsUnsupported(let reason), .audioCutUnavailable(let reason):
            return reason
        case .smartCutUnsupported(let reason):
            return "Experimental Smart Cut unavailable: \(reason)"
        case .externalTrackUnsupported(let reason):
            return "External track error: \(reason)"
        }
    }

    public var remediation: String {
        switch self {
        case .noKeptSegments:
            return "Undo a cut or reset edits so at least one segment remains."
        case .missingFFmpeg:
            return "Install FFmpeg (e.g. brew install ffmpeg) or set FASTCUT_FFMPEG_PATH."
        case .unsupportedContainer:
            return "Supported output containers are MP4, MOV, M4V, MKV, and WebM (depending on codecs)."
        case .noVideoStream:
            return "Open a valid video file."
        case .missingKeyframeIndex:
            return "Wait for keyframe indexing to finish before exporting interior cuts."
        case .noAccessPointForCut:
            return "Move the cut point later or include the start of the video."
        case .outputMatchesSource, .destinationExists:
            return "Choose a different file name or folder."
        case .unsupportedCodec:
            return "Try MKV container for wider codec compatibility."
        case .incompatibleStreamForContainer:
            return "Switch the output container (for example MKV) or deselect the incompatible track."
        case .noAudioStreamsSelected:
            return "Select at least one audio stream or use a source file with audio."
        case .audioSettingsUnsupported:
            return "Adjust the audio format, sample rate, channel count or selected tracks."
        case .audioCutUnavailable:
            return "Extend the kept range or choose Convert Audio for sample-level cuts."
        case .smartCutUnsupported:
            return "Use lossless Stream Copy mode instead."
        case .externalTrackUnsupported:
            return "Choose a compatible audio/subtitle file or clear the external track."
        }
    }
}

public struct ExportPlan: Equatable, Sendable {
    public let sourceURL: URL
    public let outputURL: URL
    public let outputFileURLs: [URL]
    public let operation: ExportOperation
    public let mode: ExportMode
    public let containerExtension: String
    public let plannedSegments: [PlannedSegment]
    public let streamDecisions: [StreamMappingDecision]
    public let warnings: [ExportWarning]
    public let blockingIssues: [ExportBlockingIssue]
    public let requestedOutputDuration: CMTime
    public let plannedOutputDuration: CMTime
    public let estimatedOutputBytes: Int64?
    public let smartCutSummary: SmartCutSummary?
    public let rotationDegreesOverride: Int?
    public let stripMetadata: Bool
    public let externalAudioURL: URL?
    public let replaceSourceAudioWithExternal: Bool
    public let externalSubtitleURL: URL?
    public let segmentLabels: [String?]
    public let usesCustomOrder: Bool
    public let impact: ExportPlanImpact
    public let audioConversion: AudioConversionSettings?
    public let preserveCoverArt: Bool
    public let isAudioOnlyOutput: Bool

    public init(
        sourceURL: URL,
        outputURL: URL,
        outputFileURLs: [URL] = [],
        operation: ExportOperation = .singleFile,
        mode: ExportMode = .streamCopy,
        containerExtension: String,
        plannedSegments: [PlannedSegment],
        streamDecisions: [StreamMappingDecision],
        warnings: [ExportWarning],
        blockingIssues: [ExportBlockingIssue],
        requestedOutputDuration: CMTime,
        plannedOutputDuration: CMTime,
        estimatedOutputBytes: Int64? = nil,
        smartCutSummary: SmartCutSummary? = nil,
        rotationDegreesOverride: Int? = nil,
        stripMetadata: Bool = false,
        externalAudioURL: URL? = nil,
        replaceSourceAudioWithExternal: Bool = false,
        externalSubtitleURL: URL? = nil,
        segmentLabels: [String?] = [],
        usesCustomOrder: Bool = false,
        impact: ExportPlanImpact = .empty,
        audioConversion: AudioConversionSettings? = nil,
        preserveCoverArt: Bool = false,
        isAudioOnlyOutput: Bool = false
    ) {
        self.sourceURL = sourceURL
        self.outputURL = outputURL
        self.outputFileURLs = outputFileURLs.isEmpty ? [outputURL] : outputFileURLs
        self.operation = operation
        self.mode = mode
        self.containerExtension = containerExtension
        self.plannedSegments = plannedSegments
        self.streamDecisions = streamDecisions
        self.warnings = warnings
        self.blockingIssues = blockingIssues
        self.requestedOutputDuration = requestedOutputDuration
        self.plannedOutputDuration = plannedOutputDuration
        self.estimatedOutputBytes = estimatedOutputBytes
        self.smartCutSummary = smartCutSummary
        self.rotationDegreesOverride = rotationDegreesOverride
        self.stripMetadata = stripMetadata
        self.externalAudioURL = externalAudioURL
        self.replaceSourceAudioWithExternal = replaceSourceAudioWithExternal
        self.externalSubtitleURL = externalSubtitleURL
        self.segmentLabels = segmentLabels
        self.usesCustomOrder = usesCustomOrder
        self.impact = impact
        self.audioConversion = audioConversion
        self.preserveCoverArt = preserveCoverArt
        self.isAudioOnlyOutput = isAudioOnlyOutput
    }

    public var canExport: Bool {
        blockingIssues.isEmpty && !plannedSegments.isEmpty
    }

    public var requiresConcatenation: Bool {
        operation != .separateSegments && plannedSegments.count > 1
    }

    public var hasBoundaryShifts: Bool {
        plannedSegments.contains { !$0.isExact } || impact.hasCollapsedGaps || impact.hasSignificantBoundaryShifts
    }

    public var includedStreamIndices: [Int] {
        streamDecisions.filter(\.included).map(\.streamIndex)
    }
}
