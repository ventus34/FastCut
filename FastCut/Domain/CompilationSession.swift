import CoreMedia
import Foundation

public enum CompilationSortMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case recordedDateAscending
    case recordedDateDescending
    case nameAscending
    case durationDescending
    case manual

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .recordedDateAscending: return "Recorded Date (Oldest)"
        case .recordedDateDescending: return "Recorded Date (Newest)"
        case .nameAscending: return "Name (A–Z)"
        case .durationDescending: return "Duration (Longest)"
        case .manual: return "Manual Order"
        }
    }

    public var shortLabel: String {
        switch self {
        case .recordedDateAscending: return "Date ↑"
        case .recordedDateDescending: return "Date ↓"
        case .nameAscending: return "Name"
        case .durationDescending: return "Duration"
        case .manual: return "Manual"
        }
    }
}

public enum CompilationFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case included
    case edited
    case incompatible

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .all: return "All"
        case .included: return "In"
        case .edited: return "Edited"
        case .incompatible: return "Issues"
        }
    }
}

public enum CompilationExportMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case streamCopy
    case normalizeEncode

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .streamCopy: return "Lossless Stream Copy"
        case .normalizeEncode: return "Normalize & Encode (VideoToolbox)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .streamCopy: return "Stream Copy"
        case .normalizeEncode: return "Normalize (VT)"
        }
    }
}

public enum CompilationChapterMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case none
    case perClip
    case perDay

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return "No Chapters"
        case .perClip: return "Chapter per Clip"
        case .perDay: return "Chapter per Day"
        }
    }
}

public enum NormalizationCodec: String, CaseIterable, Identifiable, Codable, Sendable {
    case hevc
    case h264

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hevc: return "HEVC (H.265)"
        case .h264: return "H.264"
        }
    }
}

public enum NormalizationResolutionPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case autoMatchMajority
    case uhd4K
    case fhd1080p
    case hd720p

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .autoMatchMajority: return "Auto (Match Majority)"
        case .uhd4K: return "4K (3840×2160)"
        case .fhd1080p: return "1080p (1920×1080)"
        case .hd720p: return "720p (1280×720)"
        }
    }
}

public enum NormalizationFPSPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case autoMatchMajority
    case fps24
    case fps30
    case fps60

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .autoMatchMajority: return "Auto (Match Majority)"
        case .fps24: return "24 fps"
        case .fps30: return "30 fps"
        case .fps60: return "60 fps"
        }
    }
}

public enum NormalizationAspectPolicy: String, CaseIterable, Identifiable, Codable, Sendable {
    case fit
    case fill

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fit: return "Fit (Letterbox / Pillarbox)"
        case .fill: return "Fill (Center Crop)"
        }
    }
}

public struct CompilationNormalizationSettings: Equatable, Codable, Sendable {
    public var codec: NormalizationCodec
    public var resolutionPreset: NormalizationResolutionPreset
    public var fpsPreset: NormalizationFPSPreset
    public var aspectPolicy: NormalizationAspectPolicy
    public var quality: Int

    public init(
        codec: NormalizationCodec = .hevc,
        resolutionPreset: NormalizationResolutionPreset = .autoMatchMajority,
        fpsPreset: NormalizationFPSPreset = .autoMatchMajority,
        aspectPolicy: NormalizationAspectPolicy = .fit,
        quality: Int = 65
    ) {
        self.codec = codec
        self.resolutionPreset = resolutionPreset
        self.fpsPreset = fpsPreset
        self.aspectPolicy = aspectPolicy
        self.quality = min(100, max(10, quality))
    }
}

public struct CompilationClip: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var url: URL
    public var isIncluded: Bool
    public var mediaInfo: MediaInfo?
    public var keyframeIndex: KeyframeIndex?
    public var keyframeIndexError: String?
    public var probeError: String?
    public var session: EditSession?
    public var playheadTime: CMTime
    public var recordedDate: Date?
    public var isMissing: Bool
    public var offlineSourceReference: ProjectFileReference?
    public var offlineExternalAudioReference: ProjectFileReference?
    public var offlineExternalSubtitleReference: ProjectFileReference?

    public init(
        id: UUID = UUID(),
        url: URL,
        isIncluded: Bool = true,
        mediaInfo: MediaInfo? = nil,
        keyframeIndex: KeyframeIndex? = nil,
        probeError: String? = nil,
        session: EditSession? = nil,
        playheadTime: CMTime = .zero,
        recordedDate: Date? = nil,
        isMissing: Bool = false,
        offlineSourceReference: ProjectFileReference? = nil,
        offlineExternalAudioReference: ProjectFileReference? = nil,
        offlineExternalSubtitleReference: ProjectFileReference? = nil
    ) {
        self.id = id
        self.url = url.standardizedFileURL
        self.isIncluded = isIncluded
        self.mediaInfo = mediaInfo
        self.keyframeIndex = keyframeIndex
        self.keyframeIndexError = nil
        self.probeError = probeError
        self.session = session
        self.playheadTime = playheadTime
        self.recordedDate = recordedDate
        self.isMissing = isMissing
        self.offlineSourceReference = offlineSourceReference
        self.offlineExternalAudioReference = offlineExternalAudioReference
        self.offlineExternalSubtitleReference = offlineExternalSubtitleReference
    }

    public var originalDuration: CMTime {
        if let info = mediaInfo, info.duration.isValidNumeric, info.duration > .zero {
            return info.duration
        }
        return session?.duration ?? .zero
    }

    public var effectiveDuration: CMTime {
        if let session {
            return session.keptDuration
        }
        return mediaInfo?.duration ?? .zero
    }

    public var isEdited: Bool {
        guard let session else { return false }
        return session.hasEdits
            || session.rotationDeltaDegrees != 0
            || session.hasCustomOrder
            || session.stripMetadata
            || session.selectedAudioStreamIndices != nil
            || session.externalAudioURL != nil
            || session.externalSubtitleURL != nil
    }

    public var hasTimeEdits: Bool {
        guard let session else { return false }
        return session.hasEdits || session.hasCustomOrder
    }

    /// Full-file rotation, remux and audio selection do not need video cut boundaries.
    public var requiresKeyframeIndex: Bool {
        guard !isAudioOnly, let session else { return false }
        return session.orderedSegments.contains {
            !$0.start.isApproximatelyEqual(to: session.sourceRange.start)
                || !$0.end.isApproximatelyEqual(to: session.sourceRange.end)
        }
    }

    public var hasVerifiedKeyframeIndex: Bool {
        guard let index = keyframeIndex, !index.isEmpty, index.isVerifiedForExport, index.isComplete else {
            return false
        }
        if let source = mediaInfo?.fileIdentity, let indexed = index.sourceFileIdentity {
            return source == indexed
        }
        return true
    }

    public var externalTrackURLs: [URL] {
        [session?.externalAudioURL, session?.externalSubtitleURL].compactMap { $0?.standardizedFileURL }
    }

    public var keptSegments: [VideoSegment] {
        if let session {
            return session.orderedSegments
        }
        guard let info = mediaInfo, info.duration.isValidNumeric, info.duration > .zero else {
            return []
        }
        return [VideoSegment(sourceRange: CMTimeRange(start: .zero, duration: info.duration))]
    }

    public var keptSegmentCount: Int {
        keptSegments.count
    }

    public var effectiveRotationDegrees: Int {
        let base = mediaInfo?.primaryVideo?.rotationDegrees ?? 0
        let delta = session?.rotationDeltaDegrees ?? 0
        return EditSession.normalizeRotation(base + delta)
    }

    public var displayDate: Date? {
        mediaInfo?.metadata.creationDate ?? recordedDate
    }

    public var isAudioOnly: Bool {
        if let info = mediaInfo {
            return info.isAudioOnly
        }
        return MediaInfo.supportedAudioExtensions.contains(url.pathExtension.lowercased())
    }

    public static func == (lhs: CompilationClip, rhs: CompilationClip) -> Bool {
        lhs.id == rhs.id
            && lhs.url == rhs.url
            && lhs.isIncluded == rhs.isIncluded
            && lhs.mediaInfo == rhs.mediaInfo
            && lhs.keyframeIndex == rhs.keyframeIndex
            && lhs.keyframeIndexError == rhs.keyframeIndexError
            && lhs.probeError == rhs.probeError
            && lhs.session == rhs.session
            && CMTimeCompare(lhs.playheadTime, rhs.playheadTime) == 0
            && lhs.recordedDate == rhs.recordedDate
            && lhs.isMissing == rhs.isMissing
            && lhs.offlineSourceReference == rhs.offlineSourceReference
            && lhs.offlineExternalAudioReference == rhs.offlineExternalAudioReference
            && lhs.offlineExternalSubtitleReference == rhs.offlineExternalSubtitleReference
    }
}

public struct CompilationCompatibilityIssue: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let clipID: UUID
    public let clipName: String
    public let shortBadge: String
    public let message: String
    public let isBlockingForStreamCopy: Bool

    public init(
        id: UUID = UUID(),
        clipID: UUID,
        clipName: String,
        shortBadge: String,
        message: String,
        isBlockingForStreamCopy: Bool
    ) {
        self.id = id
        self.clipID = clipID
        self.clipName = clipName
        self.shortBadge = shortBadge
        self.message = message
        self.isBlockingForStreamCopy = isBlockingForStreamCopy
    }
}

public struct CompilationExportPlan: Equatable, Sendable {
    public let clips: [CompilationClip]
    public let allInputURLs: [URL]
    public let inputIdentities: [URL: CacheFileIdentity]
    public let outputURL: URL
    public let containerExtension: String
    public let exportMode: CompilationExportMode
    public let chapterMode: CompilationChapterMode
    public let normalization: CompilationNormalizationSettings
    public let resolvedTargetWidth: Int?
    public let resolvedTargetHeight: Int?
    public let resolvedTargetFPS: Double?
    public let totalDuration: CMTime
    public let totalSegmentCount: Int
    public let estimatedOutputBytes: Int64?
    public let issues: [CompilationCompatibilityIssue]
    public let generalBlockingIssues: [String]

    public init(
        clips: [CompilationClip],
        allInputURLs: [URL],
        outputURL: URL,
        containerExtension: String,
        exportMode: CompilationExportMode,
        chapterMode: CompilationChapterMode,
        normalization: CompilationNormalizationSettings,
        resolvedTargetWidth: Int?,
        resolvedTargetHeight: Int?,
        resolvedTargetFPS: Double?,
        totalDuration: CMTime,
        totalSegmentCount: Int,
        estimatedOutputBytes: Int64?,
        issues: [CompilationCompatibilityIssue],
        generalBlockingIssues: [String],
        inputIdentities: [URL: CacheFileIdentity] = [:]
    ) {
        self.clips = clips
        self.allInputURLs = allInputURLs
        self.inputIdentities = inputIdentities
        self.outputURL = outputURL
        self.containerExtension = containerExtension
        self.exportMode = exportMode
        self.chapterMode = chapterMode
        self.normalization = normalization
        self.resolvedTargetWidth = resolvedTargetWidth
        self.resolvedTargetHeight = resolvedTargetHeight
        self.resolvedTargetFPS = resolvedTargetFPS
        self.totalDuration = totalDuration
        self.totalSegmentCount = totalSegmentCount
        self.estimatedOutputBytes = estimatedOutputBytes
        self.issues = issues
        self.generalBlockingIssues = generalBlockingIssues
    }

    public var blockingStreamCopyIssues: [CompilationCompatibilityIssue] {
        issues.filter(\.isBlockingForStreamCopy)
    }

    public var warnings: [CompilationCompatibilityIssue] {
        issues.filter { !$0.isBlockingForStreamCopy }
    }

    public var incompatibleClipIDs: Set<UUID> {
        Set(blockingStreamCopyIssues.map(\.clipID))
    }

    public var canExportStreamCopy: Bool {
        !clips.isEmpty && generalBlockingIssues.isEmpty && blockingStreamCopyIssues.isEmpty
    }

    public var canExport: Bool {
        guard !clips.isEmpty && generalBlockingIssues.isEmpty else { return false }
        switch exportMode {
        case .streamCopy:
            return blockingStreamCopyIssues.isEmpty
        case .normalizeEncode:
            return clips.allSatisfy { !$0.isMissing && $0.mediaInfo != nil && $0.probeError == nil && $0.keptSegmentCount > 0 && !$0.isAudioOnly }
        }
    }
}
