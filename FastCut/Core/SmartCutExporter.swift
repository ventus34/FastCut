import CoreMedia
import Foundation

public final class SmartCutExporter: Sendable {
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

    public func export(
        plan: ExportPlan,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        sourceRange: CMTimeRange,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportResult {
        guard plan.canExport else {
            let reason = plan.blockingIssues.first?.message ?? "Smart Cut plan is invalid."
            throw StreamCopyExportError.invalidPlan(reason)
        }
        guard plan.mode == .smartCutExperimental else {
            throw StreamCopyExportError.invalidPlan("SmartCutExporter only handles experimental Smart Cut plans.")
        }
        guard let video = mediaInfo.primaryVideo else {
            throw StreamCopyExportError.invalidPlan("Source has no video stream.")
        }
        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }

        let fm = FileManager.default
        if plan.operation == .separateSegments {
            try OutputFiles.requireAvailable(plan.outputFileURLs, protecting: [plan.sourceURL])
        }
        let destinationDir = plan.operation == .separateSegments
            ? (plan.outputURL.hasDirectoryPath ? plan.outputURL : plan.outputURL.deletingLastPathComponent())
            : plan.outputURL.deletingLastPathComponent()
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        let tempDir = destinationDir.appendingPathComponent(".fastcut-smartcut-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempDir)
        }

        let ext = plan.containerExtension.isEmpty ? "mp4" : plan.containerExtension
        let realIndices = plan.includedStreamIndices.filter { $0 < 10_000 }
        let includedSubtitles = mediaInfo.auxiliaryStreams.filter {
            $0.codecType == "subtitle" && realIndices.contains($0.index)
        }
        let subtitleIndices = Set(includedSubtitles.map(\.index))
        let subtitlePackets = includedSubtitles.isEmpty ? [] : try await probe.subtitlePackets(in: mediaInfo)
        let streamIndices = realIndices.filter { !subtitleIndices.contains($0) }
        let audioStreams = mediaInfo.audioStreams.filter { streamIndices.contains($0.index) }
        let tracker = FFmpegProgressParser()

        if plan.operation == .separateSegments {
            var tempOutputs: [URL] = []
            var totalSize: Int64 = 0
            var firstVerified: MediaInfo?
            let total = plan.plannedSegments.count

            for (idx, seg) in plan.plannedSegments.enumerated() {
                try Task.checkCancellation()
                let outTemp = tempDir.appendingPathComponent(String(format: "part_%04d.%@", idx, ext))
                let segTempDir = tempDir.appendingPathComponent("seg_\(idx)", isDirectory: true)
                try fm.createDirectory(at: segTempDir, withIntermediateDirectories: true)
                let videoOutput = segTempDir.appendingPathComponent("video.\(ext)")

                let baseFrac = Double(idx) / Double(total) * 0.90
                let sliceFrac = (1.0 / Double(total)) * 0.90

                try await extractAndJoinPieces(
                    segments: [seg],
                    sourceURL: plan.sourceURL,
                    outputURL: videoOutput,
                    workingDir: segTempDir,
                    ffmpeg: ffmpeg,
                    video: video,
                    audioStreams: audioStreams,
                    streamIndices: streamIndices,
                    keyframeIndex: keyframeIndex,
                    sourceRange: sourceRange,
                    containerExtension: ext,
                    stripMetadata: plan.stripMetadata,
                    tracker: tracker,
                    baseFraction: baseFrac,
                    sliceFraction: sliceFrac,
                    segmentOffset: idx,
                    totalSegments: total,
                    onProgress: onProgress
                )

                let expectedSubtitles = try await completeFile(
                    videoURL: videoOutput,
                    outputURL: outTemp,
                    mediaInfo: mediaInfo,
                    plan: plan,
                    ranges: [seg.actualRange],
                    subtitles: includedSubtitles,
                    subtitlePackets: subtitlePackets,
                    containerExtension: ext,
                    ffmpeg: ffmpeg
                )
                let report = try await verifier.verifyExport(
                    tempURL: outTemp,
                    source: mediaInfo,
                    plan: plan,
                    expectedDurationOverride: seg.actualRange.duration,
                    expectedSubtitles: expectedSubtitles
                )
                if firstVerified == nil { firstVerified = report.verifiedMediaInfo }
                totalSize += report.fileSize
                tempOutputs.append(outTemp)
            }

            try OutputFiles.publishNewFiles(Array(zip(tempOutputs, plan.outputFileURLs)), protecting: [plan.sourceURL])

            onProgress(ExportProgress(
                fractionCompleted: 1.0,
                stageDescription: "Done",
                currentSegment: total,
                totalSegments: total,
                bytesWritten: totalSize
            ))

            return ExportResult(
                outputURL: plan.outputFileURLs[0],
                outputURLs: plan.outputFileURLs,
                verifiedMediaInfo: firstVerified ?? mediaInfo,
                fileSize: totalSize
            )
        }

        // Single-file Smart Cut
        let totalSegs = plan.plannedSegments.count
        let tempVideoURL = tempDir.appendingPathComponent("smart_video.\(ext)")
        let tempFinalURL = tempDir.appendingPathComponent("smart_final.\(ext)")

        try await extractAndJoinPieces(
            segments: plan.plannedSegments,
            sourceURL: plan.sourceURL,
            outputURL: tempVideoURL,
            workingDir: tempDir,
            ffmpeg: ffmpeg,
            video: video,
            audioStreams: audioStreams,
            streamIndices: streamIndices,
            keyframeIndex: keyframeIndex,
            sourceRange: sourceRange,
            containerExtension: ext,
            stripMetadata: plan.stripMetadata,
            tracker: tracker,
            baseFraction: 0.02,
            sliceFraction: 0.88,
            segmentOffset: 0,
            totalSegments: totalSegs,
            onProgress: onProgress
        )

        let expectedSubtitles = try await completeFile(
            videoURL: tempVideoURL,
            outputURL: tempFinalURL,
            mediaInfo: mediaInfo,
            plan: plan,
            ranges: plan.plannedSegments.map(\.actualRange),
            subtitles: includedSubtitles,
            subtitlePackets: subtitlePackets,
            containerExtension: ext,
            ffmpeg: ffmpeg
        )
        try Task.checkCancellation()
        onProgress(ExportProgress(
            fractionCompleted: 0.96,
            stageDescription: "Verifying Smart Cut output…",
            currentSegment: totalSegs,
            totalSegments: totalSegs
        ))

        let report = try await verifier.verifyExport(
            tempURL: tempFinalURL,
            source: mediaInfo,
            plan: plan,
            expectedSubtitles: expectedSubtitles
        )
        let verified = report.verifiedMediaInfo
        let fileSize = report.fileSize

        try OutputFiles.publish(tempFinalURL, to: plan.outputURL, protecting: [plan.sourceURL])

        onProgress(ExportProgress(
            fractionCompleted: 1.0,
            stageDescription: "Done",
            currentSegment: totalSegs,
            totalSegments: totalSegs,
            bytesWritten: fileSize
        ))

        return ExportResult(
            outputURL: plan.outputURL,
            outputURLs: [plan.outputURL],
            verifiedMediaInfo: verified,
            fileSize: fileSize
        )
    }

    private func extractAndJoinPieces(
        segments: [PlannedSegment],
        sourceURL: URL,
        outputURL: URL,
        workingDir: URL,
        ffmpeg: URL,
        video: VideoStreamInfo,
        audioStreams: [AudioStreamInfo],
        streamIndices: [Int],
        keyframeIndex: KeyframeIndex?,
        sourceRange: CMTimeRange,
        containerExtension: String,
        stripMetadata: Bool,
        tracker: FFmpegProgressParser,
        baseFraction: Double,
        sliceFraction: Double,
        segmentOffset: Int,
        totalSegments: Int,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws {
        var pieceJobs: [(segIndex: Int, piece: ExportPlanner.SmartCutPiece)] = []
        for (idx, seg) in segments.enumerated() {
            let pieces = ExportPlanner.smartCutPieces(for: seg, sourceRange: sourceRange, keyframeIndex: keyframeIndex)
            for piece in pieces {
                pieceJobs.append((idx, piece))
            }
        }

        let totalDurationUs = max(1.0, pieceJobs.reduce(0.0) { $0 + $1.piece.range.duration.seconds * 1_000_000.0 })
        let pieceBudget = pieceJobs.count > 1 ? sliceFraction * 0.85 : sliceFraction
        var elapsedBudget = 0.0
        var pieceNames: [String] = []

        for (pieceCounter, job) in pieceJobs.enumerated() {
            try Task.checkCancellation()
            let pieceName = String(format: "piece_%04d.%@", pieceCounter, containerExtension)
            let pieceURL = workingDir.appendingPathComponent(pieceName)
            pieceNames.append(pieceName)

            let pieceDurUs = max(1.0, job.piece.range.duration.seconds * 1_000_000.0)
            let pieceShare = pieceBudget * (pieceDurUs / totalDurationUs)
            let pieceStartFraction = baseFraction + elapsedBudget
            let currentSegDisplay = segmentOffset + job.segIndex + 1
            let stage = job.piece.reencode
                ? "Re-encoding boundary GOP (\(currentSegDisplay)/\(totalSegments))…"
                : "Copying core GOPs (\(currentSegDisplay)/\(totalSegments))…"

            onProgress(ExportProgress(
                fractionCompleted: pieceStartFraction,
                stageDescription: stage,
                currentSegment: currentSegDisplay,
                totalSegments: totalSegments
            ))

            let args: [String]
            if job.piece.reencode {
                args = reencodePieceArguments(
                    sourceURL: sourceURL,
                    outputURL: pieceURL,
                    range: job.piece.range,
                    video: video,
                    audioStreams: audioStreams,
                    containerExtension: containerExtension,
                    stripMetadata: stripMetadata
                )
            } else {
                let planned = PlannedSegment(index: 0, requestedRange: job.piece.range, actualRange: job.piece.range)
                args = StreamCopyExporter.segmentExtractArguments(
                    sourceURL: sourceURL,
                    segmentOutputURL: pieceURL,
                    segment: planned,
                    sourceRange: sourceRange,
                    streamIndices: streamIndices,
                    stripMetadata: stripMetadata
                )
            }

            _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false) { line in
                if let progress = tracker.parseLine(
                    line,
                    durationMicros: pieceDurUs,
                    baseFraction: pieceStartFraction,
                    sliceFraction: pieceShare,
                    stage: stage,
                    current: currentSegDisplay,
                    total: totalSegments
                ) {
                    onProgress(progress)
                }
            }
            elapsedBudget += pieceShare
        }

        try Task.checkCancellation()

        if pieceNames.count == 1 {
            let onlyPiece = workingDir.appendingPathComponent(pieceNames[0])
            if containerExtension == "mp4" || containerExtension == "m4v" {
                let faststartArgs = [
                    "-nostdin", "-hide_banner", "-y",
                    "-i", onlyPiece.path,
                    "-map", "0", "-c", "copy",
                    "-map_metadata", stripMetadata ? "-1" : "0",
                    "-movflags", "+faststart",
                    outputURL.path
                ]
                _ = try await runner.run(executableURL: ffmpeg, arguments: faststartArgs)
            } else {
                try FileManager.default.moveItem(at: onlyPiece, to: outputURL)
            }
            return
        }

        let joinStart = baseFraction + pieceBudget
        let joinShare = sliceFraction - pieceBudget
        let joinStage = "Joining Smart Cut pieces…"
        onProgress(ExportProgress(
            fractionCompleted: joinStart,
            stageDescription: joinStage,
            currentSegment: totalSegments,
            totalSegments: totalSegments
        ))

        let concatListURL = workingDir.appendingPathComponent("concat.txt")
        let content = pieceNames
            .map { "file '\(FFmpegConcatEscaper.escapePath($0))'" }
            .joined(separator: "\n") + "\n"
        try content.write(to: concatListURL, atomically: true, encoding: .utf8)

        let concatArgs = StreamCopyExporter.concatArguments(
            concatListURL: concatListURL,
            outputURL: outputURL,
            containerExtension: containerExtension,
            stripMetadata: stripMetadata
        )
        _ = try await runner.run(
            executableURL: ffmpeg,
            arguments: concatArgs,
            currentDirectoryURL: workingDir,
            captureStdout: false
        ) { line in
            if let progress = tracker.parseLine(
                line,
                durationMicros: totalDurationUs,
                baseFraction: joinStart,
                sliceFraction: joinShare,
                stage: joinStage,
                current: totalSegments,
                total: totalSegments
            ) {
                onProgress(progress)
            }
        }
    }

    private func completeFile(
        videoURL: URL,
        outputURL: URL,
        mediaInfo: MediaInfo,
        plan: ExportPlan,
        ranges: [CMTimeRange],
        subtitles: [AuxiliaryStreamInfo],
        subtitlePackets: [MediaProbe.SubtitlePacket],
        containerExtension: String,
        ffmpeg: URL
    ) async throws -> [AuxiliaryStreamInfo] {
        let indicesWithPackets = Set(subtitlePackets.lazy.filter { packet in
            ranges.contains(where: packet.overlaps)
        }.map(\.streamIndex))
        let expectedSubtitles = subtitles.filter { indicesWithPackets.contains($0.index) }

        let rotation = plan.rotationDegreesOverride ?? (mediaInfo.primaryVideo?.rotationDegrees ?? 0)
        let restoreRotation = rotation != 0 && ["mp4", "mov", "m4v"].contains(containerExtension)
        let hasExternalTracks = plan.externalAudioURL != nil || plan.externalSubtitleURL != nil

        guard restoreRotation || !expectedSubtitles.isEmpty || hasExternalTracks else {
            try FileManager.default.moveItem(at: videoURL, to: outputURL)
            return expectedSubtitles
        }

        let coreCompletedURL: URL
        if hasExternalTracks {
            coreCompletedURL = outputURL.deletingLastPathComponent()
                .appendingPathComponent("core_complete_\(UUID().uuidString).\(containerExtension)")
        } else {
            coreCompletedURL = outputURL
        }

        if restoreRotation || !expectedSubtitles.isEmpty {
            var args = ["-nostdin", "-hide_banner", "-y"]
            if restoreRotation {
                args.append(contentsOf: ["-display_rotation:v:0", "\(rotation)"])
            }
            args.append(contentsOf: ["-i", videoURL.path])
            if !expectedSubtitles.isEmpty, let lastRange = ranges.last {
                args.append(contentsOf: ["-to", TimeFormatting.formatFFmpegSeconds(lastRange.end), "-i", mediaInfo.url.path])
            }
            args.append(contentsOf: ["-map", "0"])
            for subtitle in expectedSubtitles {
                args.append(contentsOf: ["-map", "1:\(subtitle.index)"])
            }
            args.append(contentsOf: ["-c", "copy", "-map_metadata", plan.stripMetadata ? "-1" : "0"])
            if !expectedSubtitles.isEmpty {
                args.append(contentsOf: ["-bsf:s", Self.subtitleCutFilter(ranges)])
            }
            if ["mp4", "m4v"].contains(containerExtension) {
                args.append(contentsOf: ["-movflags", "+faststart"])
            }
            args.append(coreCompletedURL.path)
            _ = try await runner.run(executableURL: ffmpeg, arguments: args)
        } else {
            try FileManager.default.moveItem(at: videoURL, to: coreCompletedURL)
        }

        if hasExternalTracks {
            let totalDuration = ranges.reduce(CMTime.zero) { CMTimeAdd($0, $1.duration) }
            let attachArgs = StreamCopyExporter.attachExternalTracksArguments(
                videoURL: coreCompletedURL,
                outputURL: outputURL,
                externalAudioURL: plan.externalAudioURL,
                replaceSourceAudio: plan.replaceSourceAudioWithExternal,
                externalSubtitleURL: plan.externalSubtitleURL,
                targetDuration: totalDuration,
                containerExtension: containerExtension,
                sourceVideo: mediaInfo.primaryVideo,
                rotationDegreesOverride: restoreRotation ? rotation : nil,
                stripMetadata: plan.stripMetadata
            )
            _ = try await runner.run(executableURL: ffmpeg, arguments: attachArgs)
            try? FileManager.default.removeItem(at: coreCompletedURL)
        }

        return expectedSubtitles
    }

    private static func subtitleCutFilter(_ ranges: [CMTimeRange]) -> String {
        // Subtitle cues can overlap a cut. Copy each overlapping packet once and map its
        // start and end to the cumulative kept time so cues survive joins and stay in sync.
        let spans = ranges.map { range in
            (
                TimeFormatting.formatFFmpegSeconds(range.start),
                TimeFormatting.formatFFmpegSeconds(range.end),
                TimeFormatting.formatFFmpegSeconds(range.duration)
            )
        }
        let overlaps = spans.map { start, end, _ in
            "lt(pts*tb,\(end))*gt((pts+max(duration,1))*tb,\(start))"
        }.joined(separator: "+")
        let shiftedPTS = spans.map { start, _, duration in
            "clip(PTS-\(start)/TB,0,\(duration)/TB)"
        }.joined(separator: "+")
        let shiftedEnd = spans.map { start, _, duration in
            "clip(PTS+DURATION-\(start)/TB,0,\(duration)/TB)"
        }.joined(separator: "+")
        return "noise=drop='not(\(overlaps))',setts=ts='\(shiftedPTS)':duration='(\(shiftedEnd))-(\(shiftedPTS))'"
    }

    private func reencodePieceArguments(
        sourceURL: URL,
        outputURL: URL,
        range: CMTimeRange,
        video: VideoStreamInfo,
        audioStreams: [AudioStreamInfo],
        containerExtension: String,
        stripMetadata: Bool
    ) -> [String] {
        var args = [
            "-nostdin", "-hide_banner", "-y",
            "-ss", TimeFormatting.formatFFmpegSeconds(range.start),
            "-noautorotate",
            "-i", sourceURL.path,
            "-t", TimeFormatting.formatFFmpegSeconds(range.duration)
        ]

        args.append(contentsOf: ["-map", "0:\(video.index)"])
        for a in audioStreams {
            args.append(contentsOf: ["-map", "0:\(a.index)"])
        }

        let isAppleContainer = ["mp4", "mov", "m4v"].contains(containerExtension.lowercased())
        let codec = video.codecName.lowercased()
        if codec == "hevc" || codec == "h265" {
            var x265Params = "open-gop=0"
            if let level = video.level, level > 0 {
                let major = level / 30
                let minor = (level % 30) / 3
                if major >= 1 && major <= 6 {
                    x265Params += ":level-idc=\(major * 10 + minor)"
                }
            }
            args.append(contentsOf: [
                "-c:v", "libx265",
                "-crf", "20",
                "-preset", "fast",
                "-x265-params", x265Params
            ])
            if isAppleContainer {
                let tag = (video.codecTag == "hev1") ? "hev1" : "hvc1"
                args.append(contentsOf: ["-tag:v", tag])
            }
            if let profile = video.profile?.lowercased(), profile.contains("main") {
                args.append(contentsOf: ["-profile:v", "main"])
            }
        } else {
            args.append(contentsOf: [
                "-c:v", "libx264",
                "-crf", "18",
                "-preset", "fast",
                "-x264-params", "open-gop=0"
            ])
            if let profile = video.profile?.lowercased() {
                if profile.contains("high") {
                    args.append(contentsOf: ["-profile:v", "high"])
                } else if profile.contains("main") {
                    args.append(contentsOf: ["-profile:v", "main"])
                } else if profile.contains("baseline") {
                    args.append(contentsOf: ["-profile:v", "baseline"])
                }
            }
            if let level = video.level, level > 0 {
                let formattedLevel = String(format: "%d.%d", level / 10, level % 10)
                args.append(contentsOf: ["-level:v", formattedLevel])
            }
        }

        if !video.hasBFrames {
            args.append(contentsOf: ["-bf", "0"])
        }

        if let pixFmt = video.pixelFormat, !pixFmt.isEmpty {
            args.append(contentsOf: ["-pix_fmt", pixFmt])
        } else {
            args.append(contentsOf: ["-pix_fmt", "yuv420p"])
        }

        if let sar = video.sampleAspectRatio,
           !sar.isEmpty, sar != "1:1", sar != "0:1", sar != "N/A" {
            args.append(contentsOf: ["-vf", "setsar=\(sar)"])
        }

        if let cp = video.colorPrimaries, !cp.isEmpty, cp != "unknown" {
            args.append(contentsOf: ["-color_primaries", cp])
        }
        if let trc = video.colorTransfer, !trc.isEmpty, trc != "unknown" {
            args.append(contentsOf: ["-color_trc", trc])
        }
        if let cs = video.colorSpace, !cs.isEmpty, cs != "unknown" {
            args.append(contentsOf: ["-colorspace", cs])
        }
        if let cr = video.colorRange, !cr.isEmpty, cr != "unknown" {
            args.append(contentsOf: ["-color_range", cr])
        }

        if isAppleContainer && video.timeBase.denominator > 0 {
            args.append(contentsOf: ["-video_track_timescale", "\(video.timeBase.denominator)"])
        }

        for (outIdx, audio) in audioStreams.enumerated() {
            let audioCodec = audio.codecName.lowercased()
            if audioCodec == "aac" {
                let kbps: Int64
                if let bps = audio.bitRate, bps > 0 {
                    kbps = min(320, max(64, bps / 1000))
                } else {
                    kbps = 192
                }
                args.append(contentsOf: ["-c:a:\(outIdx)", "aac", "-b:a:\(outIdx)", "\(kbps)k"])
                if let sr = audio.sampleRate, sr > 0 {
                    args.append(contentsOf: ["-ar:a:\(outIdx)", "\(sr)"])
                }
                if let ch = audio.channels, ch > 0 {
                    args.append(contentsOf: ["-ac:a:\(outIdx)", "\(ch)"])
                }
            } else {
                args.append(contentsOf: ["-c:a:\(outIdx)", "copy"])
            }
        }

        args.append(contentsOf: [
            "-map_metadata", stripMetadata ? "-1" : "0",
            "-avoid_negative_ts", "make_zero",
            "-progress", "pipe:1",
            "-nostats",
            outputURL.path
        ])
        return args
    }
}
