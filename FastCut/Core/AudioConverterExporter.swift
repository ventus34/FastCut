import CoreMedia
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

public actor AudioEncoderResolver {
    public static let shared = AudioEncoderResolver()
    private var cache: [String: Bool] = [:]

    public func hasLibVorbis(ffmpegURL: URL, runner: ProcessRunner) async -> Bool {
        let key = ffmpegURL.standardizedFileURL.path
        if let cached = cache[key] {
            return cached
        }
        let result: Bool
        do {
            let output = try await runner.run(
                executableURL: ffmpegURL,
                arguments: ["-hide_banner", "-encoders"]
            )
            let text = String(data: output.stdout, encoding: .utf8) ?? ""
            result = text.contains(" libvorbis ")
        } catch {
            result = false
        }
        cache[key] = result
        return result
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
        sourceSampleRate: Int? = nil,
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
            let codec = settings.pcmBitDepth == .bit16 ? "pcm_s16be" : "pcm_s24be"
            args.append(contentsOf: ["-c:a", codec, "-write_id3v2", "1"])
        }

        if let resolvedRate = settings.resolvedSampleRate(sourceRate: sourceSampleRate) {
            args.append(contentsOf: ["-ar", "\(resolvedRate)"])
        }
        if let ch = settings.channels.channelCount {
            args.append(contentsOf: ["-ac", "\(ch)"])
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

    public static func buildFilterComplex(
        audioStreamIndices: [Int],
        segments: [PlannedSegment],
        sourceStart: CMTime,
        settings: AudioConversionSettings,
        loudnormMeasurements: LoudnormMeasurements? = nil,
        analysisMode: Bool = false
    ) -> (filterComplex: String, outputLabels: [String]) {
        var chains: [String] = []
        var outputLabels: [String] = []
        let targetDuration = segments.reduce(0.0) { $0 + max(0.0, $1.actualRange.duration.seconds) }
        let fades = clampedFades(
            fadeIn: settings.fadeInSeconds,
            fadeOut: settings.fadeOutSeconds,
            durationSeconds: targetDuration
        )

        for (streamPos, streamIdx) in audioStreamIndices.enumerated() {
            var segLabels: [String] = []
            for (segPos, seg) in segments.enumerated() {
                let relStart = max(0.0, CMTimeSubtract(seg.actualRange.start, sourceStart).seconds)
                let relEnd = max(relStart + 0.001, CMTimeSubtract(seg.actualRange.end, sourceStart).seconds)
                let startStr = String(format: "%.6f", relStart)
                let endStr = String(format: "%.6f", relEnd)
                let label = "s\(streamPos)_\(segPos)"
                chains.append("[0:\(streamIdx)]atrim=start=\(startStr):end=\(endStr),asetpts=PTS-STARTPTS[\(label)]")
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
                } else if let m = loudnormMeasurements {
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
        sourceSampleRate: Int?,
        coverArtStreamIndex: Int?,
        stripMetadata: Bool,
        hasLibVorbis: Bool,
        loudnormMeasurements: LoudnormMeasurements? = nil
    ) -> [String] {
        var args = ["-nostdin", "-hide_banner", "-y", "-i", sourceURL.path]

        let built = buildFilterComplex(
            audioStreamIndices: audioStreamIndices,
            segments: segments,
            sourceStart: sourceStart,
            settings: settings,
            loudnormMeasurements: loudnormMeasurements,
            analysisMode: false
        )

        args.append(contentsOf: ["-filter_complex", built.filterComplex])
        for label in built.outputLabels {
            args.append(contentsOf: ["-map", "[\(label)]"])
        }

        if let coverArtStreamIndex {
            args.append(contentsOf: ["-map", "0:\(coverArtStreamIndex)", "-c:v", "copy", "-disposition:v:0", "attached_pic"])
        } else {
            args.append("-vn")
        }

        args.append(contentsOf: encoderArguments(
            for: settings,
            sourceSampleRate: sourceSampleRate,
            hasLibVorbis: hasLibVorbis
        ))

        args.append(contentsOf: ["-map_metadata", stripMetadata ? "-1" : "0"])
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
            source = try await probe.probe(url: plan.sourceURL)
        }

        let streamIndices = plan.includedStreamIndices.filter { $0 < 10_000 }
        let selectedStreams = source.audioStreams.filter { streamIndices.contains($0.index) }
        let sourceSampleRate = selectedStreams.first?.sampleRate
        let coverArtIndex = plan.preserveCoverArt ? source.attachedPictureStream?.index : nil
        let hasLibVorbis = (settings.format == .ogg)
            ? await AudioEncoderResolver.shared.hasLibVorbis(ffmpegURL: ffmpeg, runner: runner)
            : false
        let ext = settings.format.fileExtension
        let tracker = FFmpegProgressParser()

        if plan.operation == .separateSegments {
            return try await exportSeparateSegments(
                plan: plan,
                source: source,
                sourceRange: sourceRange,
                streamIndices: streamIndices,
                settings: settings,
                sourceSampleRate: sourceSampleRate,
                coverArtIndex: coverArtIndex,
                hasLibVorbis: hasLibVorbis,
                ffmpeg: ffmpeg,
                tempDir: tempDir,
                ext: ext,
                tracker: tracker,
                onProgress: onProgress
            )
        }

        let totalDurationSec = max(0.001, plan.plannedOutputDuration.seconds)
        var measurements: LoudnormMeasurements? = nil
        let encodeBaseFraction: Double
        if settings.loudnessNormalization.enabled && totalDurationSec >= 3.0 {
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
                audioStreamIndices: [streamIndices[0]],
                settings: settings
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
            sourceSampleRate: sourceSampleRate,
            coverArtStreamIndex: coverArtIndex,
            stripMetadata: plan.stripMetadata,
            hasLibVorbis: hasLibVorbis,
            loudnormMeasurements: measurements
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

        let report = try await verifier.verifyExport(tempURL: tempFinalURL, source: source, plan: plan)
        let fileSize = report.fileSize
        let verified = report.verifiedMediaInfo

        try OutputFiles.publish(tempFinalURL, to: plan.outputURL, protecting: [plan.sourceURL])

        onProgress(ExportProgress(
            fractionCompleted: 1.0,
            stageDescription: "Done",
            currentSegment: 1,
            totalSegments: 1,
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
        source: MediaInfo,
        sourceRange: CMTimeRange,
        streamIndices: [Int],
        settings: AudioConversionSettings,
        sourceSampleRate: Int?,
        coverArtIndex: Int?,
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

        for (idx, segment) in plan.plannedSegments.enumerated() {
            try Task.checkCancellation()
            let tempOut = tempDir.appendingPathComponent(String(format: "part_%04d.%@", idx, ext))
            let segDurSec = max(0.001, segment.actualRange.duration.seconds)
            let baseFraction = Double(idx) / Double(total) * 0.92
            let sliceFraction = (1.0 / Double(total)) * 0.92

            var measurements: LoudnormMeasurements? = nil
            if settings.loudnessNormalization.enabled && segDurSec >= 3.0 {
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
                    audioStreamIndices: [streamIndices[0]],
                    settings: settings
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
                sourceSampleRate: sourceSampleRate,
                coverArtStreamIndex: coverArtIndex,
                stripMetadata: plan.stripMetadata,
                hasLibVorbis: hasLibVorbis,
                loudnormMeasurements: measurements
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
            verifiedMediaInfo: fallbackInfo,
            fileSize: totalSize
        )
    }

    private func analyzeLoudness(
        ffmpeg: URL,
        sourceURL: URL,
        segments: [PlannedSegment],
        sourceStart: CMTime,
        audioStreamIndices: [Int],
        settings: AudioConversionSettings
    ) async throws -> LoudnormMeasurements? {
        let built = Self.buildFilterComplex(
            audioStreamIndices: audioStreamIndices,
            segments: segments,
            sourceStart: sourceStart,
            settings: settings,
            loudnormMeasurements: nil,
            analysisMode: true
        )
        guard let firstLabel = built.outputLabels.first else { return nil }
        let args = [
            "-nostdin", "-hide_banner",
            "-i", sourceURL.path,
            "-filter_complex", built.filterComplex,
            "-map", "[\(firstLabel)]",
            "-f", "null", "-"
        ]
        do {
            let output = try await runner.run(executableURL: ffmpeg, arguments: args)
            return LoudnormMeasurements.parse(fromFFmpegStderr: output.stderr)
        } catch is CancellationError {
            throw CancellationError()
        } catch ProcessError.cancelled {
            throw ProcessError.cancelled
        } catch {
            // Fall back cleanly to single-pass loudnorm if analysis pass fails
            return nil
        }
    }
}
