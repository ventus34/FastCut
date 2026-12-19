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
        isAudioOnly: Bool = false
    ) -> [String] {
        var args = [
            "-nostdin", "-hide_banner", "-y",
            "-f", "concat",
            "-safe", "0",
            "-i", concatListURL.path
        ]
        if isAudioOnly {
            args.append(contentsOf: ["-vn", "-map", "0:a"])
        } else {
            args.append(contentsOf: ["-map", "0:v:0", "-map", "0:a?"])
        }
        args.append(contentsOf: [
            // Raw FLAC concat with -c copy keeps clip 1's STREAMINFO total_samples and
            // resets frame sample numbers; lossless -c:a flac writes valid headers.
            "-c", (isAudioOnly && containerExtension == "flac") ? "flac" : "copy",
            "-map_metadata", "0"
        ])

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

    public func merge(
        plan: MergePlan,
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

        let concatListURL = tempDir.appendingPathComponent("concat.txt")
        let concatContent = plan.clips
            .map { "file '\(FFmpegConcatEscaper.escapePath($0.url.path))'" }
            .joined(separator: "\n") + "\n"
        try concatContent.write(to: concatListURL, atomically: true, encoding: .utf8)

        let ext = plan.containerExtension.isEmpty ? "mp4" : plan.containerExtension
        let tempFinalURL = tempDir.appendingPathComponent("merged.\(ext)")
        let reference = plan.clips.first?.mediaInfo

        onProgress(ExportProgress(
            fractionCompleted: 0.05,
            stageDescription: "Merging \(plan.clips.count) clips…",
            currentSegment: 1,
            totalSegments: plan.clips.count
        ))

        let totalUs = max(1.0, plan.totalDuration.seconds * 1_000_000.0)
        let tracker = FFmpegProgressParser()
        let args = Self.mergeArguments(
            concatListURL: concatListURL,
            outputURL: tempFinalURL,
            containerExtension: ext,
            sourceVideo: reference?.primaryVideo,
            isAudioOnly: reference?.isAudioOnly == true
        )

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

            verified = try await probe.probe(url: tempFinalURL)
            guard verified.primaryVideo != nil || verified.primaryAudio != nil else {
                throw StreamCopyExportError.verificationFailed("Merged output contains no readable media stream.")
            }
        }

        try OutputFiles.publish(tempFinalURL, to: plan.outputURL, protecting: plan.clips.map(\.url))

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
            verifiedMediaInfo: verified,
            fileSize: fileSize
        )
    }
}
