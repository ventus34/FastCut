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

public actor WaveformGenerator {
    private var cache: [String: WaveformData] = [:]
    private var cachedURL: URL?
    private var generation: Int = 0
    private let runner: ProcessRunner
    private let ffmpegURL: URL?

    public init(runner: ProcessRunner = ProcessRunner(), ffmpegURL: URL? = nil) {
        self.runner = runner
        self.ffmpegURL = ffmpegURL
    }

    public func clearCache() {
        generation += 1
        cache.removeAll()
        cachedURL = nil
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
        let standardized = url.standardizedFileURL
        if cachedURL != standardized {
            clearCache()
            cachedURL = standardized
        }

        let cacheKey = "\(audioStreamIndex):\(bucketCount)"
        if let existing = cache[cacheKey] {
            return existing
        }

        let activeGeneration = generation
        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            return nil
        }

        // Keep total PCM output bounded (~3.2 MB max even for multi-hour recordings).
        let sampleRate = min(2000, max(100, Int((1_600_000.0 / max(1.0, duration.seconds)).rounded())))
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

        guard let output = try? await runner.run(executableURL: ffmpeg, arguments: args) else {
            return nil
        }
        guard !Task.isCancelled, self.generation == activeGeneration else {
            return nil
        }

        let peaks = Self.computePeaks(fromPCM16LE: output.stdout, bucketCount: bucketCount)
        guard !peaks.isEmpty else { return nil }
        let waveform = WaveformData(peaks: peaks, duration: duration)
        cache[cacheKey] = waveform
        return waveform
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
