import CoreMedia
import Foundation

public struct VideoSegment: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let sourceRange: CMTimeRange
    public var label: String?

    public init(id: UUID = UUID(), sourceRange: CMTimeRange, label: String? = nil) {
        self.id = id
        self.sourceRange = sourceRange
        self.label = label
    }

    public var start: CMTime {
        sourceRange.start
    }

    public var end: CMTime {
        sourceRange.end
    }

    public var duration: CMTime {
        sourceRange.duration
    }

    public static func == (lhs: VideoSegment, rhs: VideoSegment) -> Bool {
        lhs.id == rhs.id && lhs.label == rhs.label && CMTimeRangeEqual(lhs.sourceRange, rhs.sourceRange)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(label)
        hasher.combine(sourceRange.start.value)
        hasher.combine(sourceRange.start.timescale)
        hasher.combine(sourceRange.duration.value)
        hasher.combine(sourceRange.duration.timescale)
    }
}
