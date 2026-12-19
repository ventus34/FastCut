import CoreMedia
import Foundation

public final class StreamCopyMerger: Sendable {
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

    public static func mergeArguments(
        concatListURL: URL,
        outputURL: URL,
        containerExtension: String,
        sourceVideo: VideoStreamInfo? = nil,
        isAudioOnly: Bool = false,
        sourceAudio: [AudioStreamInfo] = []
    ) -> [String] {
        var args = [
            "-nostdin", "-hide_banner", "-y",
            "-f", "concat",
            "-safe", "0",
            "-i", concatListURL.path
        ]
        if isAudioOnly {
            args.insert("-xerror", at: 3)
            args.append(contentsOf: ["-vn", "-map", "0:a"])
        } else {
            args.append(contentsOf: ["-map", "0:v:0", "-map", "0:a?"])
        }
        args += ["-c", "copy", "-map_metadata", "0"]
        if isAudioOnly {
            for (position, stream) in sourceAudio.enumerated() where stream.codecName.lowercased() == "flac" {
                args += AudioMuxerArguments.flacEncoder(stream: stream, outputIndex: position)
            }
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

    public static func flacFilterMergeArguments(
        inputURLs: [URL],
        concatListURL: URL?,
        outputURL: URL,
        containerExtension: String,
        sourceAudio: [AudioStreamInfo]
    ) -> [String] {
        var args = ["-nostdin", "-hide_banner", "-y", "-xerror"]
        let allFLAC = sourceAudio.allSatisfy { $0.codecName.lowercased() == "flac" }
        let flacBaseInput: Int
        if !allFLAC, let concatListURL {
            args += ["-f", "concat", "-safe", "0", "-i", concatListURL.path]
            flacBaseInput = 1
        } else {
            flacBaseInput = 0
        }
        for url in inputURLs {
            args += ["-i", url.path]
        }

        var chains: [String] = []
        for (position, stream) in sourceAudio.enumerated() where stream.codecName.lowercased() == "flac" {
            let labels = (0..<inputURLs.count).map { "[\(flacBaseInput + $0):a:\(position)]" }.joined()
            chains.append("\(labels)concat=n=\(inputURLs.count):v=0:a=1[a\(position)]")
        }
        args += ["-filter_complex", chains.joined(separator: ";")]

        for (position, stream) in sourceAudio.enumerated() {
            if stream.codecName.lowercased() == "flac" {
                args += ["-map", "[a\(position)]"]
            } else {
                args += ["-map", "0:a:\(position)"]
            }
        }
        args.append("-vn")
        if !allFLAC {
            args += ["-c:a", "copy"]
        }
        for (position, stream) in sourceAudio.enumerated() where stream.codecName.lowercased() == "flac" {
            args += AudioMuxerArguments.flacEncoder(stream: stream, outputIndex: position)
        }
        args += ["-map_metadata", "0"]
        args += AudioMuxerArguments.container(containerExtension)
        args.append(contentsOf: ["-progress", "pipe:1", "-nostats", outputURL.path])
        return args
    }

    public func merge(
        plan: MergePlan,
        allowOverwrite: Bool = true,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportResult {
        guard plan.canMerge else {
            let reason = plan.blockingIssues.first?.message ?? "Merge plan is invalid."
            throw StreamCopyExportError.invalidPlan(reason)
        }
        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }

        let fm = FileManager.default
        let destDir = plan.outputURL.deletingLastPathComponent()
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        let tempDir = destDir.appendingPathComponent(".fastcut-merge-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempDir)
        }

        let reference = plan.clips.first?.mediaInfo
        let isAudioOnly = reference?.isAudioOnly == true
        let sourceAudio = reference?.audioStreams ?? []
        let hasFLAC = isAudioOnly && sourceAudio.contains { $0.codecName.lowercased() == "flac" }
        let allFLAC = hasFLAC && sourceAudio.allSatisfy { $0.codecName.lowercased() == "flac" }
        let ext = plan.containerExtension.isEmpty ? "mp4" : plan.containerExtension
        var inputURLs = plan.clips.map(\.url)
        if isAudioOnly && !allFLAC && plan.clips.contains(where: { $0.mediaInfo?.auxiliaryStreams.isEmpty == false }) {
            // The concat demuxer matches streams by position. Remove cover art and
            // other auxiliary streams from every input before joining.
            for (index, clip) in plan.clips.enumerated() {
                try Task.checkCancellation()
                let cleanURL = tempDir.appendingPathComponent("audio-\(index).\(ext)")
                let args = ["-nostdin", "-hide_banner", "-y", "-xerror", "-i", clip.url.path,
                            "-map", "0:a", "-vn", "-c:a", "copy", "-map_metadata", "0"]
                    + AudioMuxerArguments.container(ext) + [cleanURL.path]
                _ = try await runner.run(executableURL: ffmpeg, arguments: args)
                inputURLs[index] = cleanURL
            }
        }

        let concatListURL: URL?
        if allFLAC {
            concatListURL = nil
        } else {
            let listURL = tempDir.appendingPathComponent("concat.txt")
            let concatContent = inputURLs
                .map { "file '\(FFmpegConcatEscaper.escapePath($0.path))'" }
                .joined(separator: "\n") + "\n"
            try concatContent.write(to: listURL, atomically: true, encoding: .utf8)
            concatListURL = listURL
        }

        let tempFinalURL = tempDir.appendingPathComponent("merged.\(ext)")

        onProgress(ExportProgress(
            fractionCompleted: 0.05,
            stageDescription: "Merging \(plan.clips.count) clips…",
            currentSegment: 1,
            totalSegments: plan.clips.count
        ))

        let totalUs = max(1.0, plan.totalDuration.seconds * 1_000_000.0)
        let tracker = FFmpegProgressParser()
        let args: [String]
        if hasFLAC {
            args = Self.flacFilterMergeArguments(
                inputURLs: inputURLs,
                concatListURL: concatListURL,
                outputURL: tempFinalURL,
                containerExtension: ext,
                sourceAudio: sourceAudio
            )
        } else {
            args = Self.mergeArguments(
                concatListURL: concatListURL!,
                outputURL: tempFinalURL,
                containerExtension: ext,
                sourceVideo: reference?.primaryVideo,
                isAudioOnly: isAudioOnly,
                sourceAudio: sourceAudio
            )
        }

        _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false) { line in
            if let progress = tracker.parseLine(
                line,
                durationMicros: totalUs,
                baseFraction: 0.05,
                sliceFraction: 0.89,
                stage: "Merging \(plan.clips.count) clips…",
                current: plan.clips.count,
                total: plan.clips.count
            ) {
                onProgress(progress)
            }
        }

        try Task.checkCancellation()
        onProgress(ExportProgress(
            fractionCompleted: 0.96,
            stageDescription: "Verifying merged file…",
            currentSegment: plan.clips.count,
            totalSegments: plan.clips.count
        ))

        let verified: MediaInfo
        let fileSize: Int64
        if let reference {
            if !reference.isAudioOnly {
                try StreamCopyHDR.restoreMOVMetadata(in: tempFinalURL, video: reference.primaryVideo)
            } else {
                try await AudioMuxerArguments.requireDecodableAudio(at: tempFinalURL, ffmpeg: ffmpeg, runner: runner)
            }
            let report = try await verifier.verifyMerge(
                tempURL: tempFinalURL,
                reference: reference,
                plan: plan
            )
            verified = report.verifiedMediaInfo
            fileSize = report.fileSize
        } else {
            let attrs = try fm.attributesOfItem(atPath: tempFinalURL.path)
            fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            guard fileSize > 0 else {
                throw StreamCopyExportError.verificationFailed("Merged output file is empty.")
            }

            verified = try await probe.probe(url: tempFinalURL, includeAudioPackets: false)
            guard verified.primaryVideo != nil || verified.primaryAudio != nil else {
                throw StreamCopyExportError.verificationFailed("Merged output contains no readable media stream.")
            }
        }

        try OutputFiles.publish(tempFinalURL, to: plan.outputURL, protecting: plan.clips.map(\.url), allowOverwrite: allowOverwrite)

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
}
