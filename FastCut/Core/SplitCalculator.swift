import CoreMedia
import Foundation

public enum ExactSplitMode: String, CaseIterable, Identifiable, Sendable {
    case estimatedFast
    case exactPacketBased

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .estimatedFast: return "Estimated (Fast)"
        case .exactPacketBased: return "Exact (Packet-Based)"
        }
    }
}

public struct GOPByteBin: Equatable, Sendable {
    public let range: CMTimeRange
    public let payloadBytes: Int64
    public let packetCount: Int

    public init(range: CMTimeRange, payloadBytes: Int64, packetCount: Int) {
        self.range = range
        self.payloadBytes = payloadBytes
        self.packetCount = packetCount
    }

    public static func == (lhs: GOPByteBin, rhs: GOPByteBin) -> Bool {
        CMTimeRangeEqual(lhs.range, rhs.range)
            && lhs.payloadBytes == rhs.payloadBytes
            && lhs.packetCount == rhs.packetCount
    }
}

public struct ContainerOverheadModel: Equatable, Sendable {
    public let fixedHeaderBytes: Int64
    public let perPacketBytes: Int64
    public let safetyMultiplier: Double

    public init(fixedHeaderBytes: Int64, perPacketBytes: Int64, safetyMultiplier: Double) {
        self.fixedHeaderBytes = fixedHeaderBytes
        self.perPacketBytes = perPacketBytes
        self.safetyMultiplier = safetyMultiplier
    }

    public static func forContainer(_ containerExtension: String) -> ContainerOverheadModel {
        switch containerExtension.lowercased() {
        case "mp4", "mov", "m4v":
            return ContainerOverheadModel(fixedHeaderBytes: 32_768, perPacketBytes: 28, safetyMultiplier: 1.015)
        case "mkv", "webm":
            return ContainerOverheadModel(fixedHeaderBytes: 16_384, perPacketBytes: 16, safetyMultiplier: 1.015)
        default:
            return ContainerOverheadModel(fixedHeaderBytes: 12_288, perPacketBytes: 16, safetyMultiplier: 1.015)
        }
    }

    public func estimatedBytes(payloadBytes: Int64, packetCount: Int) -> Int64 {
        let raw = Double(payloadBytes + Int64(max(0, packetCount)) * perPacketBytes + fixedHeaderBytes)
        return Int64((raw * safetyMultiplier).rounded(.up))
    }
}

public enum ExactSizeSplitError: Error, LocalizedError, Equatable, Sendable {
    case missingKeyframeIndex
    case invalidTargetLimit
    case noPacketsFound
    case indivisibleSegmentExceedsLimit(range: CMTimeRange, estimatedOrActualBytes: Int64, limitBytes: Int64)

    public var errorDescription: String? {
        switch self {
        case .missingKeyframeIndex:
            return "Keyframe index is required for exact size-limited splitting."
        case .invalidTargetLimit:
            return "Target chunk size must be greater than zero."
        case .noPacketsFound:
            return "Could not read packet sizes from the source media."
        case .indivisibleSegmentExceedsLimit(let range, let bytes, let limit):
            let f = ByteCountFormatter()
            f.allowedUnits = [.useKB, .useMB, .useGB]
            f.countStyle = .file
            let actualStr = f.string(fromByteCount: bytes)
            let limitStr = f.string(fromByteCount: limit)
            return "Indivisible GOP segment (\(TimeFormatting.formatTimecode(range.start)) → \(TimeFormatting.formatTimecode(range.end))) is \(actualStr), which exceeds the \(limitStr) limit. Stream Copy cannot split inside a single GOP — increase the size limit or use Smart Cut."
        }
    }

    public static func == (lhs: ExactSizeSplitError, rhs: ExactSizeSplitError) -> Bool {
        switch (lhs, rhs) {
        case (.missingKeyframeIndex, .missingKeyframeIndex),
             (.invalidTargetLimit, .invalidTargetLimit),
             (.noPacketsFound, .noPacketsFound):
            return true
        case (.indivisibleSegmentExceedsLimit(let lr, let lb, let ll),
              .indivisibleSegmentExceedsLimit(let rr, let rb, let rl)):
            return CMTimeRangeEqual(lr, rr) && lb == rb && ll == rl
        default:
            return false
        }
    }
}

public struct ExactSizeSplitPart: Identifiable, Equatable, Sendable {
    public let id: Int
    public let index: Int
    public let range: CMTimeRange
    public let estimatedBytes: Int64
    public let atomRange: Range<Int>

    public init(index: Int, range: CMTimeRange, estimatedBytes: Int64, atomRange: Range<Int>) {
        self.id = index
        self.index = index
        self.range = range
        self.estimatedBytes = estimatedBytes
        self.atomRange = atomRange
    }

    public static func == (lhs: ExactSizeSplitPart, rhs: ExactSizeSplitPart) -> Bool {
        lhs.index == rhs.index
            && CMTimeRangeEqual(lhs.range, rhs.range)
            && lhs.estimatedBytes == rhs.estimatedBytes
            && lhs.atomRange == rhs.atomRange
    }
}

public struct ExactSizeSplitPlan: Equatable, Sendable {
    public let parts: [ExactSizeSplitPart]
    public let atoms: [GOPByteBin]
    public let targetBytes: Int64
    public let containerExtension: String

    public init(
        parts: [ExactSizeSplitPart],
        atoms: [GOPByteBin],
        targetBytes: Int64,
        containerExtension: String
    ) {
        self.parts = parts
        self.atoms = atoms
        self.targetBytes = targetBytes
        self.containerExtension = containerExtension
    }

    public var splitBoundaries: [CMTime] {
        guard parts.count > 1 else { return [] }
        return parts.dropFirst().map(\.range.start)
    }
}

public struct PacketSizeSample: Sendable {
    public let streamIndex: Int
    public let timestampSeconds: Double
    public let byteSize: Int64

    public init(streamIndex: Int, timestampSeconds: Double, byteSize: Int64) {
        self.streamIndex = streamIndex
        self.timestampSeconds = timestampSeconds
        self.byteSize = byteSize
    }
}

public final class PacketSizeAnalyzer: Sendable {
    private let runner: ProcessRunner
    private let ffprobeURL: URL?

    public init(runner: ProcessRunner = ProcessRunner(), ffprobeURL: URL? = nil) {
        self.runner = runner
        self.ffprobeURL = ffprobeURL
    }

    public func buildGOPBins(
        for url: URL,
        mediaInfo: MediaInfo,
        sourceRange: CMTimeRange,
        includedStreamIndices: Set<Int>,
        keyframeIndex: KeyframeIndex
    ) async throws -> [GOPByteBin] {
        guard let binary = ffprobeURL ?? ToolLocator.locate("ffprobe") else {
            throw MediaProbeError.ffprobeNotFound
        }
        let boundaries = SplitCalculator.allowedSplitBoundaries(in: keyframeIndex, sourceRange: sourceRange)
        let args = [
            "-v", "error",
            "-show_entries", "packet=stream_index,pts_time,dts_time,size,flags",
            "-print_format", "csv=p=0",
            url.path
        ]

        let startOffsetSec = mediaInfo.startTime.isValidNumeric ? mediaInfo.startTime.seconds : 0.0
        let accumulator = BinAccumulator(binCount: boundaries.count - 1)
        let boundarySeconds = boundaries.map(\.seconds)

        _ = try await runner.run(
            executableURL: binary,
            arguments: args,
            captureStdout: false
        ) { line in
            guard let sample = Self.parseCSVLine(line, inputStartSeconds: startOffsetSec),
                  includedStreamIndices.contains(sample.streamIndex) else {
                return
            }
            let binIdx = Self.binIndex(forTimestamp: sample.timestampSeconds, boundarySeconds: boundarySeconds)
            accumulator.add(binIndex: binIdx, bytes: sample.byteSize)
        }

        let (binPayloads, binCounts, totalMatchedPackets) = accumulator.snapshot()
        guard totalMatchedPackets > 0 else {
            throw ExactSizeSplitError.noPacketsFound
        }

        return (0..<(boundaries.count - 1)).map { idx in
            GOPByteBin(
                range: CMTimeRange(start: boundaries[idx], end: boundaries[idx + 1]),
                payloadBytes: binPayloads[idx],
                packetCount: binCounts[idx]
            )
        }
    }

    private final class BinAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private var payloads: [Int64]
        private var counts: [Int]
        private var totalMatched = 0

        init(binCount: Int) {
            self.payloads = Array(repeating: 0, count: binCount)
            self.counts = Array(repeating: 0, count: binCount)
        }

        func add(binIndex: Int, bytes: Int64) {
            lock.lock()
            payloads[binIndex] += bytes
            counts[binIndex] += 1
            totalMatched += 1
            lock.unlock()
        }

        func snapshot() -> ([Int64], [Int], Int) {
            lock.lock()
            defer { lock.unlock() }
            return (payloads, counts, totalMatched)
        }
    }

    public static func parseCSVLine(_ line: String, inputStartSeconds: Double = 0) -> PacketSizeSample? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let cols = trimmed.split(separator: ",", omittingEmptySubsequences: false)
        guard cols.count >= 4,
              let streamIndex = Int(cols[0].trimmingCharacters(in: .whitespaces)),
              let byteSize = Int64(cols[3].trimmingCharacters(in: .whitespaces)),
              byteSize >= 0 else {
            return nil
        }
        let ptsVal = Double(cols[1].trimmingCharacters(in: .whitespaces))
        let dtsVal = Double(cols[2].trimmingCharacters(in: .whitespaces))
        guard let rawSec = ptsVal ?? dtsVal, rawSec.isFinite else {
            return nil
        }
        return PacketSizeSample(
            streamIndex: streamIndex,
            timestampSeconds: rawSec - inputStartSeconds,
            byteSize: byteSize
        )
    }

    public static func buildBins(
        samples: [PacketSizeSample],
        boundaries: [CMTime],
        includedStreamIndices: Set<Int>
    ) -> [GOPByteBin] {
        guard boundaries.count >= 2 else { return [] }
        let boundarySeconds = boundaries.map(\.seconds)
        var payloads = Array(repeating: Int64(0), count: boundaries.count - 1)
        var counts = Array(repeating: 0, count: boundaries.count - 1)

        for sample in samples where includedStreamIndices.contains(sample.streamIndex) {
            let idx = binIndex(forTimestamp: sample.timestampSeconds, boundarySeconds: boundarySeconds)
            payloads[idx] += sample.byteSize
            counts[idx] += 1
        }

        return (0..<(boundaries.count - 1)).map { idx in
            GOPByteBin(
                range: CMTimeRange(start: boundaries[idx], end: boundaries[idx + 1]),
                payloadBytes: payloads[idx],
                packetCount: counts[idx]
            )
        }
    }

    private static func binIndex(forTimestamp sec: Double, boundarySeconds: [Double]) -> Int {
        let binCount = boundarySeconds.count - 1
        guard binCount > 1 else { return 0 }
        // Binary search for largest boundary index i in 0..<binCount with boundarySeconds[i] <= sec
        var low = 0
        var high = binCount
        while low < high {
            let mid = (low + high) / 2
            if boundarySeconds[mid] <= sec + 0.0005 {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return min(binCount - 1, max(0, low - 1))
    }
}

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

    public static func allowedSplitBoundaries(
        in keyframeIndex: KeyframeIndex,
        sourceRange: CMTimeRange
    ) -> [CMTime] {
        let minEdge = CMTime(value: 50, timescale: 1000)
        let closedInterior = keyframeIndex.points.filter { point in
            point.isClosedGOP
                && CMTimeCompare(point.pts, CMTimeAdd(sourceRange.start, minEdge)) > 0
                && CMTimeCompare(point.pts, CMTimeSubtract(sourceRange.end, minEdge)) < 0
        }.map(\.pts)

        let interior: [CMTime]
        if !closedInterior.isEmpty {
            interior = closedInterior
        } else {
            interior = keyframeIndex.points.filter { point in
                point.isRandomAccess
                    && CMTimeCompare(point.pts, CMTimeAdd(sourceRange.start, minEdge)) > 0
                    && CMTimeCompare(point.pts, CMTimeSubtract(sourceRange.end, minEdge)) < 0
            }.map(\.pts)
        }

        var boundaries: [CMTime] = [sourceRange.start]
        for pt in interior {
            if let last = boundaries.last, CMTimeCompare(pt, CMTimeAdd(last, minEdge)) > 0 {
                boundaries.append(pt)
            }
        }
        boundaries.append(sourceRange.end)
        return boundaries
    }

    public static func planExactSizeSplit(
        atoms: [GOPByteBin],
        targetBytes: Int64,
        containerExtension: String
    ) -> Result<ExactSizeSplitPlan, ExactSizeSplitError> {
        guard targetBytes > 0 else {
            return .failure(.invalidTargetLimit)
        }
        guard !atoms.isEmpty else {
            return .failure(.noPacketsFound)
        }

        let model = ContainerOverheadModel.forContainer(containerExtension)
        var parts: [ExactSizeSplitPart] = []
        var cursor = 0

        while cursor < atoms.count {
            let first = atoms[cursor]
            let singleEst = model.estimatedBytes(payloadBytes: first.payloadBytes, packetCount: first.packetCount)
            if singleEst > targetBytes {
                return .failure(.indivisibleSegmentExceedsLimit(
                    range: first.range,
                    estimatedOrActualBytes: singleEst,
                    limitBytes: targetBytes
                ))
            }

            var endAtom = cursor
            var accumPayload = first.payloadBytes
            var accumPackets = first.packetCount
            var bestEstimate = singleEst

            while endAtom + 1 < atoms.count {
                let next = atoms[endAtom + 1]
                let candidatePayload = accumPayload + next.payloadBytes
                let candidatePackets = accumPackets + next.packetCount
                let candidateEst = model.estimatedBytes(payloadBytes: candidatePayload, packetCount: candidatePackets)
                if candidateEst <= targetBytes {
                    endAtom += 1
                    accumPayload = candidatePayload
                    accumPackets = candidatePackets
                    bestEstimate = candidateEst
                } else {
                    break
                }
            }

            let partRange = CMTimeRange(start: atoms[cursor].range.start, end: atoms[endAtom].range.end)
            parts.append(ExactSizeSplitPart(
                index: parts.count,
                range: partRange,
                estimatedBytes: bestEstimate,
                atomRange: cursor..<(endAtom + 1)
            ))
            cursor = endAtom + 1
        }

        return .success(ExactSizeSplitPlan(
            parts: parts,
            atoms: atoms,
            targetBytes: targetBytes,
            containerExtension: containerExtension
        ))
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
