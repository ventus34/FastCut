import CoreMedia
import Foundation

public enum FFmpegConcatEscaper {
    public static func escapePath(_ path: String) -> String {
        path.replacingOccurrences(of: "'", with: "'\\''")
    }
}

public struct ExportProgress: Equatable, Sendable {
    public let fractionCompleted: Double
    public let stageDescription: String
    public let currentSegment: Int
    public let totalSegments: Int
    public let bytesWritten: Int64?
    public let speedMultiplier: Double?
    public let elapsedSeconds: Double
    public let estimatedRemainingSeconds: Double?

    public init(
        fractionCompleted: Double,
        stageDescription: String,
        currentSegment: Int,
        totalSegments: Int,
        bytesWritten: Int64? = nil,
        speedMultiplier: Double? = nil,
        elapsedSeconds: Double = 0,
        estimatedRemainingSeconds: Double? = nil
    ) {
        self.fractionCompleted = min(max(fractionCompleted, 0), 1)
        self.stageDescription = stageDescription
        self.currentSegment = currentSegment
        self.totalSegments = totalSegments
        self.bytesWritten = bytesWritten
        self.speedMultiplier = speedMultiplier
        self.elapsedSeconds = elapsedSeconds
        self.estimatedRemainingSeconds = estimatedRemainingSeconds
    }
}

public struct ExportResult: Equatable, Sendable {
    public let outputURL: URL
    public let outputURLs: [URL]
    public let verifiedMediaInfo: MediaInfo
    public let fileSize: Int64

    public init(
        outputURL: URL,
        outputURLs: [URL] = [],
        verifiedMediaInfo: MediaInfo,
        fileSize: Int64
    ) {
        self.outputURL = outputURL
        self.outputURLs = outputURLs.isEmpty ? [outputURL] : outputURLs
        self.verifiedMediaInfo = verifiedMediaInfo
        self.fileSize = fileSize
    }
}

public enum StreamCopyExportError: Error, LocalizedError, Sendable {
    case invalidPlan(String)
    case ffmpegNotFound
    case verificationFailed(String)
    case destinationPublishFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPlan(let message):
            return message
        case .ffmpegNotFound:
            return "FFmpeg executable was not found. Install FFmpeg or set FASTCUT_FFMPEG_PATH."
        case .verificationFailed(let detail):
            return "Exported file failed verification: \(detail)"
        case .destinationPublishFailed(let detail):
            return "Could not save exported file: \(detail)"
        }
    }
}

private final class FFmpegProgressParser: @unchecked Sendable {
    private let lock = NSLock()
    private let startedAt = Date()
    private var bytesWritten: Int64?
    private var speedMultiplier: Double?

    func parse(line: String, fraction: Double, stage: String, current: Int, total: Int) -> ExportProgress? {
        lock.lock()
        defer { lock.unlock() }

        if line.hasPrefix("total_size=") {
            let val = line.dropFirst("total_size=".count)
            if let bytes = Int64(val) {
                bytesWritten = bytes
            }
            return nil
        }

        if line.hasPrefix("speed=") {
            let raw = line.dropFirst("speed=".count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "x", with: "")
            if let spd = Double(raw), spd.isFinite, spd > 0 {
                speedMultiplier = spd
            }
            return nil
        }

        guard let outUs = Self.parseOutTimeMicros(line) else {
            return nil
        }

        let elapsed = Date().timeIntervalSince(startedAt)
        let eta: Double?
        if fraction >= 0.05 && fraction < 0.99 && elapsed >= 0.5 {
            let totalEstimated = elapsed / fraction
            eta = max(0, totalEstimated - elapsed)
        } else {
            eta = nil
        }

        _ = outUs
        return ExportProgress(
            fractionCompleted: fraction,
            stageDescription: stage,
            currentSegment: current,
            totalSegments: total,
            bytesWritten: bytesWritten,
            speedMultiplier: speedMultiplier,
            elapsedSeconds: elapsed,
            estimatedRemainingSeconds: eta
        )
    }

    static func parseOutTimeMicros(_ line: String) -> Double? {
        if line.hasPrefix("out_time_us=") {
            return Double(line.dropFirst("out_time_us=".count))
        }
        if line.hasPrefix("out_time_ms=") {
            return Double(line.dropFirst("out_time_ms=".count))
        }
        return nil
    }
}

public final class StreamCopyExporter: Sendable {
    private let runner: ProcessRunner
    private let probe: MediaProbe
    private let verifier: ExportVerifier
    private let ffmpegURL: URL?

    public init(
        runner: ProcessRunner = ProcessRunner(),
        probe: MediaProbe? = nil,
        ffmpegURL: URL? = nil,
        ffprobeURL: URL? = nil
    ) {
        self.runner = runner
        let resolvedProbe = probe ?? MediaProbe(runner: runner, ffprobeURL: ffprobeURL)
        self.probe = resolvedProbe
        self.verifier = ExportVerifier(probe: resolvedProbe)
        self.ffmpegURL = ffmpegURL
    }

    public static func singleSegmentArguments(
        sourceURL: URL,
        outputURL: URL,
        segment: PlannedSegment,
        sourceRange: CMTimeRange,
        streamIndices: [Int],
        containerExtension: String
    ) -> [String] {
        var args = ["-nostdin", "-hide_banner", "-y"]

        let trimStart = CMTimeCompare(segment.actualRange.start, CMTimeAdd(sourceRange.start, .fastCutTolerance)) > 0
        let trimEnd = CMTimeCompare(segment.actualRange.end, CMTimeSubtract(sourceRange.end, .fastCutTolerance)) < 0

        if trimStart {
            args.append(contentsOf: ["-ss", TimeFormatting.formatFFmpegSeconds(segment.actualRange.start)])
        }

        args.append(contentsOf: ["-i", sourceURL.path])

        if trimEnd {
            args.append(contentsOf: ["-t", TimeFormatting.formatFFmpegSeconds(segment.actualRange.duration)])
        }

        for index in streamIndices {
            args.append(contentsOf: ["-map", "0:\(index)"])
        }

        args.append(contentsOf: [
            "-c", "copy",
            "-map_metadata", "0",
            "-avoid_negative_ts", "make_zero"
        ])

        if containerExtension == "mp4" || containerExtension == "m4v" {
            args.append(contentsOf: ["-movflags", "+faststart"])
        }

        args.append(contentsOf: ["-progress", "pipe:1", "-nostats", outputURL.path])
        return args
    }

    public static func audioExtractArguments(
        sourceURL: URL,
        outputURL: URL,
        segment: PlannedSegment,
        sourceRange: CMTimeRange,
        audioStreamIndices: [Int],
        containerExtension: String
    ) -> [String] {
        var args = ["-nostdin", "-hide_banner", "-y"]

        let trimStart = CMTimeCompare(segment.actualRange.start, CMTimeAdd(sourceRange.start, .fastCutTolerance)) > 0
        let trimEnd = CMTimeCompare(segment.actualRange.end, CMTimeSubtract(sourceRange.end, .fastCutTolerance)) < 0

        if trimStart {
            args.append(contentsOf: ["-ss", TimeFormatting.formatFFmpegSeconds(segment.actualRange.start)])
        }

        args.append(contentsOf: ["-i", sourceURL.path])

        if trimEnd {
            args.append(contentsOf: ["-t", TimeFormatting.formatFFmpegSeconds(segment.actualRange.duration)])
        }

        args.append("-vn")
        for index in audioStreamIndices {
            args.append(contentsOf: ["-map", "0:\(index)"])
        }

        args.append(contentsOf: [
            "-c:a", "copy",
            "-map_metadata", "0",
            "-avoid_negative_ts", "make_zero"
        ])

        if containerExtension == "m4a" {
            args.append(contentsOf: ["-movflags", "+faststart"])
        }

        args.append(contentsOf: ["-progress", "pipe:1", "-nostats", outputURL.path])
        return args
    }

    public static func segmentExtractArguments(
        sourceURL: URL,
        segmentOutputURL: URL,
        segment: PlannedSegment,
        sourceRange: CMTimeRange,
        streamIndices: [Int]
    ) -> [String] {
        var args = ["-nostdin", "-hide_banner", "-y"]

        let trimStart = CMTimeCompare(segment.actualRange.start, CMTimeAdd(sourceRange.start, .fastCutTolerance)) > 0
        let trimEnd = CMTimeCompare(segment.actualRange.end, CMTimeSubtract(sourceRange.end, .fastCutTolerance)) < 0

        if trimStart {
            args.append(contentsOf: ["-ss", TimeFormatting.formatFFmpegSeconds(segment.actualRange.start)])
        }

        args.append(contentsOf: ["-i", sourceURL.path])

        if trimEnd {
            args.append(contentsOf: ["-t", TimeFormatting.formatFFmpegSeconds(segment.actualRange.duration)])
        }

        for index in streamIndices {
            args.append(contentsOf: ["-map", "0:\(index)"])
        }

        args.append(contentsOf: [
            "-c", "copy",
            "-map_metadata", "0",
            "-avoid_negative_ts", "make_zero",
            "-progress", "pipe:1", "-nostats",
            segmentOutputURL.path
        ])
        return args
    }

    public static func concatArguments(
        concatListURL: URL,
        outputURL: URL,
        containerExtension: String
    ) -> [String] {
        var args = [
            "-nostdin", "-hide_banner", "-y",
            "-f", "concat",
            "-safe", "0",
            "-i", concatListURL.path,
            "-map", "0",
            "-c", "copy",
            "-map_metadata", "0"
        ]

        if containerExtension == "mp4" || containerExtension == "m4v" || containerExtension == "m4a" {
            args.append(contentsOf: ["-movflags", "+faststart"])
        }

        args.append(contentsOf: ["-progress", "pipe:1", "-nostats", outputURL.path])
        return args
    }

    public func export(
        plan: ExportPlan,
        sourceRange: CMTimeRange,
        sourceMediaInfo: MediaInfo? = nil,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportResult {
        guard plan.canExport else {
            let reason = plan.blockingIssues.first?.message ?? "Export plan is invalid."
            throw StreamCopyExportError.invalidPlan(reason)
        }
        guard plan.mode == .streamCopy else {
            throw StreamCopyExportError.invalidPlan("StreamCopyExporter only executes Stream Copy plans.")
        }
        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }

        let fm = FileManager.default
        let destinationDir: URL
        if plan.operation == .separateSegments {
            destinationDir = plan.outputURL.hasDirectoryPath
                ? plan.outputURL
                : plan.outputURL.deletingLastPathComponent()
        } else {
            destinationDir = plan.outputURL.deletingLastPathComponent()
        }
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        let tempDir = destinationDir.appendingPathComponent(".fastcut-tmp-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempDir)
        }

        let ext = plan.containerExtension.isEmpty ? "mp4" : plan.containerExtension
        let streamIndices = plan.includedStreamIndices
        let tracker = FFmpegProgressParser()

        if plan.operation == .separateSegments {
            return try await exportSeparateSegments(
                plan: plan,
                sourceRange: sourceRange,
                sourceMediaInfo: sourceMediaInfo,
                ffmpeg: ffmpeg,
                tempDir: tempDir,
                ext: ext,
                streamIndices: streamIndices,
                tracker: tracker,
                onProgress: onProgress
            )
        }

        let tempFinalURL = tempDir.appendingPathComponent("output.\(ext)")

        if plan.plannedSegments.count == 1, let single = plan.plannedSegments.first {
            let stageLabel = plan.operation == .extractAudio
                ? "Extracting audio…"
                : (plan.operation == .remuxOnly ? "Remuxing container…" : "Copying stream…")
            onProgress(ExportProgress(fractionCompleted: 0.02, stageDescription: stageLabel, currentSegment: 1, totalSegments: 1))

            let durationUs = max(1.0, single.actualRange.duration.seconds * 1_000_000.0)
            let args: [String]
            if plan.operation == .extractAudio {
                args = Self.audioExtractArguments(
                    sourceURL: plan.sourceURL,
                    outputURL: tempFinalURL,
                    segment: single,
                    sourceRange: sourceRange,
                    audioStreamIndices: streamIndices,
                    containerExtension: ext
                )
            } else {
                args = Self.singleSegmentArguments(
                    sourceURL: plan.sourceURL,
                    outputURL: tempFinalURL,
                    segment: single,
                    sourceRange: sourceRange,
                    streamIndices: streamIndices,
                    containerExtension: ext
                )
            }

            _ = try await runner.run(executableURL: ffmpeg, arguments: args) { line in
                if let outUs = FFmpegProgressParser.parseOutTimeMicros(line) {
                    let frac = min(0.92, max(0.02, (outUs / durationUs) * 0.92))
                    if let progress = tracker.parse(line: line, fraction: frac, stage: stageLabel, current: 1, total: 1) {
                        onProgress(progress)
                    }
                } else {
                    _ = tracker.parse(line: line, fraction: 0.02, stage: stageLabel, current: 1, total: 1)
                }
            }
        } else {
            let total = plan.plannedSegments.count
            var segmentFilenames: [String] = []

            for (idx, segment) in plan.plannedSegments.enumerated() {
                try Task.checkCancellation()
                let segName = String(format: "seg_%04d.%@", idx, ext)
                let segURL = tempDir.appendingPathComponent(segName)
                segmentFilenames.append(segName)

                let baseFraction = Double(idx) / Double(total) * 0.75
                let sliceFraction = (1.0 / Double(total)) * 0.75
                let segDurUs = max(1.0, segment.actualRange.duration.seconds * 1_000_000.0)
                let stage = "Extracting segment \(idx + 1) of \(total)…"

                onProgress(ExportProgress(
                    fractionCompleted: baseFraction,
                    stageDescription: stage,
                    currentSegment: idx + 1,
                    totalSegments: total
                ))

                let args: [String]
                if plan.operation == .extractAudio {
                    args = Self.audioExtractArguments(
                        sourceURL: plan.sourceURL,
                        outputURL: segURL,
                        segment: segment,
                        sourceRange: sourceRange,
                        audioStreamIndices: streamIndices,
                        containerExtension: ext
                    )
                } else {
                    args = Self.segmentExtractArguments(
                        sourceURL: plan.sourceURL,
                        segmentOutputURL: segURL,
                        segment: segment,
                        sourceRange: sourceRange,
                        streamIndices: streamIndices
                    )
                }

                _ = try await runner.run(executableURL: ffmpeg, arguments: args) { line in
                    if let outUs = FFmpegProgressParser.parseOutTimeMicros(line) {
                        let local = min(1.0, max(0.0, outUs / segDurUs))
                        if let progress = tracker.parse(
                            line: line,
                            fraction: baseFraction + local * sliceFraction,
                            stage: stage,
                            current: idx + 1,
                            total: total
                        ) {
                            onProgress(progress)
                        }
                    } else {
                        _ = tracker.parse(line: line, fraction: baseFraction, stage: stage, current: idx + 1, total: total)
                    }
                }
            }

            try Task.checkCancellation()
            onProgress(ExportProgress(
                fractionCompleted: 0.78,
                stageDescription: "Joining segments…",
                currentSegment: total,
                totalSegments: total
            ))

            let concatListURL = tempDir.appendingPathComponent("concat.txt")
            let concatContent = segmentFilenames
                .map { "file '\(FFmpegConcatEscaper.escapePath($0))'" }
                .joined(separator: "\n") + "\n"
            try concatContent.write(to: concatListURL, atomically: true, encoding: .utf8)

            let totalDurUs = max(1.0, plan.plannedOutputDuration.seconds * 1_000_000.0)
            let concatArgs = Self.concatArguments(
                concatListURL: concatListURL,
                outputURL: tempFinalURL,
                containerExtension: ext
            )

            _ = try await runner.run(
                executableURL: ffmpeg,
                arguments: concatArgs,
                currentDirectoryURL: tempDir
            ) { line in
                if let outUs = FFmpegProgressParser.parseOutTimeMicros(line) {
                    let local = min(1.0, max(0.0, outUs / totalDurUs))
                    if let progress = tracker.parse(
                        line: line,
                        fraction: 0.78 + local * 0.16,
                        stage: "Joining segments…",
                        current: total,
                        total: total
                    ) {
                        onProgress(progress)
                    }
                } else {
                    _ = tracker.parse(line: line, fraction: 0.78, stage: "Joining segments…", current: total, total: total)
                }
            }
        }

        try Task.checkCancellation()
        onProgress(ExportProgress(
            fractionCompleted: 0.96,
            stageDescription: "Verifying output…",
            currentSegment: plan.plannedSegments.count,
            totalSegments: plan.plannedSegments.count
        ))

        let verified: MediaInfo
        let fileSize: Int64
        if let sourceMediaInfo {
            let report = try await verifier.verifyExport(
                tempURL: tempFinalURL,
                source: sourceMediaInfo,
                plan: plan
            )
            verified = report.verifiedMediaInfo
            fileSize = report.fileSize
        } else {
            (verified, fileSize) = try await verifyFile(
                at: tempFinalURL,
                expectVideo: plan.operation != .extractAudio,
                expectedAudioCount: plan.streamDecisions.filter { $0.included && $0.codecType == "audio" }.count
            )
        }

        try publishAtomically(from: tempFinalURL, to: plan.outputURL)

        onProgress(ExportProgress(
            fractionCompleted: 1.0,
            stageDescription: "Done",
            currentSegment: plan.plannedSegments.count,
            totalSegments: plan.plannedSegments.count,
            bytesWritten: fileSize
        ))

        let finalVerified = MediaInfo(
            url: plan.outputURL,
            formatName: verified.formatName,
            formatLongName: verified.formatLongName,
            fileSize: fileSize,
            startTime: verified.startTime,
            duration: verified.duration,
            bitRate: verified.bitRate,
            videoStreams: verified.videoStreams,
            audioStreams: verified.audioStreams,
            auxiliaryStreams: verified.auxiliaryStreams
        )

        return ExportResult(
            outputURL: plan.outputURL,
            outputURLs: [plan.outputURL],
            verifiedMediaInfo: finalVerified,
            fileSize: fileSize
        )
    }

    private func exportSeparateSegments(
        plan: ExportPlan,
        sourceRange: CMTimeRange,
        sourceMediaInfo: MediaInfo?,
        ffmpeg: URL,
        tempDir: URL,
        ext: String,
        streamIndices: [Int],
        tracker: FFmpegProgressParser,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportResult {
        let total = plan.plannedSegments.count
        let expectedAudioCount = plan.streamDecisions.filter { $0.included && $0.codecType == "audio" }.count
        var tempOutputs: [URL] = []
        var totalSize: Int64 = 0
        var firstVerified: MediaInfo?

        for (idx, segment) in plan.plannedSegments.enumerated() {
            try Task.checkCancellation()
            let tempOut = tempDir.appendingPathComponent(String(format: "part_%04d.%@", idx, ext))
            let baseFraction = Double(idx) / Double(total) * 0.92
            let sliceFraction = (1.0 / Double(total)) * 0.92
            let segDurUs = max(1.0, segment.actualRange.duration.seconds * 1_000_000.0)
            let stage = "Exporting segment \(idx + 1) of \(total)…"

            onProgress(ExportProgress(
                fractionCompleted: baseFraction,
                stageDescription: stage,
                currentSegment: idx + 1,
                totalSegments: total
            ))

            let args = Self.singleSegmentArguments(
                sourceURL: plan.sourceURL,
                outputURL: tempOut,
                segment: segment,
                sourceRange: sourceRange,
                streamIndices: streamIndices,
                containerExtension: ext
            )

            _ = try await runner.run(executableURL: ffmpeg, arguments: args) { line in
                if let outUs = FFmpegProgressParser.parseOutTimeMicros(line) {
                    let local = min(1.0, max(0.0, outUs / segDurUs))
                    if let progress = tracker.parse(
                        line: line,
                        fraction: baseFraction + local * sliceFraction,
                        stage: stage,
                        current: idx + 1,
                        total: total
                    ) {
                        onProgress(progress)
                    }
                }
            }

            let verified: MediaInfo
            let size: Int64
            if let sourceMediaInfo {
                let report = try await verifier.verifyExport(
                    tempURL: tempOut,
                    source: sourceMediaInfo,
                    plan: plan,
                    expectedDurationOverride: segment.actualRange.duration
                )
                verified = report.verifiedMediaInfo
                size = report.fileSize
            } else {
                (verified, size) = try await verifyFile(
                    at: tempOut,
                    expectVideo: true,
                    expectedAudioCount: expectedAudioCount
                )
            }
            if firstVerified == nil {
                firstVerified = verified
            }
            totalSize += size
            tempOutputs.append(tempOut)
        }

        try Task.checkCancellation()
        onProgress(ExportProgress(
            fractionCompleted: 0.96,
            stageDescription: "Publishing segments…",
            currentSegment: total,
            totalSegments: total
        ))

        for (tempOut, targetURL) in zip(tempOutputs, plan.outputFileURLs) {
            try publishAtomically(from: tempOut, to: targetURL)
        }

        onProgress(ExportProgress(
            fractionCompleted: 1.0,
            stageDescription: "Done",
            currentSegment: total,
            totalSegments: total,
            bytesWritten: totalSize
        ))

        let fallbackInfo = firstVerified ?? MediaInfo(
            url: plan.outputFileURLs[0],
            formatName: ext,
            duration: plan.plannedOutputDuration,
            videoStreams: [],
            audioStreams: []
        )

        return ExportResult(
            outputURL: plan.outputFileURLs[0],
            outputURLs: plan.outputFileURLs,
            verifiedMediaInfo: fallbackInfo,
            fileSize: totalSize
        )
    }

    private func verifyFile(
        at url: URL,
        expectVideo: Bool,
        expectedAudioCount: Int
    ) async throws -> (MediaInfo, Int64) {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize > 0 else {
            throw StreamCopyExportError.verificationFailed("Generated file is empty.")
        }

        let verified = try await probe.probe(url: url)
        if expectVideo && verified.primaryVideo == nil {
            throw StreamCopyExportError.verificationFailed("Output file contains no video stream.")
        }
        if verified.audioStreams.count != expectedAudioCount {
            throw StreamCopyExportError.verificationFailed(
                "Expected \(expectedAudioCount) audio stream(s), found \(verified.audioStreams.count)."
            )
        }
        return (verified, fileSize)
    }

    private func publishAtomically(from tempURL: URL, to destinationURL: URL) throws {
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: destinationURL.path) {
                _ = try fm.replaceItemAt(destinationURL, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: destinationURL)
            }
        } catch {
            throw StreamCopyExportError.destinationPublishFailed(error.localizedDescription)
        }
    }
}
