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
        containerExtension: String,
        sourceVideo: VideoStreamInfo? = nil,
        rotationDegreesOverride: Int? = nil,
        stripMetadata: Bool = false
    ) -> [String] {
        var args = ["-nostdin", "-hide_banner", "-y"]
        let targetContainer = outputURL.pathExtension.lowercased()
        let usesEditLists = ["mov", "mp4", "m4v"].contains(targetContainer)

        let trimStart = CMTimeCompare(segment.actualRange.start, CMTimeAdd(sourceRange.start, .fastCutTolerance)) > 0
        let trimEnd = CMTimeCompare(segment.actualRange.end, CMTimeSubtract(sourceRange.end, .fastCutTolerance)) < 0

        if let rotationDegreesOverride, usesEditLists {
            args.append(contentsOf: ["-display_rotation:v:0", "\(rotationDegreesOverride)"])
        }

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
            "-map_metadata", stripMetadata ? "-1" : "0",
            "-avoid_negative_ts", usesEditLists ? "disabled" : "make_zero"
        ])

        // A backward seek can include audio preroll, and B-frame reordering can pass
        // video beyond -t. Keep audio packets that straddle the start of the cut.
        var excludedVideoTimestamps: [String] = []
        var excludedAudioTimestamps: [String] = []
        if trimStart {
            let beforeStart = "lt(pts*tb,-0.000001)"
            excludedVideoTimestamps.append(beforeStart)
            excludedAudioTimestamps.append("\(beforeStart)*lte((pts+duration)*tb,0)")
        }
        if trimEnd {
            let duration = TimeFormatting.formatFFmpegSeconds(segment.actualRange.duration)
            let atOrAfterEnd = "gte(pts*tb+0.000001,\(duration))"
            excludedVideoTimestamps.append(atOrAfterEnd)
            excludedAudioTimestamps.append(atOrAfterEnd)
        }
        if !excludedVideoTimestamps.isEmpty {
            args += [
                "-bsf:v", "noise=drop='\(excludedVideoTimestamps.joined(separator: "+"))'",
                "-bsf:a", "noise=drop='\(excludedAudioTimestamps.joined(separator: "+"))'"
            ]
        }

        if containerExtension == "mp4" || containerExtension == "m4v" {
            args.append(contentsOf: ["-movflags", "+faststart"])
        }

        args += StreamCopyHDR.muxerArguments(container: targetContainer, video: sourceVideo)
        args.append(contentsOf: ["-progress", "pipe:1", "-nostats", outputURL.path])
        return args
    }

    public static func audioExtractArguments(
        sourceURL: URL,
        outputURL: URL,
        segment: PlannedSegment,
        sourceRange: CMTimeRange,
        audioStreamIndices: [Int],
        containerExtension: String,
        stripMetadata: Bool = false,
        coverArtStreamIndex: Int? = nil
    ) -> [String] {
        var args = ["-nostdin", "-hide_banner", "-y"]

        let trimStart = CMTimeCompare(segment.actualRange.start, CMTimeAdd(sourceRange.start, .fastCutTolerance)) > 0
        let trimEnd = CMTimeCompare(segment.actualRange.end, CMTimeSubtract(sourceRange.end, .fastCutTolerance)) < 0

        args.append(contentsOf: ["-i", sourceURL.path])

        // An input seek with stream copy can retain audio from the prior video keyframe.
        if trimStart {
            args.append(contentsOf: ["-ss", TimeFormatting.formatFFmpegSeconds(segment.actualRange.start)])
        }
        if trimEnd {
            args.append(contentsOf: ["-t", TimeFormatting.formatFFmpegSeconds(segment.actualRange.duration)])
        }

        for index in audioStreamIndices {
            args.append(contentsOf: ["-map", "0:\(index)"])
        }

        if let coverArtStreamIndex {
            args.append(contentsOf: ["-map", "0:\(coverArtStreamIndex)", "-c:v", "copy", "-disposition:v:0", "attached_pic"])
        } else {
            args.append("-vn")
        }

        args.append(contentsOf: [
            "-c:a", "copy",
            "-map_metadata", stripMetadata ? "-1" : "0",
            "-avoid_negative_ts", "make_zero"
        ])

        if containerExtension == "m4a" {
            args.append(contentsOf: ["-movflags", "+faststart"])
        } else if containerExtension == "mp3" {
            args.append(contentsOf: ["-id3v2_version", "3"])
        } else if containerExtension == "aiff" || containerExtension == "aif" {
            args.append(contentsOf: ["-write_id3v2", "1"])
        }

        args.append(contentsOf: ["-progress", "pipe:1", "-nostats", outputURL.path])
        return args
    }

    public static func segmentExtractArguments(
        sourceURL: URL,
        segmentOutputURL: URL,
        segment: PlannedSegment,
        sourceRange: CMTimeRange,
        streamIndices: [Int],
        sourceVideo: VideoStreamInfo? = nil,
        stripMetadata: Bool = false
    ) -> [String] {
        singleSegmentArguments(
            sourceURL: sourceURL,
            outputURL: segmentOutputURL,
            segment: segment,
            sourceRange: sourceRange,
            streamIndices: streamIndices,
            containerExtension: "",
            sourceVideo: sourceVideo,
            rotationDegreesOverride: nil,
            stripMetadata: stripMetadata
        )
    }

    public static func concatArguments(
        concatListURL: URL,
        outputURL: URL,
        containerExtension: String,
        sourceVideo: VideoStreamInfo? = nil,
        rotationDegreesOverride: Int? = nil,
        stripMetadata: Bool = false,
        isAudioOnly: Bool = false,
        coverArtSourceURL: URL? = nil,
        coverArtStreamIndex: Int? = nil
    ) -> [String] {
        var args = ["-nostdin", "-hide_banner", "-y"]
        let usesEditLists = ["mov", "mp4", "m4v"].contains(containerExtension)
        if !isAudioOnly, let rotationDegreesOverride, usesEditLists {
            args.append(contentsOf: ["-display_rotation:v:0", "\(rotationDegreesOverride)"])
        }
        if !isAudioOnly && usesEditLists {
            // Concat can report the first audio preroll packet as the input start.
            // Keep the segment timeline anchored to zero for the final edit list.
            args.append("-copyts")
        }
        args += [
            "-f", "concat",
            "-safe", "0",
            "-i", concatListURL.path
        ]
        if isAudioOnly, let coverArtSourceURL, let coverArtStreamIndex {
            args += [
                "-i", coverArtSourceURL.path,
                "-map", "0:a",
                "-map", "1:\(coverArtStreamIndex)",
                "-c:a", containerExtension == "flac" ? "flac" : "copy",
                "-c:v", "copy",
                "-disposition:v:0", "attached_pic",
                "-map_metadata", stripMetadata ? "-1" : "1"
            ]
        } else {
            args += [
                "-map", isAudioOnly ? "0:a" : "0",
                // Raw FLAC concat with -c copy keeps clip 1's STREAMINFO total_samples and
                // resets frame sample numbers; lossless -c:a flac writes valid headers.
                "-c", (isAudioOnly && containerExtension == "flac") ? "flac" : "copy",
                "-map_metadata", stripMetadata ? "-1" : "0"
            ]
            if isAudioOnly {
                args.append("-vn")
            }
        }
        if !isAudioOnly && usesEditLists {
            args += ["-avoid_negative_ts", "disabled"]
        }

        if containerExtension == "mp4" || containerExtension == "m4v" || containerExtension == "m4a" {
            args.append(contentsOf: ["-movflags", "+faststart"])
        } else if containerExtension == "mp3" {
            args.append(contentsOf: ["-id3v2_version", "3"])
        } else if containerExtension == "aiff" || containerExtension == "aif" {
            args.append(contentsOf: ["-write_id3v2", "1"])
        }

        if !isAudioOnly {
            args += StreamCopyHDR.muxerArguments(container: containerExtension, video: sourceVideo)
        }
        args.append(contentsOf: ["-progress", "pipe:1", "-nostats", outputURL.path])
        return args
    }

    static func attachExternalTracksArguments(
        videoURL: URL,
        outputURL: URL,
        externalAudioURL: URL?,
        replaceSourceAudio: Bool,
        externalSubtitleURL: URL?,
        targetDuration: CMTime,
        containerExtension: String,
        sourceVideo: VideoStreamInfo?,
        rotationDegreesOverride: Int?,
        stripMetadata: Bool
    ) -> [String] {
        var args = ["-nostdin", "-hide_banner", "-y"]
        let usesEditLists = ["mov", "mp4", "m4v"].contains(containerExtension)
        if let rotationDegreesOverride, usesEditLists {
            args.append(contentsOf: ["-display_rotation:v:0", "\(rotationDegreesOverride)"])
        }
        args.append(contentsOf: ["-i", videoURL.path])

        var nextInput = 1
        var extAudioInput: Int?
        if let externalAudioURL {
            args.append(contentsOf: ["-i", externalAudioURL.path])
            extAudioInput = nextInput
            nextInput += 1
        }
        var extSubInput: Int?
        if let externalSubtitleURL {
            args.append(contentsOf: ["-i", externalSubtitleURL.path])
            extSubInput = nextInput
            nextInput += 1
        }

        args.append(contentsOf: ["-map", "0:v:0"])
        if !replaceSourceAudio {
            args.append(contentsOf: ["-map", "0:a?"])
        }
        if let extAudioInput {
            args.append(contentsOf: ["-map", "\(extAudioInput):a:0"])
        }
        args.append(contentsOf: ["-map", "0:s?"])
        if let extSubInput {
            args.append(contentsOf: ["-map", "\(extSubInput):s:0"])
        }

        args.append(contentsOf: ["-c:v", "copy", "-c:a", "copy"])
        if extSubInput != nil {
            if usesEditLists {
                args.append(contentsOf: ["-c:s", "mov_text"])
            } else if containerExtension == "webm" {
                args.append(contentsOf: ["-c:s", "webvtt"])
            } else {
                args.append(contentsOf: ["-c:s", "copy"])
            }
        } else {
            args.append(contentsOf: ["-c:s", "copy"])
        }

        args.append(contentsOf: ["-map_metadata", stripMetadata ? "-1" : "0"])
        if targetDuration.isValidNumeric && targetDuration > .zero {
            args.append(contentsOf: ["-t", TimeFormatting.formatFFmpegSeconds(targetDuration)])
        }
        if containerExtension == "mp4" || containerExtension == "m4v" {
            args.append(contentsOf: ["-movflags", "+faststart"])
        }
        args += StreamCopyHDR.muxerArguments(container: containerExtension, video: sourceVideo)
        args.append(outputURL.path)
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
            try OutputFiles.requireAvailable(plan.outputFileURLs, protecting: [plan.sourceURL])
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
        let streamIndices = plan.includedStreamIndices.filter { $0 < 10_000 }
        let tracker = FFmpegProgressParser()
        let source: MediaInfo
        if let sourceMediaInfo {
            source = sourceMediaInfo
        } else {
            source = try await probe.probe(url: plan.sourceURL)
        }
        let isAudioOnlyOutput = plan.operation == .extractAudio || plan.isAudioOnlyOutput || source.isAudioOnly
        let sourceVideo = isAudioOnlyOutput ? nil : source.primaryVideo
        let coverArtStreamIndex = (isAudioOnlyOutput && plan.preserveCoverArt) ? source.attachedPictureStream?.index : nil

        if plan.operation == .separateSegments {
            return try await exportSeparateSegments(
                plan: plan,
                sourceRange: sourceRange,
                source: source,
                ffmpeg: ffmpeg,
                tempDir: tempDir,
                ext: ext,
                streamIndices: streamIndices,
                isAudioOnlyOutput: isAudioOnlyOutput,
                coverArtStreamIndex: coverArtStreamIndex,
                tracker: tracker,
                onProgress: onProgress
            )
        }

        let needsExternalAttach = !isAudioOnlyOutput
            && (plan.externalAudioURL != nil || plan.externalSubtitleURL != nil)
        let tempCoreURL = tempDir.appendingPathComponent("core.\(ext)")
        let tempFinalURL = tempDir.appendingPathComponent("output.\(ext)")

        if plan.plannedSegments.count == 1, let single = plan.plannedSegments.first {
            let stageLabel = isAudioOnlyOutput
                ? (plan.operation == .extractAudio ? "Extracting audio…" : "Copying audio stream…")
                : (plan.operation == .remuxOnly ? "Remuxing container…" : "Copying stream…")
            onProgress(ExportProgress(fractionCompleted: 0.02, stageDescription: stageLabel, currentSegment: 1, totalSegments: 1))

            let durationUs = max(1.0, single.actualRange.duration.seconds * 1_000_000.0)
            let args: [String]
            if isAudioOnlyOutput {
                args = Self.audioExtractArguments(
                    sourceURL: plan.sourceURL,
                    outputURL: tempCoreURL,
                    segment: single,
                    sourceRange: sourceRange,
                    audioStreamIndices: streamIndices,
                    containerExtension: ext,
                    stripMetadata: plan.stripMetadata,
                    coverArtStreamIndex: coverArtStreamIndex
                )
            } else {
                args = Self.singleSegmentArguments(
                    sourceURL: plan.sourceURL,
                    outputURL: tempCoreURL,
                    segment: single,
                    sourceRange: sourceRange,
                    streamIndices: streamIndices,
                    containerExtension: ext,
                    sourceVideo: sourceVideo,
                    rotationDegreesOverride: plan.rotationDegreesOverride,
                    stripMetadata: plan.stripMetadata
                )
            }

            _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false) { line in
                if let progress = tracker.parseLine(
                    line,
                    durationMicros: durationUs,
                    baseFraction: 0.02,
                    sliceFraction: needsExternalAttach ? 0.84 : 0.90,
                    stage: stageLabel,
                    current: 1,
                    total: 1
                ) {
                    onProgress(progress)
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
                if isAudioOnlyOutput {
                    args = Self.audioExtractArguments(
                        sourceURL: plan.sourceURL,
                        outputURL: segURL,
                        segment: segment,
                        sourceRange: sourceRange,
                        audioStreamIndices: streamIndices,
                        containerExtension: ext,
                        stripMetadata: plan.stripMetadata,
                        coverArtStreamIndex: nil
                    )
                } else {
                    args = Self.segmentExtractArguments(
                        sourceURL: plan.sourceURL,
                        segmentOutputURL: segURL,
                        segment: segment,
                        sourceRange: sourceRange,
                        streamIndices: streamIndices,
                        sourceVideo: sourceVideo,
                        stripMetadata: plan.stripMetadata
                    )
                }

                _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false) { line in
                    if let progress = tracker.parseLine(
                        line,
                        durationMicros: segDurUs,
                        baseFraction: baseFraction,
                        sliceFraction: sliceFraction,
                        stage: stage,
                        current: idx + 1,
                        total: total
                    ) {
                        onProgress(progress)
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
                outputURL: tempCoreURL,
                containerExtension: ext,
                sourceVideo: sourceVideo,
                rotationDegreesOverride: plan.rotationDegreesOverride,
                stripMetadata: plan.stripMetadata,
                isAudioOnly: isAudioOnlyOutput,
                coverArtSourceURL: coverArtStreamIndex != nil ? plan.sourceURL : nil,
                coverArtStreamIndex: coverArtStreamIndex
            )

            _ = try await runner.run(
                executableURL: ffmpeg,
                arguments: concatArgs,
                currentDirectoryURL: tempDir,
                captureStdout: false
            ) { line in
                if let progress = tracker.parseLine(
                    line,
                    durationMicros: totalDurUs,
                    baseFraction: 0.78,
                    sliceFraction: needsExternalAttach ? 0.12 : 0.16,
                    stage: "Joining segments…",
                    current: total,
                    total: total
                ) {
                    onProgress(progress)
                }
            }
        }

        if needsExternalAttach {
            try Task.checkCancellation()
            onProgress(ExportProgress(
                fractionCompleted: 0.91,
                stageDescription: "Attaching external tracks…",
                currentSegment: plan.plannedSegments.count,
                totalSegments: plan.plannedSegments.count
            ))
            let attachArgs = Self.attachExternalTracksArguments(
                videoURL: tempCoreURL,
                outputURL: tempFinalURL,
                externalAudioURL: plan.externalAudioURL,
                replaceSourceAudio: plan.replaceSourceAudioWithExternal,
                externalSubtitleURL: plan.externalSubtitleURL,
                targetDuration: plan.plannedOutputDuration,
                containerExtension: ext,
                sourceVideo: sourceVideo,
                rotationDegreesOverride: plan.rotationDegreesOverride,
                stripMetadata: plan.stripMetadata
            )
            _ = try await runner.run(executableURL: ffmpeg, arguments: attachArgs)
        } else {
            try fm.moveItem(at: tempCoreURL, to: tempFinalURL)
        }

        try Task.checkCancellation()
        onProgress(ExportProgress(
            fractionCompleted: 0.96,
            stageDescription: "Verifying output…",
            currentSegment: plan.plannedSegments.count,
            totalSegments: plan.plannedSegments.count
        ))

        try StreamCopyHDR.restoreMOVMetadata(in: tempFinalURL, video: sourceVideo)
        let report = try await verifier.verifyExport(tempURL: tempFinalURL, source: source, plan: plan)
        let verified = report.verifiedMediaInfo
        let fileSize = report.fileSize

        try OutputFiles.publish(tempFinalURL, to: plan.outputURL, protecting: [plan.sourceURL])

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
            auxiliaryStreams: verified.auxiliaryStreams,
            chapters: verified.chapters,
            metadata: verified.metadata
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
        source: MediaInfo,
        ffmpeg: URL,
        tempDir: URL,
        ext: String,
        streamIndices: [Int],
        isAudioOnlyOutput: Bool,
        coverArtStreamIndex: Int?,
        tracker: FFmpegProgressParser,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportResult {
        let total = plan.plannedSegments.count
        var tempOutputs: [URL] = []
        var totalSize: Int64 = 0
        var firstVerified: MediaInfo?
        let needsExternalAttach = !isAudioOnlyOutput && (plan.externalAudioURL != nil || plan.externalSubtitleURL != nil)

        for (idx, segment) in plan.plannedSegments.enumerated() {
            try Task.checkCancellation()
            let tempCore = tempDir.appendingPathComponent(String(format: "part_core_%04d.%@", idx, ext))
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

            let args: [String]
            if isAudioOnlyOutput {
                args = Self.audioExtractArguments(
                    sourceURL: plan.sourceURL,
                    outputURL: tempCore,
                    segment: segment,
                    sourceRange: sourceRange,
                    audioStreamIndices: streamIndices,
                    containerExtension: ext,
                    stripMetadata: plan.stripMetadata,
                    coverArtStreamIndex: coverArtStreamIndex
                )
            } else {
                args = Self.singleSegmentArguments(
                    sourceURL: plan.sourceURL,
                    outputURL: tempCore,
                    segment: segment,
                    sourceRange: sourceRange,
                    streamIndices: streamIndices,
                    containerExtension: ext,
                    sourceVideo: source.primaryVideo,
                    rotationDegreesOverride: plan.rotationDegreesOverride,
                    stripMetadata: plan.stripMetadata
                )
            }

            _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false) { line in
                if let progress = tracker.parseLine(
                    line,
                    durationMicros: segDurUs,
                    baseFraction: baseFraction,
                    sliceFraction: sliceFraction,
                    stage: stage,
                    current: idx + 1,
                    total: total
                ) {
                    onProgress(progress)
                }
            }

            if needsExternalAttach {
                let attachArgs = Self.attachExternalTracksArguments(
                    videoURL: tempCore,
                    outputURL: tempOut,
                    externalAudioURL: plan.externalAudioURL,
                    replaceSourceAudio: plan.replaceSourceAudioWithExternal,
                    externalSubtitleURL: plan.externalSubtitleURL,
                    targetDuration: segment.actualRange.duration,
                    containerExtension: ext,
                    sourceVideo: source.primaryVideo,
                    rotationDegreesOverride: plan.rotationDegreesOverride,
                    stripMetadata: plan.stripMetadata
                )
                _ = try await runner.run(executableURL: ffmpeg, arguments: attachArgs)
            } else {
                try FileManager.default.moveItem(at: tempCore, to: tempOut)
            }

            try Task.checkCancellation()
            try StreamCopyHDR.restoreMOVMetadata(in: tempOut, video: source.primaryVideo)
            let report = try await verifier.verifyExport(
                tempURL: tempOut,
                source: source,
                plan: plan,
                expectedDurationOverride: segment.actualRange.duration
            )
            if firstVerified == nil {
                firstVerified = report.verifiedMediaInfo
            }
            totalSize += report.fileSize
            tempOutputs.append(tempOut)
        }

        try Task.checkCancellation()
        onProgress(ExportProgress(
            fractionCompleted: 0.96,
            stageDescription: "Publishing segments…",
            currentSegment: total,
            totalSegments: total
        ))

        try OutputFiles.publishNewFiles(Array(zip(tempOutputs, plan.outputFileURLs)), protecting: [plan.sourceURL])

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
}
