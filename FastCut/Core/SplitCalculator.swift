import CoreMedia
import Foundation

public struct SplitCalculator: Sendable {
    public static func splitByChapters(
        _ chapters: [ChapterInfo],
        sourceRange: CMTimeRange
    ) -> [(time: CMTime, label: String?)] {
        guard !chapters.isEmpty else { return [] }
        let minEdge = CMTime(value: 50, timescale: 1000)
        var result: [(time: CMTime, label: String?)] = []
        for chapter in chapters {
            let clamped = chapter.start.clamped(to: sourceRange)
            if CMTimeCompare(clamped, CMTimeAdd(sourceRange.start, minEdge)) >= 0
                && CMTimeCompare(clamped, CMTimeSubtract(sourceRange.end, minEdge)) <= 0 {
                result.append((time: clamped, label: chapter.title))
            } else if clamped.isApproximatelyEqual(to: sourceRange.start, tolerance: minEdge) {
                result.append((time: sourceRange.start, label: chapter.title))
            }
        }
        return result
    }

    public static func splitByDuration(
        sourceRange: CMTimeRange,
        chunkSeconds: Double,
        keyframeIndex: KeyframeIndex?
    ) -> [CMTime] {
        guard sourceRange.duration.isValidNumeric,
              chunkSeconds >= 0.5,
              sourceRange.duration.seconds > chunkSeconds else {
            return []
        }

        let totalSec = sourceRange.duration.seconds
        var boundaries: [CMTime] = []
        var offset = chunkSeconds
        while offset < totalSec - 0.25 {
            let rawTime = CMTimeAdd(
                sourceRange.start,
                CMTime(seconds: offset, preferredTimescale: 60_000)
            )
            let resolved = snapBoundary(rawTime, sourceRange: sourceRange, keyframeIndex: keyframeIndex, preferAtOrBefore: false)
            if let resolved, !isDuplicateOrEdge(resolved, existing: boundaries, sourceRange: sourceRange) {
                boundaries.append(resolved)
            }
            offset += chunkSeconds
        }
        return boundaries
    }

    public static func splitByTargetSize(
        sourceRange: CMTimeRange,
        fileSize: Int64,
        targetBytes: Int64,
        keyframeIndex: KeyframeIndex?
    ) -> [CMTime] {
        guard fileSize > 0, targetBytes > 0, fileSize > targetBytes,
              sourceRange.duration.isValidNumeric, sourceRange.duration.seconds > 1.0 else {
            return []
        }

        // Conservative 0.94 factor accounts for container header & VBR bitrate variance.
        let safeTarget = Double(targetBytes) * 0.94
        let fractionPerChunk = min(0.95, max(0.02, safeTarget / Double(fileSize)))
        let estimatedChunkSeconds = sourceRange.duration.seconds * fractionPerChunk
        guard estimatedChunkSeconds >= 0.5 else { return [] }

        var boundaries: [CMTime] = []
        var offset = estimatedChunkSeconds
        let totalSec = sourceRange.duration.seconds
        while offset < totalSec - 0.25 {
            let rawTime = CMTimeAdd(
                sourceRange.start,
                CMTime(seconds: offset, preferredTimescale: 60_000)
            )
            let resolved = snapBoundary(rawTime, sourceRange: sourceRange, keyframeIndex: keyframeIndex, preferAtOrBefore: true)
            if let resolved, !isDuplicateOrEdge(resolved, existing: boundaries, sourceRange: sourceRange) {
                boundaries.append(resolved)
                let actualOffset = CMTimeSubtract(resolved, sourceRange.start).seconds
                offset = max(actualOffset + estimatedChunkSeconds, offset + estimatedChunkSeconds)
            } else {
                offset += estimatedChunkSeconds
            }
        }
        return boundaries
    }

    private static func snapBoundary(
        _ time: CMTime,
        sourceRange: CMTimeRange,
        keyframeIndex: KeyframeIndex?,
        preferAtOrBefore: Bool
    ) -> CMTime? {
        guard let keyframeIndex, !keyframeIndex.isEmpty else {
            return time.clamped(to: sourceRange)
        }
        if preferAtOrBefore {
            if let before = keyframeIndex.nearestAtOrBefore(time, closedGOPOnly: false) {
                return before.pts.clamped(to: sourceRange)
            }
        }
        if let after = keyframeIndex.nearestAtOrAfter(time, closedGOPOnly: false) {
            return after.pts.clamped(to: sourceRange)
        }
        if let before = keyframeIndex.nearestAtOrBefore(time, closedGOPOnly: false) {
            return before.pts.clamped(to: sourceRange)
        }
        return time.clamped(to: sourceRange)
    }

    private static func isDuplicateOrEdge(
        _ time: CMTime,
        existing: [CMTime],
        sourceRange: CMTimeRange
    ) -> Bool {
        let minEdge = CMTime(value: 100, timescale: 1000)
        if CMTimeCompare(time, CMTimeAdd(sourceRange.start, minEdge)) <= 0 { return true }
        if CMTimeCompare(time, CMTimeSubtract(sourceRange.end, minEdge)) >= 0 { return true }
        return existing.contains { $0.isApproximatelyEqual(to: time, tolerance: minEdge) }
    }
}
