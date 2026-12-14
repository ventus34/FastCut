import CoreMedia
import Foundation

public struct EditSession: Equatable, Sendable {
    public let sourceURL: URL
    public let sourceRange: CMTimeRange
    public var segments: [VideoSegment]
    public var segmentOrder: [UUID]? = nil
    public var markA: CMTime?
    public var markB: CMTime?
    /// `nil` means include all audio streams; non-nil explicitly selects specific stream indices.
    public var selectedAudioStreamIndices: Set<Int>?
    public var includeCompatibleSubtitles: Bool = true
    public var rotationDeltaDegrees: Int = 0
    public var stripMetadata: Bool = false
    public var externalAudioURL: URL? = nil
    public var replaceSourceAudioWithExternal: Bool = false
    public var externalSubtitleURL: URL? = nil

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
        self.segmentOrder = nil
        self.markA = nil
        self.markB = nil
        self.selectedAudioStreamIndices = nil
        self.includeCompatibleSubtitles = true
        self.rotationDeltaDegrees = 0
        self.stripMetadata = false
        self.externalAudioURL = nil
        self.replaceSourceAudioWithExternal = false
        self.externalSubtitleURL = nil
    }

    public var duration: CMTime {
        sourceRange.duration
    }

    public var orderedSegments: [VideoSegment] {
        guard let segmentOrder, !segmentOrder.isEmpty else {
            return segments
        }
        let byId = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0) })
        var seen = Set<UUID>()
        var result: [VideoSegment] = []
        result.reserveCapacity(segments.count)
        for id in segmentOrder {
            if let seg = byId[id], seen.insert(id).inserted {
                result.append(seg)
            }
        }
        for seg in segments where !seen.contains(seg.id) {
            result.append(seg)
        }
        return result
    }

    public var hasCustomOrder: Bool {
        guard segmentOrder != nil, segments.count > 1 else { return false }
        let orderedIds = orderedSegments.map(\.id)
        let chronoIds = segments.map(\.id)
        return orderedIds != chronoIds
    }

    func withSourceDuration(_ duration: CMTime) -> EditSession {
        guard duration.isValidNumeric, duration > .zero, duration != sourceRange.duration else { return self }
        var updated = EditSession(sourceURL: sourceURL, duration: duration, startTime: sourceRange.start)
        if hasEdits {
            updated.segments = Self.normalize(segments, within: updated.sourceRange, mergeAdjacent: false)
        }
        updated.segmentOrder = segmentOrder
        updated.reconcileSegmentOrder()
        updated.markA = markA?.clamped(to: updated.sourceRange)
        updated.markB = markB?.clamped(to: updated.sourceRange)
        updated.selectedAudioStreamIndices = selectedAudioStreamIndices
        updated.includeCompatibleSubtitles = includeCompatibleSubtitles
        updated.rotationDeltaDegrees = rotationDeltaDegrees
        updated.stripMetadata = stripMetadata
        updated.externalAudioURL = externalAudioURL
        updated.replaceSourceAudioWithExternal = replaceSourceAudioWithExternal
        updated.externalSubtitleURL = externalSubtitleURL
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
        if hasCustomOrder { return true }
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
        reconcileSegmentOrder()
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
        var idReplacements: [UUID: [UUID]] = [:]

        for segment in segments {
            let intersection = CMTimeRangeGetIntersection(segment.sourceRange, otherRange: clampedCut)
            if !intersection.isValid || intersection.duration <= .zero {
                updated.append(segment)
                continue
            }

            changed = true
            let hasLeft = CMTimeCompare(segment.start, intersection.start) < 0
            let hasRight = CMTimeCompare(intersection.end, segment.end) < 0
            let leftRange = hasLeft ? CMTimeRange(start: segment.start, end: intersection.start) : .zero
            let rightRange = hasRight ? CMTimeRange(start: intersection.end, end: segment.end) : .zero
            let validLeft = hasLeft && leftRange.duration > .zero
            let validRight = hasRight && rightRange.duration > .zero

            if validLeft && !validRight {
                updated.append(VideoSegment(id: segment.id, sourceRange: leftRange, label: segment.label))
            } else if !validLeft && validRight {
                updated.append(VideoSegment(id: segment.id, sourceRange: rightRange, label: segment.label))
            } else if validLeft && validRight {
                let left = VideoSegment(sourceRange: leftRange, label: segment.label)
                let right = VideoSegment(sourceRange: rightRange, label: segment.label)
                updated.append(left)
                updated.append(right)
                idReplacements[segment.id] = [left.id, right.id]
            } else {
                idReplacements[segment.id] = []
            }
        }

        guard changed else { return false }
        segments = Self.normalize(updated, within: sourceRange, mergeAdjacent: false)
        if let order = segmentOrder, !idReplacements.isEmpty {
            segmentOrder = order.flatMap { idReplacements[$0] ?? [$0] }
        }
        reconcileSegmentOrder()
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
                updated.append(VideoSegment(id: segment.id, sourceRange: intersection, label: segment.label))
            }
        }

        let normalized = Self.normalize(updated, within: sourceRange, mergeAdjacent: false)
        let same = normalized.count == segments.count && zip(normalized, segments).allSatisfy {
            CMTimeRangeEqual($0.sourceRange, $1.sourceRange)
        }
        guard !same else {
            clearSelection()
            return false
        }

        segments = normalized
        reconcileSegmentOrder()
        clearSelection()
        return true
    }

    @discardableResult
    public mutating func trimStart(to time: CMTime) -> Bool {
        guard time.isValidNumeric else { return false }
        let clamped = time.clamped(to: sourceRange)
        guard CMTimeCompare(clamped, sourceRange.start) > 0 else { return false }
        return removeRange(CMTimeRange(start: sourceRange.start, end: clamped))
    }

    @discardableResult
    public mutating func trimEnd(to time: CMTime) -> Bool {
        guard time.isValidNumeric else { return false }
        let clamped = time.clamped(to: sourceRange)
        guard CMTimeCompare(clamped, sourceRange.end) < 0 else { return false }
        return removeRange(CMTimeRange(start: clamped, end: sourceRange.end))
    }

    @discardableResult
    public mutating func split(at time: CMTime) -> Bool {
        guard time.isValidNumeric else { return false }
        let clamped = time.clamped(to: sourceRange)
        let minPart = CMTime(value: 1, timescale: 100) // 10 ms minimum part

        var updated: [VideoSegment] = []
        var splitReplacement: (oldID: UUID, leftID: UUID, rightID: UUID)?

        for segment in segments {
            if CMTimeCompare(clamped, CMTimeAdd(segment.start, minPart)) > 0
                && CMTimeCompare(clamped, CMTimeSubtract(segment.end, minPart)) < 0 {
                let left = VideoSegment(
                    sourceRange: CMTimeRange(start: segment.start, end: clamped),
                    label: segment.label
                )
                let right = VideoSegment(
                    sourceRange: CMTimeRange(start: clamped, end: segment.end),
                    label: segment.label
                )
                updated.append(left)
                updated.append(right)
                splitReplacement = (segment.id, left.id, right.id)
            } else {
                updated.append(segment)
            }
        }

        guard let rep = splitReplacement else { return false }
        segments = updated
        if var order = segmentOrder, let idx = order.firstIndex(of: rep.oldID) {
            order.replaceSubrange(idx...idx, with: [rep.leftID, rep.rightID])
            segmentOrder = order
        }
        return true
    }

    @discardableResult
    public mutating func applySplits(at boundaries: [(time: CMTime, label: String?)]) -> Bool {
        guard !segments.isEmpty else { return false }
        let sorted = boundaries
            .filter { $0.time.isValidNumeric }
            .sorted { CMTimeCompare($0.time, $1.time) < 0 }

        let prevSegments = segments
        for entry in sorted {
            _ = split(at: entry.time)
        }

        let labeledBoundaries = sorted.filter { $0.label?.isEmpty == false }
        if !labeledBoundaries.isEmpty {
            let tolerance = CMTime(value: 50, timescale: 1000)
            for idx in segments.indices {
                if let match = labeledBoundaries.first(where: { $0.time.isApproximatelyEqual(to: segments[idx].start, tolerance: tolerance) }) {
                    segments[idx].label = match.label
                }
            }
        }

        return segments != prevSegments
    }

    @discardableResult
    public mutating func toggleSegment(at time: CMTime) -> Bool {
        guard time.isValidNumeric else { return false }
        let clamped = time.clamped(to: sourceRange)
        if let kept = segmentContaining(clamped) {
            return removeSegment(id: kept.id)
        }
        for gap in removedRanges {
            if CMTimeCompare(clamped, gap.start) >= 0 && CMTimeCompare(clamped, gap.end) <= 0 {
                let restored = VideoSegment(sourceRange: gap)
                segments = Self.normalize(segments + [restored], within: sourceRange, mergeAdjacent: false)
                reconcileSegmentOrder()
                return true
            }
        }
        return false
    }

    @discardableResult
    public mutating func removeSegment(id: UUID) -> Bool {
        let countBefore = segments.count
        segments.removeAll { $0.id == id }
        guard segments.count != countBefore else { return false }
        reconcileSegmentOrder()
        return true
    }

    @discardableResult
    public mutating func setSegmentLabel(_ label: String?, for id: UUID) -> Bool {
        guard let idx = segments.firstIndex(where: { $0.id == id }) else { return false }
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
        guard segments[idx].label != normalized else { return false }
        segments[idx].label = normalized
        return true
    }

    @discardableResult
    public mutating func updateSegmentRange(id: UUID, start: CMTime, end: CMTime) -> Bool {
        guard let idx = segments.firstIndex(where: { $0.id == id }),
              start.isValidNumeric, end.isValidNumeric else { return false }

        let minDuration = CMTime(value: 20, timescale: 1000)
        let lowerBound = idx > 0 ? segments[idx - 1].end : sourceRange.start
        let upperBound = idx + 1 < segments.count ? segments[idx + 1].start : sourceRange.end

        let clampedStart = min(max(start, lowerBound), CMTimeSubtract(upperBound, minDuration))
        let clampedEnd = max(min(end, upperBound), CMTimeAdd(clampedStart, minDuration))
        guard CMTimeCompare(clampedEnd, clampedStart) > 0 else { return false }

        let newRange = CMTimeRange(start: clampedStart, end: clampedEnd)
        guard !CMTimeRangeEqual(newRange, segments[idx].sourceRange) else { return false }
        segments[idx] = VideoSegment(id: segments[idx].id, sourceRange: newRange, label: segments[idx].label)
        return true
    }

    @discardableResult
    public mutating func moveSegmentOrder(id: UUID, by delta: Int) -> Bool {
        guard segments.count > 1 else { return false }
        var order = orderedSegments.map(\.id)
        guard let idx = order.firstIndex(of: id) else { return false }
        let target = idx + delta
        guard target >= 0, target < order.count, target != idx else { return false }
        order.swapAt(idx, target)
        segmentOrder = order
        return true
    }

    public mutating func reorderSegments(ids: [UUID]) {
        let validIds = Set(segments.map(\.id))
        var filtered = ids.filter { validIds.contains($0) }
        for seg in segments where !filtered.contains(seg.id) {
            filtered.append(seg.id)
        }
        segmentOrder = filtered
    }

    public mutating func applyImportedCutList(_ result: CutListImportResult) {
        segments = result.segments
        segmentOrder = result.segmentOrder
        reconcileSegmentOrder()
        clearSelection()
    }

    @discardableResult
    public mutating func invertSelection() -> Bool {
        let gaps = removedRanges
        guard !gaps.isEmpty || !segments.isEmpty else { return false }
        segments = gaps.map { VideoSegment(sourceRange: $0) }
        segmentOrder = nil
        clearSelection()
        return true
    }

    public mutating func rotateClockwise() {
        rotationDeltaDegrees = Self.normalizeRotation(rotationDeltaDegrees - 90)
    }

    public mutating func rotateCounterClockwise() {
        rotationDeltaDegrees = Self.normalizeRotation(rotationDeltaDegrees + 90)
    }

    public static func normalizeRotation(_ degrees: Int) -> Int {
        let mod = ((degrees % 360) + 360) % 360
        switch mod {
        case 90: return 90
        case 180: return 180
        case 270: return -90
        default: return 0
        }
    }

    @discardableResult
    public mutating func resetEdits() -> Bool {
        guard hasEdits || markA != nil || markB != nil || segments.contains(where: { $0.label != nil }) else {
            return false
        }
        if sourceRange.duration > .zero {
            segments = [VideoSegment(sourceRange: sourceRange)]
        } else {
            segments = []
        }
        segmentOrder = nil
        clearSelection()
        return true
    }

    private mutating func reconcileSegmentOrder() {
        guard let order = segmentOrder else { return }
        let existing = Set(segments.map(\.id))
        var filtered = order.filter { existing.contains($0) }
        for seg in segments where !filtered.contains(seg.id) {
            filtered.append(seg.id)
        }
        let chrono = segments.map(\.id)
        segmentOrder = (filtered == chrono) ? nil : filtered
    }

    public static func normalize(
        _ input: [VideoSegment],
        within bounds: CMTimeRange,
        mergeAdjacent: Bool = true
    ) -> [VideoSegment] {
        guard bounds.isValid, bounds.duration > .zero else { return [] }

        let clampedAndFiltered: [VideoSegment] = input.compactMap { segment in
            let clamped = CMTimeRangeGetIntersection(segment.sourceRange, otherRange: bounds)
            guard clamped.isValid, clamped.duration > .zero else { return nil }
            return VideoSegment(id: segment.id, sourceRange: clamped, label: segment.label)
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
            let cmp = CMTimeCompare(segment.start, last.end)
            let shouldMerge = mergeAdjacent ? (cmp <= 0) : (cmp < 0)
            if shouldMerge {
                let newEnd = CMTimeCompare(segment.end, last.end) > 0 ? segment.end : last.end
                merged[merged.count - 1] = VideoSegment(
                    id: last.id,
                    sourceRange: CMTimeRange(start: last.start, end: newEnd),
                    label: last.label ?? segment.label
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
        for segment in orderedSegments {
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
        let ordered = orderedSegments
        for (index, segment) in ordered.enumerated() {
            let cmp = CMTimeCompare(remaining, segment.duration)
            if cmp < 0 || (cmp == 0 && index == ordered.count - 1) {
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
            && lhs.segmentOrder == rhs.segmentOrder
            && lhs.markA == rhs.markA
            && lhs.markB == rhs.markB
            && lhs.selectedAudioStreamIndices == rhs.selectedAudioStreamIndices
            && lhs.includeCompatibleSubtitles == rhs.includeCompatibleSubtitles
            && lhs.rotationDeltaDegrees == rhs.rotationDeltaDegrees
            && lhs.stripMetadata == rhs.stripMetadata
            && lhs.externalAudioURL == rhs.externalAudioURL
            && lhs.replaceSourceAudioWithExternal == rhs.replaceSourceAudioWithExternal
            && lhs.externalSubtitleURL == rhs.externalSubtitleURL
    }
}
