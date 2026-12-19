import CoreMedia
import Foundation

public enum AccessPointSafety: String, Equatable, Hashable, Sendable {
    case verifiedClosedGOP
    case openGOPWithLeadingFrames
    case discardable
}

public struct AccessPoint: Equatable, Hashable, Sendable {
    public let pts: CMTime
    public let dts: CMTime?
    public let flags: String
    public let safety: AccessPointSafety
    let openGOPEndBoundary: CMTime?

    public var isRandomAccess: Bool { safety != .discardable }
    public var isClosedGOP: Bool { safety == .verifiedClosedGOP }

    public init(
        pts: CMTime,
        dts: CMTime? = nil,
        flags: String = "K_",
        safety: AccessPointSafety = .verifiedClosedGOP,
        openGOPEndBoundary: CMTime? = nil
    ) {
        self.pts = pts
        self.dts = dts
        self.flags = flags
        self.safety = safety
        self.openGOPEndBoundary = openGOPEndBoundary
    }

    public init(pts: CMTime, dts: CMTime? = nil, flags: String = "K_", isRandomAccess: Bool) {
        self.init(pts: pts, dts: dts, flags: flags, safety: isRandomAccess ? .verifiedClosedGOP : .discardable)
    }

    public static func == (lhs: AccessPoint, rhs: AccessPoint) -> Bool {
        CMTimeCompare(lhs.pts, rhs.pts) == 0
            && lhs.flags == rhs.flags
            && lhs.safety == rhs.safety
            && lhs.openGOPEndBoundary == rhs.openGOPEndBoundary
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(pts.value)
        hasher.combine(pts.timescale)
        hasher.combine(flags)
        hasher.combine(safety)
    }
}

/// Incremental decode-order parser that tracks open-GOP leading frames while keeping
/// memory proportional only to keyframe count (never storing non-keyframe packets).
public final class KeyframeStreamParser: @unchecked Sendable {
    private struct AccessGroup {
        let point: AccessPoint
        let highestEarlierPTS: CMTime?
        var lowestPTS: CMTime
    }

    private let lock = NSLock()
    private let timeBase: Rational
    private let inputStart: CMTime
    private var groups: [AccessGroup] = []
    private var fallbackDiscardablePoints: [AccessPoint] = []
    private var highestPTS: CMTime?
    private var hasCompletePTS = true

    public init(timeBase: Rational, inputStart: CMTime = .zero) {
        self.timeBase = timeBase
        self.inputStart = inputStart
    }

    public func consumeLine(_ line: String) {
        guard timeBase.isValid else { return }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let columns = trimmed.split(separator: ",", omittingEmptySubsequences: false)
        guard columns.count >= 3 else { return }

        let ptsField = columns[0].trimmingCharacters(in: .whitespaces)
        let dtsField = columns[1].trimmingCharacters(in: .whitespaces)
        let flagsField = columns[2].trimmingCharacters(in: .whitespaces)

        let ptsTicks = Int64(ptsField)
        let dtsTicks = Int64(dtsField)
        let isKeyframe = flagsField.contains("K")
        let isDiscardable = flagsField.contains("D")

        lock.lock()
        defer { lock.unlock() }

        let highestEarlierPTS = highestPTS
        let pts = ptsTicks.map { CMTimeSubtract(timeBase.cmTime(forTicks: $0), inputStart) }
        if let pts, pts.isValidNumeric {
            highestPTS = max(highestPTS ?? pts, pts)
        } else {
            hasCompletePTS = false
        }

        // A discardable keyframe cannot start an access group, but its PTS still
        // constrains cuts around the group it belongs to.
        if !isKeyframe || isDiscardable {
            if let pts, pts.isValidNumeric, !groups.isEmpty {
                let last = groups.count - 1
                groups[last].lowestPTS = min(groups[last].lowestPTS, pts)
            }
        }
        guard isKeyframe else { return }

        guard let resolvedTicks = ptsTicks ?? dtsTicks else { return }
        let ptsTime = CMTimeSubtract(timeBase.cmTime(forTicks: resolvedTicks), inputStart)
        guard ptsTime.isValidNumeric else { return }
        let dtsTime = dtsTicks.map { CMTimeSubtract(timeBase.cmTime(forTicks: $0), inputStart) }

        if isDiscardable {
            fallbackDiscardablePoints.append(
                AccessPoint(pts: ptsTime, dts: dtsTime, flags: flagsField, safety: .discardable)
            )
        } else {
            groups.append(AccessGroup(
                point: AccessPoint(pts: ptsTime, dts: dtsTime, flags: flagsField),
                highestEarlierPTS: highestEarlierPTS,
                lowestPTS: ptsTime
            ))
        }
    }

    public func finish() -> KeyframeIndex {
        lock.lock()
        defer { lock.unlock() }
        guard !groups.isEmpty else {
            return KeyframeIndex(points: fallbackDiscardablePoints, timeBase: timeBase)
        }

        var lowestLaterPTS: CMTime?
        let points = groups.reversed().map { group in
            defer { lowestLaterPTS = min(lowestLaterPTS ?? group.lowestPTS, group.lowestPTS) }
            guard group.lowestPTS < group.point.pts else { return group.point }

            // End before the leading frames when the keyframe splits decode order and presentation order.
            let endIsSeparate = hasCompletePTS
                && (group.highestEarlierPTS.map { $0 < group.lowestPTS } ?? true)
                && (lowestLaterPTS.map { group.lowestPTS <= $0 } ?? true)
            return AccessPoint(
                pts: group.point.pts,
                dts: group.point.dts,
                flags: group.point.flags,
                safety: .openGOPWithLeadingFrames,
                openGOPEndBoundary: endIsSeparate ? group.lowestPTS : nil
            )
        }
        return KeyframeIndex(points: Array(points.reversed()), timeBase: timeBase)
    }
}

public struct KeyframeIndex: Equatable, Sendable {
    public let points: [AccessPoint]
    public let timeBase: Rational
    public let isComplete: Bool
    public let isVerifiedForExport: Bool
    public let sourceFileIdentity: CacheFileIdentity?
    private let endBoundaries: [CMTime]

    public init(
        points: [AccessPoint],
        timeBase: Rational,
        isComplete: Bool = true,
        isVerifiedForExport: Bool = true,
        sourceFileIdentity: CacheFileIdentity? = nil
    ) {
        let sorted = points.sorted { CMTimeCompare($0.pts, $1.pts) < 0 }
        var deduplicated: [AccessPoint] = []
        deduplicated.reserveCapacity(sorted.count)
        for point in sorted {
            if let last = deduplicated.last, CMTimeCompare(last.pts, point.pts) == 0 {
                continue
            }
            deduplicated.append(point)
        }
        self.points = deduplicated
        self.timeBase = timeBase
        self.isComplete = isComplete
        self.isVerifiedForExport = isVerifiedForExport
        self.sourceFileIdentity = sourceFileIdentity
        self.endBoundaries = deduplicated.compactMap { point in
            point.isClosedGOP ? point.pts : point.openGOPEndBoundary
        }.sorted()
    }

    public var isEmpty: Bool { points.isEmpty }

    public var hasOpenGOP: Bool {
        points.contains { $0.safety == .openGOPWithLeadingFrames }
    }

    /// Only the visible access points that are far enough apart to draw.
    /// Dense runs of points are skipped using their sorted timestamps.
    func pointsForDisplay(in range: CMTimeRange, minimumSpacing: CMTime) -> [AccessPoint] {
        guard !points.isEmpty, range.isValid, range.duration > .zero else { return [] }

        func firstIndex(atOrAfter time: CMTime, startingAt start: Int) -> Int {
            var low = start
            var high = points.count
            while low < high {
                let mid = low + (high - low) / 2
                if points[mid].pts < time { low = mid + 1 } else { high = mid }
            }
            return low
        }

        var index = firstIndex(atOrAfter: range.start, startingAt: 0)
        var visible: [AccessPoint] = []
        while index < points.count, points[index].pts <= range.end {
            let point = points[index]
            visible.append(point)
            let nextTime = CMTimeAdd(point.pts, minimumSpacing)
            index += 1
            if index < points.count, points[index].pts < nextTime {
                index = firstIndex(atOrAfter: nextTime, startingAt: index)
            }
        }
        return visible
    }

    public func accessPoint(near time: CMTime, tolerance: CMTime = .fastCutTolerance) -> AccessPoint? {
        guard let candidate = nearestAtOrBefore(time, tolerance: tolerance) else { return nil }
        return candidate.pts.isApproximatelyEqual(to: time, tolerance: tolerance) ? candidate : nil
    }

    public func previous(before time: CMTime, tolerance: CMTime = .fastCutTolerance) -> AccessPoint? {
        guard !points.isEmpty, time.isValidNumeric else { return nil }
        let threshold = CMTimeSubtract(time, tolerance)
        var low = 0
        var high = points.count
        while low < high {
            let mid = (low + high) / 2
            if CMTimeCompare(points[mid].pts, threshold) < 0 {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let idx = low - 1
        return idx >= 0 ? points[idx] : nil
    }

    public func next(after time: CMTime, tolerance: CMTime = .fastCutTolerance) -> AccessPoint? {
        guard !points.isEmpty, time.isValidNumeric else { return nil }
        let threshold = CMTimeAdd(time, tolerance)
        var low = 0
        var high = points.count
        while low < high {
            let mid = (low + high) / 2
            if CMTimeCompare(points[mid].pts, threshold) <= 0 {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low < points.count ? points[low] : nil
    }

    public func nearestAtOrBefore(
        _ time: CMTime,
        tolerance: CMTime = .fastCutTolerance,
        closedGOPOnly: Bool = false
    ) -> AccessPoint? {
        guard !points.isEmpty, time.isValidNumeric else { return nil }
        let threshold = CMTimeAdd(time, tolerance)
        var low = 0
        var high = points.count
        while low < high {
            let mid = (low + high) / 2
            if CMTimeCompare(points[mid].pts, threshold) <= 0 {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let idx = low - 1
        if closedGOPOnly, idx >= 0 {
            return points[...idx].last(where: \.isClosedGOP)
        }
        return idx >= 0 ? points[idx] : nil
    }

    public func nearestAtOrAfter(
        _ time: CMTime,
        tolerance: CMTime = .fastCutTolerance,
        closedGOPOnly: Bool = false
    ) -> AccessPoint? {
        guard !points.isEmpty, time.isValidNumeric else { return nil }
        let threshold = CMTimeSubtract(time, tolerance)
        var low = 0
        var high = points.count
        while low < high {
            let mid = (low + high) / 2
            if CMTimeCompare(points[mid].pts, threshold) < 0 {
                low = mid + 1
            } else {
                high = mid
            }
        }
        if closedGOPOnly {
            return points[low...].first(where: \.isClosedGOP)
        }
        return low < points.count ? points[low] : nil
    }

    func endBoundary(atOrAfter time: CMTime, tolerance: CMTime = .fastCutTolerance) -> CMTime? {
        let threshold = CMTimeSubtract(time, tolerance)
        var low = 0
        var high = endBoundaries.count
        while low < high {
            let mid = low + (high - low) / 2
            if endBoundaries[mid] < threshold {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low < endBoundaries.count ? endBoundaries[low] : nil
    }

    public func endBoundary(atOrBefore time: CMTime, tolerance: CMTime = .fastCutTolerance) -> CMTime? {
        guard !endBoundaries.isEmpty, time.isValidNumeric else { return nil }
        let threshold = CMTimeAdd(time, tolerance)
        var low = 0
        var high = endBoundaries.count
        while low < high {
            let mid = low + (high - low) / 2
            if endBoundaries[mid] <= threshold {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let idx = low - 1
        return idx >= 0 ? endBoundaries[idx] : nil
    }

    public static func parseCSV(_ csv: String, timeBase: Rational) -> KeyframeIndex {
        let parser = KeyframeStreamParser(timeBase: timeBase)
        csv.enumerateLines { line, _ in
            parser.consumeLine(line)
        }
        return parser.finish()
    }

    public static func build(
        for url: URL,
        mediaInfo: MediaInfo,
        runner: ProcessRunner = ProcessRunner(),
        ffprobeURL: URL? = nil
    ) async throws -> KeyframeIndex {
        guard let binary = ffprobeURL ?? ToolLocator.locate("ffprobe") else {
            throw MediaProbeError.ffprobeNotFound
        }
        guard let video = mediaInfo.primaryVideo else {
            return KeyframeIndex(points: [], timeBase: Rational(numerator: 1, denominator: 90_000), isComplete: true)
        }
        let before = CacheFileIdentity.compute(for: url)
        if let expected = mediaInfo.fileIdentity, before != expected {
            throw MediaProbeError.sourceChanged(url.path)
        }

        let args = [
            "-v", "error",
            "-select_streams", "\(video.index)",
            "-show_entries", "packet=pts,dts,flags",
            "-print_format", "csv=p=0",
            url.path
        ]

        // Packet timestamps include the demuxer start. The playhead and FFmpeg's input seek are relative to it.
        let parser = KeyframeStreamParser(timeBase: video.timeBase, inputStart: mediaInfo.startTime)
        _ = try await runner.run(
            executableURL: binary,
            arguments: args,
            captureStdout: false
        ) { line in
            parser.consumeLine(line)
        }
        let parsed = parser.finish()
        let identity = CacheFileIdentity.compute(for: url)
        if let before, identity != before {
            throw MediaProbeError.sourceChanged(url.path)
        }
        return KeyframeIndex(
            points: parsed.points,
            timeBase: parsed.timeBase,
            isComplete: parsed.isComplete,
            isVerifiedForExport: true,
            sourceFileIdentity: identity
        )
    }
}
