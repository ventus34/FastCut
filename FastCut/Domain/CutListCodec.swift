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

public struct CutListOverlapMerge: Equatable, Sendable {
    public let mergedRange: CMTimeRange
    public let sourceRowIndices: [Int]
    public let description: String

    public init(mergedRange: CMTimeRange, sourceRowIndices: [Int], description: String) {
        self.mergedRange = mergedRange
        self.sourceRowIndices = sourceRowIndices
        self.description = description
    }

    public static func == (lhs: CutListOverlapMerge, rhs: CutListOverlapMerge) -> Bool {
        CMTimeRangeEqual(lhs.mergedRange, rhs.mergedRange)
            && lhs.sourceRowIndices == rhs.sourceRowIndices
            && lhs.description == rhs.description
    }
}

public struct CutListImportResult: Equatable, Sendable {
    public let segments: [VideoSegment]
    public let segmentOrder: [UUID]?
    public let clampedRowCount: Int
    public let discardedRowCount: Int
    public let overlapMerges: [CutListOverlapMerge]

    public init(
        segments: [VideoSegment],
        segmentOrder: [UUID]? = nil,
        clampedRowCount: Int = 0,
        discardedRowCount: Int = 0,
        overlapMerges: [CutListOverlapMerge] = []
    ) {
        self.segments = segments
        self.segmentOrder = segmentOrder
        self.clampedRowCount = clampedRowCount
        self.discardedRowCount = discardedRowCount
        self.overlapMerges = overlapMerges
    }

    public var orderedSegments: [VideoSegment] {
        guard let segmentOrder, !segmentOrder.isEmpty else { return segments }
        let byId = Dictionary(uniqueKeysWithValues: segments.map { ($0.id, $0) })
        var seen = Set<UUID>()
        var result: [VideoSegment] = []
        result.reserveCapacity(segments.count)
        for id in segmentOrder {
            if let seg = byId[id], seen.insert(id).inserted {
                result.append(seg)
            }
        }
        for seg in segments where !seen.contains(seg.id) {
            result.append(seg)
        }
        return result
    }

    public var hasCustomOrder: Bool {
        guard let segmentOrder, segments.count > 1 else { return false }
        return segmentOrder != segments.map(\.id)
    }

    public var summaryDescription: String {
        var parts: [String] = []
        if !overlapMerges.isEmpty {
            parts.append("\(overlapMerges.count) overlap merge(s)")
        }
        if clampedRowCount > 0 {
            parts.append("\(clampedRowCount) clamped row(s)")
        }
        if discardedRowCount > 0 {
            parts.append("\(discardedRowCount) discarded row(s)")
        }
        return parts.joined(separator: ", ")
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

    private struct ImportedRow {
        let rowIndex: Int
        let inputOrderIndex: Int
        let range: CMTimeRange
        let label: String?
    }

    private struct NormalizedCluster {
        let id: UUID
        let range: CMTimeRange
        let label: String?
        let earliestInputOrder: Int
        let rowIndices: [Int]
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
        try importJSONCutList(data, sourceRange: sourceRange).orderedSegments
    }

    public static func importJSONCutList(
        _ data: Data,
        sourceRange: CMTimeRange
    ) throws -> CutListImportResult {
        let payload: JSONPayload
        do {
            payload = try JSONDecoder().decode(JSONPayload.self, from: data)
        } catch {
            throw CutListCodecError.invalidFormat(error.localizedDescription)
        }
        var rows: [ImportedRow] = []
        var discarded = 0
        for (idx, entry) in payload.segments.enumerated() {
            let rowNumber = idx + 1
            guard entry.startSeconds.isFinite, entry.endSeconds.isFinite, entry.endSeconds > entry.startSeconds else {
                discarded += 1
                continue
            }
            let start = CMTime(seconds: entry.startSeconds, preferredTimescale: 60_000)
            let end = CMTime(seconds: entry.endSeconds, preferredTimescale: 60_000)
            let trimmedLabel = entry.label?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedLabel = (trimmedLabel?.isEmpty == false) ? trimmedLabel : nil
            rows.append(ImportedRow(
                rowIndex: rowNumber,
                inputOrderIndex: rows.count,
                range: CMTimeRange(start: start, end: end),
                label: normalizedLabel
            ))
        }
        return try normalizePreservingOrder(
            rows,
            preDiscardedCount: discarded,
            within: sourceRange,
            emptyErrorMessage: "No valid segments inside media range."
        )
    }

    public static func exportCSV(segments: [VideoSegment]) -> String {
        var lines = ["start_seconds,end_seconds,label"]
        for seg in segments {
            let escapedLabel = (seg.label ?? "")
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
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
        try importCSVCutList(text, sourceRange: sourceRange).orderedSegments
    }

    public static func importCSVCutList(
        _ text: String,
        sourceRange: CMTimeRange
    ) throws -> CutListImportResult {
        var rows: [ImportedRow] = []
        var discarded = 0
        var rowNumber = 0
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.lowercased().hasPrefix("start") { continue }
            rowNumber += 1
            let fields = splitCSVLine(line)
            guard fields.count >= 2 else {
                discarded += 1
                continue
            }
            let start = parseSecondsOrTimecode(fields[0])
            let end = parseSecondsOrTimecode(fields[1])
            guard let start, let end, CMTimeCompare(end, start) > 0 else {
                discarded += 1
                continue
            }
            let rawLabel = fields.count >= 3 ? fields[2].trimmingCharacters(in: .whitespacesAndNewlines) : nil
            let label = (rawLabel?.isEmpty == false) ? rawLabel : nil
            rows.append(ImportedRow(
                rowIndex: rowNumber,
                inputOrderIndex: rows.count,
                range: CMTimeRange(start: start, end: end),
                label: label
            ))
        }
        return try normalizePreservingOrder(
            rows,
            preDiscardedCount: discarded,
            within: sourceRange,
            emptyErrorMessage: "No valid CSV segment rows found."
        )
    }

    private static func normalizePreservingOrder(
        _ rows: [ImportedRow],
        preDiscardedCount: Int,
        within bounds: CMTimeRange,
        emptyErrorMessage: String
    ) throws -> CutListImportResult {
        guard bounds.isValid, bounds.duration > .zero else {
            throw CutListCodecError.invalidFormat(emptyErrorMessage)
        }

        var clampedCount = 0
        var discardedCount = preDiscardedCount
        var inBounds: [ImportedRow] = []
        inBounds.reserveCapacity(rows.count)

        for row in rows {
            let intersection = CMTimeRangeGetIntersection(row.range, otherRange: bounds)
            guard intersection.isValid, intersection.duration > .zero else {
                discardedCount += 1
                continue
            }
            if !CMTimeRangeEqual(intersection, row.range) {
                clampedCount += 1
            }
            inBounds.append(ImportedRow(
                rowIndex: row.rowIndex,
                inputOrderIndex: row.inputOrderIndex,
                range: intersection,
                label: row.label
            ))
        }

        guard !inBounds.isEmpty else {
            throw CutListCodecError.invalidFormat(emptyErrorMessage)
        }

        let sortedChrono = inBounds.sorted { lhs, rhs in
            let startCmp = CMTimeCompare(lhs.range.start, rhs.range.start)
            if startCmp != 0 { return startCmp < 0 }
            let endCmp = CMTimeCompare(lhs.range.end, rhs.range.end)
            if endCmp != 0 { return endCmp < 0 }
            return lhs.inputOrderIndex < rhs.inputOrderIndex
        }

        var clusters: [NormalizedCluster] = []
        for row in sortedChrono {
            guard let last = clusters.last else {
                clusters.append(NormalizedCluster(
                    id: UUID(),
                    range: row.range,
                    label: row.label,
                    earliestInputOrder: row.inputOrderIndex,
                    rowIndices: [row.rowIndex]
                ))
                continue
            }

            // Merge strictly overlapping ranges (preserving touching segments where start == last.end).
            if CMTimeCompare(row.range.start, last.range.end) < 0 {
                let newEnd = CMTimeCompare(row.range.end, last.range.end) > 0 ? row.range.end : last.range.end
                let mergedRange = CMTimeRange(start: last.range.start, end: newEnd)
                let preferIncoming = row.inputOrderIndex < last.earliestInputOrder
                let mergedLabel: String?
                if preferIncoming {
                    mergedLabel = row.label ?? last.label
                } else {
                    mergedLabel = last.label ?? row.label
                }
                clusters[clusters.count - 1] = NormalizedCluster(
                    id: last.id,
                    range: mergedRange,
                    label: mergedLabel,
                    earliestInputOrder: min(last.earliestInputOrder, row.inputOrderIndex),
                    rowIndices: last.rowIndices + [row.rowIndex]
                )
            } else {
                clusters.append(NormalizedCluster(
                    id: UUID(),
                    range: row.range,
                    label: row.label,
                    earliestInputOrder: row.inputOrderIndex,
                    rowIndices: [row.rowIndex]
                ))
            }
        }

        let overlapMerges: [CutListOverlapMerge] = clusters.compactMap { cluster in
            guard cluster.rowIndices.count > 1 else { return nil }
            let rowsList = cluster.rowIndices.sorted()
            let rowNumbersText = rowsList.map { "#\($0)" }.joined(separator: ", ")
            let startText = TimeFormatting.formatTimecode(cluster.range.start)
            let endText = TimeFormatting.formatTimecode(cluster.range.end)
            return CutListOverlapMerge(
                mergedRange: cluster.range,
                sourceRowIndices: rowsList,
                description: "Rows \(rowNumbersText) overlapped and merged into \(startText) → \(endText)."
            )
        }

        let segments = clusters.map { VideoSegment(id: $0.id, sourceRange: $0.range, label: $0.label) }
        let orderedClusterIDs = clusters
            .sorted { $0.earliestInputOrder < $1.earliestInputOrder }
            .map(\.id)
        let chronoIDs = segments.map(\.id)
        let segmentOrder: [UUID]? = (segments.count > 1 && orderedClusterIDs != chronoIDs)
            ? orderedClusterIDs
            : nil

        return CutListImportResult(
            segments: segments,
            segmentOrder: segmentOrder,
            clampedRowCount: clampedCount,
            discardedRowCount: discardedCount,
            overlapMerges: overlapMerges
        )
    }

    public static func exportEDL(
        segments: [VideoSegment],
        title: String,
        fps: Double = 30.0
    ) -> String {
        let safeFPS = fps.isFinite && fps > 0 ? fps : 30.0
        let intFPS = max(1, Int(safeFPS.rounded()))
        var lines = [
            "TITLE: \(title)",
            "FCM: NON-DROP FRAME",
            ""
        ]
        var recFrameCursor = 0
        for (idx, seg) in segments.enumerated() {
            let num = String(format: "%03d", idx + 1)
            let srcInFrames = max(0, Int((max(0.0, seg.start.seconds) * safeFPS).rounded()))
            let srcOutFrames = max(srcInFrames + 1, Int((max(0.0, seg.end.seconds) * safeFPS).rounded()))
            let segFrames = srcOutFrames - srcInFrames
            let recInFrames = recFrameCursor
            let recOutFrames = recFrameCursor + segFrames
            recFrameCursor = recOutFrames
            let srcIn = formatSMPTE(totalFrames: srcInFrames, intFPS: intFPS)
            let srcOut = formatSMPTE(totalFrames: srcOutFrames, intFPS: intFPS)
            let recIn = formatSMPTE(totalFrames: recInFrames, intFPS: intFPS)
            let recOut = formatSMPTE(totalFrames: recOutFrames, intFPS: intFPS)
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

    private static func formatSMPTE(totalFrames: Int, intFPS: Int) -> String {
        let clampedFrames = max(0, totalFrames)
        let ff = clampedFrames % intFPS
        let totalSec = clampedFrames / intFPS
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
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "\"" {
                if inQuotes, i + 1 < chars.count, chars[i + 1] == "\"" {
                    current.append("\"")
                    i += 2
                    continue
                } else {
                    inQuotes.toggle()
                }
            } else if ch == "," && !inQuotes {
                result.append(current)
                current = ""
            } else {
                current.append(ch)
            }
            i += 1
        }
        result.append(current)
        return result
    }
}
