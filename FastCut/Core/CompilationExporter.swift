import CoreMedia
import Foundation

public final class CompilationExporter: Sendable {
    private let runner: ProcessRunner
    private let probe: MediaProbe
    private let streamCopyExporter: StreamCopyExporter
    private let ffmpegURL: URL?
    private let ffprobeURL: URL?

    private static let hardwareCacheLock = NSLock()
    private static nonisolated(unsafe) var hardwareEncoderCache: [String: Bool] = [:]

    public init(
        runner: ProcessRunner = ProcessRunner(),
        probe: MediaProbe? = nil,
        streamCopyExporter: StreamCopyExporter? = nil,
        ffmpegURL: URL? = nil,
        ffprobeURL: URL? = nil
    ) {
        self.runner = runner
        let resolvedProbe = probe ?? MediaProbe(runner: runner, ffprobeURL: ffprobeURL)
        self.probe = resolvedProbe
        self.streamCopyExporter = streamCopyExporter ?? StreamCopyExporter(
            runner: runner,
            probe: resolvedProbe,
            ffmpegURL: ffmpegURL,
            ffprobeURL: ffprobeURL
        )
        self.ffmpegURL = ffmpegURL
        self.ffprobeURL = ffprobeURL
    }

    // MARK: - FFMETADATA1 Chapter Helpers

    public static func escapeFFMetadataValue(_ raw: String) -> String {
        var result = raw.replacingOccurrences(of: "\\", with: "\\\\")
        result = result.replacingOccurrences(of: "=", with: "\\=")
        result = result.replacingOccurrences(of: ";", with: "\\;")
        result = result.replacingOccurrences(of: "#", with: "\\#")
        result = result.replacingOccurrences(of: "\r\n", with: " ")
        result = result.replacingOccurrences(of: "\n", with: " ")
        result = result.replacingOccurrences(of: "\r", with: " ")
        return result
    }

    public static func buildChapterEntries(
        for clips: [CompilationClip],
        pieceDurations: [Double],
        mode: CompilationChapterMode,
        calendar: Calendar = .current
    ) -> [(title: String, durationSeconds: Double)] {
        guard mode != .none, !clips.isEmpty else { return [] }
        let paired = zip(clips, pieceDurations)

        switch mode {
        case .none:
            return []
        case .perClip:
            return paired.compactMap { clip, dur in
                guard dur > 0.01 else { return nil }
                let stem = clip.url.deletingPathExtension().lastPathComponent
                let title = stem.isEmpty ? clip.url.lastPathComponent : stem
                return (title: title, durationSeconds: dur)
            }
        case .perDay:
            let dayFormatter = DateFormatter()
            dayFormatter.locale = Locale(identifier: "en_US_POSIX")
            dayFormatter.calendar = calendar
            dayFormatter.timeZone = calendar.timeZone
            dayFormatter.dateFormat = "yyyy-MM-dd"

            var result: [(title: String, durationSeconds: Double)] = []
            for (idx, (clip, dur)) in paired.enumerated() {
                guard dur > 0.01 else { continue }
                let label: String
                if let date = clip.displayDate {
                    label = dayFormatter.string(from: date)
                } else {
                    label = "Clip \(idx + 1)"
                }
                if let last = result.last, last.title == label {
                    result[result.count - 1].durationSeconds += dur
                } else {
                    result.append((title: label, durationSeconds: dur))
                }
            }
            return result
        }
    }

    public static func buildFFMetadataChapters(entries: [(title: String, durationSeconds: Double)]) -> String {
        var lines = [";FFMETADATA1"]
        var cursorMs: Int64 = 0
        for entry in entries {
            let durMs = max(1, Int64((entry.durationSeconds * 1000.0).rounded()))
            let startMs = cursorMs
            let endMs = cursorMs + durMs
            cursorMs = endMs
            lines.append("[CHAPTER]")
            lines.append("TIMEBASE=1/1000")
            lines.append("START=\(startMs)")
            lines.append("END=\(endMs)")
            lines.append("title=\(escapeFFMetadataValue(entry.title))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - FFmpeg Argument Builders

    public static func normalizeSegmentArguments(
        sourceURL: URL,
        outputURL: URL,
        segmentRange: CMTimeRange,
        sourceStartTime: CMTime = .zero,
        targetWidth: Int,
        targetHeight: Int,
        targetFPS: Double,
        aspectPolicy: NormalizationAspectPolicy,
        userRotationDeltaDegrees: Int = 0,
        selectedAudioStreamIndices: [Int],
        stripMetadata: Bool = false,
        codec: NormalizationCodec,
        quality: Int,
        useHardwareEncoder: Bool
    ) -> [String] {
        let evenW = max(2, targetWidth & ~1)
        let evenH = max(2, targetHeight & ~1)
        let clampedQuality = min(100, max(10, quality))
        let fpsString = formatFPSForFilter(targetFPS)

        var args = ["-nostdin", "-hide_banner", "-y", "-xerror"]
        let effectiveSourceStart = sourceStartTime.isValidNumeric ? sourceStartTime : .zero
        let seekOffset = max(.zero, CMTimeSubtract(segmentRange.start, effectiveSourceStart))
        if seekOffset > .fastCutTolerance {
            args += ["-ss", TimeFormatting.formatFFmpegSeconds(seekOffset)]
        }
        args += ["-i", sourceURL.path]

        let durationSec = max(0.01, segmentRange.duration.seconds)
        if selectedAudioStreamIndices.isEmpty {
            args += [
                "-f", "lavfi",
                "-t", String(format: "%.6f", durationSec),
                "-i", "anullsrc=channel_layout=stereo:sample_rate=48000"
            ]
        }

        args += ["-t", String(format: "%.6f", durationSec)]

        var filters: [String] = []
        let normRot = EditSession.normalizeRotation(userRotationDeltaDegrees)
        switch normRot {
        case -90, 270:
            // FastCut stores clockwise rotation as -90; FFmpeg transpose=1 rotates 90° CW.
            filters.append("transpose=1")
        case 180, -180:
            filters.append("hflip,vflip")
        case 90, -270:
            // FastCut stores counter-clockwise rotation as +90; FFmpeg transpose=2 rotates 90° CCW.
            filters.append("transpose=2")
        default:
            break
        }

        switch aspectPolicy {
        case .fit:
            filters.append("scale=\(evenW):\(evenH):force_original_aspect_ratio=decrease")
            filters.append("pad=\(evenW):\(evenH):(ow-iw)/2:(oh-ih)/2:black")
        case .fill:
            filters.append("scale=\(evenW):\(evenH):force_original_aspect_ratio=increase")
            filters.append("crop=\(evenW):\(evenH)")
        }
        filters.append("fps=\(fpsString)")
        filters.append("setsar=1")
        filters.append("format=yuv420p")

        if selectedAudioStreamIndices.count > 1 {
            let videoFilter = "[0:v:0]\(filters.joined(separator: ","))[vout]"
            let audioInputs = selectedAudioStreamIndices.map { "[0:\($0)]" }.joined()
            let audioFilter = "\(audioInputs)amix=inputs=\(selectedAudioStreamIndices.count):normalize=0,aresample=async=1:first_pts=0[aout]"
            args += ["-filter_complex", "\(videoFilter);\(audioFilter)"]
            args += ["-map", "[vout]", "-map", "[aout]"]
            args += ["-c:a", "aac", "-b:a", "192k", "-ar", "48000", "-ac", "2"]
        } else {
            args += ["-vf", filters.joined(separator: ",")]
            args += ["-map", "0:v:0"]
            if let onlyAudioIdx = selectedAudioStreamIndices.first {
                args += [
                    "-map", "0:\(onlyAudioIdx)",
                    "-c:a", "aac",
                    "-b:a", "192k",
                    "-ar", "48000",
                    "-ac", "2",
                    "-af", "aresample=async=1:first_pts=0"
                ]
            } else {
                args += [
                    "-map", "1:a:0",
                    "-c:a", "aac",
                    "-b:a", "192k",
                    "-ar", "48000",
                    "-ac", "2"
                ]
            }
        }

        if stripMetadata {
            args += ["-map_metadata", "-1", "-map_chapters", "-1", "-metadata", "location="]
        }

        if useHardwareEncoder {
            switch codec {
            case .hevc:
                args += [
                    "-c:v", "hevc_videotoolbox",
                    "-q:v", "\(clampedQuality)",
                    "-tag:v", "hvc1",
                    "-pix_fmt", "yuv420p"
                ]
            case .h264:
                args += [
                    "-c:v", "h264_videotoolbox",
                    "-q:v", "\(clampedQuality)",
                    "-pix_fmt", "yuv420p"
                ]
            }
        } else {
            switch codec {
            case .hevc:
                let crf = softwareCRF(forQuality: clampedQuality, hevc: true)
                args += [
                    "-c:v", "libx265",
                    "-crf", "\(crf)",
                    "-preset", "fast",
                    "-tag:v", "hvc1",
                    "-pix_fmt", "yuv420p"
                ]
            case .h264:
                let crf = softwareCRF(forQuality: clampedQuality, hevc: false)
                args += [
                    "-c:v", "libx264",
                    "-crf", "\(crf)",
                    "-preset", "fast",
                    "-pix_fmt", "yuv420p"
                ]
            }
        }

        // Normalize always outputs 8-bit yuv420p SDR; tag explicitly as BT.709 so HDR sources are never mislabeled as 8-bit HDR10/PQ.
        args += [
            "-colorspace", "bt709",
            "-color_primaries", "bt709",
            "-color_trc", "bt709",
            "-color_range", "tv"
        ]

        let ext = outputURL.pathExtension.lowercased()
        if ["mp4", "mov", "m4v"].contains(ext) {
            args += ["-video_track_timescale", "90000", "-movflags", "+faststart"]
        }
        args += ["-avoid_negative_ts", "make_zero"]
        args += ["-progress", "pipe:1", "-nostats", outputURL.path]
        return args
    }

    public static func concatCompilationArguments(
        concatListURL: URL,
        chaptersMetadataURL: URL?,
        outputURL: URL,
        containerExtension: String,
        sourceVideo: VideoStreamInfo? = nil,
        isAudioOnly: Bool = false,
        stripMetadata: Bool = false
    ) -> [String] {
        var args = [
            "-nostdin", "-hide_banner", "-y",
            "-f", "concat",
            "-safe", "0",
            "-i", concatListURL.path
        ]
        if let chaptersMetadataURL {
            args += ["-i", chaptersMetadataURL.path]
        }

        if isAudioOnly {
            args += ["-vn", "-map", "0:a"]
        } else {
            args += ["-map", "0:v:0", "-map", "0:a?"]
        }
        args += ["-c", "copy", "-map_metadata", stripMetadata ? "-1" : "0"]
        if stripMetadata {
            args += ["-metadata", "location="]
        }
        if chaptersMetadataURL != nil {
            args += ["-map_chapters", "1"]
        }

        let ext = containerExtension.lowercased()
        if ["mp4", "m4v", "m4a"].contains(ext) {
            args += ["-movflags", "+faststart"]
            if !isAudioOnly, ["mp4", "m4v"].contains(ext),
               let tb = sourceVideo?.timeBase, tb.numerator == 1, tb.denominator > 0 {
                args += ["-video_track_timescale", "\(tb.denominator)"]
            }
        } else if ext == "mp3" {
            args += ["-id3v2_version", "3"]
        } else if ext == "aiff" || ext == "aif" {
            args += ["-write_id3v2", "1"]
        }

        if !isAudioOnly {
            args += StreamCopyHDR.muxerArguments(container: ext, video: sourceVideo)
        }
        args += ["-progress", "pipe:1", "-nostats", outputURL.path]
        return args
    }

    // MARK: - Main Export Entry Point

    public func export(
        plan: CompilationExportPlan,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportResult {
        guard plan.canExport else {
            let reason = plan.generalBlockingIssues.first
                ?? plan.blockingStreamCopyIssues.first?.message
                ?? "Compilation export plan is invalid."
            throw StreamCopyExportError.invalidPlan(reason)
        }
        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }

        let fm = FileManager.default
        // Fail fast if any source clip disappeared or became unreadable between planning and export.
        for clip in plan.clips {
            if clip.isMissing || !fm.fileExists(atPath: clip.url.path) {
                throw StreamCopyExportError.invalidPlan("Source clip “\(clip.url.lastPathComponent)” is missing or unavailable.")
            }
        }

        let destDir = plan.outputURL.deletingLastPathComponent()
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        let tempDir = destDir.appendingPathComponent(".fastcut-compilation-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempDir)
        }

        let ext = plan.containerExtension.isEmpty ? "mp4" : plan.containerExtension.lowercased()
        let isAudioOnly = plan.clips.first?.mediaInfo?.isAudioOnly == true

        let outputURL: URL
        let pieceDurations: [Double]
        let pieceURLs: [URL]

        switch plan.exportMode {
        case .streamCopy:
            (pieceURLs, pieceDurations) = try await prepareStreamCopyPieces(
                plan: plan,
                ffmpeg: ffmpeg,
                tempDir: tempDir,
                containerExtension: ext,
                isAudioOnly: isAudioOnly,
                onProgress: onProgress
            )
            outputURL = try await finalizeConcatenation(
                pieceURLs: pieceURLs,
                pieceDurations: pieceDurations,
                plan: plan,
                ffmpeg: ffmpeg,
                tempDir: tempDir,
                containerExtension: ext,
                isAudioOnly: isAudioOnly,
                preserveHDRFromReference: true,
                onProgress: onProgress
            )

        case .normalizeEncode:
            if isAudioOnly {
                (pieceURLs, pieceDurations) = try await prepareStreamCopyPieces(
                    plan: plan,
                    ffmpeg: ffmpeg,
                    tempDir: tempDir,
                    containerExtension: ext,
                    isAudioOnly: true,
                    onProgress: onProgress
                )
            } else {
                (pieceURLs, pieceDurations) = try await prepareNormalizedPieces(
                    plan: plan,
                    ffmpeg: ffmpeg,
                    tempDir: tempDir,
                    containerExtension: ext,
                    onProgress: onProgress
                )
            }
            outputURL = try await finalizeConcatenation(
                pieceURLs: pieceURLs,
                pieceDurations: pieceDurations,
                plan: plan,
                ffmpeg: ffmpeg,
                tempDir: tempDir,
                containerExtension: ext,
                isAudioOnly: isAudioOnly,
                preserveHDRFromReference: false,
                onProgress: onProgress
            )
        }

        try Task.checkCancellation()
        onProgress(ExportProgress(
            fractionCompleted: 0.96,
            stageDescription: "Verifying compilation…",
            currentSegment: plan.clips.count,
            totalSegments: plan.clips.count
        ))

        let anyStripMetadata = plan.clips.contains { $0.session?.stripMetadata == true }

        let verified: MediaInfo
        let fileSize: Int64
        let expectedTotalDuration = pieceDurations.reduce(0.0, +)

        if !isAudioOnly, plan.exportMode == .streamCopy, let refVideo = plan.clips.first?.mediaInfo?.primaryVideo {
            try StreamCopyHDR.restoreMOVMetadata(in: outputURL, video: refVideo)
        }

        let attrs = try fm.attributesOfItem(atPath: outputURL.path)
        fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize > 0 else {
            throw StreamCopyExportError.verificationFailed("Compilation output file is empty.")
        }

        verified = try await probe.probe(url: outputURL, includeAudioPackets: false)
        if isAudioOnly {
            guard verified.primaryAudio != nil else {
                throw StreamCopyExportError.verificationFailed("Compilation output contains no readable audio stream.")
            }
        } else {
            guard verified.primaryVideo != nil else {
                throw StreamCopyExportError.verificationFailed("Compilation output contains no readable video stream.")
            }
            if plan.exportMode == .normalizeEncode, let tw = plan.resolvedTargetWidth, let th = plan.resolvedTargetHeight, let ov = verified.primaryVideo {
                if ov.width != tw || ov.height != th {
                    throw StreamCopyExportError.verificationFailed("Normalized output resolution mismatch (\(ov.width)×\(ov.height) vs \(tw)×\(th)).")
                }
            }
        }

        // Strict duration & A/V sync verification before publishing over any destination.
        if expectedTotalDuration > 0.1 {
            let fps = verified.primaryVideo?.nominalFPS ?? 25.0
            let tolerance = max(0.35, 2.0 / fps) + 0.03 * Double(max(1, pieceURLs.count))
            let actualContainerDur = verified.duration.seconds
            if !verified.duration.isValidNumeric || actualContainerDur <= 0 || abs(actualContainerDur - expectedTotalDuration) > tolerance {
                throw StreamCopyExportError.verificationFailed(
                    String(format: "Compilation duration mismatch (expected %.2fs, got %.2fs).", expectedTotalDuration, actualContainerDur)
                )
            }
            if let vDur = verified.primaryVideo?.duration, vDur.isValidNumeric, vDur.seconds > 0 {
                if abs(vDur.seconds - expectedTotalDuration) > tolerance {
                    throw StreamCopyExportError.verificationFailed(
                        String(format: "Compilation video stream duration mismatch (expected %.2fs, got %.2fs).", expectedTotalDuration, vDur.seconds)
                    )
                }
                if let aDur = verified.primaryAudio?.duration, aDur.isValidNumeric, aDur.seconds > 0 {
                    if abs(vDur.seconds - aDur.seconds) > max(0.6, tolerance) {
                        throw StreamCopyExportError.verificationFailed(
                            String(format: "Compilation video/audio duration mismatch (video %.2fs vs audio %.2fs).", vDur.seconds, aDur.seconds)
                        )
                    }
                }
            }
            if let aDur = verified.primaryAudio?.duration, aDur.isValidNumeric, aDur.seconds > 0 {
                if abs(aDur.seconds - expectedTotalDuration) > tolerance {
                    throw StreamCopyExportError.verificationFailed(
                        String(format: "Compilation audio stream duration mismatch (expected %.2fs, got %.2fs).", expectedTotalDuration, aDur.seconds)
                    )
                }
            }
        }
        _ = anyStripMetadata

        try OutputFiles.publish(outputURL, to: plan.outputURL, protecting: plan.allInputURLs)

        onProgress(ExportProgress(
            fractionCompleted: 1.0,
            stageDescription: "Done",
            currentSegment: plan.clips.count,
            totalSegments: plan.clips.count,
            bytesWritten: fileSize
        ))

        return ExportResult(
            outputURL: plan.outputURL,
            outputURLs: [plan.outputURL],
            verifiedMediaInfo: verified.withURL(plan.outputURL),
            fileSize: fileSize
        )
    }

    // MARK: - Stream Copy Preparation

    private func prepareStreamCopyPieces(
        plan: CompilationExportPlan,
        ffmpeg: URL,
        tempDir: URL,
        containerExtension ext: String,
        isAudioOnly: Bool,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ([URL], [Double]) {
        var pieceURLs: [URL] = []
        var pieceDurations: [Double] = []
        var pieceInfos: [MediaInfo] = []
        let totalClips = max(1, plan.clips.count)
        let slicePerClip = 0.72 / Double(totalClips)
        let refVideoTimeBase = plan.clips.first?.mediaInfo?.primaryVideo?.timeBase

        for (idx, clip) in plan.clips.enumerated() {
            try Task.checkCancellation()
            guard let info = clip.mediaInfo else {
                throw StreamCopyExportError.invalidPlan("Missing metadata for “\(clip.url.lastPathComponent)”.")
            }

            let baseFraction = 0.03 + Double(idx) * slicePerClip
            let needsCustomExport = clip.isEdited
                || clip.url.pathExtension.lowercased() != ext
                || (!isAudioOnly && !info.auxiliaryStreams.isEmpty)

            if !needsCustomExport {
                onProgress(ExportProgress(
                    fractionCompleted: baseFraction + slicePerClip * 0.5,
                    stageDescription: "Preparing clip \(idx + 1)/\(totalClips): \(clip.url.lastPathComponent)",
                    currentSegment: idx + 1,
                    totalSegments: totalClips
                ))
                pieceURLs.append(clip.url)
                pieceDurations.append(max(0.01, info.duration.seconds))
                pieceInfos.append(info)
                continue
            }

            let pieceURL = tempDir.appendingPathComponent("clip-\(String(format: "%04d", idx)).\(ext)")
            if !clip.isEdited && (!isAudioOnly && !info.auxiliaryStreams.isEmpty || clip.url.pathExtension.lowercased() != ext) {
                // Fast stream-copy strip of auxiliary/data streams (e.g. iPhone tmcd) so concat matches cleanly
                onProgress(ExportProgress(
                    fractionCompleted: baseFraction + slicePerClip * 0.3,
                    stageDescription: "Remuxing clip \(idx + 1)/\(totalClips): \(clip.url.lastPathComponent)",
                    currentSegment: idx + 1,
                    totalSegments: totalClips
                ))
                var args = [
                    "-nostdin", "-hide_banner", "-y", "-xerror",
                    "-i", clip.url.path
                ]
                if isAudioOnly {
                    args += ["-vn", "-map", "0:a", "-c", "copy", "-map_metadata", "0"]
                } else {
                    args += ["-map", "0:v:0", "-map", "0:a?", "-c", "copy", "-map_metadata", "0"]
                }
                if ["mp4", "m4v", "m4a"].contains(ext) {
                    args += ["-movflags", "+faststart"]
                    if let tb = refVideoTimeBase, tb.numerator == 1, tb.denominator > 0 {
                        args += ["-video_track_timescale", "\(tb.denominator)"]
                    }
                }
                args.append(pieceURL.path)
                _ = try await runner.run(executableURL: ffmpeg, arguments: args)
                let pieceInfo = try await probe.probe(url: pieceURL, includeAudioPackets: false)
                pieceURLs.append(pieceURL)
                pieceDurations.append(max(0.01, pieceInfo.duration.seconds))
                pieceInfos.append(pieceInfo)
                continue
            }

            let session = clip.session ?? EditSession(sourceURL: clip.url, duration: info.duration, startTime: .zero)
            let kfIndex: KeyframeIndex?
            if isAudioOnly {
                kfIndex = nil
            } else if let cached = clip.keyframeIndex {
                kfIndex = cached
            } else {
                onProgress(ExportProgress(
                    fractionCompleted: baseFraction,
                    stageDescription: "Indexing keyframes \(idx + 1)/\(totalClips): \(clip.url.lastPathComponent)",
                    currentSegment: idx + 1,
                    totalSegments: totalClips
                ))
                kfIndex = try? await KeyframeIndex.build(
                    for: clip.url,
                    mediaInfo: info,
                    runner: runner,
                    ffprobeURL: ffprobeURL
                )
            }

            let singlePlan = ExportPlanner.makePlan(
                session: session,
                mediaInfo: info,
                keyframeIndex: kfIndex,
                outputURL: pieceURL,
                ffmpegAvailable: true,
                operation: .singleFile,
                mode: .streamCopy,
                outputContainer: OutputContainer(rawValue: ext)
            )
            guard singlePlan.blockingIssues.isEmpty else {
                let msg = singlePlan.blockingIssues.first?.message ?? "Clip export plan invalid."
                throw StreamCopyExportError.invalidPlan("\(clip.url.lastPathComponent): \(msg)")
            }

            let result = try await streamCopyExporter.export(
                plan: singlePlan,
                sourceRange: session.sourceRange,
                sourceMediaInfo: info
            ) { update in
                onProgress(ExportProgress(
                    fractionCompleted: baseFraction + update.fractionCompleted * slicePerClip,
                    stageDescription: "Trimming clip \(idx + 1)/\(totalClips): \(clip.url.lastPathComponent)",
                    currentSegment: idx + 1,
                    totalSegments: totalClips,
                    bytesWritten: update.bytesWritten
                ))
            }
            pieceURLs.append(result.outputURL)
            pieceDurations.append(max(0.01, result.verifiedMediaInfo.duration.seconds))
            pieceInfos.append(result.verifiedMediaInfo)
        }

        // Verify/align stream time bases across all prepared pieces before concatenating.
        if !isAudioOnly && pieceInfos.count > 1, let expectedVideoTB = pieceInfos[0].primaryVideo?.timeBase {
            for i in 1..<pieceInfos.count {
                if let pieceVideoTB = pieceInfos[i].primaryVideo?.timeBase,
                   pieceVideoTB.doubleValue != expectedVideoTB.doubleValue {
                    if ["mp4", "mov", "m4v"].contains(ext), expectedVideoTB.numerator == 1, expectedVideoTB.denominator > 0 {
                        let alignedURL = tempDir.appendingPathComponent("aligned-\(String(format: "%04d", i)).\(ext)")
                        let alignArgs = [
                            "-nostdin", "-hide_banner", "-y", "-xerror",
                            "-i", pieceURLs[i].path,
                            "-map", "0:v:0", "-map", "0:a?",
                            "-c", "copy", "-map_metadata", "0",
                            "-video_track_timescale", "\(expectedVideoTB.denominator)",
                            "-movflags", "+faststart",
                            alignedURL.path
                        ]
                        _ = try await runner.run(executableURL: ffmpeg, arguments: alignArgs)
                        let alignedInfo = try await probe.probe(url: alignedURL, includeAudioPackets: false)
                        pieceURLs[i] = alignedURL
                        pieceDurations[i] = max(0.01, alignedInfo.duration.seconds)
                        pieceInfos[i] = alignedInfo
                    }
                    if let updatedTB = pieceInfos[i].primaryVideo?.timeBase,
                       updatedTB.doubleValue != expectedVideoTB.doubleValue {
                        throw StreamCopyExportError.verificationFailed(
                            "Prepared clips have mismatched video time bases (\(updatedTB) vs \(expectedVideoTB)). Use Normalize & Encode instead."
                        )
                    }
                }
            }
        }
        if pieceInfos.count > 1 {
            let refAudioTBs = pieceInfos[0].audioStreams.map(\.timeBase)
            for i in 1..<pieceInfos.count {
                let pieceAudioTBs = pieceInfos[i].audioStreams.map(\.timeBase)
                if pieceAudioTBs.count != refAudioTBs.count {
                    throw StreamCopyExportError.verificationFailed("Prepared clips have mismatched audio stream counts.")
                }
                for (aTB, rTB) in zip(pieceAudioTBs, refAudioTBs) where aTB?.doubleValue != rTB?.doubleValue {
                    throw StreamCopyExportError.verificationFailed(
                        "Prepared clips have mismatched audio time bases (\(aTB?.description ?? "?") vs \(rTB?.description ?? "?")). Use Normalize & Encode instead."
                    )
                }
            }
        }

        return (pieceURLs, pieceDurations)
    }

    // MARK: - Normalize & Encode Preparation

    private func prepareNormalizedPieces(
        plan: CompilationExportPlan,
        ffmpeg: URL,
        tempDir: URL,
        containerExtension ext: String,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ([URL], [Double]) {
        guard let targetW = plan.resolvedTargetWidth,
              let targetH = plan.resolvedTargetHeight,
              let targetFPS = plan.resolvedTargetFPS else {
            throw StreamCopyExportError.invalidPlan("Could not determine target normalization dimensions.")
        }

        let hwEncoderName = plan.normalization.codec == .hevc ? "hevc_videotoolbox" : "h264_videotoolbox"
        var useHardware = await isEncoderAvailable(name: hwEncoderName, ffmpeg: ffmpeg)

        var workItems: [(clipIdx: Int, segIdx: Int, clip: CompilationClip, info: MediaInfo, segment: VideoSegment)] = []
        for (clipIdx, clip) in plan.clips.enumerated() {
            guard let info = clip.mediaInfo else { continue }
            for (segIdx, seg) in clip.keptSegments.enumerated() {
                workItems.append((clipIdx, segIdx, clip, info, seg))
            }
        }
        guard !workItems.isEmpty else {
            throw StreamCopyExportError.invalidPlan("No segments available to normalize.")
        }

        var pieceURLs: [URL] = []
        var pieceDurations: [Double] = []
        var clipAccumulatedDurations = Array(repeating: 0.0, count: plan.clips.count)
        let totalItems = workItems.count
        let slicePerItem = 0.80 / Double(totalItems)

        for (itemIdx, item) in workItems.enumerated() {
            try Task.checkCancellation()
            let pieceURL = tempDir.appendingPathComponent(
                "norm-\(String(format: "%04d", item.clipIdx))-\(String(format: "%03d", item.segIdx)).\(ext)"
            )
            let baseFraction = 0.04 + Double(itemIdx) * slicePerItem
            let selectedAudioIndices = CompilationPlanner.selectedAudioStreams(for: item.clip, in: item.info).map(\.index)
            let sourceStartTime = item.clip.session?.sourceRange.start ?? item.info.startTime
            let stripMetadata = item.clip.session?.stripMetadata == true
            let durSec = max(0.01, item.segment.duration.seconds)
            let durUs = durSec * 1_000_000.0
            let label = "Encoding \(itemIdx + 1)/\(totalItems): \(item.clip.url.lastPathComponent)"

            func runEncode(hardware: Bool) async throws {
                let args = Self.normalizeSegmentArguments(
                    sourceURL: item.clip.url,
                    outputURL: pieceURL,
                    segmentRange: item.segment.sourceRange,
                    sourceStartTime: sourceStartTime,
                    targetWidth: targetW,
                    targetHeight: targetH,
                    targetFPS: targetFPS,
                    aspectPolicy: plan.normalization.aspectPolicy,
                    userRotationDeltaDegrees: item.clip.session?.rotationDeltaDegrees ?? 0,
                    selectedAudioStreamIndices: selectedAudioIndices,
                    stripMetadata: stripMetadata,
                    codec: plan.normalization.codec,
                    quality: plan.normalization.quality,
                    useHardwareEncoder: hardware
                )
                let tracker = FFmpegProgressParser()
                _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false) { line in
                    if let progress = tracker.parseLine(
                        line,
                        durationMicros: durUs,
                        baseFraction: baseFraction,
                        sliceFraction: slicePerItem,
                        stage: label,
                        current: itemIdx + 1,
                        total: totalItems
                    ) {
                        onProgress(progress)
                    }
                }
            }

            if useHardware {
                do {
                    try await runEncode(hardware: true)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if case ProcessError.cancelled = error {
                        throw error
                    }
                    // Fallback to software encoder if VideoToolbox session fails (e.g. headless/sandbox)
                    try? FileManager.default.removeItem(at: pieceURL)
                    useHardware = false
                    try await runEncode(hardware: false)
                }
            } else {
                try await runEncode(hardware: false)
            }

            let probedDur = (try? await probe.probe(url: pieceURL, includeAudioPackets: false).duration.seconds) ?? durSec
            pieceURLs.append(pieceURL)
            clipAccumulatedDurations[item.clipIdx] += max(0.01, probedDur)
        }

        pieceDurations = clipAccumulatedDurations
        return (pieceURLs, pieceDurations)
    }

    // MARK: - Final Concatenation & Chapters

    private func finalizeConcatenation(
        pieceURLs: [URL],
        pieceDurations: [Double],
        plan: CompilationExportPlan,
        ffmpeg: URL,
        tempDir: URL,
        containerExtension ext: String,
        isAudioOnly: Bool,
        preserveHDRFromReference: Bool,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> URL {
        let chaptersURL: URL?
        if plan.chapterMode != .none {
            let entries = Self.buildChapterEntries(
                for: plan.clips,
                pieceDurations: pieceDurations,
                mode: plan.chapterMode
            )
            if !entries.isEmpty {
                let metaURL = tempDir.appendingPathComponent("chapters.txt")
                let text = Self.buildFFMetadataChapters(entries: entries)
                try text.write(to: metaURL, atomically: true, encoding: .utf8)
                chaptersURL = metaURL
            } else {
                chaptersURL = nil
            }
        } else {
            chaptersURL = nil
        }

        let tempFinalURL = tempDir.appendingPathComponent("compilation.\(ext)")

        if pieceURLs.count == 1 && chaptersURL == nil && pieceURLs[0].path.hasPrefix(tempDir.path) {
            return pieceURLs[0]
        }

        for pieceURL in pieceURLs {
            guard FileManager.default.fileExists(atPath: pieceURL.path) else {
                throw StreamCopyExportError.invalidPlan("Prepared clip “\(pieceURL.lastPathComponent)” is missing or unavailable.")
            }
        }

        let concatListURL = tempDir.appendingPathComponent("concat.txt")
        let concatContent = pieceURLs
            .map { "file '\(FFmpegConcatEscaper.escapePath($0.path))'" }
            .joined(separator: "\n") + "\n"
        try concatContent.write(to: concatListURL, atomically: true, encoding: .utf8)

        onProgress(ExportProgress(
            fractionCompleted: 0.85,
            stageDescription: "Assembling \(pieceURLs.count) piece(s)…",
            currentSegment: plan.clips.count,
            totalSegments: plan.clips.count
        ))

        let totalUs = max(1.0, plan.totalDuration.seconds * 1_000_000.0)
        let tracker = FFmpegProgressParser()
        let anyStripMetadata = plan.clips.contains { $0.session?.stripMetadata == true }
        let args = Self.concatCompilationArguments(
            concatListURL: concatListURL,
            chaptersMetadataURL: chaptersURL,
            outputURL: tempFinalURL,
            containerExtension: ext,
            sourceVideo: preserveHDRFromReference ? plan.clips.first?.mediaInfo?.primaryVideo : nil,
            isAudioOnly: isAudioOnly,
            stripMetadata: anyStripMetadata
        )

        _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false) { line in
            if let progress = tracker.parseLine(
                line,
                durationMicros: totalUs,
                baseFraction: 0.85,
                sliceFraction: 0.10,
                stage: "Assembling compilation…",
                current: plan.clips.count,
                total: plan.clips.count
            ) {
                onProgress(progress)
            }
        }
        return tempFinalURL
    }

    // MARK: - Encoder Detection Helpers

    private func isEncoderAvailable(name: String, ffmpeg: URL) async -> Bool {
        let key = "\(ffmpeg.path)|\(name)"
        if let cached = Self.hardwareCacheLock.withLock({ Self.hardwareEncoderCache[key] }) {
            return cached
        }
        guard let output = try? await runner.run(executableURL: ffmpeg, arguments: ["-hide_banner", "-encoders"]) else {
            return false
        }
        let text = String(decoding: output.stdout, as: UTF8.self) + output.stderr
        let available = text.contains(name)
        Self.hardwareCacheLock.withLock {
            Self.hardwareEncoderCache[key] = available
        }
        return available
    }

    private static func formatFPSForFilter(_ fps: Double) -> String {
        if abs(fps - (24000.0 / 1001.0)) < 0.01 { return "24000/1001" }
        if abs(fps - (30000.0 / 1001.0)) < 0.01 { return "30000/1001" }
        if abs(fps - (60000.0 / 1001.0)) < 0.01 { return "60000/1001" }
        return String(format: "%g", fps)
    }

    private static func softwareCRF(forQuality quality: Int, hevc: Bool) -> Int {
        // quality 10..100 -> CRF ~34..14 (H.264) or ~36..16 (HEVC)
        let normalized = Double(100 - min(100, max(10, quality))) / 90.0
        let base = hevc ? 16.0 : 14.0
        return Int((base + normalized * 20.0).rounded())
    }
}
