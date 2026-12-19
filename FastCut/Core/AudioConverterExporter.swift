import CoreMedia
import Darwin
import Foundation

public struct LoudnormMeasurements: Equatable, Sendable {
    public let inputI: String
    public let inputTP: String
    public let inputLRA: String
    public let inputThresh: String
    public let targetOffset: String

    public init(
        inputI: String,
        inputTP: String,
        inputLRA: String,
        inputThresh: String,
        targetOffset: String
    ) {
        self.inputI = inputI
        self.inputTP = inputTP
        self.inputLRA = inputLRA
        self.inputThresh = inputThresh
        self.targetOffset = targetOffset
    }

    public static func parse(fromFFmpegStderr stderr: String) -> LoudnormMeasurements? {
        guard let openBrace = stderr.lastIndex(of: "{"),
              let closeBrace = stderr[openBrace...].firstIndex(of: "}") else {
            return nil
        }
        let jsonSlice = String(stderr[openBrace...closeBrace])
        guard let data = jsonSlice.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inputI = dict["input_i"] as? String,
              let inputTP = dict["input_tp"] as? String,
              let inputLRA = dict["input_lra"] as? String,
              let inputThresh = dict["input_thresh"] as? String,
              let targetOffset = dict["target_offset"] as? String else {
            return nil
        }
        let values = [inputI, inputTP, inputLRA, inputThresh, targetOffset]
        guard values.allSatisfy({ Double($0)?.isFinite == true }) else {
            return nil
        }
        return LoudnormMeasurements(
            inputI: inputI,
            inputTP: inputTP,
            inputLRA: inputLRA,
            inputThresh: inputThresh,
            targetOffset: targetOffset
        )
    }
}

enum FFmpegEncoderListing {
    struct ExecutableIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init?(url: URL) {
            var attributes = stat()
            let result = url.withUnsafeFileSystemRepresentation { path in
                guard let path else { return Int32(-1) }
                return stat(path, &attributes)
            }
            guard result == 0 else { return nil }
            device = attributes.st_dev
            inode = attributes.st_ino
            size = attributes.st_size
            modifiedSeconds = attributes.st_mtimespec.tv_sec
            modifiedNanoseconds = attributes.st_mtimespec.tv_nsec
            changedSeconds = attributes.st_ctimespec.tv_sec
            changedNanoseconds = attributes.st_ctimespec.tv_nsec
        }
    }

    static func names(in output: ProcessOutput, mediaType: Character) -> Set<String> {
        let text = String(decoding: output.stdout, as: UTF8.self) + "\n" + output.stderr
        return Set(text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard columns.count >= 2, columns[0].count == 6,
                  columns[0].first == mediaType, columns[1] != "=" else { return nil }
            return String(columns[1])
        })
    }
}

public final class AudioEncoderResolver: @unchecked Sendable {
    public static let shared = AudioEncoderResolver()
    private let lock = NSLock()
    private var cache: [URL: (identity: FFmpegEncoderListing.ExecutableIdentity, names: Set<String>)] = [:]

    /// Both the synchronous export planner and the executor use the same
    /// capabilities. Failed or interrupted lookups never populate the cache.
    public func encoders(ffmpegURL: URL?) -> Set<String>? {
        guard let key = ffmpegURL?.resolvingSymlinksInPath(),
              let identity = FFmpegEncoderListing.ExecutableIdentity(url: key) else { return nil }
        if let cached = lock.withLock({ cache[key] }), cached.identity == identity {
            return cached.names
        }
        guard let output = try? ProcessRunner().runSynchronously(
            executableURL: key, arguments: ["-hide_banner", "-encoders"], timeout: 10
        ) else { return nil }

        let names = FFmpegEncoderListing.names(in: output, mediaType: "A")
        guard !names.isEmpty, FFmpegEncoderListing.ExecutableIdentity(url: key) == identity else { return nil }
        lock.withLock { cache[key] = (identity, names) }
        return names
    }
}

public final class AudioConverterExporter: Sendable {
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

    public static func encoderArguments(
        for settings: AudioConversionSettings,
        hasLibVorbis: Bool = false
    ) -> [String] {
        var args: [String] = []

        switch settings.format {
        case .mp3:
            args.append(contentsOf: ["-c:a", "libmp3lame"])
            if settings.bitrateMode == .cbr {
                args.append(contentsOf: ["-b:a", "\(settings.bitrateKbps)k"])
            } else {
                let q: String
                switch settings.vbrQuality {
                case .high: q = "0"
                case .medium: q = "2"
                case .compact: q = "4"
                }
                args.append(contentsOf: ["-q:a", q])
            }
            args.append(contentsOf: ["-id3v2_version", "3"])

        case .aac:
            args.append(contentsOf: ["-c:a", "aac"])
            if settings.bitrateMode == .cbr {
                args.append(contentsOf: ["-b:a", "\(settings.bitrateKbps)k"])
            } else {
                let q: String
                switch settings.vbrQuality {
                case .high: q = "2"
                case .medium: q = "1.5"
                case .compact: q = "1.0"
                }
                args.append(contentsOf: ["-q:a", q])
            }
            args.append(contentsOf: ["-movflags", "+faststart"])

        case .flac:
            args.append(contentsOf: ["-c:a", "flac", "-compression_level", "\(settings.flacCompressionLevel)"])

        case .wav:
            let codec: String
            switch settings.pcmBitDepth {
            case .bit16: codec = "pcm_s16le"
            case .bit24: codec = "pcm_s24le"
            case .bit32Float: codec = "pcm_f32le"
            }
            args.append(contentsOf: ["-c:a", codec])

        case .opus:
            args.append(contentsOf: ["-c:a", "libopus"])
            if settings.bitrateMode == .cbr {
                args.append(contentsOf: ["-vbr", "off", "-b:a", "\(settings.bitrateKbps)k"])
            } else {
                let kbps: Int
                switch settings.vbrQuality {
                case .high: kbps = 192
                case .medium: kbps = 128
                case .compact: kbps = 96
                }
                args.append(contentsOf: ["-vbr", "on", "-b:a", "\(kbps)k"])
            }

        case .alac:
            args.append(contentsOf: ["-c:a", "alac", "-movflags", "+faststart"])

        case .ogg:
            if hasLibVorbis {
                args.append(contentsOf: ["-c:a", "libvorbis"])
                if settings.bitrateMode == .cbr {
                    args.append(contentsOf: ["-b:a", "\(settings.bitrateKbps)k"])
                } else {
                    let q: String
                    switch settings.vbrQuality {
                    case .high: q = "6"
                    case .medium: q = "4"
                    case .compact: q = "2"
                    }
                    args.append(contentsOf: ["-q:a", q])
                }
            } else {
                let effectiveKbps = settings.bitrateMode == .cbr
                    ? settings.bitrateKbps
                    : settings.vbrQuality.approximateKbps
                args.append(contentsOf: ["-c:a", "vorbis", "-strict", "-2", "-b:a", "\(effectiveKbps)k"])
            }

        case .aiff:
            args.append(contentsOf: ["-c:a", settings.expectedProbeCodecName, "-write_id3v2", "1"])
        }

        return args
    }

    public static func clampedFades(
        fadeIn: Double,
        fadeOut: Double,
        durationSeconds: Double
    ) -> (fadeIn: Double, fadeOut: Double) {
        let dur = max(0.0, durationSeconds)
        guard dur > 0.001 else { return (0, 0) }
        var inSec = max(0.0, fadeIn)
        var outSec = max(0.0, fadeOut)
        let total = inSec + outSec
        if total > dur {
            let scale = dur / total
            inSec *= scale
            outSec *= scale
        }
        return (inSec, outSec)
    }

    private static func channelLayoutString(for stream: AudioStreamInfo) -> String {
        if let layout = stream.channelLayout?.trimmingCharacters(in: .whitespacesAndNewlines),
           !layout.isEmpty, layout.lowercased() != "unknown" {
            return layout
        }
        let ch = stream.channels ?? 2
        switch ch {
        case 1: return "mono"
        case 2: return "stereo"
        default: return "\(max(1, ch))c"
        }
    }

    public static func buildFilterComplex(
        audioStreamIndices: [Int],
        segments: [PlannedSegment],
        sourceStart: CMTime,
        settings: AudioConversionSettings,
        sourceSampleRates: [Int: Int] = [:],
        trackDurations: [Int: Double] = [:],
        loudnormMeasurements: [Int: LoudnormMeasurements] = [:],
        analysisMode: Bool = false,
        source: MediaInfo? = nil,
        sourceRange: CMTimeRange? = nil,
        alignmentStreams: [AudioStreamInfo] = []
    ) -> (filterComplex: String, outputLabels: [String]) {
        var chains: [String] = []
        var outputLabels: [String] = []
        let requestedDuration = segments.reduce(0.0) { $0 + max(0.0, $1.actualRange.duration.seconds) }
        let posixLocale = Locale(identifier: "en_US_POSIX")
        let syncStreams = alignmentStreams.count > 1 ? alignmentStreams : []
        let streamByIndex = Dictionary(uniqueKeysWithValues: syncStreams.map { ($0.index, $0) })

        for (streamPos, streamIdx) in audioStreamIndices.enumerated() {
            let targetDuration = trackDurations[streamIdx] ?? requestedDuration
            let fades = clampedFades(fadeIn: settings.fadeInSeconds, fadeOut: settings.fadeOutSeconds,
                                     durationSeconds: targetDuration)
            var segLabels: [String] = []
            for (segPos, seg) in segments.enumerated() {
                let label = "s\(streamPos)_\(segPos)"
                if !syncStreams.isEmpty,
                   let source,
                   let sourceRange,
                   let stream = streamByIndex[streamIdx],
                   let env = AudioCutTiming.segmentEnvelope(
                       for: seg.actualRange, sourceRange: sourceRange, source: source, streams: syncStreams
                   ) {
                    let rate = stream.sampleRate ?? 48_000
                    let segSamples = max(1, Int64((env.duration.seconds * Double(rate)).rounded()))
                    if let avail = AudioCutTiming.availableRange(
                        for: seg.actualRange, sourceRange: sourceRange, source: source, stream: stream
                    ) {
                        let envStartRel = max(0.0, CMTimeSubtract(env.start, sourceRange.start).seconds + source.startTime.seconds)
                        let envEndRel = max(envStartRel, CMTimeSubtract(env.end, sourceRange.start).seconds + source.startTime.seconds)
                        let startStr = String(format: "%.6f", locale: posixLocale, envStartRel)
                        let endStr = String(format: "%.6f", locale: posixLocale, envEndRel)
                        let leadGap = max(0.0, CMTimeSubtract(avail.start, env.start).seconds)
                        let leadSamples = Int64((leadGap * Double(rate)).rounded())
                        var segFilters = [
                            "atrim=start=\(startStr):end=\(endStr)",
                            "asetpts=PTS-STARTPTS"
                        ]
                        if leadSamples > 0 {
                            segFilters.append("adelay=\(leadSamples)S:all=1")
                        }
                        segFilters += [
                            "apad=whole_len=\(segSamples)",
                            "atrim=end_sample=\(segSamples)",
                            "asetpts=PTS-STARTPTS"
                        ]
                        chains.append("[0:\(streamIdx)]\(segFilters.joined(separator: ","))[\(label)]")
                    } else {
                        let layout = channelLayoutString(for: stream)
                        chains.append("anullsrc=r=\(rate):cl=\(layout),atrim=end_sample=\(segSamples),asetpts=PTS-STARTPTS[\(label)]")
                    }
                } else {
                    let relStart = max(0.0, CMTimeSubtract(seg.actualRange.start, sourceStart).seconds)
                    let relEnd = CMTimeSubtract(seg.actualRange.end, sourceStart).seconds
                    let startStr = String(format: "%.6f", locale: posixLocale, relStart)
                    let endStr = String(format: "%.6f", locale: posixLocale, relEnd)
                    chains.append("[0:\(streamIdx)]atrim=start=\(startStr):end=\(endStr),asetpts=PTS-STARTPTS[\(label)]")
                }
                segLabels.append("[\(label)]")
            }

            var currentLabel: String
            if segLabels.count == 1 {
                currentLabel = String(segLabels[0].dropFirst().dropLast())
            } else {
                let catLabel = "cat\(streamPos)"
                chains.append("\(segLabels.joined())concat=n=\(segLabels.count):v=0:a=1[\(catLabel)]")
                currentLabel = catLabel
            }

            var postFilters: [String] = []
            let rate = settings.resolvedSampleRate(sourceRate: sourceSampleRates[streamIdx])
            if let rate {
                postFilters.append("aresample=\(rate)")
            }
            if let channels = settings.channels.channelCount {
                postFilters.append("aformat=channel_layouts=\(channels == 1 ? "mono" : "stereo")")
            }
            if fades.fadeIn > 0.001 {
                postFilters.append(String(format: "afade=t=in:st=0:d=%.4f", fades.fadeIn))
            }
            if fades.fadeOut > 0.001 {
                let outStart = max(0.0, targetDuration - fades.fadeOut)
                postFilters.append(String(format: "afade=t=out:st=%.4f:d=%.4f", outStart, fades.fadeOut))
            }

            if settings.loudnessNormalization.enabled {
                let ln = settings.loudnessNormalization
                if analysisMode {
                    postFilters.append(String(
                        format: "loudnorm=I=%.2f:TP=%.2f:LRA=%.2f:print_format=json",
                        ln.targetLUFS, ln.truePeakDBTP, ln.loudnessRangeLU
                    ))
                } else if let m = loudnormMeasurements[streamIdx] {
                    postFilters.append(String(
                        format: "loudnorm=I=%.2f:TP=%.2f:LRA=%.2f:measured_I=%@:measured_LRA=%@:measured_TP=%@:measured_thresh=%@:offset=%@:linear=true",
                        ln.targetLUFS, ln.truePeakDBTP, ln.loudnessRangeLU,
                        m.inputI, m.inputLRA, m.inputTP, m.inputThresh, m.targetOffset
                    ))
                } else {
                    postFilters.append(String(
                        format: "loudnorm=I=%.2f:TP=%.2f:LRA=%.2f",
                        ln.targetLUFS, ln.truePeakDBTP, ln.loudnessRangeLU
                    ))
                }
                // Dynamic loudnorm uses a 192 kHz internal sample rate. Restore the
                // rate of this particular track, in both analysis and encoding.
                postFilters.append("aresample=\(rate ?? 48_000)")
            }

            if !postFilters.isEmpty {
                let outLabel = "out\(streamPos)"
                chains.append("[\(currentLabel)]\(postFilters.joined(separator: ","))[\(outLabel)]")
                currentLabel = outLabel
            }

            outputLabels.append(currentLabel)
        }

        return (chains.joined(separator: ";"), outputLabels)
    }

    public static func convertArguments(
        sourceURL: URL,
        outputURL: URL,
        segments: [PlannedSegment],
        sourceStart: CMTime,
        audioStreamIndices: [Int],
        settings: AudioConversionSettings,
        sourceSampleRates: [Int: Int],
        trackDurations: [Int: Double] = [:],
        coverArt: AuxiliaryStreamInfo?,
        stripMetadata: Bool,
        hasLibVorbis: Bool,
        copyChapters: Bool = false,
        loudnormMeasurements: [Int: LoudnormMeasurements] = [:],
        source: MediaInfo? = nil,
        sourceRange: CMTimeRange? = nil,
        alignmentStreams: [AudioStreamInfo] = []
    ) -> [String] {
        var args = ["-nostdin", "-hide_banner", "-y", "-xerror", "-i", sourceURL.path]

        let built = buildFilterComplex(
            audioStreamIndices: audioStreamIndices,
            segments: segments,
            sourceStart: sourceStart,
            settings: settings,
            sourceSampleRates: sourceSampleRates,
            trackDurations: trackDurations,
            loudnormMeasurements: loudnormMeasurements,
            analysisMode: false,
            source: source,
            sourceRange: sourceRange,
            alignmentStreams: alignmentStreams
        )

        args.append(contentsOf: ["-filter_complex", built.filterComplex])
        for label in built.outputLabels {
            args.append(contentsOf: ["-map", "[\(label)]"])
        }

        args += AudioMuxerArguments.attachedCover(input: 0, stream: coverArt)

        args.append(contentsOf: encoderArguments(
            for: settings,
            hasLibVorbis: hasLibVorbis
        ))

        args += AudioMuxerArguments.metadata(
            input: 0, streamIndices: audioStreamIndices, strip: stripMetadata, copyChapters: copyChapters
        )
        args.append(contentsOf: ["-progress", "pipe:1", "-nostats", outputURL.path])
        return args
    }

    public func export(
        plan: ExportPlan,
        sourceRange: CMTimeRange,
        sourceMediaInfo: MediaInfo? = nil,
        allowOverwrite: Bool = true,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportResult {
        guard plan.canExport else {
            throw StreamCopyExportError.invalidPlan(issue: plan.blockingIssues.first, fallback: "Export plan is invalid.")
        }
        guard plan.mode == .audioConvert, let settings = plan.audioConversion else {
            throw StreamCopyExportError.invalidPlan("AudioConverterExporter requires an audio conversion plan.")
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

        let tempDir = destinationDir.appendingPathComponent(".fastcut-audio-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempDir)
        }

        let source: MediaInfo
        if let sourceMediaInfo {
            source = sourceMediaInfo
        } else {
            source = try await probe.probe(url: plan.sourceURL, includeAudioPackets: false)
        }

        let selectedStreams = source.audioStreams.filter { plan.includedStreamIndices.contains($0.index) }
        guard !selectedStreams.isEmpty else {
            throw StreamCopyExportError.invalidPlan("No audio streams are selected.")
        }
        guard let encoders = AudioEncoderResolver.shared.encoders(ffmpegURL: ffmpeg) else {
            throw StreamCopyExportError.invalidPlan("Could not inspect the installed FFmpeg audio encoders.")
        }
        if let error = settings.validationErrors(for: selectedStreams, encoders: encoders).first {
            throw StreamCopyExportError.invalidPlan(error)
        }
        let streamIndices = selectedStreams.map(\.index)
        let sourceSampleRates = Dictionary(uniqueKeysWithValues: selectedStreams.compactMap { stream in
            stream.sampleRate.map { (stream.index, $0) }
        })
        let coverArt = plan.preserveCoverArt ? source.attachedPictureStream : nil
        let hasLibVorbis = encoders.contains("libvorbis")
        let ext = settings.format.fileExtension
        let tracker = FFmpegProgressParser()

        if plan.operation == .separateSegments {
            return try await exportSeparateSegments(
                plan: plan,
                source: source,
                sourceRange: sourceRange,
                streamIndices: streamIndices,
                settings: settings,
                sourceSampleRates: sourceSampleRates,
                coverArt: coverArt,
                hasLibVorbis: hasLibVorbis,
                ffmpeg: ffmpeg,
                tempDir: tempDir,
                ext: ext,
                tracker: tracker,
                onProgress: onProgress
            )
        }

        let rawDurations = AudioCutTiming.decodedDurations(
            segments: plan.plannedSegments, sourceRange: sourceRange, source: source, streams: selectedStreams
        )
        guard !rawDurations.values.contains(where: { $0 <= 0 }) else {
            throw StreamCopyExportError.invalidPlan("One or more selected audio tracks contain no samples in the chosen range.")
        }
        let syncInfo = AudioCutTiming.synchronizedDurations(
            segments: plan.plannedSegments, sourceRange: sourceRange, source: source, streams: selectedStreams
        )
        let trackDurations = syncInfo.trackDurations
        guard let totalDurationSec = trackDurations.values.max(), totalDurationSec > 0 else {
            throw StreamCopyExportError.invalidPlan("One or more selected audio tracks contain no samples in the chosen range.")
        }
        var measurements: [Int: LoudnormMeasurements] = [:]
        let encodeBaseFraction: Double
        if settings.loudnessNormalization.enabled {
            onProgress(ExportProgress(
                fractionCompleted: 0.04,
                stageDescription: "Analyzing loudness (Pass 1/2)…",
                currentSegment: 1,
                totalSegments: 1
            ))
            measurements = try await analyzeLoudness(
                ffmpeg: ffmpeg,
                sourceURL: plan.sourceURL,
                segments: plan.plannedSegments,
                sourceStart: sourceRange.start,
                audioStreamIndices: streamIndices,
                sourceSampleRates: sourceSampleRates,
                trackDurations: trackDurations,
                settings: settings,
                source: source,
                sourceRange: sourceRange,
                alignmentStreams: selectedStreams
            )
            encodeBaseFraction = 0.35
        } else {
            encodeBaseFraction = 0.04
        }

        try Task.checkCancellation()
        let tempFinalURL = tempDir.appendingPathComponent("output.\(ext)")
        let stageLabel = "Converting to \(settings.format.displayName)…"
        onProgress(ExportProgress(
            fractionCompleted: encodeBaseFraction,
            stageDescription: stageLabel,
            currentSegment: 1,
            totalSegments: 1
        ))

        let args = Self.convertArguments(
            sourceURL: plan.sourceURL,
            outputURL: tempFinalURL,
            segments: plan.plannedSegments,
            sourceStart: sourceRange.start,
            audioStreamIndices: streamIndices,
            settings: settings,
            sourceSampleRates: sourceSampleRates,
            trackDurations: trackDurations,
            coverArt: coverArt,
            stripMetadata: plan.stripMetadata,
            hasLibVorbis: hasLibVorbis,
            copyChapters: source.isAudioOnly && plan.plannedSegments.count == 1 && !AudioCutTiming.isTrimmed(plan.plannedSegments[0].actualRange, in: sourceRange),
            loudnormMeasurements: measurements,
            source: source,
            sourceRange: sourceRange,
            alignmentStreams: selectedStreams
        )

        let durationUs = max(1.0, totalDurationSec * 1_000_000.0)
        _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false) { line in
            if let progress = tracker.parseLine(
                line,
                durationMicros: durationUs,
                baseFraction: encodeBaseFraction,
                sliceFraction: 0.92 - encodeBaseFraction,
                stage: stageLabel,
                current: 1,
                total: 1
            ) {
                onProgress(progress)
            }
        }

        try Task.checkCancellation()
        onProgress(ExportProgress(
            fractionCompleted: 0.95,
            stageDescription: "Verifying converted audio…",
            currentSegment: 1,
            totalSegments: 1
        ))

        try await AudioMuxerArguments.requireDecodableAudio(at: tempFinalURL, ffmpeg: ffmpeg, runner: runner)
        let report = try await verifier.verifyExport(
            tempURL: tempFinalURL, source: source, plan: plan,
            expectedDurationOverride: CMTime(seconds: totalDurationSec, preferredTimescale: 1_000_000)
        )
        let fileSize = report.fileSize
        let verified = report.verifiedMediaInfo

        try OutputFiles.publish(tempFinalURL, to: plan.outputURL, protecting: [plan.sourceURL], allowOverwrite: allowOverwrite)

        onProgress(ExportProgress(
            fractionCompleted: 1.0,
            stageDescription: "Done",
            currentSegment: 1,
            totalSegments: 1,
            bytesWritten: fileSize
        ))

        let finalVerified = verified.withURL(plan.outputURL)

        return ExportResult(
            outputURL: plan.outputURL,
            outputURLs: [plan.outputURL],
            verifiedMediaInfo: finalVerified,
            fileSize: fileSize
        )
    }

    private func exportSeparateSegments(
        plan: ExportPlan,
        source: MediaInfo,
        sourceRange: CMTimeRange,
        streamIndices: [Int],
        settings: AudioConversionSettings,
        sourceSampleRates: [Int: Int],
        coverArt: AuxiliaryStreamInfo?,
        hasLibVorbis: Bool,
        ffmpeg: URL,
        tempDir: URL,
        ext: String,
        tracker: FFmpegProgressParser,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportResult {
        let total = plan.plannedSegments.count
        var tempOutputs: [URL] = []
        var totalSize: Int64 = 0
        var firstVerified: MediaInfo?

        let selectedStreams = source.audioStreams.filter { streamIndices.contains($0.index) }
        for (idx, segment) in plan.plannedSegments.enumerated() {
            try Task.checkCancellation()
            let tempOut = tempDir.appendingPathComponent(String(format: "part_%04d.%@", idx, ext))
            let rawDurations = AudioCutTiming.decodedDurations(
                segments: [segment], sourceRange: sourceRange, source: source,
                streams: selectedStreams
            )
            guard !rawDurations.values.contains(where: { $0 <= 0 }) else {
                throw StreamCopyExportError.invalidPlan("Segment \(idx + 1) has no samples for a selected audio track.")
            }
            let trackDurations = AudioCutTiming.synchronizedDurations(
                segments: [segment], sourceRange: sourceRange, source: source, streams: selectedStreams
            ).trackDurations
            guard let segDurSec = trackDurations.values.max(), segDurSec > 0 else {
                throw StreamCopyExportError.invalidPlan("Segment \(idx + 1) has no samples for a selected audio track.")
            }
            let baseFraction = Double(idx) / Double(total) * 0.92
            let sliceFraction = (1.0 / Double(total)) * 0.92

            var measurements: [Int: LoudnormMeasurements] = [:]
            if settings.loudnessNormalization.enabled {
                onProgress(ExportProgress(
                    fractionCompleted: baseFraction,
                    stageDescription: "Analyzing loudness for part \(idx + 1)/\(total)…",
                    currentSegment: idx + 1,
                    totalSegments: total
                ))
                measurements = try await analyzeLoudness(
                    ffmpeg: ffmpeg,
                    sourceURL: plan.sourceURL,
                    segments: [segment],
                    sourceStart: sourceRange.start,
                    audioStreamIndices: streamIndices,
                    sourceSampleRates: sourceSampleRates,
                    trackDurations: trackDurations,
                    settings: settings,
                    source: source,
                    sourceRange: sourceRange,
                    alignmentStreams: selectedStreams
                )
            }

            let stage = "Converting part \(idx + 1) of \(total)…"
            onProgress(ExportProgress(
                fractionCompleted: baseFraction,
                stageDescription: stage,
                currentSegment: idx + 1,
                totalSegments: total
            ))

            let args = Self.convertArguments(
                sourceURL: plan.sourceURL,
                outputURL: tempOut,
                segments: [segment],
                sourceStart: sourceRange.start,
                audioStreamIndices: streamIndices,
                settings: settings,
                sourceSampleRates: sourceSampleRates,
                trackDurations: trackDurations,
                coverArt: coverArt,
                stripMetadata: plan.stripMetadata,
                hasLibVorbis: hasLibVorbis,
                copyChapters: source.isAudioOnly && !AudioCutTiming.isTrimmed(segment.actualRange, in: sourceRange),
                loudnormMeasurements: measurements,
                source: source,
                sourceRange: sourceRange,
                alignmentStreams: selectedStreams
            )

            let durationUs = max(1.0, segDurSec * 1_000_000.0)
            _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false) { line in
                if let progress = tracker.parseLine(
                    line,
                    durationMicros: durationUs,
                    baseFraction: baseFraction,
                    sliceFraction: sliceFraction,
                    stage: stage,
                    current: idx + 1,
                    total: total
                ) {
                    onProgress(progress)
                }
            }

            try await AudioMuxerArguments.requireDecodableAudio(at: tempOut, ffmpeg: ffmpeg, runner: runner)
            let report = try await verifier.verifyExport(
                tempURL: tempOut,
                source: source,
                plan: plan,
                expectedDurationOverride: CMTime(seconds: segDurSec, preferredTimescale: 1_000_000)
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
            stageDescription: "Publishing audio segments…",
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
            verifiedMediaInfo: fallbackInfo.withURL(plan.outputFileURLs[0]),
            fileSize: totalSize
        )
    }

    private func analyzeLoudness(
        ffmpeg: URL,
        sourceURL: URL,
        segments: [PlannedSegment],
        sourceStart: CMTime,
        audioStreamIndices: [Int],
        sourceSampleRates: [Int: Int],
        trackDurations: [Int: Double],
        settings: AudioConversionSettings,
        source: MediaInfo? = nil,
        sourceRange: CMTimeRange? = nil,
        alignmentStreams: [AudioStreamInfo] = []
    ) async throws -> [Int: LoudnormMeasurements] {
        var measurements: [Int: LoudnormMeasurements] = [:]
        for streamIndex in audioStreamIndices {
            try Task.checkCancellation()
            let built = Self.buildFilterComplex(
                audioStreamIndices: [streamIndex],
                segments: segments,
                sourceStart: sourceStart,
                settings: settings,
                sourceSampleRates: sourceSampleRates,
                trackDurations: trackDurations,
                analysisMode: true,
                source: source,
                sourceRange: sourceRange,
                alignmentStreams: alignmentStreams
            )
            guard let label = built.outputLabels.first else { continue }
            let args = [
                "-nostdin", "-hide_banner", "-xerror",
                "-i", sourceURL.path,
                "-filter_complex", built.filterComplex,
                "-map", "[\(label)]",
                "-f", "null", "-"
            ]
            let output = try await runner.run(executableURL: ffmpeg, arguments: args)
            // Silence and clips shorter than the EBU measurement window can return
            // non-finite statistics. Use dynamic normalization only for that track.
            measurements[streamIndex] = LoudnormMeasurements.parse(fromFFmpegStderr: output.stderr)
        }
        return measurements
    }
}
