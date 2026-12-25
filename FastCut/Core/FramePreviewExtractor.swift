import AppKit
import CoreMedia
import Foundation

public final class FramePreviewExtractor: Sendable {
    private let runner: ProcessRunner
    private let ffmpegURL: URL?

    public init(runner: ProcessRunner = ProcessRunner(), ffmpegURL: URL? = nil) {
        self.runner = runner
        self.ffmpegURL = ffmpegURL
    }

    public static func arguments(for url: URL, at time: CMTime, maxWidth: Int = 1920) -> [String] {
        let clamped = time.isValidNumeric && time > .zero ? time : .zero
        return [
            "-nostdin",
            "-hide_banner",
            "-v", "error",
            "-ss", TimeFormatting.formatFFmpegSeconds(clamped),
            "-i", url.path,
            "-frames:v", "1",
            "-vf", "scale='min(\(maxWidth),iw)':-2",
            "-f", "image2pipe",
            "-vcodec", "png",
            "pipe:1"
        ]
    }

    public func extractFrameData(url: URL, at time: CMTime, maxWidth: Int = 1920) async throws -> Data {
        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let output = try await runner.run(
            executableURL: ffmpeg,
            arguments: Self.arguments(for: url, at: time, maxWidth: maxWidth),
            timeout: 60
        )
        return output.stdout
    }

    public func extractNSImage(url: URL, at time: CMTime, maxWidth: Int = 1920) async throws -> NSImage? {
        let data = try await extractFrameData(url: url, at: time, maxWidth: maxWidth)
        guard !data.isEmpty else { return nil }
        return NSImage(data: data)
    }
}
