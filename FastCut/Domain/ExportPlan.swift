import CoreMedia
import Foundation

public enum ExportMode: String, Equatable, Sendable {
    case streamCopy

    public var displayName: String {
        switch self {
        case .streamCopy: return "Stream Copy"
        }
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

public enum ExportBlockingIssue: Equatable, Sendable {
    case noKeptSegments
    case missingFFmpeg
    case unsupportedContainer(String)
    case noVideoStream
    case missingKeyframeIndex
    case noAccessPointForCut(CMTime)
    case outputMatchesSource
    case unsupportedCodec(String)

    public var message: String {
        switch self {
        case .noKeptSegments:
            return "No kept video segments remain to export."
        case .missingFFmpeg:
            return "FFmpeg executable was not found."
        case .unsupportedContainer(let ext):
            return "Container “\(ext.isEmpty ? "unknown" : ext)” is not supported for Stream Copy in MVP."
        case .noVideoStream:
            return "Source file has no readable video stream."
        case .missingKeyframeIndex:
            return "Keyframe index is still loading or unavailable for interior cuts."
        case .noAccessPointForCut(let time):
            return "No verified access point found before \(TimeFormatting.formatTimecode(time))."
        case .outputMatchesSource:
            return "Output path cannot overwrite the source file."
        case .unsupportedCodec(let codec):
            return "Video codec “\(codec)” is not validated for Stream Copy in MVP."
        }
    }

    public var remediation: String {
        switch self {
        case .noKeptSegments:
            return "Undo a cut or reset edits so at least one segment remains."
        case .missingFFmpeg:
            return "Install FFmpeg (e.g. brew install ffmpeg) or set FASTCUT_FFMPEG_PATH."
        case .unsupportedContainer:
            return "MVP supports MP4, MOV, and M4V containers."
        case .noVideoStream:
            return "Open a valid video file."
        case .missingKeyframeIndex:
            return "Wait for keyframe indexing to finish before exporting interior cuts."
        case .noAccessPointForCut:
            return "Move the cut point later or include the start of the video."
        case .outputMatchesSource:
            return "Choose a different file name or folder."
        case .unsupportedCodec:
            return "MVP Stream Copy supports H.264, HEVC, ProRes, and MPEG-4."
        }
    }
}

public struct ExportPlan: Equatable, Sendable {
    public let sourceURL: URL
    public let outputURL: URL
    public let mode: ExportMode
    public let containerExtension: String
    public let plannedSegments: [PlannedSegment]
    public let streamDecisions: [StreamMappingDecision]
    public let warnings: [ExportWarning]
    public let blockingIssues: [ExportBlockingIssue]
    public let requestedOutputDuration: CMTime
    public let plannedOutputDuration: CMTime

    public init(
        sourceURL: URL,
        outputURL: URL,
        mode: ExportMode = .streamCopy,
        containerExtension: String,
        plannedSegments: [PlannedSegment],
        streamDecisions: [StreamMappingDecision],
        warnings: [ExportWarning],
        blockingIssues: [ExportBlockingIssue],
        requestedOutputDuration: CMTime,
        plannedOutputDuration: CMTime
    ) {
        self.sourceURL = sourceURL
        self.outputURL = outputURL
        self.mode = mode
        self.containerExtension = containerExtension
        self.plannedSegments = plannedSegments
        self.streamDecisions = streamDecisions
        self.warnings = warnings
        self.blockingIssues = blockingIssues
        self.requestedOutputDuration = requestedOutputDuration
        self.plannedOutputDuration = plannedOutputDuration
    }

    public var canExport: Bool {
        blockingIssues.isEmpty && !plannedSegments.isEmpty
    }

    public var requiresConcatenation: Bool {
        plannedSegments.count > 1
    }

    public var hasBoundaryShifts: Bool {
        plannedSegments.contains { !$0.isExact }
    }

    public var includedStreamIndices: [Int] {
        streamDecisions.filter(\.included).map(\.streamIndex)
    }
}
