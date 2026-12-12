import CoreMedia
import Foundation

public struct EditSession: Equatable, Sendable {
    public let sourceURL: URL
    public let sourceRange: CMTimeRange
    public var segments: [VideoSegment]
    public var markA: CMTime?
    public var markB: CMTime?
    /// `nil` means include all audio streams; non-nil explicitly selects specific stream indices.
    public var selectedAudioStreamIndices: Set<Int>?
    public var includeCompatibleSubtitles: Bool = true

    public init(sourceURL: URL, duration: CMTime, startTime: CMTime = .zero) {
        self.sourceURL = sourceURL
        let validStart = startTime.isValidNumeric ? startTime : .zero
        let validDuration = duration.isValidNumeric && duration > .zero ? duration : .zero
        let fullRange = CMTimeRange(start: validStart, duration: validDuration)
        self.sourceRange = fullRange
        if validDuration > .zero {
            self.segments = [VideoSegment(sourceRange: fullRange)]
        } else {
            self.segments = []
        }
        self.markA = nil
        self.markB = nil
        self.selectedAudioStreamIndices = nil
        self.includeCompatibleSubtitles = true
    }

    public var duration: CMTime {
        sourceRange.duration
    }

    func withSourceDuration(_ duration: CMTime) -> EditSession {
        guard duration.isValidNumeric, duration > .zero, duration != sourceRange.duration else { return self }
        var updated = EditSession(sourceURL: sourceURL, duration: duration, startTime: sourceRange.start)
        if hasEdits {
            updated.segments = Self.normalize(segments, within: updated.sourceRange)
        }
        updated.markA = markA?.clamped(to: updated.sourceRange)
        updated.markB = markB?.clamped(to: updated.sourceRange)
        updated.selectedAudioStreamIndices = selectedAudioStreamIndices
        updated.includeCompatibleSubtitles = includeCompatibleSubtitles
        return updated
    }

    public var selection: CMTimeRange? {
        guard let a = markA, let b = markB, a.isValidNumeric, b.isValidNumeric else {
            return nil
        }
        let clampedA = a.clamped(to: sourceRange)
        let clampedB = b.clamped(to: sourceRange)
        let cmp = CMTimeCompare(clampedA, clampedB)
        if cmp == 0 {
            return nil
        }
        let start = cmp < 0 ? clampedA : clampedB
        let end = cmp < 0 ? clampedB : clampedA
        return CMTimeRange(start: start, end: end)
    }

    public var keptDuration: CMTime {
        segments.reduce(.zero) { acc, segment in
            CMTimeAdd(acc, segment.duration)
        }
    }

    public var removedDuration: CMTime {
        let diff = CMTimeSubtract(duration, keptDuration)
        return diff < .zero ? .zero : diff
    }

    public var removedRanges: [CMTimeRange] {
        guard sourceRange.duration > .zero else { return [] }
        var result: [CMTimeRange] = []
        var cursor = sourceRange.start

        for segment in segments {
            if CMTimeCompare(segment.start, cursor) > 0 {
                result.append(CMTimeRange(start: cursor, end: segment.start))
            }
            if CMTimeCompare(segment.end, cursor) > 0 {
                cursor = segment.end
            }
        }

        if CMTimeCompare(cursor, sourceRange.end) < 0 {
            result.append(CMTimeRange(start: cursor, end: sourceRange.end))
        }
        return result
    }

    public var hasEdits: Bool {
        guard segments.count == 1, let only = segments.first else {
            return !segments.isEmpty || sourceRange.duration > .zero
        }
        return !CMTimeRangeEqual(only.sourceRange, sourceRange)
    }

    public func isAudioStreamSelected(_ index: Int) -> Bool {
        guard let selectedAudioStreamIndices else { return true }
        return selectedAudioStreamIndices.contains(index)
    }

    public mutating func setMarkA(_ time: CMTime) {
        guard time.isValidNumeric else { return }
        markA = time.clamped(to: sourceRange)
    }

    public mutating func setMarkB(_ time: CMTime) {
        guard time.isValidNumeric else { return }
        markB = time.clamped(to: sourceRange)
    }

    public mutating func clearSelection() {
        markA = nil
        markB = nil
    }

    @discardableResult
    public mutating func keepSelection() -> Bool {
        guard let selection else { return false }
        let kept = hasEdits ? segments : []
        let updated = Self.normalize(kept + [VideoSegment(sourceRange: selection)], within: sourceRange)
        clearSelection()

        guard !updated.elementsEqual(segments, by: { CMTimeRangeEqual($0.sourceRange, $1.sourceRange) }) else {
            return false
        }
        segments = updated
        return true
    }

    @discardableResult
    public mutating func removeSelection() -> Bool {
        guard let selection else { return false }
        return removeRange(selection)
    }

    @discardableResult
    public mutating func removeRange(_ range: CMTimeRange) -> Bool {
        let clampedCut = CMTimeRangeGetIntersection(range, otherRange: sourceRange)
        guard clampedCut.isValid, clampedCut.duration > .zero else {
            return false
        }

        var updated: [VideoSegment] = []
        var changed = false

        for segment in segments {
            let intersection = CMTimeRangeGetIntersection(segment.sourceRange, otherRange: clampedCut)
            if !intersection.isValid || intersection.duration <= .zero {
                updated.append(segment)
                continue
            }

            changed = true
            if CMTimeCompare(segment.start, intersection.start) < 0 {
                let leftRange = CMTimeRange(start: segment.start, end: intersection.start)
                if leftRange.duration > .zero {
                    updated.append(VideoSegment(sourceRange: leftRange))
                }
            }
            if CMTimeCompare(intersection.end, segment.end) < 0 {
                let rightRange = CMTimeRange(start: intersection.end, end: segment.end)
                if rightRange.duration > .zero {
                    updated.append(VideoSegment(sourceRange: rightRange))
                }
            }
        }

        guard changed else { return false }
        segments = Self.normalize(updated, within: sourceRange)
        clearSelection()
        return true
    }

    @discardableResult
    public mutating func keepOnlySelection() -> Bool {
        guard let selection else { return false }
        return keepOnlyRange(selection)
    }

    @discardableResult
    public mutating func keepOnlyRange(_ range: CMTimeRange) -> Bool {
        let clampedKeep = CMTimeRangeGetIntersection(range, otherRange: sourceRange)
        guard clampedKeep.isValid, clampedKeep.duration > .zero else {
            return false
        }

        var updated: [VideoSegment] = []
        for segment in segments {
            let intersection = CMTimeRangeGetIntersection(segment.sourceRange, otherRange: clampedKeep)
            if intersection.isValid, intersection.duration > .zero {
                updated.append(VideoSegment(sourceRange: intersection))
            }
        }

        let normalized = Self.normalize(updated, within: sourceRange)
        let same = normalized.count == segments.count && zip(normalized, segments).allSatisfy {
            CMTimeRangeEqual($0.sourceRange, $1.sourceRange)
        }
        guard !same else {
            clearSelection()
            return false
        }

        segments = normalized
        clearSelection()
        return true
    }

    @discardableResult
    public mutating func resetEdits() -> Bool {
        guard hasEdits || markA != nil || markB != nil else { return false }
        if sourceRange.duration > .zero {
            segments = [VideoSegment(sourceRange: sourceRange)]
        } else {
            segments = []
        }
        clearSelection()
        return true
    }

    public static func normalize(_ input: [VideoSegment], within bounds: CMTimeRange) -> [VideoSegment] {
        guard bounds.isValid, bounds.duration > .zero else { return [] }

        let clampedAndFiltered: [VideoSegment] = input.compactMap { segment in
            let clamped = CMTimeRangeGetIntersection(segment.sourceRange, otherRange: bounds)
            guard clamped.isValid, clamped.duration > .zero else { return nil }
            return VideoSegment(id: segment.id, sourceRange: clamped)
        }

        let sorted = clampedAndFiltered.sorted { lhs, rhs in
            let startCmp = CMTimeCompare(lhs.start, rhs.start)
            if startCmp != 0 {
                return startCmp < 0
            }
            return CMTimeCompare(lhs.end, rhs.end) < 0
        }

        var merged: [VideoSegment] = []
        for segment in sorted {
            guard let last = merged.last else {
                merged.append(segment)
                continue
            }
            if CMTimeCompare(segment.start, last.end) <= 0 {
                let newEnd = CMTimeCompare(segment.end, last.end) > 0 ? segment.end : last.end
                merged[merged.count - 1] = VideoSegment(
                    id: last.id,
                    sourceRange: CMTimeRange(start: last.start, end: newEnd)
                )
            } else {
                merged.append(segment)
            }
        }

        return merged
    }

    public func isKept(_ sourceTime: CMTime) -> Bool {
        guard sourceTime.isValidNumeric else { return false }
        return segments.contains { segment in
            CMTimeCompare(sourceTime, segment.start) >= 0 && CMTimeCompare(sourceTime, segment.end) < 0
        }
    }

    public func segmentContaining(_ sourceTime: CMTime) -> VideoSegment? {
        guard sourceTime.isValidNumeric else { return nil }
        return segments.first { segment in
            CMTimeCompare(sourceTime, segment.start) >= 0 && CMTimeCompare(sourceTime, segment.end) < 0
        }
    }

    public func nextKeptRange(atOrAfter sourceTime: CMTime) -> CMTimeRange? {
        guard sourceTime.isValidNumeric else { return nil }
        for segment in segments {
            if CMTimeCompare(sourceTime, segment.end) < 0 {
                let start = CMTimeCompare(sourceTime, segment.start) > 0 ? sourceTime : segment.start
                return CMTimeRange(start: start, end: segment.end)
            }
        }
        return nil
    }

    public func outputTime(forSourceTime sourceTime: CMTime) -> CMTime? {
        guard sourceTime.isValidNumeric else { return nil }
        var accumulated = CMTime.zero
        for segment in segments {
            if CMTimeCompare(sourceTime, segment.start) >= 0 && CMTimeCompare(sourceTime, segment.end) <= 0 {
                let offset = CMTimeSubtract(sourceTime, segment.start)
                return CMTimeAdd(accumulated, offset)
            }
            accumulated = CMTimeAdd(accumulated, segment.duration)
        }
        return nil
    }

    public func sourceTime(forOutputTime outputTime: CMTime) -> CMTime? {
        guard outputTime.isValidNumeric, outputTime >= .zero else { return nil }
        var remaining = outputTime
        for (index, segment) in segments.enumerated() {
            let cmp = CMTimeCompare(remaining, segment.duration)
            if cmp < 0 || (cmp == 0 && index == segments.count - 1) {
                return CMTimeAdd(segment.start, remaining)
            }
            remaining = CMTimeSubtract(remaining, segment.duration)
        }
        return nil
    }

    public static func == (lhs: EditSession, rhs: EditSession) -> Bool {
        lhs.sourceURL == rhs.sourceURL
            && CMTimeRangeEqual(lhs.sourceRange, rhs.sourceRange)
            && lhs.segments == rhs.segments
            && lhs.markA == rhs.markA
            && lhs.markB == rhs.markB
            && lhs.selectedAudioStreamIndices == rhs.selectedAudioStreamIndices
            && lhs.includeCompatibleSubtitles == rhs.includeCompatibleSubtitles
    }
}
