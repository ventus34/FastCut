import CoreMedia
import Foundation

/// Presentation intervals of compressed audio packets, in the demuxer's time line.
public struct AudioPacketIndex: Equatable, Sendable {
    struct Packet: Equatable, Sendable {
        let start: Double
        let end: Double
        let playableEnd: Double
    }

    private let packetsByStream: [Int: [Packet]]

    init(packetsByStream: [Int: [Packet]] = [:]) {
        self.packetsByStream = packetsByStream.mapValues { $0.sorted { $0.start < $1.start } }
    }

    func mediaDuration(stream: Int, sourceStart: CMTime) -> CMTime? {
        guard let last = packetsByStream[stream]?.last else { return nil }
        let duration = last.playableEnd - sourceStart.seconds
        guard duration.isFinite, duration > 0 else { return nil }
        return CMTime(seconds: duration, preferredTimescale: 1_000_000_000)
    }

    /// Only complete packets inside an interior selection qualify. At the physical
    /// file boundaries, keep codec priming and end padding together with the media.
    func containedRange(
        stream: Int, requested: CMTimeRange, sourceStart: CMTime,
        trimsStart: Bool, trimsEnd: Bool
    ) -> CMTimeRange? {
        guard let packets = packetsByStream[stream], !packets.isEmpty else { return nil }
        let origin = sourceStart.seconds
        let start = requested.start.seconds + origin
        let end = requested.end.seconds + origin
        let epsilon = 1e-9

        func firstPacket(startingAt threshold: Double) -> Int {
            var low = 0
            var high = packets.count
            while low < high {
                let mid = low + (high - low) / 2
                if packets[mid].start < threshold {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return low
        }

        var first = trimsStart ? firstPacket(startingAt: start - epsilon) : 0
        var last = trimsEnd ? firstPacket(startingAt: end) - 1 : packets.count - 1
        while first <= last && trimsEnd && packets[first].end > end + epsilon {
            first += 1
        }
        while last >= first && trimsEnd && packets[last].end > end + epsilon {
            last -= 1
        }
        guard first <= last, first < packets.count else { return nil }
        let keptStart = max(requested.start.seconds, packets[first].start - origin)
        let packetEnd = trimsEnd ? packets[last].end : packets[last].playableEnd
        let keptEnd = min(requested.end.seconds, packetEnd - origin)
        guard keptEnd > keptStart else { return nil }
        return CMTimeRange(
            start: CMTime(seconds: keptStart, preferredTimescale: 1_000_000_000),
            end: CMTime(seconds: keptEnd, preferredTimescale: 1_000_000_000)
        )
    }
}

final class AudioPacketStreamParser: @unchecked Sendable {
    private let timeBases: [Int: Rational]
    private let sampleRates: [Int: Int]
    private let lock = NSLock()
    private var packets: [Int: [AudioPacketIndex.Packet]] = [:]
    private var invalidStreams: Set<Int> = []

    init(streams: [AudioStreamInfo]) {
        timeBases = Dictionary(uniqueKeysWithValues: streams.compactMap { stream in
            stream.timeBase.map { (stream.index, $0) }
        })
        sampleRates = Dictionary(uniqueKeysWithValues: streams.compactMap { stream in
            stream.sampleRate.map { (stream.index, $0) }
        })
    }

    func consumeLine(_ line: String) {
        let columns = line.split(separator: ",", omittingEmptySubsequences: false)
        guard columns.count >= 3, let stream = Int(columns[0]), let base = timeBases[stream] else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let pts = Int64(columns[1]), let duration = Int64(columns[2]), duration > 0 else {
            // Some containers omit the duration of a priming packet. A zero-duration
            // packet will never be copied into an interior cut.
            if Int64(columns[1]) == nil || packets[stream]?.isEmpty == false {
                invalidStreams.insert(stream)
            }
            return
        }
        let start = Double(pts) * base.doubleValue
        let end = start + Double(duration) * base.doubleValue
        guard start.isFinite, end.isFinite, end > start else {
            invalidStreams.insert(stream)
            return
        }
        var playableEnd = end
        if columns.count >= 5, let padding = Int64(columns[4]), padding > 0,
           let rate = sampleRates[stream], rate > 0 {
            playableEnd = max(start, end - Double(padding) / Double(rate))
        }
        packets[stream, default: []].append(AudioPacketIndex.Packet(start: start, end: end, playableEnd: playableEnd))
    }

    func finish() -> AudioPacketIndex {
        lock.lock()
        defer { lock.unlock() }
        return AudioPacketIndex(packetsByStream: packets.filter { !invalidStreams.contains($0.key) })
    }
}

enum AudioCutTiming {
    static func isTrimmed(_ range: CMTimeRange, in sourceRange: CMTimeRange) -> Bool {
        range.start > sourceRange.start || range.end < sourceRange.end
    }

    static func relativeRange(_ range: CMTimeRange, in sourceRange: CMTimeRange) -> CMTimeRange {
        CMTimeRange(start: CMTimeSubtract(range.start, sourceRange.start), duration: range.duration)
    }

    static func availableRange(
        for requested: CMTimeRange, sourceRange: CMTimeRange,
        source: MediaInfo, stream: AudioStreamInfo
    ) -> CMTimeRange? {
        let start = CMTimeAdd(sourceRange.start, CMTimeSubtract(stream.startTime, source.startTime))
        let end = stream.duration.map { CMTimeAdd(start, $0) } ?? sourceRange.end
        let lower = max(requested.start, start)
        let upper = min(requested.end, end)
        guard upper > lower else { return nil }
        return CMTimeRange(start: lower, end: upper)
    }

    static func decodedDurations(
        segments: [PlannedSegment], sourceRange: CMTimeRange, source: MediaInfo, streams: [AudioStreamInfo]
    ) -> [Int: Double] {
        Dictionary(uniqueKeysWithValues: streams.map { stream in
            let duration = segments.reduce(0.0) { total, segment in
                total + (availableRange(for: segment.actualRange, sourceRange: sourceRange,
                                        source: source, stream: stream)?.duration.seconds ?? 0)
            }
            return (stream.index, duration)
        })
    }

    static func segmentEnvelope(
        for requested: CMTimeRange, sourceRange: CMTimeRange,
        source: MediaInfo, streams: [AudioStreamInfo]
    ) -> CMTimeRange? {
        let available = streams.compactMap {
            availableRange(for: requested, sourceRange: sourceRange, source: source, stream: $0)
        }
        guard let start = available.map(\.start).min(),
              let end = available.map(\.end).max(),
              end > start else {
            return nil
        }
        return CMTimeRange(start: start, end: end)
    }

    static func synchronizedDurations(
        segments: [PlannedSegment], sourceRange: CMTimeRange,
        source: MediaInfo, streams: [AudioStreamInfo]
    ) -> (trackDurations: [Int: Double], hasStaggeredTracks: Bool) {
        if streams.count <= 1 {
            return (decodedDurations(segments: segments, sourceRange: sourceRange, source: source, streams: streams), false)
        }
        var totalEnvelopeSeconds = 0.0
        var staggered = false
        for segment in segments {
            guard let env = segmentEnvelope(for: segment.actualRange, sourceRange: sourceRange, source: source, streams: streams) else {
                continue
            }
            totalEnvelopeSeconds += env.duration.seconds
            if !staggered {
                for stream in streams {
                    guard let avail = availableRange(for: segment.actualRange, sourceRange: sourceRange, source: source, stream: stream) else {
                        staggered = true
                        break
                    }
                    if abs(CMTimeSubtract(avail.start, env.start).seconds) > 0.001
                        || abs(CMTimeSubtract(avail.end, env.end).seconds) > 0.001 {
                        staggered = true
                        break
                    }
                }
            }
        }
        let durations = Dictionary(uniqueKeysWithValues: streams.map { ($0.index, totalEnvelopeSeconds) })
        return (durations, staggered)
    }

    static func needsEndBoundary(stream: AudioStreamInfo, trimsStart: Bool, trimsEnd: Bool) -> Bool {
        // An MP3 stream copy that begins in the middle must not carry a final
        // partial/padded frame as if it were complete. Otherwise muxing the
        // original end padding without its matching start delay can synthesize
        // an incorrect Xing/LAME delay and discard extra audio at the new start.
        trimsEnd || (trimsStart && stream.codecName.lowercased() == "mp3")
    }

    /// The envelope of the retained packets/samples across selected audio tracks.
    /// A missing index or a selection containing no whole packet cannot be verified.
    static func actualRange(
        for requested: CMTimeRange, sourceRange: CMTimeRange,
        source: MediaInfo, streams: [AudioStreamInfo], index: AudioPacketIndex?
    ) -> CMTimeRange? {
        guard !streams.isEmpty else { return nil }
        let trimmed = isTrimmed(requested, in: sourceRange)
        if !trimmed && source.isAudioOnly { return requested }
        let relative = relativeRange(requested, in: sourceRange)
        let trimsStart = requested.start > sourceRange.start
        let trimsEnd = requested.end < sourceRange.end
        var ranges: [CMTimeRange] = []
        for stream in streams {
            if !trimmed || stream.supportsLosslessSampleTrimming {
                guard let available = availableRange(for: requested, sourceRange: sourceRange, source: source, stream: stream) else { return nil }
                ranges.append(relativeRange(available, in: sourceRange))
            } else {
                guard let range = index?.containedRange(
                    stream: stream.index, requested: relative, sourceStart: source.startTime,
                    trimsStart: trimsStart,
                    trimsEnd: needsEndBoundary(stream: stream, trimsStart: trimsStart, trimsEnd: trimsEnd)
                ) else { return nil }
                ranges.append(range)
            }
        }
        guard let start = ranges.map(\.start).min(), let end = ranges.map(\.end).max() else { return nil }
        return CMTimeRange(start: CMTimeAdd(start, sourceRange.start), end: CMTimeAdd(end, sourceRange.start))
    }
}
