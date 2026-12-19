import CoreMedia
import Foundation

public final class CompilationExporter: Sendable {
    private let runner: ProcessRunner
    private let probe: MediaProbe
    private let streamCopyExporter: StreamCopyExporter
    private let ffmpegURL: URL?
    private let ffprobeURL: URL?

    private static let hardwareCacheLock = NSLock()
    private static nonisolated(unsafe) var hardwareEncoderCache: [URL: (identity: FFmpegEncoderListing.ExecutableIdentity, names: Set<String>)] = [:]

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
        useHardwareEncoder: Bool,
        sourceVideo: VideoStreamInfo? = nil,
        colorAwareScale: Bool = false,
        externalAudioURL: URL? = nil,
        externalAudioOffset: CMTime = .zero,
        replaceSourceAudio: Bool = false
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

        let durationString = TimeFormatting.formatFFmpegSeconds(segmentRange.duration)
        var audioInputs = replaceSourceAudio ? [] : selectedAudioStreamIndices.map { "0:\($0)" }
        if let externalAudioURL {
            if externalAudioOffset > .zero {
                args += ["-ss", TimeFormatting.formatFFmpegSeconds(externalAudioOffset)]
            }
            args += ["-i", externalAudioURL.path]
            audioInputs.append("1:a:0")
        }
        if audioInputs.isEmpty {
            args += [
                "-f", "lavfi",
                "-t", durationString,
                "-i", "anullsrc=channel_layout=stereo:sample_rate=48000"
            ]
            audioInputs.append("1:a:0")
        }

        args += ["-t", durationString]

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

        // Establish the input color description before conversion. For untagged
        // SDR, BT.709 is the default for this editing workflow. For HDR, use the
        // signalled compatible base layer.
        let color = Self.inputColorDescription(sourceVideo)
        filters.append("setparams=range=\(color.range):color_primaries=\(color.primaries):color_trc=\(color.transfer):colorspace=\(color.matrix)")
        var scalingColorOptions = ":out_color_matrix=bt709:out_range=tv"
        if colorAwareScale {
            // FFmpeg's color-aware scaler converts the transfer/gamut as well
            // as the matrix. Perceptual intent tone maps HDR into SDR.
            scalingColorOptions += ":out_primaries=bt709:out_transfer=bt709:intent=perceptual"
        } else if color.primaries != "bt709" || color.transfer != "bt709" {
            // Legacy FFmpeg builds can convert SDR with the colorspace filter.
            // HDR is rejected before encoding if color-aware scale is unavailable.
            filters.append("colorspace=all=bt709:range=tv:format=yuv420p")
        }

        switch aspectPolicy {
        case .fit:
            filters.append("scale=\(evenW):\(evenH):force_original_aspect_ratio=decrease:force_divisible_by=2\(scalingColorOptions)")
            filters.append("pad=\(evenW):\(evenH):(ow-iw)/2:(oh-ih)/2:black")
        case .fill:
            filters.append("scale=\(evenW):\(evenH):force_original_aspect_ratio=increase:force_divisible_by=2\(scalingColorOptions)")
            filters.append("crop=\(evenW):\(evenH)")
        }
        filters.append("fps=\(fpsString)")
        filters.append("setsar=1")
        filters.append("format=yuv420p")
        filters.append("sidedata=mode=delete")
        filters.append("setparams=range=limited:color_primaries=bt709:color_trc=bt709:colorspace=bt709")

        args += ["-vf", filters.joined(separator: ","), "-map", sourceVideo.map { "0:\($0.index)" } ?? "0:v:0"]
        let audioFilter = "aresample=48000:async=1:first_pts=0,aformat=channel_layouts=stereo,apad,atrim=duration=\(durationString)"
        if audioInputs.count > 1 {
            // Keep each input on the output segment timeline and avoid clipping
            // when multiple selected tracks are mixed into the stereo result.
            let chains = audioInputs.enumerated().map { index, input in
                "[\(input)]\(audioFilter)[amix\(index)]"
            }
            let labels = audioInputs.indices.map { "[amix\($0)]" }.joined()
            let mix = "\(labels)amix=inputs=\(audioInputs.count):duration=longest:normalize=1[aout]"
            args += ["-filter_complex", (chains + [mix]).joined(separator: ";"), "-map", "[aout]"]
        } else {
            args += ["-map", audioInputs[0], "-af", audioFilter]
        }
        args += ["-c:a", "aac", "-b:a", "192k", "-ar", "48000", "-ac", "2"]
        // Individual segments never carry old source chapters. The compilation
        // chapter list is created from the verified output durations.
        args += ["-map_chapters", "-1"]

        if stripMetadata {
            args += ["-map_metadata", "-1", "-metadata", "location="]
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

        // The frames have already been converted above. Keep the bitstream VUI
        // and container color description consistent with the new SDR pixels.
        args += [
            "-colorspace", "bt709",
            "-color_primaries", "bt709",
            "-color_trc", "bt709",
            "-color_range", "tv"
        ]
        let metadataFilter = codec == .hevc ? "hevc_metadata" : "h264_metadata"
        args += ["-bsf:v", "\(metadataFilter)=colour_primaries=1:transfer_characteristics=1:matrix_coefficients=1:video_full_range_flag=0"]

        let ext = outputURL.pathExtension.lowercased()
        if ["mp4", "mov", "m4v"].contains(ext) {
            args += ["-video_track_timescale", "90000", "-movflags", "+faststart", "-write_tmcd", "0"]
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
        sourceAudio: [AudioStreamInfo] = [],
        isAudioOnly: Bool = false,
        stripMetadata: Bool = false
    ) -> [String] {
        let ext = containerExtension.lowercased()
        let usesEditLists = !isAudioOnly && ["mp4", "mov", "m4v"].contains(ext)
        var args = ["-nostdin", "-hide_banner", "-y", "-xerror"]
        if usesEditLists { args.append("-copyts") }
        args += [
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
        if usesEditLists {
            args += ["-avoid_negative_ts", "disabled", "-write_tmcd", "0"]
        }
        // Independently encoded AAC tracks contain a preroll packet. At a join
        // it can overlap the last packet of the preceding piece by up to one
        // packet. Apply only that bounded timestamp correction. Larger backward
        // jumps remain errors under -xerror; audio packets are never re-encoded.
        for (index, audio) in sourceAudio.enumerated() where audio.codecName.lowercased() == "aac" {
            args += [
                "-bsf:a:\(index)",
                "setts=ts='if(isnan(PREV_OUTDTS),TS,if(between(TS,PREV_OUTDTS-DURATION,PREV_OUTDTS),PREV_OUTDTS+1,TS))'"
            ]
        }
        if stripMetadata {
            args += ["-metadata", "location="]
        }
        if chaptersMetadataURL != nil {
            args += ["-map_chapters", "1"]
        } else {
            args += ["-map_chapters", "-1"]
        }

        if ["mp4", "m4v", "m4a"].contains(ext) {
            args += ["-movflags", "+faststart"]
        } else if ext == "mp3" {
            args += ["-id3v2_version", "3"]
        } else if ext == "aiff" || ext == "aif" {
            args += ["-write_id3v2", "1"]
        }
        if !isAudioOnly, ["mp4", "mov", "m4v"].contains(ext),
           let tb = sourceVideo?.timeBase, tb.numerator == 1, tb.denominator > 0 {
            args += ["-video_track_timescale", "\(tb.denominator)"]
        }

        if !isAudioOnly {
            args += StreamCopyHDR.muxerArguments(container: ext, video: sourceVideo)
        }
        args += ["-progress", "pipe:1", "-nostats", outputURL.path]
        return args
    }

    // MARK: - Main Export Entry Point

    private struct PreparedPiece {
        let url: URL
        let info: MediaInfo
        let clipIndex: Int
    }

    private struct PreparedCompilation {
        let pieces: [PreparedPiece]
        let requiresDecodeVerification: Bool

        func clipDurations(count: Int) -> [Double] {
            var durations = Array(repeating: 0.0, count: count)
            for piece in pieces {
                durations[piece.clipIndex] += piece.info.duration.seconds
            }
            return durations
        }
    }

    public func export(
        plan: CompilationExportPlan,
        allowOverwrite: Bool = true,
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

        let inputIdentities = try snapshotInputs(for: plan)
        let fm = FileManager.default
        let destDir = plan.outputURL.deletingLastPathComponent()
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let tempDir = destDir.appendingPathComponent(".fastcut-compilation-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let ext = plan.containerExtension.lowercased()
        let isAudioOnly = plan.clips.first?.mediaInfo?.isAudioOnly == true
        let prepared: PreparedCompilation
        switch plan.exportMode {
        case .streamCopy:
            prepared = try await prepareStreamCopyPieces(
                plan: plan, ffmpeg: ffmpeg, tempDir: tempDir,
                containerExtension: ext, isAudioOnly: isAudioOnly, onProgress: onProgress
            )
        case .normalizeEncode:
            prepared = try await prepareNormalizedPieces(
                plan: plan, ffmpeg: ffmpeg, tempDir: tempDir,
                containerExtension: ext, onProgress: onProgress
            )
        }

        guard let reference = prepared.pieces.first?.info else {
            throw StreamCopyExportError.verificationFailed("No prepared clips.")
        }
        try verifyPreparedStreams(prepared.pieces, isAudioOnly: isAudioOnly)
        try requireUnchangedInputs(inputIdentities)
        let pieceDurations = prepared.clipDurations(count: plan.clips.count)
        let outputURL = try await finalizeConcatenation(
            prepared: prepared, pieceDurations: pieceDurations, plan: plan,
            ffmpeg: ffmpeg, tempDir: tempDir, containerExtension: ext,
            isAudioOnly: isAudioOnly, onProgress: onProgress
        )

        try Task.checkCancellation()
        onProgress(ExportProgress(
            fractionCompleted: 0.96, stageDescription: "Verifying compilation…",
            currentSegment: plan.clips.count, totalSegments: plan.clips.count
        ))

        if !isAudioOnly, plan.exportMode == .streamCopy {
            try StreamCopyHDR.restoreMOVMetadata(in: outputURL, video: reference.primaryVideo)
        }
        let attrs = try fm.attributesOfItem(atPath: outputURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize > 0 else {
            throw StreamCopyExportError.verificationFailed("Compilation output file is empty.")
        }

        let verified = try await probe.probe(url: outputURL, includeAudioPackets: false)
        try verifyStreamParameters(verified, against: reference, isAudioOnly: isAudioOnly)
        if plan.exportMode == .normalizeEncode {
            try verifyNormalizedFormat(verified, plan: plan)
        }
        try verifyFinalDuration(verified, prepared: prepared)
        if plan.chapterMode != .none {
            let entries = Self.buildChapterEntries(for: plan.clips, pieceDurations: pieceDurations, mode: plan.chapterMode)
            guard verified.chapters.count == entries.count else {
                throw StreamCopyExportError.verificationFailed("Compilation chapter count differs from the export plan.")
            }
        }

        // Stream copy stays fast for matching files. When the input stream layout
        // or codec initialization differs, also decode the completed joins to
        // catch a valid-looking container carrying undecodable packets.
        let checkAACJoins = prepared.pieces.count > 1 && reference.audioStreams.contains { $0.codecName == "aac" }
        if prepared.requiresDecodeVerification || checkAACJoins {
            onProgress(ExportProgress(
                fractionCompleted: 0.97, stageDescription: "Checking compilation playback…",
                currentSegment: plan.clips.count, totalSegments: plan.clips.count
            ))
            var args = ["-nostdin", "-v", "error", "-xerror", "-i", outputURL.path]
            if !isAudioOnly && prepared.requiresDecodeVerification { args += ["-map", "0:v:0"] }
            args += ["-map", "0:a?", "-progress", "pipe:1", "-nostats", "-f", "null", "-"]
            _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false)
        }

        // A missing file may be reported by the concat demuxer as EOF. Check
        // again immediately before publication, independent of FFmpeg's status.
        try requireUnchangedInputs(inputIdentities)
        try OutputFiles.publish(outputURL, to: plan.outputURL, protecting: plan.allInputURLs, allowOverwrite: allowOverwrite)

        onProgress(ExportProgress(
            fractionCompleted: 1.0, stageDescription: "Done",
            currentSegment: plan.clips.count, totalSegments: plan.clips.count, bytesWritten: fileSize
        ))

        return ExportResult(
            outputURL: plan.outputURL, outputURLs: [plan.outputURL],
            verifiedMediaInfo: verified.withURL(plan.outputURL), fileSize: fileSize
        )
    }

    private func snapshotInputs(for plan: CompilationExportPlan) throws -> [URL: CacheFileIdentity] {
        var identities = plan.inputIdentities
        for clip in plan.clips {
            guard !clip.isMissing, let info = clip.mediaInfo else {
                throw StreamCopyExportError.invalidPlan("Source clip “\(clip.url.lastPathComponent)” is unavailable.")
            }
            if let session = clip.session, session.sourceURL.standardizedFileURL != clip.url {
                throw StreamCopyExportError.invalidPlan("The clip's edits refer to a different source.")
            }
            if clip.requiresKeyframeIndex && plan.exportMode == .streamCopy && !clip.hasVerifiedKeyframeIndex {
                throw StreamCopyExportError.invalidPlan("Verified keyframes are required for “\(clip.url.lastPathComponent)”.")
            }
            for url in [clip.url] + clip.externalTrackURLs {
                guard let actual = CacheFileIdentity.compute(for: url) else {
                    throw StreamCopyExportError.invalidPlan("Source “\(url.lastPathComponent)” is missing or unreadable.")
                }
                let expected = identities[url] ?? (url == clip.url ? info.fileIdentity : nil)
                if let expected, expected != actual {
                    throw StreamCopyExportError.invalidPlan("Source “\(url.lastPathComponent)” changed after it was inspected. Reload the clip and review its edits.")
                }
                identities[url] = actual
            }
        }
        return identities
    }

    private func requireUnchangedInputs(_ identities: [URL: CacheFileIdentity]) throws {
        try Task.checkCancellation()
        for (url, expected) in identities {
            guard CacheFileIdentity.compute(for: url) == expected else {
                throw StreamCopyExportError.verificationFailed("Source “\(url.lastPathComponent)” was changed or removed during export.")
            }
        }
    }

    // MARK: - Stream Copy Preparation

    private func prepareStreamCopyPieces(
        plan: CompilationExportPlan,
        ffmpeg: URL,
        tempDir: URL,
        containerExtension ext: String,
        isAudioOnly: Bool,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> PreparedCompilation {
        var pieces: [PreparedPiece] = []
        var requiresDecodeVerification = isAudioOnly
        let totalClips = plan.clips.count
        let slicePerClip = 0.72 / Double(max(1, totalClips))
        let refVideoTimeBase = plan.clips.first?.mediaInfo?.primaryVideo?.timeBase

        for (idx, clip) in plan.clips.enumerated() {
            try Task.checkCancellation()
            guard let info = clip.mediaInfo else {
                throw StreamCopyExportError.invalidPlan("Missing metadata for “\(clip.url.lastPathComponent)”.")
            }
            guard clip.externalTrackURLs.isEmpty else {
                throw StreamCopyExportError.invalidPlan("External tracks cannot be copied losslessly in a compilation. Use Normalize & Encode for audio or export the clip individually.")
            }

            let baseFraction = 0.03 + Double(idx) * slicePerClip
            let selectedAudio = CompilationPlanner.selectedAudioStreams(for: clip, in: info)
            let canonical = Self.hasCanonicalStreamLayout(info, audioCount: selectedAudio.count, isAudioOnly: isAudioOnly)
            let needsRemux = !canonical || clip.url.pathExtension.lowercased() != ext
            // Clip stream indices are positional in the concat demuxer, so
            // non-canonical inputs must be explicitly mapped before joining.
            requiresDecodeVerification = requiresDecodeVerification || !canonical
            if !clip.isEdited && !needsRemux {
                onProgress(ExportProgress(
                    fractionCompleted: baseFraction + slicePerClip * 0.5,
                    stageDescription: "Preparing clip \(idx + 1)/\(totalClips): \(clip.url.lastPathComponent)",
                    currentSegment: idx + 1, totalSegments: totalClips
                ))
                pieces.append(PreparedPiece(url: clip.url, info: info, clipIndex: idx))
                continue
            }

            let pieceURL = tempDir.appendingPathComponent("clip-\(String(format: "%04d", idx)).\(ext)")
            var pieceInfo: MediaInfo
            var preparedURL = pieceURL
            if clip.isEdited {
                let singlePlan = CompilationPlanner.makeStreamCopyClipPlan(
                    clip: clip, mediaInfo: info, outputURL: pieceURL,
                    outputContainer: OutputContainer(rawValue: ext)
                )
                guard singlePlan.canExport, let session = clip.session else {
                    throw StreamCopyExportError.invalidPlan("\(clip.url.lastPathComponent): \(singlePlan.blockingIssues.first?.message ?? "No valid cut plan.")")
                }

                let result = try await streamCopyExporter.export(
                    plan: singlePlan, sourceRange: session.sourceRange, sourceMediaInfo: info
                ) { update in
                    onProgress(ExportProgress(
                        fractionCompleted: baseFraction + update.fractionCompleted * slicePerClip,
                        stageDescription: "Trimming clip \(idx + 1)/\(totalClips): \(clip.url.lastPathComponent)",
                        currentSegment: idx + 1, totalSegments: totalClips, bytesWritten: update.bytesWritten
                    ))
                }
                pieceInfo = result.verifiedMediaInfo.withURL(result.outputURL)
                preparedURL = result.outputURL
            } else {
                onProgress(ExportProgress(
                    fractionCompleted: baseFraction + slicePerClip * 0.3,
                    stageDescription: "Remuxing clip \(idx + 1)/\(totalClips): \(clip.url.lastPathComponent)",
                    currentSegment: idx + 1, totalSegments: totalClips
                ))
                pieceInfo = try await remuxCanonicalPiece(
                    source: info, outputURL: pieceURL, ffmpeg: ffmpeg,
                    ext: ext, videoTimeBase: refVideoTimeBase, stripMetadata: false
                )
            }

            // Even the single-clip exporter can create a QuickTime timecode
            // or chapter track. Remove any auxiliary stream in the piece.
            if !Self.hasCanonicalStreamLayout(pieceInfo, audioCount: selectedAudio.count, isAudioOnly: isAudioOnly) {
                guard pieceInfo.audioStreams.count == selectedAudio.count else {
                    throw StreamCopyExportError.verificationFailed("Prepared clip “\(clip.url.lastPathComponent)” has the wrong number of audio streams.")
                }
                let canonicalURL = tempDir.appendingPathComponent("canonical-\(String(format: "%04d", idx)).\(ext)")
                pieceInfo = try await remuxCanonicalPiece(
                    source: pieceInfo, outputURL: canonicalURL, ffmpeg: ffmpeg,
                    ext: ext, videoTimeBase: refVideoTimeBase, stripMetadata: clip.session?.stripMetadata == true
                )
                preparedURL = canonicalURL
                requiresDecodeVerification = true
            }
            guard Self.hasCanonicalStreamLayout(pieceInfo, audioCount: selectedAudio.count, isAudioOnly: isAudioOnly) else {
                throw StreamCopyExportError.verificationFailed("Could not normalize the stream order of “\(clip.url.lastPathComponent)”.")
            }
            pieces.append(PreparedPiece(url: preparedURL, info: pieceInfo, clipIndex: idx))
        }

        // Remuxed MOV-family files sometimes choose a new video track
        // timescale even though the original clips had matching time bases.
        if !isAudioOnly, let expectedTB = pieces.first?.info.primaryVideo?.timeBase {
            for i in pieces.indices.dropFirst() where pieces[i].info.primaryVideo?.timeBase.doubleValue != expectedTB.doubleValue {
                guard ["mp4", "mov", "m4v"].contains(ext), expectedTB.numerator == 1, expectedTB.denominator > 0 else {
                    throw StreamCopyExportError.verificationFailed("Prepared clips have mismatched video time bases. Use Normalize & Encode.")
                }
                let piece = pieces[i]
                let alignedURL = tempDir.appendingPathComponent("aligned-\(String(format: "%04d", i)).\(ext)")
                let info = try await remuxCanonicalPiece(
                    source: piece.info, outputURL: alignedURL, ffmpeg: ffmpeg, ext: ext,
                    videoTimeBase: expectedTB, stripMetadata: plan.clips[piece.clipIndex].session?.stripMetadata == true
                )
                pieces[i] = PreparedPiece(url: alignedURL, info: info, clipIndex: piece.clipIndex)
                requiresDecodeVerification = true
            }
        }
        return PreparedCompilation(
            pieces: pieces, requiresDecodeVerification: requiresDecodeVerification || Self.hasDifferentCodecConfiguration(pieces)
        )
    }

    private static func hasCanonicalStreamLayout(_ info: MediaInfo, audioCount: Int, isAudioOnly: Bool) -> Bool {
        guard info.auxiliaryStreams.isEmpty, info.audioStreams.count == audioCount else { return false }
        if isAudioOnly {
            return info.videoStreams.isEmpty && info.audioStreams.map(\.index) == Array(0..<audioCount)
        }
        return info.videoStreams.count == 1 && info.primaryVideo?.index == 0
            && info.audioStreams.map(\.index) == Array(1..<(audioCount + 1))
    }

    private func remuxCanonicalPiece(
        source: MediaInfo,
        outputURL: URL,
        ffmpeg: URL,
        ext: String,
        videoTimeBase: Rational?,
        stripMetadata: Bool
    ) async throws -> MediaInfo {
        var args = ["-nostdin", "-hide_banner", "-y", "-xerror", "-i", source.url.path]
        if let video = source.primaryVideo {
            args += ["-map", "0:\(video.index)"]
        }
        for audio in source.audioStreams {
            args += ["-map", "0:\(audio.index)"]
        }
        args += ["-c", "copy", "-map_metadata", stripMetadata ? "-1" : "0", "-map_chapters", "-1"]
        if stripMetadata { args += ["-metadata", "location="] }
        if ["mp4", "m4v", "m4a"].contains(ext) {
            args += ["-movflags", "+faststart"]
        }
        if let video = source.primaryVideo, ["mp4", "mov", "m4v"].contains(ext) {
            let timeBase = videoTimeBase ?? video.timeBase
            if timeBase.numerator == 1 && timeBase.denominator > 0 {
                args += ["-video_track_timescale", "\(timeBase.denominator)"]
            }
            args += ["-write_tmcd", "0"]
        }
        args += StreamCopyHDR.muxerArguments(container: ext, video: source.primaryVideo)
        args += ["-progress", "pipe:1", "-nostats", outputURL.path]
        _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false)
        try StreamCopyHDR.restoreMOVMetadata(in: outputURL, video: source.primaryVideo)
        let output = try await probe.probe(url: outputURL, includeAudioPackets: false)
        let fps = max(1, source.primaryVideo?.nominalFPS ?? 25)
        let packet = source.audioStreams.map(\.packetDurationEstimate).max() ?? 0
        let tolerance = max(0.06, 2 / fps, 2 * packet)
        guard output.duration.isValidNumeric, output.duration > .zero,
              abs(output.duration.seconds - source.duration.seconds) <= tolerance else {
            throw StreamCopyExportError.verificationFailed("Remuxing “\(source.url.lastPathComponent)” changed its duration.")
        }
        if let sourceVideo = source.primaryVideo {
            guard let video = output.primaryVideo,
                  (video.rotationDegrees - sourceVideo.rotationDegrees) % 360 == 0,
                  video.hdrFormat == sourceVideo.hdrFormat,
                  ExportVerifier.hdrIssues(source: sourceVideo, output: video, container: ext).isEmpty else {
                throw StreamCopyExportError.verificationFailed("Remuxing “\(source.url.lastPathComponent)” could not preserve its orientation or HDR metadata.")
            }
        }
        return output
    }

    // MARK: - Normalize & Encode Preparation

    private struct NormalizationWorkItem {
        let clipIndex: Int
        let segmentIndex: Int
        let clip: CompilationClip
        let info: MediaInfo
        let segment: VideoSegment
        let externalAudioOffset: CMTime
    }

    private func prepareNormalizedPieces(
        plan: CompilationExportPlan,
        ffmpeg: URL,
        tempDir: URL,
        containerExtension ext: String,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> PreparedCompilation {
        guard let targetW = plan.resolvedTargetWidth, let targetH = plan.resolvedTargetHeight,
              let targetFPS = plan.resolvedTargetFPS, targetFPS.isFinite, targetFPS > 0 else {
            throw StreamCopyExportError.invalidPlan("Could not determine target normalization dimensions.")
        }
        guard let container = OutputContainer(rawValue: ext),
              container.supportedVideoCodecs.contains(plan.normalization.codec.rawValue),
              container.supportedAudioCodecs.contains("aac") else {
            throw StreamCopyExportError.invalidPlan("This container cannot contain the normalized video and AAC audio.")
        }
        let colorAwareScale = try await supportsColorAwareScale(ffmpeg: ffmpeg)
        var workItems: [NormalizationWorkItem] = []
        var externalAudioDurations: [URL: CMTime] = [:]
        for (clipIdx, clip) in plan.clips.enumerated() {
            guard let info = clip.mediaInfo, let video = info.primaryVideo else {
                throw StreamCopyExportError.invalidPlan("Missing video metadata for “\(clip.url.lastPathComponent)”.")
            }
            if let reason = CompilationPlanner.normalizationColorBlockingReason(for: video) {
                throw StreamCopyExportError.invalidPlan(reason)
            }
            if video.hdrFormat != .sdr && !colorAwareScale {
                throw StreamCopyExportError.invalidPlan("HDR to SDR tone mapping requires FFmpeg with color-aware scale and perceptual intent. Update FFmpeg or use Stream Copy.")
            }
            if clip.session?.externalSubtitleURL != nil {
                throw StreamCopyExportError.invalidPlan("Compilation does not support external subtitle tracks. Export the clip individually or remove the attachment.")
            }
            if let audio = clip.session?.externalAudioURL, externalAudioDurations[audio] == nil {
                let externalInfo = try await probe.probe(url: audio, includeAudioPackets: false)
                guard let stream = externalInfo.primaryAudio else {
                    throw StreamCopyExportError.invalidPlan("External file “\(audio.lastPathComponent)” has no audio stream.")
                }
                let duration = stream.duration ?? externalInfo.duration
                guard duration.isValidNumeric && duration > .zero else {
                    throw StreamCopyExportError.invalidPlan("External audio “\(audio.lastPathComponent)” has no readable duration.")
                }
                externalAudioDurations[audio] = duration
            }

            var offset = CMTime.zero
            for (segIdx, segment) in clip.keptSegments.enumerated() {
                workItems.append(NormalizationWorkItem(
                    clipIndex: clipIdx, segmentIndex: segIdx, clip: clip,
                    info: info, segment: segment, externalAudioOffset: offset
                ))
                offset = CMTimeAdd(offset, segment.duration)
            }
        }
        guard !workItems.isEmpty else {
            throw StreamCopyExportError.invalidPlan("No segments available to normalize.")
        }
        let hwEncoder = plan.normalization.codec == .hevc ? "hevc_videotoolbox" : "h264_videotoolbox"
        let hardwareAvailable = await isEncoderAvailable(name: hwEncoder, ffmpeg: ffmpeg)
        let totalItems = workItems.count

        // All pieces of one normalized movie use the same encoder. If the
        // hardware path fails or emits invalid color/stream parameters, restart
        // the pass using software rather than concatenating unlike bitstreams.
        func encodePass(hardware: Bool) async throws -> PreparedCompilation {
            var pieces: [PreparedPiece] = []
            let slicePerItem = 0.80 / Double(totalItems)
            for (itemIdx, item) in workItems.enumerated() {
                try Task.checkCancellation()
                // Use a single intermediate container that records precise
                // stream durations and a shared track timescale. The final
                // concatenation then muxes into the user's chosen container.
                let pieceURL = tempDir.appendingPathComponent(
                    "norm-\(String(format: "%04d", item.clipIndex))-\(String(format: "%03d", item.segmentIndex)).mp4"
                )
                let selectedAudio = CompilationPlanner.selectedAudioStreams(for: item.clip, in: item.info).map(\.index)
                let externalAudio = item.clip.session?.externalAudioURL.flatMap { url -> URL? in
                    guard let duration = externalAudioDurations[url], item.externalAudioOffset < duration else { return nil }
                    return url
                }
                let args = Self.normalizeSegmentArguments(
                    sourceURL: item.clip.url, outputURL: pieceURL,
                    segmentRange: item.segment.sourceRange,
                    sourceStartTime: item.clip.session?.sourceRange.start ?? .zero,
                    targetWidth: targetW, targetHeight: targetH, targetFPS: targetFPS,
                    aspectPolicy: plan.normalization.aspectPolicy,
                    userRotationDeltaDegrees: item.clip.session?.rotationDeltaDegrees ?? 0,
                    selectedAudioStreamIndices: selectedAudio,
                    stripMetadata: item.clip.session?.stripMetadata == true,
                    codec: plan.normalization.codec, quality: plan.normalization.quality,
                    useHardwareEncoder: hardware, sourceVideo: item.info.primaryVideo,
                    colorAwareScale: colorAwareScale, externalAudioURL: externalAudio,
                    externalAudioOffset: item.externalAudioOffset,
                    replaceSourceAudio: item.clip.session?.replaceSourceAudioWithExternal == true
                )
                let tracker = FFmpegProgressParser()
                let label = "Encoding \(itemIdx + 1)/\(totalItems): \(item.clip.url.lastPathComponent)"
                let baseFraction = 0.04 + Double(itemIdx) * slicePerItem
                let durUs = item.segment.duration.seconds * 1_000_000.0
                _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false) { line in
                    if let progress = tracker.parseLine(
                        line, durationMicros: durUs, baseFraction: baseFraction,
                        sliceFraction: slicePerItem, stage: label, current: itemIdx + 1, total: totalItems
                    ) {
                        onProgress(progress)
                    }
                }
                let info = try await probe.probe(url: pieceURL, includeAudioPackets: false)
                try verifyNormalizedFormat(info, plan: plan)
                try verifyNormalizedPieceDuration(info, expected: item.segment.duration, fps: targetFPS, clipName: item.clip.url.lastPathComponent)
                pieces.append(PreparedPiece(url: pieceURL, info: info, clipIndex: item.clipIndex))
            }
            return PreparedCompilation(
                pieces: pieces, requiresDecodeVerification: Self.hasDifferentCodecConfiguration(pieces)
            )
        }

        if hardwareAvailable {
            do {
                return try await encodePass(hardware: true)
            } catch is CancellationError {
                throw CancellationError()
            } catch ProcessError.cancelled {
                throw ProcessError.cancelled
            } catch {
                onProgress(ExportProgress(
                    fractionCompleted: 0.04, stageDescription: "Retrying normalization with software encoder…",
                    currentSegment: 1, totalSegments: totalItems
                ))
                return try await encodePass(hardware: false)
            }
        }
        return try await encodePass(hardware: false)
    }

    // MARK: - Verification

    private static func hasDifferentCodecConfiguration(_ pieces: [PreparedPiece]) -> Bool {
        guard let first = pieces.first?.info else { return false }
        return pieces.dropFirst().contains { piece in
            piece.info.primaryVideo?.extradataHash != first.primaryVideo?.extradataHash
                || piece.info.primaryVideo?.profile != first.primaryVideo?.profile
                || piece.info.audioStreams.map(\.extradataHash) != first.audioStreams.map(\.extradataHash)
        }
    }

    private func verifyPreparedStreams(_ pieces: [PreparedPiece], isAudioOnly: Bool) throws {
        guard let reference = pieces.first?.info else {
            throw StreamCopyExportError.verificationFailed("No streams to concatenate.")
        }
        for piece in pieces {
            guard Self.hasCanonicalStreamLayout(piece.info, audioCount: reference.audioStreams.count, isAudioOnly: isAudioOnly),
                  piece.info.duration.isValidNumeric, piece.info.duration > .zero else {
                throw StreamCopyExportError.verificationFailed("A prepared clip has a mismatched stream layout or invalid duration.")
            }
            try verifyStreamParameters(piece.info, against: reference, isAudioOnly: isAudioOnly)
            if piece.info.primaryVideo?.timeBase.doubleValue != reference.primaryVideo?.timeBase.doubleValue
                || piece.info.audioStreams.map({ $0.timeBase?.doubleValue }) != reference.audioStreams.map({ $0.timeBase?.doubleValue }) {
                throw StreamCopyExportError.verificationFailed("Prepared clips have mismatched stream time bases. Use Normalize & Encode.")
            }
        }
    }

    private func verifyStreamParameters(_ info: MediaInfo, against reference: MediaInfo, isAudioOnly: Bool) throws {
        if !isAudioOnly {
            guard let video = info.primaryVideo, let expected = reference.primaryVideo,
                  info.videoStreams.count == 1,
                  video.codecName == expected.codecName,
                  video.width == expected.width, video.height == expected.height,
                  video.pixelFormat == expected.pixelFormat, video.bitDepth == expected.bitDepth,
                  (video.rotationDegrees - expected.rotationDegrees) % 360 == 0,
                  video.hdrFormat == expected.hdrFormat,
                  video.dolbyVisionConfiguration == expected.dolbyVisionConfiguration,
                  ExportVerifier.hdrIssues(source: expected, output: video, container: info.containerExtension).isEmpty else {
                throw StreamCopyExportError.verificationFailed("Compilation video parameters differ from the prepared streams.")
            }
        } else if !info.videoStreams.isEmpty {
            throw StreamCopyExportError.verificationFailed("Audio compilation unexpectedly contains video.")
        }
        guard info.audioStreams.count == reference.audioStreams.count else {
            throw StreamCopyExportError.verificationFailed("Compilation audio track count differs from the prepared streams.")
        }
        for (audio, expected) in zip(info.audioStreams, reference.audioStreams) {
            let needsMatchingConfig = ["aac", "alac", "opus", "vorbis"].contains(audio.codecName.lowercased())
            guard audio.codecName == expected.codecName,
                  audio.channels == expected.channels,
                  audio.sampleRate == expected.sampleRate,
                  audio.channelLayout == expected.channelLayout,
                  audio.bitDepth == expected.bitDepth,
                  audio.sampleFormat == expected.sampleFormat,
                  audio.profile == expected.profile,
                  !needsMatchingConfig || audio.extradataHash == expected.extradataHash else {
                throw StreamCopyExportError.verificationFailed("Compilation audio parameters differ from the prepared streams. Use Normalize & Encode.")
            }
        }
    }

    private func verifyNormalizedFormat(_ info: MediaInfo, plan: CompilationExportPlan) throws {
        guard let video = info.primaryVideo, video.width == plan.resolvedTargetWidth,
              video.height == plan.resolvedTargetHeight,
              video.codecName == plan.normalization.codec.rawValue,
              video.pixelFormat == "yuv420p", video.bitDepth == 8,
              video.rotationDegrees == 0,
              video.hdrFormat == .sdr, video.dolbyVisionConfiguration == nil,
              video.colorSpace == "bt709", video.colorTransfer == "bt709",
              video.colorPrimaries == "bt709", video.colorRange == "tv" else {
            throw StreamCopyExportError.verificationFailed("Normalized video does not match the requested 8-bit SDR BT.709 format.")
        }
        guard info.audioStreams.count == 1, let audio = info.primaryAudio,
              audio.codecName == "aac", audio.sampleRate == 48_000, audio.channels == 2 else {
            throw StreamCopyExportError.verificationFailed("Normalized audio does not match the requested AAC stereo format.")
        }
    }

    private func verifyNormalizedPieceDuration(_ info: MediaInfo, expected: CMTime, fps: Double, clipName: String) throws {
        let wanted = expected.seconds
        let frameTolerance = max(0.05, 2 / fps + 0.005)
        let containerTolerance = max(frameTolerance, 4 / fps + 0.03)
        guard wanted > 0, info.duration.isValidNumeric,
              abs(info.duration.seconds - wanted) <= containerTolerance,
              let videoDuration = info.primaryVideo?.duration,
              videoDuration.isValidNumeric, videoDuration > .zero,
              abs(videoDuration.seconds - wanted) <= frameTolerance,
              let audioDuration = info.primaryAudio?.duration,
              audioDuration.isValidNumeric, audioDuration > .zero,
              abs(audioDuration.seconds - wanted) <= containerTolerance else {
            throw StreamCopyExportError.verificationFailed(
                String(format: "Normalized clip “%@” duration differs from the requested range (%.3fs expected, %.3fs produced).", clipName, wanted, info.duration.seconds)
            )
        }
    }

    private func verifyFinalDuration(_ info: MediaInfo, prepared: PreparedCompilation) throws {
        let expected = prepared.pieces.reduce(0.0) { $0 + $1.info.duration.seconds }
        let fps = max(1.0, info.primaryVideo?.nominalFPS ?? 25.0)
        let packetDuration = info.audioStreams.map(\.packetDurationEstimate).max() ?? 0
        let tolerance = max(0.1, 2 / fps) + Double(prepared.pieces.count) * max(0.005, packetDuration)
        guard expected > 0, info.duration.isValidNumeric, info.duration > .zero,
              abs(info.duration.seconds - expected) <= tolerance else {
            throw StreamCopyExportError.verificationFailed(
                String(format: "Compilation duration mismatch (expected %.3fs, got %.3fs).", expected, info.duration.seconds)
            )
        }

        // The concat demuxer offsets each piece by the preceding container
        // duration. Account for shorter/later streams in the last piece instead
        // of rejecting source material with intentionally differing track ends.
        guard let last = prepared.pieces.last else { return }
        let priorDuration = expected - last.info.duration.seconds
        func verifyTrack(_ actual: CMTime?, lastDuration: CMTime?, label: String) throws {
            guard let actual, let lastDuration, actual.isValidNumeric, lastDuration.isValidNumeric,
                  actual > .zero, lastDuration > .zero else { return }
            let expectedTrack = priorDuration + lastDuration.seconds
            if abs(actual.seconds - expectedTrack) > tolerance {
                throw StreamCopyExportError.verificationFailed(
                    String(format: "Compilation %@ duration mismatch (expected %.3fs, got %.3fs).", label, expectedTrack, actual.seconds)
                )
            }
        }
        try verifyTrack(info.primaryVideo?.duration, lastDuration: last.info.primaryVideo?.duration, label: "video")
        for (index, audio) in info.audioStreams.enumerated() {
            let lastAudio = last.info.audioStreams[index]
            try verifyTrack(audio.duration, lastDuration: lastAudio.duration, label: "audio #\(index + 1)")
        }
    }

    // MARK: - Final Concatenation & Chapters

    private func finalizeConcatenation(
        prepared: PreparedCompilation,
        pieceDurations: [Double],
        plan: CompilationExportPlan,
        ffmpeg: URL,
        tempDir: URL,
        containerExtension ext: String,
        isAudioOnly: Bool,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> URL {
        let chaptersURL: URL?
        if plan.chapterMode != .none {
            let entries = Self.buildChapterEntries(for: plan.clips, pieceDurations: pieceDurations, mode: plan.chapterMode)
            if !entries.isEmpty {
                let metaURL = tempDir.appendingPathComponent("chapters.txt")
                try Self.buildFFMetadataChapters(entries: entries).write(to: metaURL, atomically: true, encoding: .utf8)
                chaptersURL = metaURL
            } else {
                chaptersURL = nil
            }
        } else {
            chaptersURL = nil
        }

        if prepared.pieces.count == 1, let piece = prepared.pieces.first,
           chaptersURL == nil, piece.info.chapters.isEmpty,
           piece.url.pathExtension.lowercased() == ext,
           piece.url.deletingLastPathComponent() == tempDir {
            return piece.url
        }

        let tempFinalURL = tempDir.appendingPathComponent("compilation.\(ext)")
        let concatListURL = tempDir.appendingPathComponent("concat.txt")
        let concatContent = prepared.pieces
            .map { "file '\(FFmpegConcatEscaper.escapePath($0.url.path))'" }
            .joined(separator: "\n") + "\n"
        try concatContent.write(to: concatListURL, atomically: true, encoding: .utf8)

        onProgress(ExportProgress(
            fractionCompleted: 0.85, stageDescription: "Assembling \(prepared.pieces.count) piece(s)…",
            currentSegment: plan.clips.count, totalSegments: plan.clips.count
        ))

        // Check the actual inputs after notifying the UI, which may take a
        // noticeable amount of time, and again after reading them.
        func verifyPiecesExist() throws {
            for piece in prepared.pieces {
                guard FileManager.default.fileExists(atPath: piece.url.path),
                      piece.info.fileIdentity.map({ CacheFileIdentity.compute(for: piece.url) == $0 }) ?? true else {
                    throw StreamCopyExportError.verificationFailed("Prepared clip “\(piece.url.lastPathComponent)” is missing or changed.")
                }
            }
        }
        try verifyPiecesExist()
        let totalUs = max(1.0, pieceDurations.reduce(0, +) * 1_000_000.0)
        let tracker = FFmpegProgressParser()
        let args = Self.concatCompilationArguments(
            concatListURL: concatListURL, chaptersMetadataURL: chaptersURL,
            outputURL: tempFinalURL, containerExtension: ext,
            sourceVideo: prepared.pieces.first?.info.primaryVideo,
            sourceAudio: prepared.pieces.first?.info.audioStreams ?? [], isAudioOnly: isAudioOnly,
            stripMetadata: plan.clips.contains { $0.session?.stripMetadata == true }
        )
        _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false) { line in
            if let progress = tracker.parseLine(
                line, durationMicros: totalUs, baseFraction: 0.85, sliceFraction: 0.10,
                stage: "Assembling compilation…", current: plan.clips.count, total: plan.clips.count
            ) {
                onProgress(progress)
            }
        }
        try verifyPiecesExist()
        return tempFinalURL
    }

    // MARK: - Encoder Detection Helpers

    private static func inputColorDescription(_ video: VideoStreamInfo?) -> (primaries: String, transfer: String, matrix: String, range: String) {
        let pixelFormat = video?.pixelFormat ?? ""
        let isRGB = ["rgb", "bgr", "gbr", "argb", "abgr"].contains { pixelFormat.hasPrefix($0) }
        func known(_ value: String?, fallback: String) -> String {
            guard let value, !["unknown", "unspecified", "reserved"].contains(value.lowercased()) else {
                return fallback
            }
            return value
        }
        let unspecifiedRange = video?.colorRange == nil || video?.colorRange == "unknown"
        let fullRange = video?.colorRange == "pc" || video?.colorRange == "jpeg"
            || (unspecifiedRange && (isRGB || pixelFormat.hasPrefix("yuvj")))
        let range = fullRange ? "full" : "limited"
        switch video?.hdrFormat ?? .sdr {
        case .hdr10:
            return ("bt2020", "smpte2084", known(video?.colorSpace, fallback: "bt2020nc"), range)
        case .hlg:
            return ("bt2020", "arib-std-b67", known(video?.colorSpace, fallback: "bt2020nc"), range)
        case .dolbyVision:
            let transfer = video?.dolbyVisionConfiguration?.compatibilityID == 4 ? "arib-std-b67" : "smpte2084"
            return ("bt2020", transfer, known(video?.colorSpace, fallback: "bt2020nc"), range)
        case .sdr:
            return (
                known(video?.colorPrimaries, fallback: "bt709"),
                known(video?.colorTransfer, fallback: isRGB ? "iec61966-2-1" : "bt709"),
                known(video?.colorSpace, fallback: isRGB ? "gbr" : "bt709"),
                range
            )
        }
    }

    private func supportsColorAwareScale(ffmpeg: URL) async throws -> Bool {
        let output = try await runner.run(executableURL: ffmpeg, arguments: ["-hide_banner", "-h", "filter=scale"], timeout: 10)
        let help = String(decoding: output.stdout, as: UTF8.self) + output.stderr
        return help.contains("out_primaries") && help.contains("out_transfer") && help.contains("perceptual")
    }

    func isEncoderAvailable(name: String, ffmpeg: URL) async -> Bool {
        let key = ffmpeg.resolvingSymlinksInPath()
        guard let identity = FFmpegEncoderListing.ExecutableIdentity(url: key) else { return false }
        if let cached = Self.hardwareCacheLock.withLock({ Self.hardwareEncoderCache[key] }),
           cached.identity == identity {
            return cached.names.contains(name)
        }
        guard let output = try? await runner.run(
            executableURL: key, arguments: ["-hide_banner", "-encoders"], timeout: 10
        ) else { return false }
        let names = FFmpegEncoderListing.names(in: output, mediaType: "V")
        guard !Task.isCancelled, FFmpegEncoderListing.ExecutableIdentity(url: key) == identity else { return false }
        if !names.isEmpty {
            Self.hardwareCacheLock.withLock { Self.hardwareEncoderCache[key] = (identity, names) }
        }
        return names.contains(name)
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
