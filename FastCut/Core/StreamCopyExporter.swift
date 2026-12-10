import CoreMedia
import Foundation

public struct ExportProgress: Equatable, Sendable {
    public let fractionCompleted: Double
    public let stageDescription: String
    public let currentSegment: Int
    public let totalSegments: Int

    public init(
        fractionCompleted: Double,
        stageDescription: String,
        currentSegment: Int,
        totalSegments: Int
    ) {
        self.fractionCompleted = min(max(fractionCompleted, 0), 1)
        self.stageDescription = stageDescription
        self.currentSegment = currentSegment
        self.totalSegments = totalSegments
    }
}

public struct ExportResult: Equatable, Sendable {
    public let outputURL: URL
    public let verifiedMediaInfo: MediaInfo
    public let fileSize: Int64

    public init(outputURL: URL, verifiedMediaInfo: MediaInfo, fileSize: Int64) {
        self.outputURL = outputURL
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

public final class StreamCopyExporter: Sendable {
    private let runner: ProcessRunner
    private let probe: MediaProbe
    private let ffmpegURL: URL?

    public init(
        runner: ProcessRunner = ProcessRunner(),
        probe: MediaProbe? = nil,
        ffmpegURL: URL? = nil,
        ffprobeURL: URL? = nil
    ) {
        self.runner = runner
        self.probe = probe ?? MediaProbe(runner: runner, ffprobeURL: ffprobeURL)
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

        if containerExtension == "mp4" || containerExtension == "m4v" {
            args.append(contentsOf: ["-movflags", "+faststart"])
        }

        args.append(contentsOf: ["-progress", "pipe:1", "-nostats", outputURL.path])
        return args
    }

    public func export(
        plan: ExportPlan,
        sourceRange: CMTimeRange,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportResult {
        guard plan.canExport else {
            let reason = plan.blockingIssues.first?.message ?? "Export plan is invalid."
            throw StreamCopyExportError.invalidPlan(reason)
        }
        guard plan.outputURL.standardizedFileURL != plan.sourceURL.standardizedFileURL else {
            throw StreamCopyExportError.invalidPlan("Output path cannot overwrite the source file.")
        }
        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }

        let fm = FileManager.default
        let destinationDir = plan.outputURL.deletingLastPathComponent()
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        let tempDir = destinationDir.appendingPathComponent(".fastcut-tmp-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempDir)
        }

        let ext = plan.containerExtension.isEmpty ? "mp4" : plan.containerExtension
        let tempFinalURL = tempDir.appendingPathComponent("output.\(ext)")
        let streamIndices = plan.includedStreamIndices

        if plan.plannedSegments.count == 1, let single = plan.plannedSegments.first {
            onProgress(ExportProgress(
                fractionCompleted: 0.02,
                stageDescription: "Copying stream…",
                currentSegment: 1,
                totalSegments: 1
            ))

            let durationUs = max(1.0, single.actualRange.duration.seconds * 1_000_000.0)
            let args = Self.singleSegmentArguments(
                sourceURL: plan.sourceURL,
                outputURL: tempFinalURL,
                segment: single,
                sourceRange: sourceRange,
                streamIndices: streamIndices,
                containerExtension: ext
            )

            _ = try await runner.run(executableURL: ffmpeg, arguments: args) { line in
                if let outUs = Self.parseOutTimeMicros(line) {
                    let frac = min(0.92, max(0.02, (outUs / durationUs) * 0.92))
                    onProgress(ExportProgress(
                        fractionCompleted: frac,
                        stageDescription: "Copying stream…",
                        currentSegment: 1,
                        totalSegments: 1
                    ))
                }
            }
        } else {
            let total = plan.plannedSegments.count
            var segmentFilenames: [String] = []
            // 75% weight for segment extractions, 20% for concat, 5% for verification/publish
            for (idx, segment) in plan.plannedSegments.enumerated() {
                try Task.checkCancellation()
                let segName = String(format: "seg_%04d.%@", idx, ext)
                let segURL = tempDir.appendingPathComponent(segName)
                segmentFilenames.append(segName)

                let baseFraction = Double(idx) / Double(total) * 0.75
                let sliceFraction = (1.0 / Double(total)) * 0.75
                let segDurUs = max(1.0, segment.actualRange.duration.seconds * 1_000_000.0)

                onProgress(ExportProgress(
                    fractionCompleted: baseFraction,
                    stageDescription: "Extracting segment \(idx + 1) of \(total)…",
                    currentSegment: idx + 1,
                    totalSegments: total
                ))

                let args = Self.segmentExtractArguments(
                    sourceURL: plan.sourceURL,
                    segmentOutputURL: segURL,
                    segment: segment,
                    sourceRange: sourceRange,
                    streamIndices: streamIndices
                )

                _ = try await runner.run(executableURL: ffmpeg, arguments: args) { line in
                    if let outUs = Self.parseOutTimeMicros(line) {
                        let local = min(1.0, max(0.0, outUs / segDurUs))
                        onProgress(ExportProgress(
                            fractionCompleted: baseFraction + local * sliceFraction,
                            stageDescription: "Extracting segment \(idx + 1) of \(total)…",
                            currentSegment: idx + 1,
                            totalSegments: total
                        ))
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
                .map { "file '\($0)'" }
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
                if let outUs = Self.parseOutTimeMicros(line) {
                    let local = min(1.0, max(0.0, outUs / totalDurUs))
                    onProgress(ExportProgress(
                        fractionCompleted: 0.78 + local * 0.16,
                        stageDescription: "Joining segments…",
                        currentSegment: total,
                        totalSegments: total
                    ))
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

        let attributes = try fm.attributesOfItem(atPath: tempFinalURL.path)
        let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize > 0 else {
            throw StreamCopyExportError.verificationFailed("Generated file is empty.")
        }

        let verified = try await probe.probe(url: tempFinalURL)
        guard let outVideo = verified.primaryVideo else {
            throw StreamCopyExportError.verificationFailed("Output file contains no video stream.")
        }

        let expectedAudioCount = plan.streamDecisions.filter { $0.included && $0.codecType == "audio" }.count
        if verified.audioStreams.count != expectedAudioCount {
            throw StreamCopyExportError.verificationFailed(
                "Expected \(expectedAudioCount) audio stream(s), found \(verified.audioStreams.count)."
            )
        }

        // Atomic publish onto target destination
        do {
            if fm.fileExists(atPath: plan.outputURL.path) {
                _ = try fm.replaceItemAt(plan.outputURL, withItemAt: tempFinalURL)
            } else {
                try fm.moveItem(at: tempFinalURL, to: plan.outputURL)
            }
        } catch {
            throw StreamCopyExportError.destinationPublishFailed(error.localizedDescription)
        }

        onProgress(ExportProgress(
            fractionCompleted: 1.0,
            stageDescription: "Done",
            currentSegment: plan.plannedSegments.count,
            totalSegments: plan.plannedSegments.count
        ))

        let finalVerified = MediaInfo(
            url: plan.outputURL,
            formatName: verified.formatName,
            formatLongName: verified.formatLongName,
            fileSize: fileSize,
            startTime: verified.startTime,
            duration: verified.duration,
            bitRate: verified.bitRate,
            videoStreams: verified.videoStreams.map { v in
                VideoStreamInfo(
                    index: v.index,
                    codecName: outVideo.codecName,
                    codecLongName: v.codecLongName,
                    codecTag: v.codecTag,
                    profile: v.profile,
                    width: v.width,
                    height: v.height,
                    pixelFormat: v.pixelFormat,
                    bitDepth: v.bitDepth,
                    rFrameRate: v.rFrameRate,
                    avgFrameRate: v.avgFrameRate,
                    timeBase: v.timeBase,
                    startTime: v.startTime,
                    duration: v.duration,
                    colorSpace: v.colorSpace,
                    colorTransfer: v.colorTransfer,
                    colorPrimaries: v.colorPrimaries,
                    colorRange: v.colorRange,
                    hdrFormat: v.hdrFormat,
                    rotationDegrees: v.rotationDegrees,
                    isVFR: v.isVFR,
                    hasBFrames: v.hasBFrames
                )
            },
            audioStreams: verified.audioStreams,
            auxiliaryStreams: verified.auxiliaryStreams
        )

        return ExportResult(outputURL: plan.outputURL, verifiedMediaInfo: finalVerified, fileSize: fileSize)
    }

    private static func parseOutTimeMicros(_ line: String) -> Double? {
        if line.hasPrefix("out_time_us=") {
            let val = line.dropFirst("out_time_us=".count)
            return Double(val)
        }
        if line.hasPrefix("out_time_ms=") {
            let val = line.dropFirst("out_time_ms=".count)
            return Double(val)
        }
        return nil
    }
}
