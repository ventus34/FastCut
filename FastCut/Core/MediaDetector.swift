import CoreMedia
import Foundation

public enum DetectionKind: String, CaseIterable, Identifiable, Sendable {
    case silence
    case blackFrames
    case sceneChanges

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .silence: return "Silence"
        case .blackFrames: return "Black Frames"
        case .sceneChanges: return "Scene Changes"
        }
    }
}

public enum MediaDetectionError: Error, LocalizedError, Sendable, Equatable {
    case noAudioStream

    public var errorDescription: String? {
        switch self {
        case .noAudioStream:
            return "Source file has no audio stream for silence detection."
        }
    }
}

public struct DetectionResult: Equatable, Sendable {
    public let kind: DetectionKind
    public let ranges: [CMTimeRange]
    public let splitPoints: [CMTime]
    public let audioStreamIndex: Int?

    public init(
        kind: DetectionKind,
        ranges: [CMTimeRange] = [],
        splitPoints: [CMTime] = [],
        audioStreamIndex: Int? = nil
    ) {
        self.kind = kind
        self.ranges = ranges
        self.splitPoints = splitPoints
        self.audioStreamIndex = audioStreamIndex
    }

    public var count: Int {
        kind == .sceneChanges ? splitPoints.count : ranges.count
    }
}

public final class MediaDetector: Sendable {
    private let runner: ProcessRunner
    private let ffmpegURL: URL?

    public init(runner: ProcessRunner = ProcessRunner(), ffmpegURL: URL? = nil) {
        self.runner = runner
        self.ffmpegURL = ffmpegURL
    }

    public static func silenceDetectionArguments(
        url: URL,
        audioStreamIndex: Int,
        noiseDB: Double = -35.0,
        minDuration: Double = 0.8
    ) -> [String] {
        let filter = String(format: "silencedetect=n=%.1fdB:d=%.2f", noiseDB, max(0.05, minDuration))
        return [
            "-nostdin", "-hide_banner", "-nostats", "-progress", "pipe:1",
            "-i", url.path,
            "-map", "0:\(audioStreamIndex)",
            "-vn", "-sn", "-dn",
            "-af", filter,
            "-f", "null", "-"
        ]
    }

    public func detectSilence(
        url: URL,
        duration: CMTime,
        audioStreamIndex: Int?,
        noiseDB: Double = -35.0,
        minDuration: Double = 0.8
    ) async throws -> DetectionResult {
        guard let audioStreamIndex else {
            throw MediaDetectionError.noAudioStream
        }
        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let args = Self.silenceDetectionArguments(
            url: url,
            audioStreamIndex: audioStreamIndex,
            noiseDB: noiseDB,
            minDuration: minDuration
        )
        let output = try await runner.run(
            executableURL: ffmpeg,
            arguments: args,
            captureStdout: false,
            maxStderrBytes: 4 * 1024 * 1024
        )
        let ranges = Self.parseSilenceDetect(output.stderr, mediaDuration: duration)
        return DetectionResult(kind: .silence, ranges: ranges, audioStreamIndex: audioStreamIndex)
    }

    public func detectBlackFrames(
        url: URL,
        duration: CMTime,
        minDuration: Double = 0.5,
        pixelThreshold: Double = 0.10
    ) async throws -> DetectionResult {
        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let filter = String(format: "blackdetect=d=%.2f:pix_th=%.2f", max(0.04, minDuration), min(1.0, max(0.01, pixelThreshold)))
        let args = [
            "-nostdin", "-hide_banner", "-nostats", "-progress", "pipe:1",
            "-i", url.path,
            "-vf", filter,
            "-an", "-f", "null", "-"
        ]
        let output = try await runner.run(
            executableURL: ffmpeg,
            arguments: args,
            captureStdout: false,
            maxStderrBytes: 4 * 1024 * 1024
        )
        let ranges = Self.parseBlackDetect(output.stderr, mediaDuration: duration)
        return DetectionResult(kind: .blackFrames, ranges: ranges)
    }

    public func detectSceneChanges(
        url: URL,
        duration: CMTime,
        threshold: Double = 12.0
    ) async throws -> DetectionResult {
        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let filter = String(format: "scdet=threshold=%.1f", max(1.0, threshold))
        let args = [
            "-nostdin", "-hide_banner", "-nostats", "-progress", "pipe:1",
            "-i", url.path,
            "-vf", filter,
            "-an", "-f", "null", "-"
        ]
        let output = try await runner.run(
            executableURL: ffmpeg,
            arguments: args,
            captureStdout: false,
            maxStderrBytes: 4 * 1024 * 1024
        )
        let points = Self.parseSceneDetect(output.stderr, mediaDuration: duration)
        return DetectionResult(kind: .sceneChanges, splitPoints: points)
    }

    public static func parseSilenceDetect(_ stderr: String, mediaDuration: CMTime) -> [CMTimeRange] {
        var ranges: [CMTimeRange] = []
        var openStart: Double?

        for rawLine in stderr.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if let startVal = extractValue(after: "silence_start:", in: line) {
                openStart = max(0, startVal)
            } else if let endVal = extractValue(after: "silence_end:", in: line) {
                let startSec = openStart ?? max(0, endVal - (extractValue(after: "silence_duration:", in: line) ?? 0))
                let endSec = max(startSec, endVal)
                if endSec > startSec {
                    ranges.append(makeRange(startSec: startSec, endSec: endSec, mediaDuration: mediaDuration))
                }
                openStart = nil
            }
        }

        if let openStart, mediaDuration.isValidNumeric, mediaDuration.seconds > openStart {
            ranges.append(makeRange(startSec: openStart, endSec: mediaDuration.seconds, mediaDuration: mediaDuration))
        }
        return ranges.filter { $0.duration > .zero }
    }

    public static func parseBlackDetect(_ stderr: String, mediaDuration: CMTime) -> [CMTimeRange] {
        var ranges: [CMTimeRange] = []
        for rawLine in stderr.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard line.contains("black_start:"), line.contains("black_end:") else { continue }
            if let startSec = extractValue(after: "black_start:", in: line),
               let endSec = extractValue(after: "black_end:", in: line),
               endSec > startSec {
                ranges.append(makeRange(startSec: max(0, startSec), endSec: endSec, mediaDuration: mediaDuration))
            }
        }
        return ranges.filter { $0.duration > .zero }
    }

    public static func parseSceneDetect(_ stderr: String, mediaDuration: CMTime) -> [CMTime] {
        var points: [CMTime] = []
        let maxSec = mediaDuration.isValidNumeric && mediaDuration.seconds > 0 ? mediaDuration.seconds : Double.greatestFiniteMagnitude
        for rawLine in stderr.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard line.contains("lavfi.scd.time:") else { continue }
            if let sec = extractValue(after: "lavfi.scd.time:", in: line), sec > 0.05, sec < maxSec - 0.05 {
                let t = CMTime(seconds: sec, preferredTimescale: 60_000)
                if let last = points.last, t.isApproximatelyEqual(to: last, tolerance: CMTime(value: 50, timescale: 1000)) {
                    continue
                }
                points.append(t)
            }
        }
        return points
    }

    private static func extractValue(after marker: String, in line: String) -> Double? {
        guard let markerRange = line.range(of: marker) else { return nil }
        let tail = line[markerRange.upperBound...].trimmingCharacters(in: .whitespaces)
        let token = tail.split(whereSeparator: { $0.isWhitespace || $0 == "|" || $0 == "," }).first
        return token.flatMap { Double($0) }
    }

    private static func makeRange(startSec: Double, endSec: Double, mediaDuration: CMTime) -> CMTimeRange {
        let maxSec = mediaDuration.isValidNumeric && mediaDuration.seconds > 0 ? mediaDuration.seconds : endSec
        let clampedStart = min(max(0, startSec), maxSec)
        let clampedEnd = min(max(clampedStart, endSec), maxSec)
        return CMTimeRange(
            start: CMTime(seconds: clampedStart, preferredTimescale: 60_000),
            end: CMTime(seconds: clampedEnd, preferredTimescale: 60_000)
        )
    }
}
