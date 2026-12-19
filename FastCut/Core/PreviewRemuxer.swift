import Foundation

public final class PreviewRemuxer: Sendable {
    private let runner: ProcessRunner
    private let ffmpegURL: URL?

    public init(runner: ProcessRunner = ProcessRunner(), ffmpegURL: URL? = nil) {
        self.runner = runner
        self.ffmpegURL = ffmpegURL
    }

    public static func canRemuxForNativePreview(_ info: MediaInfo) -> Bool {
        guard !info.isAVPlayerNativelyPlayable else { return false }
        let ext = info.containerExtension
        guard ["mkv", "ts", "mts"].contains(ext) else { return false }
        guard let video = info.primaryVideo else { return false }
        let codec = video.codecName.lowercased()
        guard ["h264", "hevc", "h265", "prores", "mpeg4"].contains(codec) else { return false }
        return info.audioStreams.allSatisfy { OutputContainer.mov.supportedAudioCodecs.contains($0.codecName.lowercased()) }
    }

    public func createPreviewMOV(for info: MediaInfo) async throws -> URL {
        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fastcut-preview-\(UUID().uuidString).mov")

        var args = [
            "-nostdin", "-hide_banner", "-v", "error", "-y",
            "-i", info.url.path,
            "-map", "0:v:0",
            "-map", "0:a?",
            "-c", "copy"
        ]
        if let v = info.primaryVideo, (v.codecName.lowercased() == "hevc" || v.codecName.lowercased() == "h265") {
            args += ["-tag:v", "hvc1"]
        }
        args += ["-progress", "pipe:1", "-nostats", tempURL.path]

        do {
            _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false)
            return tempURL
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }
}
