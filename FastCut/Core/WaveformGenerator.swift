import CoreMedia
import Foundation

public struct WaveformData: Equatable, Sendable {
    public let peaks: [Float]
    public let duration: CMTime

    public init(peaks: [Float], duration: CMTime) {
        self.peaks = peaks
        self.duration = duration
    }
}

public struct WaveformPyramid: Codable, Equatable, Sendable {
    public let durationSeconds: Double
    /// Ordered coarse-to-fine (e.g. 600, 2400, 9600, 24000 buckets).
    public let levels: [[Float]]

    public init(durationSeconds: Double, levels: [[Float]]) {
        self.durationSeconds = max(0.001, durationSeconds)
        self.levels = levels.filter { !$0.isEmpty }.sorted { $0.count < $1.count }
    }

    public var coarsestPeaks: [Float] {
        levels.first ?? []
    }

    public func slice(
        for visibleRange: CMTimeRange,
        targetBuckets: Int
    ) -> (peaks: [Float], range: CMTimeRange, needsHigherDetail: Bool) {
        guard !levels.isEmpty, targetBuckets > 0 else {
            return ([], visibleRange, false)
        }
        let clampedStart = max(0.0, min(visibleRange.start.seconds, durationSeconds))
        let clampedEnd = max(clampedStart + 0.001, min(visibleRange.end.seconds, durationSeconds))
        let visibleFraction = max(0.001, min(1.0, (clampedEnd - clampedStart) / durationSeconds))

        // Pick the coarsest level that still provides >= targetBuckets in the visible fraction
        var chosenLevel = levels.last!
        for level in levels {
            let visibleCount = Double(level.count) * visibleFraction
            if visibleCount >= Double(targetBuckets) * 0.9 {
                chosenLevel = level
                break
            }
        }

        let totalCount = chosenLevel.count
        let startIdx = max(0, min(totalCount - 1, Int((clampedStart / durationSeconds * Double(totalCount)).rounded(.down))))
        let endIdx = max(startIdx + 1, min(totalCount, Int((clampedEnd / durationSeconds * Double(totalCount)).rounded(.up))))
        let sliceRangeStart = (Double(startIdx) / Double(totalCount)) * durationSeconds
        let sliceRangeEnd = (Double(endIdx) / Double(totalCount)) * durationSeconds
        let actualRange = CMTimeRange(
            start: CMTime(seconds: sliceRangeStart, preferredTimescale: 60_000),
            end: CMTime(seconds: sliceRangeEnd, preferredTimescale: 60_000)
        )

        let rawSlice = Array(chosenLevel[startIdx..<endIdx])
        let needsHigherDetail = chosenLevel.count == levels.last!.count
            && Double(rawSlice.count) < Double(targetBuckets) * 0.6
        return (rawSlice, actualRange, needsHigherDetail)
    }
}

public struct WaveformWindowSlice: Equatable, Sendable {
    public let range: CMTimeRange
    public let peaks: [Float]

    public init(range: CMTimeRange, peaks: [Float]) {
        self.range = range
        self.peaks = peaks
    }

    public static func == (lhs: WaveformWindowSlice, rhs: WaveformWindowSlice) -> Bool {
        CMTimeRangeEqual(lhs.range, rhs.range) && lhs.peaks == rhs.peaks
    }
}

private final class StreamingPCMLevelAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var peaks: [Float]
    private let estimatedTotalSamples: Double
    private var sampleIndex: Int = 0
    private var carryByte: UInt8?

    init(bucketCount: Int, estimatedTotalSamples: Double) {
        self.peaks = [Float](repeating: 0, count: max(1, bucketCount))
        self.estimatedTotalSamples = max(1.0, estimatedTotalSamples)
    }

    func append(chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        let count = peaks.count
        var offset = 0
        let total = chunk.count

        chunk.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            if let carry = carryByte, total > 0 {
                let hi = UInt16(base.load(fromByteOffset: 0, as: UInt8.self))
                let signed = Int16(bitPattern: UInt16(carry) | (hi << 8))
                let level = min(1.0, Float(abs(Int32(signed))) / 32_768.0)
                let idx = min(count - 1, max(0, Int((Double(sampleIndex) / estimatedTotalSamples) * Double(count))))
                if level > peaks[idx] { peaks[idx] = level }
                sampleIndex += 1
                carryByte = nil
                offset = 1
            }

            while offset + 1 < total {
                let lo = UInt16(base.load(fromByteOffset: offset, as: UInt8.self))
                let hi = UInt16(base.load(fromByteOffset: offset + 1, as: UInt8.self))
                let signed = Int16(bitPattern: lo | (hi << 8))
                let level = min(1.0, Float(abs(Int32(signed))) / 32_768.0)
                let idx = min(count - 1, max(0, Int((Double(sampleIndex) / estimatedTotalSamples) * Double(count))))
                if level > peaks[idx] { peaks[idx] = level }
                sampleIndex += 1
                offset += 2
            }

            if offset < total {
                carryByte = base.load(fromByteOffset: offset, as: UInt8.self)
            }
        }
    }

    func finish() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        guard sampleIndex > 0 else { return [] }
        return peaks
    }
}

public actor WaveformGenerator {
    private var pyramidCache: [String: WaveformPyramid] = [:]
    private var cachedIdentity: CacheFileIdentity?
    private var generation: Int = 0
    private let runner: ProcessRunner
    private let ffmpegURL: URL?
    private let diskCache: MediaDiskCache?

    public init(
        runner: ProcessRunner = ProcessRunner(),
        ffmpegURL: URL? = nil,
        diskCache: MediaDiskCache? = .shared
    ) {
        self.runner = runner
        self.ffmpegURL = ffmpegURL
        self.diskCache = diskCache
    }

    public func clearCache() {
        generation += 1
        pyramidCache.removeAll()
        cachedIdentity = nil
    }

    private func prepareSource(_ url: URL) -> CacheFileIdentity? {
        guard !Task.isCancelled, let identity = CacheFileIdentity.compute(for: url) else { return nil }
        if cachedIdentity != identity {
            clearCache()
            cachedIdentity = identity
        }
        return identity
    }

    public func generatePyramid(
        for url: URL,
        audioStreamIndex: Int,
        duration: CMTime
    ) async -> WaveformPyramid? {
        guard duration.isValidNumeric, duration.seconds > 0.05 else {
            return nil
        }
        let standardized = url.standardizedFileURL
        guard let identity = prepareSource(standardized) else { return nil }
        let activeGeneration = generation

        let signature = "wf_pyramid_v2_s\(audioStreamIndex)_d\(duration.seconds.bitPattern)"
        if let existing = pyramidCache[signature] {
            return existing
        }

        let cached = await diskCache?.loadWaveformPyramid(
            identity: identity,
            audioStreamIndex: audioStreamIndex,
            signature: signature
        )
        guard !Task.isCancelled, generation == activeGeneration else { return nil }
        if let cached {
            guard CacheFileIdentity.compute(for: standardized) == identity else { return nil }
            pyramidCache[signature] = cached
            return cached
        }

        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            return nil
        }

        // Finest LOD scales up to 24,000 buckets for long clips while streaming PCM directly without buffering
        let sampleRate = min(4000, max(400, Int((2_400_000.0 / max(1.0, duration.seconds)).rounded())))
        let finestBucketCount = min(24_000, max(2400, Int((duration.seconds * 80.0).rounded())))
        let estimatedTotalSamples = duration.seconds * Double(sampleRate)
        let accumulator = StreamingPCMLevelAccumulator(
            bucketCount: finestBucketCount,
            estimatedTotalSamples: estimatedTotalSamples
        )

        let args = [
            "-nostdin",
            "-hide_banner",
            "-v", "error",
            "-i", standardized.path,
            "-vn",
            "-map", "0:\(audioStreamIndex)",
            "-ac", "1",
            "-ar", "\(sampleRate)",
            "-f", "s16le",
            "pipe:1"
        ]

        guard (try? await runner.run(
            executableURL: ffmpeg,
            arguments: args,
            captureStdout: false,
            onStdoutChunk: { chunk in
                accumulator.append(chunk: chunk)
            }
        )) != nil else {
            return nil
        }
        guard !Task.isCancelled, generation == activeGeneration,
              CacheFileIdentity.compute(for: standardized) == identity else {
            return nil
        }

        let finest = accumulator.finish()
        guard !finest.isEmpty else { return nil }

        let targetSizes = [600, 2400, 9600, 24000]
        var levels: [[Float]] = []
        for size in targetSizes where size < finest.count {
            levels.append(Self.downsamplePeaks(finest, to: size))
        }
        levels.append(finest)

        let pyramid = WaveformPyramid(durationSeconds: duration.seconds, levels: levels)
        pyramidCache[signature] = pyramid
        if let diskCache {
            await diskCache.storeWaveformPyramid(
                pyramid,
                identity: identity,
                audioStreamIndex: audioStreamIndex,
                signature: signature
            )
        }
        guard !Task.isCancelled, generation == activeGeneration else { return nil }
        return pyramid
    }

    public func generateWindowSlice(
        for url: URL,
        audioStreamIndex: Int,
        range: CMTimeRange,
        targetBuckets: Int
    ) async -> WaveformWindowSlice? {
        guard targetBuckets > 0, range.isValid, range.duration.seconds > 0.05 else {
            return nil
        }
        let standardized = url.standardizedFileURL
        guard let identity = prepareSource(standardized) else { return nil }
        let activeGeneration = generation
        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            return nil
        }

        let clampedBuckets = min(2400, max(200, targetBuckets))
        let sliceSeconds = range.duration.seconds
        let sampleRate = min(16_000, max(2000, Int((Double(clampedBuckets * 12) / max(0.1, sliceSeconds)).rounded())))
        let accumulator = StreamingPCMLevelAccumulator(
            bucketCount: clampedBuckets,
            estimatedTotalSamples: sliceSeconds * Double(sampleRate)
        )

        let args = [
            "-nostdin",
            "-hide_banner",
            "-v", "error",
            "-ss", TimeFormatting.formatFFmpegSeconds(range.start),
            "-t", TimeFormatting.formatFFmpegSeconds(range.duration),
            "-i", standardized.path,
            "-vn",
            "-map", "0:\(audioStreamIndex)",
            "-ac", "1",
            "-ar", "\(sampleRate)",
            "-f", "s16le",
            "pipe:1"
        ]

        guard (try? await runner.run(
            executableURL: ffmpeg,
            arguments: args,
            captureStdout: false,
            onStdoutChunk: { chunk in
                accumulator.append(chunk: chunk)
            }
        )) != nil else {
            return nil
        }
        guard !Task.isCancelled, generation == activeGeneration,
              CacheFileIdentity.compute(for: standardized) == identity else {
            return nil
        }

        let peaks = accumulator.finish()
        guard !peaks.isEmpty else { return nil }
        return WaveformWindowSlice(range: range, peaks: peaks)
    }

    public func generate(
        for url: URL,
        audioStreamIndex: Int,
        duration: CMTime,
        bucketCount: Int = 600
    ) async -> WaveformData? {
        guard bucketCount > 0, duration.isValidNumeric, duration.seconds > 0.05 else {
            return nil
        }
        if let pyramid = await generatePyramid(for: url, audioStreamIndex: audioStreamIndex, duration: duration) {
            let fullRange = CMTimeRange(start: .zero, duration: duration)
            let sliced = pyramid.slice(for: fullRange, targetBuckets: bucketCount)
            let resampled = Self.downsamplePeaks(sliced.peaks, to: bucketCount)
            if !resampled.isEmpty {
                return WaveformData(peaks: resampled, duration: duration)
            }
        }
        return nil
    }

    public static func downsamplePeaks(_ source: [Float], to targetCount: Int) -> [Float] {
        guard targetCount > 0, !source.isEmpty else { return [] }
        if source.count == targetCount { return source }
        if source.count < targetCount {
            return (0..<targetCount).map { idx in
                let srcIdx = min(source.count - 1, Int((Double(idx) / Double(targetCount)) * Double(source.count)))
                return source[srcIdx]
            }
        }
        var result = [Float](repeating: 0, count: targetCount)
        let ratio = Double(source.count) / Double(targetCount)
        for i in 0..<targetCount {
            let start = Int((Double(i) * ratio).rounded(.down))
            let end = min(source.count, max(start + 1, Int((Double(i + 1) * ratio).rounded(.down))))
            var peak: Float = 0
            for j in start..<end where source[j] > peak {
                peak = source[j]
            }
            result[i] = peak
        }
        return result
    }

    public static func computePeaks(fromPCM16LE data: Data, bucketCount: Int) -> [Float] {
        guard bucketCount > 0 else { return [] }
        let sampleCount = data.count / 2
        guard sampleCount > 0 else { return [] }

        var peaks = [Float](repeating: 0, count: bucketCount)
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            let samplesPerBucket = Double(sampleCount) / Double(bucketCount)
            for bucket in 0..<bucketCount {
                let startSample = Int((Double(bucket) * samplesPerBucket).rounded(.down))
                let endSample = min(sampleCount, max(startSample + 1, Int((Double(bucket + 1) * samplesPerBucket).rounded(.down))))
                var maxAbs: Int32 = 0
                for idx in startSample..<endSample {
                    let byteOffset = idx * 2
                    let lo = UInt16(base.load(fromByteOffset: byteOffset, as: UInt8.self))
                    let hi = UInt16(base.load(fromByteOffset: byteOffset + 1, as: UInt8.self))
                    let signed = Int16(bitPattern: lo | (hi << 8))
                    let absVal = abs(Int32(signed))
                    if absVal > maxAbs {
                        maxAbs = absVal
                    }
                }
                peaks[bucket] = min(1.0, Float(maxAbs) / 32_768.0)
            }
        }
        return peaks
    }
}
