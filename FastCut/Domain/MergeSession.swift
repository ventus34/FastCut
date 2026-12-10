import CoreMedia
import Foundation

public struct MergeClip: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let url: URL
    public let mediaInfo: MediaInfo?
    public let probeError: String?

    public init(
        id: UUID = UUID(),
        url: URL,
        mediaInfo: MediaInfo? = nil,
        probeError: String? = nil
    ) {
        self.id = id
        self.url = url
        self.mediaInfo = mediaInfo
        self.probeError = probeError
    }
}

public struct MergeCompatibilityIssue: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let clipIndex: Int
    public let clipName: String
    public let message: String
    public let isBlocking: Bool

    public init(
        id: UUID = UUID(),
        clipIndex: Int,
        clipName: String,
        message: String,
        isBlocking: Bool
    ) {
        self.id = id
        self.clipIndex = clipIndex
        self.clipName = clipName
        self.message = message
        self.isBlocking = isBlocking
    }
}

public struct MergePlan: Equatable, Sendable {
    public let clips: [MergeClip]
    public let outputURL: URL
    public let containerExtension: String
    public let totalDuration: CMTime
    public let estimatedOutputBytes: Int64?
    public let issues: [MergeCompatibilityIssue]

    public init(
        clips: [MergeClip],
        outputURL: URL,
        containerExtension: String,
        totalDuration: CMTime,
        estimatedOutputBytes: Int64?,
        issues: [MergeCompatibilityIssue]
    ) {
        self.clips = clips
        self.outputURL = outputURL
        self.containerExtension = containerExtension
        self.totalDuration = totalDuration
        self.estimatedOutputBytes = estimatedOutputBytes
        self.issues = issues
    }

    public var blockingIssues: [MergeCompatibilityIssue] {
        issues.filter(\.isBlocking)
    }

    public var warnings: [MergeCompatibilityIssue] {
        issues.filter { !$0.isBlocking }
    }

    public var canMerge: Bool {
        clips.count >= 2 && blockingIssues.isEmpty
    }
}
