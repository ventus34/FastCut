import Foundation

enum AudioMuxerArguments {
    static func container(_ ext: String) -> [String] {
        switch ext.lowercased() {
        case "m4a", "mov": return ["-movflags", "+faststart"]
        case "mp3": return ["-id3v2_version", "3"]
        case "aiff", "aif": return ["-write_id3v2", "1"]
        default: return []
        }
    }

    static func metadata(input: Int, streamIndices: [Int], strip: Bool, copyChapters: Bool = false) -> [String] {
        if strip {
            return ["-map_metadata", "-1", "-map_metadata:s", "-1", "-map_chapters", "-1"]
        }
        var args = ["-map_metadata", "\(input)", "-map_chapters", copyChapters ? "\(input)" : "-1"]
        if let first = streamIndices.first {
            // Ogg and Opus commonly carry their album/artist tags on the audio stream.
            // Global tags have priority when both locations define the same key.
            args += ["-map_metadata", "\(input):s:\(first)"]
        }
        for (position, stream) in streamIndices.enumerated() {
            args += ["-map_metadata:s:a:\(position)", "\(input):s:\(stream)"]
        }
        return args
    }

    static func attachedCover(input: Int, stream: AuxiliaryStreamInfo?) -> [String] {
        guard let stream else { return ["-vn"] }
        let codec = stream.codecName?.lowercased()
        return [
            "-map", "\(input):\(stream.index)",
            "-c:v", (codec == "mjpeg" || codec == "png") ? "copy" : "png",
            "-disposition:v:0", "attached_pic"
        ]
    }

    // FLAC's raw STREAMINFO and frame sample counters must be rebuilt after joining.
    // Keep the original depth and enable the native encoder's full integer precision.
    static func flacEncoder(stream: AudioStreamInfo, outputIndex: Int) -> [String] {
        var args = ["-c:a:\(outputIndex)", "flac"]
        if let depth = stream.bitDepth {
            args += ["-bits_per_raw_sample:a:\(outputIndex)", "\(depth)"]
            if depth > 24 {
                args += ["-strict:a:\(outputIndex)", "experimental"]
            }
        }
        return args
    }

    static func requireDecodableAudio(at url: URL, ffmpeg: URL, runner: ProcessRunner) async throws {
        _ = try await runner.run(
            executableURL: ffmpeg,
            arguments: ["-nostdin", "-hide_banner", "-v", "error", "-xerror", "-i", url.path,
                        "-map", "0:a", "-progress", "pipe:1", "-nostats", "-f", "null", "-"],
            captureStdout: false
        )
    }
}
