import CoreMedia
import Foundation

public struct SubtitleTrackOption: Identifiable, Equatable, Sendable {
    public static let offID = "off"

    public let id: String
    public let streamIndex: Int?
    public let isExternal: Bool
    public let isBitmap: Bool
    public let displayName: String

    public init(
        id: String,
        streamIndex: Int? = nil,
        isExternal: Bool = false,
        isBitmap: Bool = false,
        displayName: String
    ) {
        self.id = id
        self.streamIndex = streamIndex
        self.isExternal = isExternal
        self.isBitmap = isBitmap
        self.displayName = displayName
    }

    public static let off = SubtitleTrackOption(id: offID, displayName: "Off")

    public static func buildOptions(
        from mediaInfo: MediaInfo?,
        externalSubtitleURL: URL?
    ) -> [SubtitleTrackOption] {
        var options: [SubtitleTrackOption] = [.off]
        if let mediaInfo {
            let subStreams = mediaInfo.auxiliaryStreams.filter { $0.codecType == "subtitle" }
            for sub in subStreams {
                var parts: [String] = []
                if let title = sub.title, !title.isEmpty {
                    parts.append(title)
                }
                if let lang = sub.language, !lang.isEmpty, lang != "und" {
                    parts.append(lang.uppercased())
                }
                if let codec = sub.codecName, !codec.isEmpty {
                    parts.append(codec.uppercased())
                }
                let label = parts.isEmpty ? "Subtitle #\(sub.index)" : "#\(sub.index) \(parts.joined(separator: " · "))"
                options.append(SubtitleTrackOption(
                    id: "stream:\(sub.index)",
                    streamIndex: sub.index,
                    isExternal: false,
                    isBitmap: SubtitleParser.isBitmapCodec(sub.codecName),
                    displayName: label
                ))
            }
        }
        if let externalSubtitleURL {
            options.append(SubtitleTrackOption(
                id: "external",
                streamIndex: nil,
                isExternal: true,
                isBitmap: false,
                displayName: "External: \(externalSubtitleURL.lastPathComponent)"
            ))
        }
        return options
    }
}

public struct SubtitleCue: Equatable, Sendable {
    public let start: CMTime
    public let end: CMTime
    public let text: String

    public init(start: CMTime, end: CMTime, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }

    public static func == (lhs: SubtitleCue, rhs: SubtitleCue) -> Bool {
        CMTimeCompare(lhs.start, rhs.start) == 0
            && CMTimeCompare(lhs.end, rhs.end) == 0
            && lhs.text == rhs.text
    }
}

public struct SubtitleParser: Sendable {
    public static func isBitmapCodec(_ codecName: String?) -> Bool {
        guard let codec = codecName?.lowercased() else { return false }
        return ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub", "pgssub", "dvdsub"].contains(codec)
    }

    public static func extractEmbeddedWebVTTCues(
        from mediaURL: URL,
        streamIndex: Int,
        runner: ProcessRunner = ProcessRunner(),
        ffmpegURL: URL? = nil
    ) async throws -> [SubtitleCue] {
        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let args = [
            "-nostdin", "-hide_banner", "-v", "error",
            "-i", mediaURL.path,
            "-map", "0:\(streamIndex)",
            "-progress", "pipe:2", "-nostats", "-f", "webvtt",
            "pipe:1"
        ]
        let output = try await runner.run(executableURL: ffmpeg, arguments: args)
        let text = String(decoding: output.stdout, as: UTF8.self)
        return parseWebVTT(text)
    }

    public static func loadCues(
        fromExternalURL url: URL,
        runner: ProcessRunner = ProcessRunner(),
        ffmpegURL: URL? = nil
    ) async throws -> [SubtitleCue] {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "vtt", "srt":
            let data = try Data(contentsOf: url)
            if let text = decodeSubtitleText(data) {
                return ext == "vtt" ? parseWebVTT(text) : parseSRT(text)
            }
            if let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") {
                let args = [
                    "-nostdin", "-hide_banner", "-v", "error",
                    "-i", url.path,
                    "-progress", "pipe:2", "-nostats", "-f", "webvtt",
                    "pipe:1"
                ]
                let output = try await runner.run(executableURL: ffmpeg, arguments: args)
                return parseWebVTT(String(decoding: output.stdout, as: UTF8.self))
            }
            return []
        default:
            if let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") {
                let args = [
                    "-nostdin", "-hide_banner", "-v", "error",
                    "-i", url.path,
                    "-progress", "pipe:2", "-nostats", "-f", "webvtt",
                    "pipe:1"
                ]
                let output = try await runner.run(executableURL: ffmpeg, arguments: args)
                return parseWebVTT(String(decoding: output.stdout, as: UTF8.self))
            }
            let data = try Data(contentsOf: url)
            return decodeSubtitleText(data).map(parseSRT) ?? []
        }
    }

    public static func decodeSubtitleText(_ data: Data) -> String? {
        if data.starts(with: [0xEF, 0xBB, 0xBF]),
           let text = String(data: data.dropFirst(3), encoding: .utf8) {
            return text
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            if var text = String(data: data, encoding: .utf16) {
                if text.hasPrefix("\u{FEFF}") {
                    text.removeFirst()
                }
                return text
            }
        }
        if var text = String(data: data, encoding: .utf8) {
            if text.hasPrefix("\u{FEFF}") {
                text.removeFirst()
            }
            return text
        }
        // Only try BOM-less UTF-16 when the byte stream actually looks like UTF-16 (even length with NUL bytes)
        if data.count >= 2, data.count.isMultiple(of: 2), data.contains(0) {
            for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
                if let text = String(data: data, encoding: encoding) {
                    return text
                }
            }
        }
        let legacyEncodings: [String.Encoding] = [
            .windowsCP1250,
            .isoLatin2,
            .windowsCP1252,
            .isoLatin1
        ]
        for encoding in legacyEncodings {
            if let text = String(data: data, encoding: encoding) {
                return text
            }
        }
        return nil
    }

    public static func parseWebVTT(_ input: String) -> [SubtitleCue] {
        let normalized = input
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []

        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let timingIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            guard let (start, end) = parseTimingLine(lines[timingIdx]) else { continue }
            let bodyLines = lines[(timingIdx + 1)...].filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let rawText = bodyLines.joined(separator: "\n")
            let clean = stripFormattingTags(rawText)
            guard !clean.isEmpty, end > start else { continue }
            cues.append(SubtitleCue(start: start, end: end, text: clean))
        }
        return cues.sorted { CMTimeCompare($0.start, $1.start) < 0 }
    }

    public static func parseSRT(_ input: String) -> [SubtitleCue] {
        parseWebVTT(input)
    }

    public static func activeCue(at time: CMTime, in cues: [SubtitleCue]) -> SubtitleCue? {
        guard !cues.isEmpty, time.isValidNumeric else { return nil }
        // Binary search for last cue with start <= time
        var low = 0
        var high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if CMTimeCompare(cues[mid].start, time) <= 0 {
                low = mid + 1
            } else {
                high = mid
            }
        }
        var idx = low - 1
        while idx >= 0 {
            let cue = cues[idx]
            if CMTimeCompare(cue.end, time) > 0 {
                return cue
            }
            // Stop scanning far back once cue ends well before time
            if CMTimeSubtract(time, cue.end).seconds > 30 {
                break
            }
            idx -= 1
        }
        return nil
    }

    private static func parseTimingLine(_ line: String) -> (CMTime, CMTime)? {
        let parts = line.components(separatedBy: "-->")
        guard parts.count == 2 else { return nil }
        let startStr = parts[0].trimmingCharacters(in: .whitespaces)
        let endToken = parts[1].trimmingCharacters(in: .whitespaces).split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        guard let start = TimeFormatting.parseTimecode(startStr),
              let end = TimeFormatting.parseTimecode(endToken) else {
            return nil
        }
        return (start, end)
    }

    private static func stripFormattingTags(_ text: String) -> String {
        var cleaned = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: "\\{\\\\[^}]+\\}", with: "", options: .regularExpression)
        cleaned = cleaned
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
