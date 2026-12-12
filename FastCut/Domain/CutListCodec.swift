import CoreMedia
import Foundation

public enum CutListCodecError: Error, LocalizedError, Sendable {
    case invalidFormat(String)

    public var errorDescription: String? {
        switch self {
        case .invalidFormat(let detail):
            return "Invalid cut list format: \(detail)"
        }
    }
}

public struct CutListCodec: Sendable {
    private struct JSONPayload: Codable {
        struct SegmentEntry: Codable {
            let startSeconds: Double
            let endSeconds: Double
            let label: String?
        }
        let version: Int
        let sourceName: String
        let segments: [SegmentEntry]
    }

    public static func exportYouTubeChapters(
        segments: [VideoSegment],
        fallbackPrefix: String = "Chapter"
    ) -> String {
        var accumulated = CMTime.zero
        var lines: [String] = []
        let totalSeconds = segments.reduce(0.0) { $0 + $1.duration.seconds }
        let includeHours = totalSeconds >= 3600

        for (index, segment) in segments.enumerated() {
            let stamp = formatYouTubeTimestamp(accumulated, forceHours: includeHours)
            let rawLabel = segment.label?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (rawLabel?.isEmpty == false) ? rawLabel! : "\(fallbackPrefix) \(index + 1)"
            lines.append("\(stamp) \(title)")
            accumulated = CMTimeAdd(accumulated, segment.duration)
        }
        return lines.joined(separator: "\n")
    }

    public static func exportJSON(session: EditSession) throws -> Data {
        let entries = session.orderedSegments.map {
            JSONPayload.SegmentEntry(
                startSeconds: $0.start.seconds,
                endSeconds: $0.end.seconds,
                label: $0.label
            )
        }
        let payload = JSONPayload(
            version: 1,
            sourceName: session.sourceURL.lastPathComponent,
            segments: entries
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(payload)
    }

    public static func importJSON(
        _ data: Data,
        sourceRange: CMTimeRange
    ) throws -> [VideoSegment] {
        let payload: JSONPayload
        do {
            payload = try JSONDecoder().decode(JSONPayload.self, from: data)
        } catch {
            throw CutListCodecError.invalidFormat(error.localizedDescription)
        }
        let segments: [VideoSegment] = payload.segments.compactMap { entry in
            guard entry.endSeconds > entry.startSeconds else { return nil }
            let start = CMTime(seconds: entry.startSeconds, preferredTimescale: 60_000)
            let end = CMTime(seconds: entry.endSeconds, preferredTimescale: 60_000)
            let range = CMTimeRange(start: start, end: end)
            return VideoSegment(sourceRange: range, label: entry.label)
        }
        let normalized = EditSession.normalize(segments, within: sourceRange, mergeAdjacent: false)
        if normalized.isEmpty {
            throw CutListCodecError.invalidFormat("No valid segments inside media range.")
        }
        return normalized
    }

    public static func exportCSV(segments: [VideoSegment]) -> String {
        var lines = ["start_seconds,end_seconds,label"]
        for seg in segments {
            let escapedLabel = (seg.label ?? "")
                .replacingOccurrences(of: "\"", with: "\"\"")
            let labelField = escapedLabel.contains(",") || escapedLabel.contains("\"")
                ? "\"\(escapedLabel)\""
                : escapedLabel
            lines.append(String(format: "%.6f,%.6f,%@", seg.start.seconds, seg.end.seconds, labelField))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func importCSV(
        _ text: String,
        sourceRange: CMTimeRange
    ) throws -> [VideoSegment] {
        var parsed: [VideoSegment] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.lowercased().hasPrefix("start") { continue }
            let fields = splitCSVLine(line)
            guard fields.count >= 2 else { continue }
            let start = parseSecondsOrTimecode(fields[0])
            let end = parseSecondsOrTimecode(fields[1])
            guard let start, let end, CMTimeCompare(end, start) > 0 else { continue }
            let label = fields.count >= 3 ? fields[2].trimmingCharacters(in: .whitespacesAndNewlines) : nil
            parsed.append(VideoSegment(
                sourceRange: CMTimeRange(start: start, end: end),
                label: (label?.isEmpty == false) ? label : nil
            ))
        }
        let normalized = EditSession.normalize(parsed, within: sourceRange, mergeAdjacent: false)
        if normalized.isEmpty {
            throw CutListCodecError.invalidFormat("No valid CSV segment rows found.")
        }
        return normalized
    }

    public static func exportEDL(
        segments: [VideoSegment],
        title: String,
        fps: Double = 30.0
    ) -> String {
        let safeFPS = fps.isFinite && fps > 0 ? fps : 30.0
        var lines = [
            "TITLE: \(title)",
            "FCM: NON-DROP FRAME",
            ""
        ]
        var recOutCursor = CMTime.zero
        for (idx, seg) in segments.enumerated() {
            let num = String(format: "%03d", idx + 1)
            let srcIn = formatSMPTE(seg.start, fps: safeFPS)
            let srcOut = formatSMPTE(seg.end, fps: safeFPS)
            let recIn = formatSMPTE(recOutCursor, fps: safeFPS)
            let nextCursor = CMTimeAdd(recOutCursor, seg.duration)
            let recOut = formatSMPTE(nextCursor, fps: safeFPS)
            recOutCursor = nextCursor
            lines.append("\(num)  AX       V     C        \(srcIn) \(srcOut) \(recIn) \(recOut)")
            if let label = seg.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                lines.append("* FROM CLIP NAME: \(label)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func formatYouTubeTimestamp(_ time: CMTime, forceHours: Bool) -> String {
        let totalSec = max(0, Int(time.seconds.rounded(.down)))
        let h = totalSec / 3600
        let m = (totalSec % 3600) / 60
        let s = totalSec % 60
        if h > 0 || forceHours {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private static func formatSMPTE(_ time: CMTime, fps: Double) -> String {
        let totalSeconds = max(0.0, time.seconds)
        let totalFrames = Int((totalSeconds * fps).rounded())
        let intFPS = max(1, Int(fps.rounded()))
        let ff = totalFrames % intFPS
        let totalSec = totalFrames / intFPS
        let ss = totalSec % 60
        let mm = (totalSec / 60) % 60
        let hh = totalSec / 3600
        return String(format: "%02d:%02d:%02d:%02d", hh, mm, ss, ff)
    }

    private static func parseSecondsOrTimecode(_ raw: String) -> CMTime? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let sec = Double(trimmed), sec.isFinite, sec >= 0 {
            return CMTime(seconds: sec, preferredTimescale: 60_000)
        }
        return TimeFormatting.parseTimecode(trimmed)
    }

    private static func splitCSVLine(_ line: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        var iterator = line.makeIterator()
        while let ch = iterator.next() {
            if ch == "\"" {
                if inQuotes {
                    inQuotes = false
                } else {
                    inQuotes = true
                }
            } else if ch == "," && !inQuotes {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        result.append(current)
        return result
    }
}
