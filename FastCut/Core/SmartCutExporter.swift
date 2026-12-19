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
        allowOverwrite: Bool = true,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportResult {
        guard plan.canExport else {
            throw StreamCopyExportError.invalidPlan(issue: plan.blockingIssues.first, fallback: "Smart Cut plan is invalid.")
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
                let audioOutput = (!audioStreams.isEmpty && !plan.replaceSourceAudioWithExternal)
                    ? segTempDir.appendingPathComponent("audio.\(ext == "m4v" ? "mp4" : ext)")
                    : nil

                let baseFrac = Double(idx) / Double(total) * 0.90
                let sliceFrac = (1.0 / Double(total)) * 0.85

                try await extractAndJoinVideoPieces(
                    segments: [seg],
                    sourceURL: plan.sourceURL,
                    outputURL: videoOutput,
                    workingDir: segTempDir,
                    ffmpeg: ffmpeg,
                    video: video,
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

                let resolvedAudioURL: URL?
                if let audioOutput {
                    try await extractAudioForSegments(
                        segments: [seg],
                        sourceURL: plan.sourceURL,
                        outputURL: audioOutput,
                        workingDir: segTempDir,
                        ffmpeg: ffmpeg,
                        audioStreams: audioStreams,
                        sourceRange: sourceRange,
                        containerExtension: ext,
                        stripMetadata: plan.stripMetadata
                    )
                    resolvedAudioURL = audioOutput
                } else {
                    resolvedAudioURL = nil
                }

                let expectedSubtitles = try await completeFile(
                    videoURL: videoOutput,
                    audioURL: resolvedAudioURL,
                    outputURL: outTemp,
                    workingDir: segTempDir,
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
        let audioTempExt = (ext == "m4v") ? "mp4" : ext
        let tempAudioURL: URL? = (!audioStreams.isEmpty && !plan.replaceSourceAudioWithExternal)
            ? tempDir.appendingPathComponent("smart_audio.\(audioTempExt)")
            : nil
        let tempFinalURL = tempDir.appendingPathComponent("smart_final.\(ext)")

        try await extractAndJoinVideoPieces(
            segments: plan.plannedSegments,
            sourceURL: plan.sourceURL,
            outputURL: tempVideoURL,
            workingDir: tempDir,
            ffmpeg: ffmpeg,
            video: video,
            keyframeIndex: keyframeIndex,
            sourceRange: sourceRange,
            containerExtension: ext,
            stripMetadata: plan.stripMetadata,
            tracker: tracker,
            baseFraction: 0.02,
            sliceFraction: tempAudioURL == nil ? 0.88 : 0.80,
            segmentOffset: 0,
            totalSegments: totalSegs,
            onProgress: onProgress
        )

        if let tempAudioURL {
            onProgress(ExportProgress(
                fractionCompleted: 0.84,
                stageDescription: "Copying audio segments…",
                currentSegment: totalSegs,
                totalSegments: totalSegs
            ))
            try await extractAudioForSegments(
                segments: plan.plannedSegments,
                sourceURL: plan.sourceURL,
                outputURL: tempAudioURL,
                workingDir: tempDir,
                ffmpeg: ffmpeg,
                audioStreams: audioStreams,
                sourceRange: sourceRange,
                containerExtension: ext,
                stripMetadata: plan.stripMetadata
            )
        }

        let expectedSubtitles = try await completeFile(
            videoURL: tempVideoURL,
            audioURL: tempAudioURL,
            outputURL: tempFinalURL,
            workingDir: tempDir,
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

        try OutputFiles.publish(tempFinalURL, to: plan.outputURL, protecting: [plan.sourceURL], allowOverwrite: allowOverwrite)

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

    private func extractAndJoinVideoPieces(
        segments: [PlannedSegment],
        sourceURL: URL,
        outputURL: URL,
        workingDir: URL,
        ffmpeg: URL,
        video: VideoStreamInfo,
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
        var pieceJobs: [(segIndex: Int, piece: ExportPlanner.SmartCutPiece, followedByCopiedPiece: Bool)] = []
        for (idx, seg) in segments.enumerated() {
            let pieces = ExportPlanner.smartCutPieces(for: seg, sourceRange: sourceRange, keyframeIndex: keyframeIndex)
            for pIdx in pieces.indices {
                let piece = pieces[pIdx]
                let followedByCopied = (pIdx + 1 < pieces.count) && piece.reencode && !pieces[pIdx + 1].reencode
                pieceJobs.append((idx, piece, followedByCopied))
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
                args = reencodeVideoPieceArguments(
                    sourceURL: sourceURL,
                    outputURL: pieceURL,
                    range: job.piece.range,
                    video: video,
                    keyframeIndex: keyframeIndex,
                    sourceRange: sourceRange,
                    containerExtension: containerExtension,
                    stripMetadata: stripMetadata,
                    followedByCopiedPiece: job.followedByCopiedPiece
                )
            } else {
                let planned = PlannedSegment(index: 0, requestedRange: job.piece.range, actualRange: job.piece.range)
                args = StreamCopyExporter.segmentExtractArguments(
                    sourceURL: sourceURL,
                    segmentOutputURL: pieceURL,
                    segment: planned,
                    sourceRange: sourceRange,
                    streamIndices: [video.index],
                    sourceVideo: video,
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
            try FileManager.default.moveItem(at: onlyPiece, to: outputURL)
            return
        }

        let joinStart = baseFraction + pieceBudget
        let joinShare = sliceFraction - pieceBudget
        let joinStage = "Joining Smart Cut video pieces…"
        onProgress(ExportProgress(
            fractionCompleted: joinStart,
            stageDescription: joinStage,
            currentSegment: totalSegments,
            totalSegments: totalSegments
        ))

        let concatListURL = workingDir.appendingPathComponent("video_concat.txt")
        let content = pieceNames
            .map { "file '\(FFmpegConcatEscaper.escapePath($0))'" }
            .joined(separator: "\n") + "\n"
        try content.write(to: concatListURL, atomically: true, encoding: .utf8)

        let concatArgs = StreamCopyExporter.concatArguments(
            concatListURL: concatListURL,
            outputURL: outputURL,
            containerExtension: containerExtension,
            sourceVideo: video,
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

    private func extractAudioForSegments(
        segments: [PlannedSegment],
        sourceURL: URL,
        outputURL: URL,
        workingDir: URL,
        ffmpeg: URL,
        audioStreams: [AudioStreamInfo],
        sourceRange: CMTimeRange,
        containerExtension: String,
        stripMetadata: Bool
    ) async throws {
        let audioExt = (containerExtension == "m4v") ? "mp4" : containerExtension
        let audioIndices = audioStreams.map(\.index)

        if segments.count == 1 {
            let args = StreamCopyExporter.audioExtractArguments(
                sourceURL: sourceURL,
                outputURL: outputURL,
                segment: segments[0],
                sourceRange: sourceRange,
                audioStreamIndices: audioIndices,
                containerExtension: audioExt,
                stripMetadata: stripMetadata
            )
            _ = try await runner.run(executableURL: ffmpeg, arguments: args)
            return
        }

        var audioNames: [String] = []
        for (idx, seg) in segments.enumerated() {
            try Task.checkCancellation()
            let audioName = String(format: "audio_seg_%04d.%@", idx, audioExt)
            let segAudioURL = workingDir.appendingPathComponent(audioName)
            let args = StreamCopyExporter.audioExtractArguments(
                sourceURL: sourceURL,
                outputURL: segAudioURL,
                segment: seg,
                sourceRange: sourceRange,
                audioStreamIndices: audioIndices,
                containerExtension: audioExt,
                stripMetadata: stripMetadata
            )
            _ = try await runner.run(executableURL: ffmpeg, arguments: args)
            audioNames.append(audioName)
        }

        let audioConcatList = workingDir.appendingPathComponent("audio_concat.txt")
        let listContent = audioNames
            .map { "file '\(FFmpegConcatEscaper.escapePath($0))'" }
            .joined(separator: "\n") + "\n"
        try listContent.write(to: audioConcatList, atomically: true, encoding: .utf8)

        let concatArgs = [
            "-nostdin", "-hide_banner", "-y",
            "-f", "concat",
            "-safe", "0",
            "-i", audioConcatList.path,
            "-map", "0:a",
            "-c:a", "copy",
            "-map_metadata", stripMetadata ? "-1" : "0",
            outputURL.path
        ]
        _ = try await runner.run(
            executableURL: ffmpeg,
            arguments: concatArgs,
            currentDirectoryURL: workingDir
        )
    }

    private func completeFile(
        videoURL: URL,
        audioURL: URL?,
        outputURL: URL,
        workingDir: URL,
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
        let needsFaststartOnly = ["mp4", "m4v"].contains(containerExtension) && audioURL == nil && !restoreRotation && expectedSubtitles.isEmpty && !hasExternalTracks

        guard audioURL != nil || restoreRotation || !expectedSubtitles.isEmpty || hasExternalTracks || needsFaststartOnly else {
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

        if audioURL != nil || restoreRotation || !expectedSubtitles.isEmpty || needsFaststartOnly {
            let isChronological = zip(ranges, ranges.dropFirst()).allSatisfy {
                CMTimeCompare($0.end, $1.start) <= 0
            }

            var reorderedSubInputs: [(url: URL, initialOffset: CMTime)] = []
            if !expectedSubtitles.isEmpty && !isChronological {
                for subtitle in expectedSubtitles {
                    if let extracted = try await extractReorderedSubtitleStream(
                        subtitle: subtitle,
                        ranges: ranges,
                        subtitlePackets: subtitlePackets,
                        mediaInfo: mediaInfo,
                        workingDir: workingDir,
                        containerExtension: containerExtension,
                        ffmpeg: ffmpeg
                    ) {
                        reorderedSubInputs.append(extracted)
                    }
                }
            }

            var args = ["-nostdin", "-hide_banner", "-y"]
            if restoreRotation {
                args.append(contentsOf: ["-display_rotation:v:0", "\(rotation)"])
            }
            args.append(contentsOf: ["-i", videoURL.path])

            var nextInput = 1
            var audioInputIdx: Int?
            if let audioURL {
                args.append(contentsOf: ["-i", audioURL.path])
                audioInputIdx = nextInput
                nextInput += 1
            }

            var subInputIdx: Int?
            var reorderedSubInputIndices: [Int] = []
            if !expectedSubtitles.isEmpty && isChronological {
                if let maxEnd = ranges.map(\.end).max() {
                    args.append(contentsOf: ["-to", TimeFormatting.formatFFmpegSeconds(maxEnd), "-i", mediaInfo.url.path])
                    subInputIdx = nextInput
                    nextInput += 1
                }
            } else if !reorderedSubInputs.isEmpty {
                for item in reorderedSubInputs {
                    if item.initialOffset > .zero {
                        args.append(contentsOf: ["-itsoffset", TimeFormatting.formatFFmpegSeconds(item.initialOffset)])
                    }
                    args.append(contentsOf: ["-i", item.url.path])
                    reorderedSubInputIndices.append(nextInput)
                    nextInput += 1
                }
            }

            args.append(contentsOf: ["-map", "0:v:0"])
            if let audioInputIdx {
                args.append(contentsOf: ["-map", "\(audioInputIdx):a"])
            }
            if let subInputIdx {
                for subtitle in expectedSubtitles {
                    args.append(contentsOf: ["-map", "\(subInputIdx):\(subtitle.index)"])
                }
            } else {
                for inputIdx in reorderedSubInputIndices {
                    args.append(contentsOf: ["-map", "\(inputIdx):s:0"])
                }
            }

            args.append(contentsOf: ["-c", "copy", "-map_metadata", plan.stripMetadata ? "-1" : "0"])
            if subInputIdx != nil {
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

    private func extractReorderedSubtitleStream(
        subtitle: AuxiliaryStreamInfo,
        ranges: [CMTimeRange],
        subtitlePackets: [MediaProbe.SubtitlePacket],
        mediaInfo: MediaInfo,
        workingDir: URL,
        containerExtension: String,
        ffmpeg: URL
    ) async throws -> (url: URL, initialOffset: CMTime)? {
        var activeEntries: [(range: CMTimeRange, outputOffset: CMTime)] = []
        var offsetCursor = CMTime.zero
        for range in ranges {
            let hasOverlap = subtitlePackets.contains {
                $0.streamIndex == subtitle.index && $0.overlaps(range)
            }
            if hasOverlap {
                activeEntries.append((range: range, outputOffset: offsetCursor))
            }
            offsetCursor = CMTimeAdd(offsetCursor, range.duration)
        }
        guard !activeEntries.isEmpty else { return nil }

        let subExt = (containerExtension == "m4v") ? "mp4" : containerExtension
        if activeEntries.count == 1 {
            let entry = activeEntries[0]
            let outURL = workingDir.appendingPathComponent("sub_s\(subtitle.index)_single.\(subExt)")
            let args = [
                "-nostdin", "-hide_banner", "-y",
                "-to", TimeFormatting.formatFFmpegSeconds(entry.range.end),
                "-i", mediaInfo.url.path,
                "-map", "0:\(subtitle.index)",
                "-vn", "-an",
                "-c:s", "copy",
                "-bsf:s", Self.subtitleCutFilter([entry.range]),
                outURL.path
            ]
            _ = try await runner.run(executableURL: ffmpeg, arguments: args)
            return (outURL, entry.outputOffset)
        }

        var concatLines: [String] = []
        for idx in activeEntries.indices {
            let entry = activeEntries[idx]
            let pieceName = "sub_s\(subtitle.index)_p\(idx).\(subExt)"
            let pieceURL = workingDir.appendingPathComponent(pieceName)
            let args = [
                "-nostdin", "-hide_banner", "-y",
                "-to", TimeFormatting.formatFFmpegSeconds(entry.range.end),
                "-i", mediaInfo.url.path,
                "-map", "0:\(subtitle.index)",
                "-vn", "-an",
                "-c:s", "copy",
                "-bsf:s", Self.subtitleCutFilter([entry.range]),
                pieceURL.path
            ]
            _ = try await runner.run(executableURL: ffmpeg, arguments: args)

            let spanToNext: CMTime = (idx + 1 < activeEntries.count)
                ? CMTimeSubtract(activeEntries[idx + 1].outputOffset, entry.outputOffset)
                : entry.range.duration
            concatLines.append("file '\(FFmpegConcatEscaper.escapePath(pieceName))'")
            concatLines.append("duration \(TimeFormatting.formatFFmpegSeconds(max(CMTime(value: 1, timescale: 1000), spanToNext)))")
        }

        let concatListURL = workingDir.appendingPathComponent("sub_s\(subtitle.index)_concat.txt")
        try (concatLines.joined(separator: "\n") + "\n")
            .write(to: concatListURL, atomically: true, encoding: .utf8)

        let joinedURL = workingDir.appendingPathComponent("sub_s\(subtitle.index)_joined.\(subExt)")
        let concatArgs = [
            "-nostdin", "-hide_banner", "-y",
            "-f", "concat",
            "-safe", "0",
            "-i", concatListURL.path,
            "-map", "0:s:0",
            "-c:s", "copy",
            joinedURL.path
        ]
        _ = try await runner.run(
            executableURL: ffmpeg,
            arguments: concatArgs,
            currentDirectoryURL: workingDir
        )
        return (joinedURL, activeEntries[0].outputOffset)
    }

    private func reencodeVideoPieceArguments(
        sourceURL: URL,
        outputURL: URL,
        range: CMTimeRange,
        video: VideoStreamInfo,
        keyframeIndex: KeyframeIndex?,
        sourceRange: CMTimeRange,
        containerExtension: String,
        stripMetadata: Bool,
        followedByCopiedPiece: Bool
    ) -> [String] {
        let nominalFPS = max(1.0, min(240.0, video.nominalFPS ?? 30.0))
        let frameDurSec = 1.0 / nominalFPS
        let rawDurSec = max(0.001, range.duration.seconds)
        let effectiveDurSec: Double
        if followedByCopiedPiece && rawDurSec > frameDurSec * 0.5 {
            let epsilon = min(0.015, max(0.002, frameDurSec * 0.25))
            effectiveDurSec = max(0.001, rawDurSec - epsilon)
        } else {
            effectiveDurSec = rawDurSec
        }

        var args = [
            "-nostdin", "-hide_banner", "-y"
        ]
        if keyframeIndex?.hasOpenGOP == true && range.start.seconds > 0.05 {
            let priorKF = keyframeIndex?.previous(before: range.start)?.pts.seconds
            let twoBackKF = priorKF.flatMap {
                keyframeIndex?.previous(before: CMTime(seconds: $0, preferredTimescale: 60_000))?.pts.seconds
            }
            let inputSeekSec = max(
                0.0,
                max(
                    sourceRange.start.seconds,
                    min(twoBackKF ?? max(0.0, (priorKF ?? range.start.seconds) - 1.0), range.start.seconds - 1.5)
                )
            )
            let outputSeekSec = max(0.0, range.start.seconds - inputSeekSec)
            if inputSeekSec > 0.0005 {
                args.append(contentsOf: ["-ss", String(format: "%.6f", inputSeekSec)])
            }
            args.append(contentsOf: ["-noautorotate", "-i", sourceURL.path])
            if outputSeekSec > 0.0005 {
                args.append(contentsOf: ["-ss", String(format: "%.6f", outputSeekSec)])
            }
        } else {
            args.append(contentsOf: [
                "-ss", TimeFormatting.formatFFmpegSeconds(range.start),
                "-noautorotate",
                "-i", sourceURL.path
            ])
        }
        let encoderTimeBase = (video.timeBase.numerator > 0 && video.timeBase.denominator > 0)
            ? "\(video.timeBase.numerator)/\(video.timeBase.denominator)"
            : "1/90000"
        args.append(contentsOf: [
            "-t", String(format: "%.6f", effectiveDurSec),
            "-map", "0:\(video.index)",
            "-an", "-sn", "-dn",
            "-fps_mode", "passthrough",
            "-enc_time_base", encoderTimeBase
        ])

        let isAppleContainer = ["mp4", "mov", "m4v"].contains(containerExtension.lowercased())
        let codec = video.codecName.lowercased()
        if codec == "vp9" {
            args.append(contentsOf: [
                "-c:v", "libvpx-vp9",
                "-crf", "24",
                "-b:v", "0",
                "-deadline", "good",
                "-cpu-used", "4",
                "-row-mt", "1"
            ])
        } else if codec == "hevc" || codec == "h265" {
            var x265Params = isAppleContainer ? "open-gop=0" : "open-gop=0:repeat-headers=1"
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
            if let profile = video.profile?.lowercased(), profile == "main" {
                args.append(contentsOf: ["-profile:v", "main"])
            }
            if !video.hasBFrames {
                args.append(contentsOf: ["-bf", "0"])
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
            if !video.hasBFrames {
                args.append(contentsOf: ["-bf", "0"])
            }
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
