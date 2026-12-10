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

    public var isRandomAccess: Bool { safety != .discardable }
    public var isClosedGOP: Bool { safety == .verifiedClosedGOP }

    public init(
        pts: CMTime,
        dts: CMTime? = nil,
        flags: String = "K_",
        safety: AccessPointSafety = .verifiedClosedGOP
    ) {
        self.pts = pts
        self.dts = dts
        self.flags = flags
        self.safety = safety
    }

    public init(pts: CMTime, dts: CMTime? = nil, flags: String = "K_", isRandomAccess: Bool) {
        self.pts = pts
        self.dts = dts
        self.flags = flags
        self.safety = isRandomAccess ? .verifiedClosedGOP : .discardable
    }

    public static func == (lhs: AccessPoint, rhs: AccessPoint) -> Bool {
        CMTimeCompare(lhs.pts, rhs.pts) == 0
            && lhs.flags == rhs.flags
            && lhs.safety == rhs.safety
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
    private let lock = NSLock()
    private let timeBase: Rational
    private let inputStart: CMTime
    private var primaryPoints: [AccessPoint] = []
    private var fallbackDiscardablePoints: [AccessPoint] = []
    private var lastPrimaryKeyPTS: CMTime?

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

        lock.lock()
        defer { lock.unlock() }

        // Check decode-order PTS regression after a keyframe (indicates open-GOP leading frames e.g. HEVC CRA/RASL)
        if !isKeyframe {
            if let lastPTS = lastPrimaryKeyPTS,
               let pktTicks = ptsTicks,
               !primaryPoints.isEmpty {
                let pktTime = CMTimeSubtract(timeBase.cmTime(forTicks: pktTicks), inputStart)
                if pktTime.isValidNumeric && CMTimeCompare(pktTime, lastPTS) < 0 {
                    let idx = primaryPoints.count - 1
                    let existing = primaryPoints[idx]
                    if existing.safety == .verifiedClosedGOP {
                        primaryPoints[idx] = AccessPoint(
                            pts: existing.pts,
                            dts: existing.dts,
                            flags: existing.flags,
                            safety: .openGOPWithLeadingFrames
                        )
                    }
                }
            }
            return
        }

        guard let resolvedTicks = ptsTicks ?? dtsTicks else { return }
        let ptsTime = CMTimeSubtract(timeBase.cmTime(forTicks: resolvedTicks), inputStart)
        guard ptsTime.isValidNumeric else { return }
        let dtsTime = dtsTicks.map { CMTimeSubtract(timeBase.cmTime(forTicks: $0), inputStart) }

        let isDiscardable = flagsField.contains("D")
        if isDiscardable {
            fallbackDiscardablePoints.append(
                AccessPoint(pts: ptsTime, dts: dtsTime, flags: flagsField, safety: .discardable)
            )
        } else {
            primaryPoints.append(
                AccessPoint(pts: ptsTime, dts: dtsTime, flags: flagsField, safety: .verifiedClosedGOP)
            )
            lastPrimaryKeyPTS = ptsTime
        }
    }

    public func finish() -> KeyframeIndex {
        lock.lock()
        let chosen = primaryPoints.isEmpty ? fallbackDiscardablePoints : primaryPoints
        lock.unlock()
        return KeyframeIndex(points: chosen, timeBase: timeBase, isComplete: true)
    }
}

public struct KeyframeIndex: Equatable, Sendable {
    public let points: [AccessPoint]
    public let timeBase: Rational
    public let isComplete: Bool

    public init(points: [AccessPoint], timeBase: Rational, isComplete: Bool = true) {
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
    }

    public var isEmpty: Bool { points.isEmpty }

    public var hasOpenGOP: Bool {
        points.contains { $0.safety == .openGOPWithLeadingFrames }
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
        return parser.finish()
    }
}
