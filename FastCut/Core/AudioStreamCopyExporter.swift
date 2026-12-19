import CoreMedia
import Foundation

/// Exports audio without lossy re-encoding. PCM and FLAC use their original
/// lossless codecs for sample-level cuts; other codecs keep complete packets.
struct AudioStreamCopyExporter: Sendable {
    let runner: ProcessRunner
    let probe: MediaProbe
    let verifier: ExportVerifier

    func export(
        plan: ExportPlan,
        source: MediaInfo,
        sourceRange: CMTimeRange,
        ffmpeg: URL,
        tempDir: URL,
        allowOverwrite: Bool = true,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportResult {
        let streams = source.audioStreams.filter { plan.includedStreamIndices.contains($0.index) }
        guard !streams.isEmpty else {
            throw StreamCopyExportError.invalidPlan("No audio streams are selected.")
        }
        let ext = plan.containerExtension
        let needsPacketIndex = streams.contains { !$0.supportsLosslessSampleTrimming }
            && plan.plannedSegments.contains { AudioCutTiming.isTrimmed($0.requestedRange, in: sourceRange) }
        var index = source.audioPacketIndex
        if needsPacketIndex && index == nil {
            onProgress(ExportProgress(fractionCompleted: 0.02, stageDescription: "Checking audio packet boundaries…",
                                      currentSegment: 1, totalSegments: plan.plannedSegments.count))
            index = try await probe.audioPacketIndex(for: source)
        }

        let segments = try plan.plannedSegments.map { segment -> PlannedSegment in
            guard let actual = AudioCutTiming.actualRange(
                for: segment.requestedRange, sourceRange: sourceRange, source: source,
                streams: streams, index: index
            ) else {
                throw StreamCopyExportError.invalidPlan(
                    "Segment \(segment.index + 1) has no verified whole audio packet for one or more tracks. Extend the range or use Convert Audio."
                )
            }
            return PlannedSegment(id: segment.id, index: segment.index, requestedRange: segment.requestedRange, actualRange: actual)
        }
        let duration = segments.reduce(CMTime.zero) { CMTimeAdd($0, $1.actualRange.duration) }
        let joining = plan.operation != .separateSegments && segments.count > 1
        let cover = plan.preserveCoverArt ? source.attachedPictureStream : nil
        var tempOutputs: [URL] = []
        var reports: [ExportVerificationReport] = []
        let tracker = FFmpegProgressParser()
        let extractionFraction = joining ? 0.75 : 0.92

        for (position, segment) in segments.enumerated() {
            try Task.checkCancellation()
            let url = tempDir.appendingPathComponent(String(format: "audio_%04d.%@", position, ext))
            let stage = "Exporting audio segment \(position + 1) of \(segments.count)…"
            let base = Double(position) / Double(segments.count) * extractionFraction
            onProgress(ExportProgress(fractionCompleted: base, stageDescription: stage,
                                      currentSegment: position + 1, totalSegments: segments.count))
            let args = try Self.segmentArguments(
                source: source, sourceRange: sourceRange, segment: segment, streams: streams,
                outputURL: url, ext: ext, stripMetadata: plan.stripMetadata,
                cover: joining ? nil : cover
            )
            _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false) { line in
                if let progress = tracker.parseLine(
                    line, durationMicros: max(1, segment.actualRange.duration.seconds * 1_000_000),
                    baseFraction: base, sliceFraction: extractionFraction / Double(segments.count),
                    stage: stage, current: position + 1, total: segments.count
                ) {
                    onProgress(progress)
                }
            }
            let report = try await verifier.verifyExport(
                tempURL: url, source: source, plan: plan,
                expectedDurationOverride: segment.actualRange.duration,
                expectedCoverArtOverride: joining ? false : nil,
                audioSegmentCount: 1
            )
            reports.append(report)
            tempOutputs.append(url)
        }

        if joining {
            try Task.checkCancellation()
            let hasFLAC = streams.contains { $0.codecName.lowercased() == "flac" }
            let allFLAC = streams.allSatisfy { $0.codecName.lowercased() == "flac" }
            let concat: URL?
            if !hasFLAC || !allFLAC {
                let concatURL = tempDir.appendingPathComponent("audio_concat.txt")
                let content = tempOutputs.map { "file '\(FFmpegConcatEscaper.escapePath($0.lastPathComponent))'" }
                    .joined(separator: "\n") + "\n"
                try content.write(to: concatURL, atomically: true, encoding: .utf8)
                concat = concatURL
            } else {
                concat = nil
            }
            let url = tempDir.appendingPathComponent("joined.\(ext)")
            let args: [String]
            if hasFLAC {
                args = Self.flacFilterConcatArguments(
                    source: source, segmentURLs: tempOutputs, concatURL: concat,
                    streams: streams, outputURL: url, ext: ext,
                    stripMetadata: plan.stripMetadata, cover: cover
                )
            } else {
                args = Self.concatArguments(
                    source: source, concatURL: concat!, streams: streams, outputURL: url,
                    ext: ext, stripMetadata: plan.stripMetadata, cover: cover
                )
            }
            let stage = "Joining audio segments…"
            onProgress(ExportProgress(fractionCompleted: 0.77, stageDescription: stage,
                                      currentSegment: segments.count, totalSegments: segments.count))
            _ = try await runner.run(
                executableURL: ffmpeg, arguments: args, currentDirectoryURL: tempDir, captureStdout: false
            ) { line in
                if let progress = tracker.parseLine(
                    line, durationMicros: max(1, duration.seconds * 1_000_000),
                    baseFraction: 0.77, sliceFraction: 0.15,
                    stage: stage, current: segments.count, total: segments.count
                ) {
                    onProgress(progress)
                }
            }
            let report = try await verifier.verifyExport(
                tempURL: url, source: source, plan: plan, expectedDurationOverride: duration
            )
            reports = [report]
            tempOutputs = [url]
        }

        onProgress(ExportProgress(fractionCompleted: 0.95, stageDescription: "Verifying audio…",
                                  currentSegment: segments.count, totalSegments: segments.count))
        for url in tempOutputs {
            try await AudioMuxerArguments.requireDecodableAudio(at: url, ffmpeg: ffmpeg, runner: runner)
        }
        try Task.checkCancellation()

        let destinations = plan.operation == .separateSegments ? plan.outputFileURLs : [plan.outputURL]
        guard tempOutputs.count == destinations.count, let first = reports.first, let destination = destinations.first else {
            throw StreamCopyExportError.invalidPlan("Audio output count does not match the export plan.")
        }
        if plan.operation == .separateSegments {
            try OutputFiles.publishNewFiles(Array(zip(tempOutputs, destinations)), protecting: [plan.sourceURL])
        } else {
            try OutputFiles.publish(tempOutputs[0], to: destination, protecting: [plan.sourceURL], allowOverwrite: allowOverwrite)
        }
        let bytes = reports.reduce(Int64.zero) { $0 + $1.fileSize }
        onProgress(ExportProgress(fractionCompleted: 1, stageDescription: "Done",
                                  currentSegment: segments.count, totalSegments: segments.count, bytesWritten: bytes))
        return ExportResult(outputURL: destination, outputURLs: destinations,
                            verifiedMediaInfo: first.verifiedMediaInfo.withURL(destination), fileSize: bytes)
    }

    static func segmentArguments(
        source: MediaInfo, sourceRange: CMTimeRange, segment: PlannedSegment,
        streams: [AudioStreamInfo], outputURL: URL, ext: String, stripMetadata: Bool,
        cover: AuxiliaryStreamInfo?
    ) throws -> [String] {
        var args = ["-nostdin", "-hide_banner", "-y", "-xerror"]
        let requested = segment.requestedRange
        let trimsStart = requested.start > sourceRange.start
        let trimsEnd = requested.end < sourceRange.end
        let trimmed = trimsStart || trimsEnd
        if trimmed {
            args.append("-copyts")
        }
        if trimsEnd && source.formatName.lowercased() != "aac" {
            // Stop demuxing shortly after the final boundary. The explicit
            // packet/sample filters below still enforce the actual selection.
            // Raw ADTS lacks a container start timestamp; its timestamps are
            // generated as the demuxer reads it, so do not impose an input limit.
            let readThrough = CMTimeSubtract(requested.end, sourceRange.start).seconds + 1
            args += ["-t", decimal(readThrough)]
        }
        args += ["-i", source.url.path]
        for stream in streams {
            args += ["-map", "0:\(stream.index)"]
        }
        args += ["-c:a", "copy"]

        if trimmed {
            let absolute = AudioCutTiming.relativeRange(requested, in: sourceRange)
            let start = absolute.start.seconds + source.startTime.seconds
            let end = absolute.end.seconds + source.startTime.seconds
            let origin = segment.actualRange.start.seconds - sourceRange.start.seconds + source.startTime.seconds
            for (position, stream) in streams.enumerated() {
                if stream.supportsLosslessSampleTrimming {
                    guard let rate = stream.sampleRate, rate > 0 else {
                        throw StreamCopyExportError.invalidPlan("Audio track #\(stream.index) has no valid sample rate.")
                    }
                    var bounds: [String] = []
                    if trimsStart {
                        bounds.append("start_pts=\(Int64(ceil(start * Double(rate) - 1e-7)))")
                    }
                    if trimsEnd {
                        bounds.append("end_pts=\(Int64(floor(end * Double(rate) + 1e-7)))")
                    }
                    let originTicks = Int64((origin * Double(rate)).rounded())
                    let filter = "asettb=1/\(rate),atrim=\(bounds.joined(separator: ":")),asetpts=PTS-(\(originTicks))"
                    args += ["-filter:a:\(position)", filter]
                    if stream.codecName.lowercased() == "flac" {
                        args += AudioMuxerArguments.flacEncoder(stream: stream, outputIndex: position)
                    } else {
                        args += ["-c:a:\(position)", stream.codecName]
                    }
                } else {
                    // Output -ss/-t alone selects a packet by its start PTS and can
                    // keep the tail beyond the requested end. Test the complete
                    // presentation interval in the bitstream filter's own time base.
                    var conditions = ["isnan(pts)", "eq(pts,nopts)"]
                    if trimsStart {
                        conditions.append("lt(pts,ceil((\(decimal(start))-0.000000001)/tb))")
                    }
                    if AudioCutTiming.needsEndBoundary(stream: stream, trimsStart: trimsStart, trimsEnd: trimsEnd) {
                        conditions += ["lte(duration,0)", "gt(pts+duration,floor((\(decimal(end))+0.000000001)/tb))"]
                    }
                    let drop = "noise=drop='\(conditions.joined(separator: "+"))'"
                    let timestamps = "setts=pts=PTS-(\(decimal(origin)))/TB:dts=DTS-(\(decimal(origin)))/TB"
                    args += ["-bsf:a:\(position)", "\(drop),\(timestamps)"]
                }
            }
        }
        args += AudioMuxerArguments.attachedCover(input: 0, stream: cover)
        args += AudioMuxerArguments.metadata(
            input: 0, streamIndices: streams.map(\.index), strip: stripMetadata, copyChapters: source.isAudioOnly && !trimmed
        )
        args += AudioMuxerArguments.container(ext)
        return args + ["-progress", "pipe:1", "-nostats", outputURL.path]
    }

    static func flacFilterConcatArguments(
        source: MediaInfo, segmentURLs: [URL], concatURL: URL?,
        streams: [AudioStreamInfo], outputURL: URL, ext: String,
        stripMetadata: Bool, cover: AuxiliaryStreamInfo?
    ) -> [String] {
        // Each cut FLAC segment carries its own STREAMINFO blocksize bounds.
        // Passing segments as independent inputs gives each one its own decoder
        // before joining decoded samples with the concat filter (avoiding
        // FFmpeg 9.1's concat demuxer "blocksize X > Y" failure).
        var args = ["-nostdin", "-hide_banner", "-y", "-xerror"]
        let allFLAC = streams.allSatisfy { $0.codecName.lowercased() == "flac" }
        let flacBaseInput: Int
        if !allFLAC, let concatURL {
            args += ["-f", "concat", "-safe", "0", "-i", concatURL.path]
            flacBaseInput = 1
        } else {
            flacBaseInput = 0
        }
        for url in segmentURLs {
            args += ["-i", url.path]
        }
        let sourceInput = flacBaseInput + segmentURLs.count
        args += ["-i", source.url.path]

        var chains: [String] = []
        for (position, stream) in streams.enumerated() where stream.codecName.lowercased() == "flac" {
            let labels = (0..<segmentURLs.count).map { "[\(flacBaseInput + $0):a:\(position)]" }.joined()
            chains.append("\(labels)concat=n=\(segmentURLs.count):v=0:a=1[a\(position)]")
        }
        args += ["-filter_complex", chains.joined(separator: ";")]

        for (position, stream) in streams.enumerated() {
            if stream.codecName.lowercased() == "flac" {
                args += ["-map", "[a\(position)]"]
            } else {
                args += ["-map", "0:a:\(position)"]
            }
        }
        if !allFLAC {
            args += ["-c:a", "copy"]
        }
        for (position, stream) in streams.enumerated() where stream.codecName.lowercased() == "flac" {
            args += AudioMuxerArguments.flacEncoder(stream: stream, outputIndex: position)
        }
        args += AudioMuxerArguments.attachedCover(input: sourceInput, stream: cover)
        args += AudioMuxerArguments.metadata(input: sourceInput, streamIndices: streams.map(\.index), strip: stripMetadata)
        args += AudioMuxerArguments.container(ext)
        return args + ["-progress", "pipe:1", "-nostats", outputURL.path]
    }

    private static func concatArguments(
        source: MediaInfo, concatURL: URL, streams: [AudioStreamInfo],
        outputURL: URL, ext: String, stripMetadata: Bool, cover: AuxiliaryStreamInfo?
    ) -> [String] {
        var args = [
            "-nostdin", "-hide_banner", "-y", "-xerror",
            "-f", "concat", "-safe", "0", "-i", concatURL.path, "-i", source.url.path,
            "-map", "0:a", "-c:a", "copy"
        ]
        for (position, stream) in streams.enumerated() where stream.codecName.lowercased() == "flac" {
            args += AudioMuxerArguments.flacEncoder(stream: stream, outputIndex: position)
        }
        args += AudioMuxerArguments.attachedCover(input: 1, stream: cover)
        args += AudioMuxerArguments.metadata(input: 1, streamIndices: streams.map(\.index), strip: stripMetadata)
        args += AudioMuxerArguments.container(ext)
        return args + ["-progress", "pipe:1", "-nostats", outputURL.path]
    }

    private static func decimal(_ value: Double) -> String {
        String(format: "%.12f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}
