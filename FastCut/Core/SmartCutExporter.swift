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
        let streamIndices = plan.includedStreamIndices
        let audioStreams = mediaInfo.audioStreams.filter { streamIndices.contains($0.index) }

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

                let baseFrac = Double(idx) / Double(total) * 0.9
                onProgress(ExportProgress(
                    fractionCompleted: baseFrac,
                    stageDescription: "Smart-cutting segment \(idx + 1) of \(total)…",
                    currentSegment: idx + 1,
                    totalSegments: total
                ))

                try await exportSingleSmartSegment(
                    segment: seg,
                    sourceURL: plan.sourceURL,
                    outputURL: outTemp,
                    workingDir: segTempDir,
                    ffmpeg: ffmpeg,
                    video: video,
                    audioStreams: audioStreams,
                    streamIndices: streamIndices,
                    keyframeIndex: keyframeIndex,
                    sourceRange: sourceRange,
                    containerExtension: ext
                )

                let report = try await verifier.verifyExport(
                    tempURL: outTemp,
                    source: mediaInfo,
                    plan: plan,
                    expectedDurationOverride: seg.actualRange.duration
                )
                if firstVerified == nil { firstVerified = report.verifiedMediaInfo }
                totalSize += report.fileSize
                tempOutputs.append(outTemp)
            }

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

            return ExportResult(
                outputURL: plan.outputFileURLs[0],
                outputURLs: plan.outputFileURLs,
                verifiedMediaInfo: firstVerified ?? mediaInfo,
                fileSize: totalSize
            )
        }

        // Single-file Smart Cut: split each kept segment into boundary re-encodes + untouched stream-copy core
        var allPieceFilenames: [String] = []
        let totalSegs = plan.plannedSegments.count
        var pieceCounter = 0

        for (segIndex, seg) in plan.plannedSegments.enumerated() {
            try Task.checkCancellation()
            let pieces = splitIntoPieces(
                segment: seg,
                sourceRange: sourceRange,
                keyframeIndex: keyframeIndex
            )

            for piece in pieces {
                try Task.checkCancellation()
                let pieceName = String(format: "piece_%04d.%@", pieceCounter, ext)
                pieceCounter += 1
                let pieceURL = tempDir.appendingPathComponent(pieceName)
                allPieceFilenames.append(pieceName)

                let frac = min(0.78, Double(segIndex) / Double(max(1, totalSegs)) * 0.78 + 0.05)
                let stage = piece.reencode
                    ? "Re-encoding boundary GOP (\(segIndex + 1)/\(totalSegs))…"
                    : "Copying core GOPs (\(segIndex + 1)/\(totalSegs))…"
                onProgress(ExportProgress(
                    fractionCompleted: frac,
                    stageDescription: stage,
                    currentSegment: segIndex + 1,
                    totalSegments: totalSegs
                ))

                if piece.reencode {
                    let args = reencodePieceArguments(
                        sourceURL: plan.sourceURL,
                        outputURL: pieceURL,
                        range: piece.range,
                        video: video,
                        audioStreams: audioStreams,
                        streamIndices: streamIndices
                    )
                    _ = try await runner.run(executableURL: ffmpeg, arguments: args)
                } else {
                    let planned = PlannedSegment(index: 0, requestedRange: piece.range, actualRange: piece.range)
                    let args = StreamCopyExporter.segmentExtractArguments(
                        sourceURL: plan.sourceURL,
                        segmentOutputURL: pieceURL,
                        segment: planned,
                        sourceRange: sourceRange,
                        streamIndices: streamIndices
                    )
                    _ = try await runner.run(executableURL: ffmpeg, arguments: args)
                }
            }
        }

        try Task.checkCancellation()
        let tempFinalURL = tempDir.appendingPathComponent("smart_final.\(ext)")

        if allPieceFilenames.count == 1 {
            let onlyPiece = tempDir.appendingPathComponent(allPieceFilenames[0])
            if ext == "mp4" || ext == "m4v" {
                let faststartArgs = [
                    "-nostdin", "-hide_banner", "-y",
                    "-i", onlyPiece.path,
                    "-map", "0", "-c", "copy", "-map_metadata", "0",
                    "-movflags", "+faststart",
                    tempFinalURL.path
                ]
                _ = try await runner.run(executableURL: ffmpeg, arguments: faststartArgs)
            } else {
                try fm.moveItem(at: onlyPiece, to: tempFinalURL)
            }
        } else {
            onProgress(ExportProgress(
                fractionCompleted: 0.85,
                stageDescription: "Joining Smart Cut pieces…",
                currentSegment: totalSegs,
                totalSegments: totalSegs
            ))
            let concatListURL = tempDir.appendingPathComponent("concat.txt")
            let content = allPieceFilenames
                .map { "file '\(FFmpegConcatEscaper.escapePath($0))'" }
                .joined(separator: "\n") + "\n"
            try content.write(to: concatListURL, atomically: true, encoding: .utf8)

            let concatArgs = StreamCopyExporter.concatArguments(
                concatListURL: concatListURL,
                outputURL: tempFinalURL,
                containerExtension: ext
            )
            _ = try await runner.run(executableURL: ffmpeg, arguments: concatArgs, currentDirectoryURL: tempDir)
        }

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
            plan: plan
        )
        let verified = report.verifiedMediaInfo
        let fileSize = report.fileSize

        try publishAtomically(from: tempFinalURL, to: plan.outputURL)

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

    private struct Piece {
        let range: CMTimeRange
        let reencode: Bool
    }

    private func splitIntoPieces(
        segment: PlannedSegment,
        sourceRange: CMTimeRange,
        keyframeIndex: KeyframeIndex?
    ) -> [Piece] {
        let start = segment.requestedRange.start
        let end = segment.requestedRange.end

        guard let keyframeIndex, !keyframeIndex.isEmpty else {
            return [Piece(range: segment.requestedRange, reencode: false)]
        }

        let startOnClosedKF: Bool
        if start.isApproximatelyEqual(to: sourceRange.start) {
            startOnClosedKF = true
        } else if let ap = keyframeIndex.accessPoint(near: start) {
            startOnClosedKF = ap.isClosedGOP
        } else {
            startOnClosedKF = false
        }

        let endOnKF = end.isApproximatelyEqual(to: sourceRange.end)
            || (keyframeIndex.nearestAtOrAfter(end)?.pts.isApproximatelyEqual(to: end) ?? false)

        if startOnClosedKF && endOnKF {
            return [Piece(range: segment.requestedRange, reencode: false)]
        }

        var pieces: [Piece] = []
        let copyStart: CMTime
        if startOnClosedKF {
            copyStart = start
        } else if let nextKF = keyframeIndex.next(after: start), CMTimeCompare(nextKF.pts, end) < 0 {
            copyStart = nextKF.pts
            pieces.append(Piece(range: CMTimeRange(start: start, end: copyStart), reencode: true))
        } else {
            return [Piece(range: segment.requestedRange, reencode: true)]
        }

        let copyEnd: CMTime
        if endOnKF {
            copyEnd = end
        } else if let prevKF = keyframeIndex.nearestAtOrBefore(end), CMTimeCompare(prevKF.pts, copyStart) > 0 {
            copyEnd = prevKF.pts
        } else {
            copyEnd = copyStart
        }

        if CMTimeCompare(copyEnd, copyStart) > 0 {
            pieces.append(Piece(range: CMTimeRange(start: copyStart, end: copyEnd), reencode: false))
        }

        if CMTimeCompare(end, copyEnd) > 0 {
            pieces.append(Piece(range: CMTimeRange(start: copyEnd, end: end), reencode: true))
        }

        return pieces
    }

    private func exportSingleSmartSegment(
        segment: PlannedSegment,
        sourceURL: URL,
        outputURL: URL,
        workingDir: URL,
        ffmpeg: URL,
        video: VideoStreamInfo,
        audioStreams: [AudioStreamInfo],
        streamIndices: [Int],
        keyframeIndex: KeyframeIndex?,
        sourceRange: CMTimeRange,
        containerExtension: String
    ) async throws {
        let pieces = splitIntoPieces(segment: segment, sourceRange: sourceRange, keyframeIndex: keyframeIndex)
        var pieceNames: [String] = []

        for (i, piece) in pieces.enumerated() {
            let name = String(format: "p_%03d.%@", i, containerExtension)
            let url = workingDir.appendingPathComponent(name)
            pieceNames.append(name)

            if piece.reencode {
                let args = reencodePieceArguments(
                    sourceURL: sourceURL,
                    outputURL: url,
                    range: piece.range,
                    video: video,
                    audioStreams: audioStreams,
                    streamIndices: streamIndices
                )
                _ = try await runner.run(executableURL: ffmpeg, arguments: args)
            } else {
                let planned = PlannedSegment(index: 0, requestedRange: piece.range, actualRange: piece.range)
                let args = StreamCopyExporter.segmentExtractArguments(
                    sourceURL: sourceURL,
                    segmentOutputURL: url,
                    segment: planned,
                    sourceRange: sourceRange,
                    streamIndices: streamIndices
                )
                _ = try await runner.run(executableURL: ffmpeg, arguments: args)
            }
        }

        if pieceNames.count == 1 {
            try FileManager.default.moveItem(at: workingDir.appendingPathComponent(pieceNames[0]), to: outputURL)
            return
        }

        let concatList = workingDir.appendingPathComponent("concat.txt")
        let content = pieceNames.map { "file '\(FFmpegConcatEscaper.escapePath($0))'" }.joined(separator: "\n") + "\n"
        try content.write(to: concatList, atomically: true, encoding: .utf8)

        let concatArgs = StreamCopyExporter.concatArguments(
            concatListURL: concatList,
            outputURL: outputURL,
            containerExtension: containerExtension
        )
        _ = try await runner.run(executableURL: ffmpeg, arguments: concatArgs, currentDirectoryURL: workingDir)
    }

    private func reencodePieceArguments(
        sourceURL: URL,
        outputURL: URL,
        range: CMTimeRange,
        video: VideoStreamInfo,
        audioStreams: [AudioStreamInfo],
        streamIndices: [Int]
    ) -> [String] {
        var args = [
            "-nostdin", "-hide_banner", "-y",
            "-ss", TimeFormatting.formatFFmpegSeconds(range.start),
            "-i", sourceURL.path,
            "-t", TimeFormatting.formatFFmpegSeconds(range.duration)
        ]

        args.append(contentsOf: ["-map", "0:\(video.index)"])
        for a in audioStreams {
            args.append(contentsOf: ["-map", "0:\(a.index)"])
        }
        _ = streamIndices

        let codec = video.codecName.lowercased()
        if codec == "hevc" || codec == "h265" {
            args.append(contentsOf: [
                "-c:v", "libx265",
                "-crf", "20",
                "-preset", "fast",
                "-tag:v", "hvc1",
                "-x265-params", "open-gop=0"
            ])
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
        }

        if let level = video.level, level > 0 {
            let formattedLevel = String(format: "%d.%d", level / 10, level % 10)
            args.append(contentsOf: ["-level:v", formattedLevel])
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

        if video.timeBase.denominator > 0 {
            args.append(contentsOf: ["-video_track_timescale", "\(video.timeBase.denominator)"])
        }

        if !audioStreams.isEmpty {
            let firstAudio = audioStreams[0]
            let firstAudioCodec = firstAudio.codecName.lowercased()
            if firstAudioCodec == "aac" {
                args.append(contentsOf: ["-c:a", "aac", "-b:a", "192k"])
                if let sr = firstAudio.sampleRate, sr > 0 {
                    args.append(contentsOf: ["-ar", "\(sr)"])
                }
                if let ch = firstAudio.channels, ch > 0 {
                    args.append(contentsOf: ["-ac", "\(ch)"])
                }
            } else {
                args.append(contentsOf: ["-c:a", "copy"])
            }
        }

        args.append(contentsOf: ["-avoid_negative_ts", "make_zero", outputURL.path])
        return args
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
