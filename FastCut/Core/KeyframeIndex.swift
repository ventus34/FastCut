import CoreMedia
import Foundation

public struct AccessPoint: Equatable, Hashable, Sendable {
    public let pts: CMTime
    public let dts: CMTime?
    public let flags: String
    public let isRandomAccess: Bool

    public init(pts: CMTime, dts: CMTime? = nil, flags: String = "K_", isRandomAccess: Bool = true) {
        self.pts = pts
        self.dts = dts
        self.flags = flags
        self.isRandomAccess = isRandomAccess
    }

    public static func == (lhs: AccessPoint, rhs: AccessPoint) -> Bool {
        CMTimeCompare(lhs.pts, rhs.pts) == 0
            && lhs.flags == rhs.flags
            && lhs.isRandomAccess == rhs.isRandomAccess
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(pts.value)
        hasher.combine(pts.timescale)
        hasher.combine(flags)
        hasher.combine(isRandomAccess)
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

    public func previous(before time: CMTime, tolerance: CMTime = .fastCutTolerance) -> AccessPoint? {
        guard !points.isEmpty, time.isValidNumeric else { return nil }
        let threshold = CMTimeSubtract(time, tolerance)
        // Binary search for greatest point with pts < threshold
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
        // Binary search for smallest point with pts > threshold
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

    public func nearestAtOrBefore(_ time: CMTime, tolerance: CMTime = .fastCutTolerance) -> AccessPoint? {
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
        return idx >= 0 ? points[idx] : nil
    }

    public func nearestAtOrAfter(_ time: CMTime, tolerance: CMTime = .fastCutTolerance) -> AccessPoint? {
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
        return low < points.count ? points[low] : nil
    }

    public static func parseCSV(_ csv: String, timeBase: Rational) -> KeyframeIndex {
        guard timeBase.isValid else {
            return KeyframeIndex(points: [], timeBase: timeBase, isComplete: true)
        }

        var primaryPoints: [AccessPoint] = []
        var fallbackDiscardablePoints: [AccessPoint] = []

        csv.enumerateLines { line, _ in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let columns = trimmed.split(separator: ",", omittingEmptySubsequences: false)
            guard columns.count >= 3 else { return }

            let ptsField = columns[0].trimmingCharacters(in: .whitespaces)
            let dtsField = columns[1].trimmingCharacters(in: .whitespaces)
            let flagsField = columns[2].trimmingCharacters(in: .whitespaces)

            guard flagsField.contains("K") else { return }

            let ptsTicks = Int64(ptsField)
            let dtsTicks = Int64(dtsField)
            guard let resolvedTicks = ptsTicks ?? dtsTicks else { return }

            let ptsTime = timeBase.cmTime(forTicks: resolvedTicks)
            guard ptsTime.isValidNumeric else { return }
            let dtsTime = dtsTicks.map { timeBase.cmTime(forTicks: $0) }

            let isDiscardable = flagsField.contains("D")
            let point = AccessPoint(
                pts: ptsTime,
                dts: dtsTime,
                flags: flagsField,
                isRandomAccess: !isDiscardable
            )
            if isDiscardable {
                fallbackDiscardablePoints.append(point)
            } else {
                primaryPoints.append(point)
            }
        }

        let chosen = primaryPoints.isEmpty ? fallbackDiscardablePoints : primaryPoints
        return KeyframeIndex(points: chosen, timeBase: timeBase, isComplete: true)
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
            "-select_streams", "v:0",
            "-show_entries", "packet=pts,dts,flags",
            "-print_format", "csv=p=0",
            url.path
        ]

        let output = try await runner.run(executableURL: binary, arguments: args)
        let csv = String(data: output.stdout, encoding: .utf8)
            ?? String(decoding: output.stdout, as: UTF8.self)
        return parseCSV(csv, timeBase: video.timeBase)
    }
}
