import CoreMedia
import Foundation

public enum MediaProbeError: Error, LocalizedError, Sendable {
    case ffprobeNotFound
    case invalidJSON(String)
    case unreadableFile(String)
    case sourceChanged(String)

    public var errorDescription: String? {
        switch self {
        case .ffprobeNotFound:
            return "ffprobe executable was not found. Install FFmpeg or configure FASTCUT_FFPROBE_PATH."
        case .invalidJSON(let detail):
            return "Failed to parse ffprobe metadata: \(detail)"
        case .unreadableFile(let path):
            return "Could not probe file: \(path)"
        case .sourceChanged(let path):
            return "Source changed while reading media metadata: \(path)"
        }
    }
}

public final class MediaProbe: Sendable {
    private let runner: ProcessRunner
    private let ffprobeURL: URL?

    public init(runner: ProcessRunner = ProcessRunner(), ffprobeURL: URL? = nil) {
        self.runner = runner
        self.ffprobeURL = ffprobeURL
    }

    public func probe(url: URL, includeAudioPackets: Bool? = nil) async throws -> MediaInfo {
        guard let binary = ffprobeURL ?? ToolLocator.locate("ffprobe") else {
            throw MediaProbeError.ffprobeNotFound
        }

        guard let before = CacheFileIdentity.compute(for: url) else {
            throw MediaProbeError.unreadableFile(url.path)
        }
        let args = [
            "-v", "error",
            "-print_format", "json",
            "-show_format",
            "-show_streams",
            "-show_data_hash", "sha256",
            "-show_chapters",
            url.path
        ]

        let output = try await runner.run(executableURL: binary, arguments: args, timeout: 60)
        var info = try Self.parse(jsonData: output.stdout, url: url)
        if let primary = info.primaryVideo,
           primary.hdrFormat != .sdr,
           primary.hdrMetadata?.hasLuminanceInfo != true {
            let frameArgs = [
                "-v", "error",
                "-select_streams", "v:0",
                "-read_intervals", "%+#1",
                "-show_frames",
                "-show_entries", "frame=side_data_list",
                "-print_format", "json",
                url.path
            ]
            if let frameOutput = try? await runner.run(executableURL: binary, arguments: frameArgs, timeout: 10) {
                let parsed = Self.parseFirstFrameHDRSideData(jsonData: frameOutput.stdout)
                let resolvedFormat: HDRFormat? = (parsed.hasDolbyVision && primary.hdrFormat != .dolbyVision) ? .dolbyVision : nil
                if let meta = parsed.hdrMetadata {
                    info.applyPrimaryVideoHDRMetadata(meta, hdrFormat: resolvedFormat)
                } else if let resolvedFormat {
                    info.applyPrimaryVideoHDRMetadata(HDRMetadata(), hdrFormat: resolvedFormat)
                }
            }
            try Task.checkCancellation()
        }
        if info.needsPacketDuration || (includeAudioPackets ?? info.isAudioOnly) {
            // Metadata and editing remain available if packet timestamps cannot be read.
            // A trimmed Stream Copy export will require a verified packet scan before writing.
            if let index = try? await audioPacketIndex(for: info) {
                info.applyAudioPacketIndex(index)
            }
            try Task.checkCancellation()
        }
        guard let after = CacheFileIdentity.compute(for: url), after == before else {
            throw MediaProbeError.sourceChanged(url.path)
        }
        info.fileIdentity = after
        return info
    }

    func audioPacketIndex(for source: MediaInfo) async throws -> AudioPacketIndex {
        let streams = source.audioStreams.filter { !$0.supportsLosslessSampleTrimming }
        guard !streams.isEmpty else { return AudioPacketIndex() }
        guard let binary = ffprobeURL ?? ToolLocator.locate("ffprobe") else {
            throw MediaProbeError.ffprobeNotFound
        }
        let parser = AudioPacketStreamParser(streams: streams)
        _ = try await runner.run(
            executableURL: binary,
            arguments: [
                "-v", "error", "-select_streams", "a",
                "-show_entries", "packet=stream_index,pts,duration:packet_side_data=skip_samples,discard_padding",
                "-of", "csv=p=0", source.url.path
            ],
            captureStdout: false,
            onStdoutLine: { parser.consumeLine($0) }
        )
        return parser.finish()
    }

    struct SubtitlePacket: Sendable {
        let streamIndex: Int
        let start: CMTime
        let duration: CMTime

        func overlaps(_ range: CMTimeRange) -> Bool {
            guard start < range.end else { return false }
            return duration > .zero ? CMTimeAdd(start, duration) > range.start : start >= range.start
        }
    }

    func subtitlePackets(in source: MediaInfo) async throws -> [SubtitlePacket] {
        guard let binary = ffprobeURL ?? ToolLocator.locate("ffprobe") else {
            throw MediaProbeError.ffprobeNotFound
        }
        let args = [
            "-v", "error", "-select_streams", "s", "-show_packets",
            "-show_entries", "packet=stream_index,pts_time,dts_time,duration_time",
            "-of", "json", source.url.path
        ]
        let output = try await runner.run(executableURL: binary, arguments: args)
        let packets = try JSONDecoder().decode(RawSubtitlePackets.self, from: output.stdout).packets
        return packets.compactMap { packet in
            guard let start = Self.parseCMTime(secondsString: packet.pts)
                ?? Self.parseCMTime(secondsString: packet.dts) else { return nil }
            return SubtitlePacket(
                streamIndex: packet.streamIndex,
                start: CMTimeSubtract(start, source.startTime),
                duration: Self.parseCMTime(secondsString: packet.duration) ?? .zero
            )
        }
    }

    public static func parse(jsonData: Data, url: URL) throws -> MediaInfo {
        let decoded: RawProbeOutput
        do {
            decoded = try JSONDecoder().decode(RawProbeOutput.self, from: jsonData)
        } catch {
            throw MediaProbeError.invalidJSON(error.localizedDescription)
        }

        let format = decoded.format
        let formatName = format?.formatName ?? url.pathExtension.lowercased()
        let formatStart = parseCMTime(secondsString: format?.startTime) ?? .zero
        let formatDuration = parseCMTime(secondsString: format?.duration) ?? .zero
        let fileSize = format?.size.flatMap { Int64($0) }
        let bitRate = format?.bitRate.flatMap { Int64($0) }

        var videoStreams: [VideoStreamInfo] = []
        var audioStreams: [AudioStreamInfo] = []
        var auxiliaryStreams: [AuxiliaryStreamInfo] = []

        for raw in decoded.streams ?? [] {
            let codecType = (raw.codecType ?? "").lowercased()
            switch codecType {
            case "video":
                // Skip attached cover art pictures (MJPEG/PNG with attached_pic disposition)
                if raw.disposition?.attachedPic == 1 {
                    auxiliaryStreams.append(
                        AuxiliaryStreamInfo(
                            index: raw.index,
                            codecType: "attachment",
                            codecName: raw.codecName,
                            codecTag: raw.codecTagString,
                            language: raw.tags?.language,
                            title: raw.tags?.title,
                            isAttachedPic: true
                        )
                    )
                    continue
                }
                videoStreams.append(buildVideoStream(from: raw, fallbackDuration: formatDuration))
            case "audio":
                audioStreams.append(buildAudioStream(from: raw, fallbackDuration: formatDuration, fallbackStart: formatStart))
            default:
                auxiliaryStreams.append(
                    AuxiliaryStreamInfo(
                        index: raw.index,
                        codecType: codecType.isEmpty ? "unknown" : codecType,
                        codecName: raw.codecName,
                        codecTag: raw.codecTagString,
                        language: raw.tags?.language,
                        title: raw.tags?.title
                    )
                )
            }
        }

        let resolvedDuration: CMTime
        if formatDuration.isValidNumeric && formatDuration > .zero {
            resolvedDuration = formatDuration
        } else if let vDur = videoStreams.first?.duration, vDur.isValidNumeric, vDur > .zero {
            resolvedDuration = vDur
        } else if let aDur = audioStreams.first?.duration, aDur.isValidNumeric, aDur > .zero {
            resolvedDuration = aDur
        } else {
            resolvedDuration = .zero
        }

        var metadataTags = format?.tags ?? [:]
        if videoStreams.isEmpty, let firstAudio = audioStreams.first,
           let streamTags = decoded.streams?.first(where: { $0.index == firstAudio.index })?.tags?.values {
            let existingKeys = Set(metadataTags.keys.map { $0.lowercased() })
            for (key, value) in streamTags where !existingKeys.contains(key.lowercased()) {
                metadataTags[key] = value
            }
        }
        let metadata = buildMetadata(from: metadataTags)

        let chapters: [ChapterInfo] = (decoded.chapters ?? []).enumerated().compactMap { idx, raw in
            guard let rawStart = parseCMTime(secondsString: raw.startTime),
                  let rawEnd = parseCMTime(secondsString: raw.endTime) else {
                return nil
            }
            let start = max(.zero, CMTimeSubtract(rawStart, formatStart))
            let end = max(start, CMTimeSubtract(rawEnd, formatStart))
            guard end > start else { return nil }
            let trimmedTitle = raw.tags?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            return ChapterInfo(
                id: raw.id ?? idx,
                start: start,
                end: end,
                title: (trimmedTitle?.isEmpty == false) ? trimmedTitle : nil
            )
        }

        return MediaInfo(
            url: url,
            formatName: formatName,
            formatLongName: format?.formatLongName,
            fileSize: fileSize,
            startTime: formatStart,
            duration: resolvedDuration,
            bitRate: bitRate,
            videoStreams: videoStreams,
            audioStreams: audioStreams,
            auxiliaryStreams: auxiliaryStreams,
            chapters: chapters,
            metadata: metadata
        )
    }

    private static func buildMetadata(from tags: [String: String]?) -> MediaMetadata {
        guard let tags, !tags.isEmpty else { return .empty }
        var lowered: [String: String] = [:]
        lowered.reserveCapacity(tags.count)
        for (key, value) in tags {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            lowered[key.lowercased()] = trimmed
        }
        let rawCreation = lowered["com.apple.quicktime.creationdate"] ?? lowered["creation_time"]
        return MediaMetadata(
            title: lowered["title"],
            artist: lowered["artist"],
            album: lowered["album"],
            albumArtist: lowered["album_artist"] ?? lowered["albumartist"],
            date: lowered["date"] ?? lowered["year"],
            genre: lowered["genre"],
            track: lowered["track"] ?? lowered["tracknumber"],
            creationDate: rawCreation.flatMap(Self.parseCreationDate)
        )
    }

    public static func parseCreationDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = isoFrac.date(from: trimmed) {
            return date
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: trimmed) {
            return date
        }

        let tzNoColon = DateFormatter()
        tzNoColon.locale = Locale(identifier: "en_US_POSIX")
        tzNoColon.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        if let date = tzNoColon.date(from: trimmed) {
            return date
        }

        let utcPlain = DateFormatter()
        utcPlain.locale = Locale(identifier: "en_US_POSIX")
        utcPlain.timeZone = TimeZone(secondsFromGMT: 0)
        utcPlain.dateFormat = "yyyy-MM-dd HH:mm:ss"
        if let date = utcPlain.date(from: trimmed) {
            return date
        }

        let isoSpaceFrac = DateFormatter()
        isoSpaceFrac.locale = Locale(identifier: "en_US_POSIX")
        isoSpaceFrac.timeZone = TimeZone(secondsFromGMT: 0)
        isoSpaceFrac.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSS"
        return isoSpaceFrac.date(from: trimmed)
    }

    private static func buildVideoStream(from raw: RawStream, fallbackDuration: CMTime) -> VideoStreamInfo {
        let timeBase = raw.timeBase.flatMap(Rational.init(parsing:)) ?? Rational(numerator: 1, denominator: 90_000)
        let rFrame = raw.rFrameRate.flatMap(Rational.init(parsing:))
        let avgFrame = raw.avgFrameRate.flatMap(Rational.init(parsing:))
        let startTime = parseCMTime(secondsString: raw.startTime) ?? .zero
        let streamDuration = parseCMTime(secondsString: raw.duration)
            ?? (fallbackDuration > .zero ? fallbackDuration : nil)

        let bitDepth = inferBitDepth(bitsPerRawSample: raw.bitsPerRawSample, pixelFormat: raw.pixFmt)
        let hdrFormat = inferHDRFormat(
            colorTransfer: raw.colorTransfer,
            sideDataList: raw.sideDataList
        )
        let hdrMetadata = parseHDRMetadata(from: raw.sideDataList)
        let rotation = inferRotation(sideDataList: raw.sideDataList, tags: raw.tags)
        let isVFR = inferIsVFR(rFrameRate: rFrame, avgFrameRate: avgFrame)

        return VideoStreamInfo(
            index: raw.index,
            codecName: raw.codecName ?? "unknown",
            codecLongName: raw.codecLongName,
            codecTag: raw.codecTagString,
            profile: raw.profile,
            level: raw.level,
            width: raw.width ?? 0,
            height: raw.height ?? 0,
            sampleAspectRatio: raw.sampleAspectRatio,
            pixelFormat: raw.pixFmt,
            bitDepth: bitDepth,
            rFrameRate: rFrame,
            avgFrameRate: avgFrame,
            timeBase: timeBase,
            startTime: startTime,
            duration: streamDuration,
            colorSpace: raw.colorSpace,
            colorTransfer: raw.colorTransfer,
            colorPrimaries: raw.colorPrimaries,
            colorRange: raw.colorRange,
            hdrFormat: hdrFormat,
            hdrMetadata: hdrMetadata,
            dolbyVisionConfiguration: raw.sideDataList?.compactMap(\.dolbyVisionConfiguration).first,
            ambientViewingEnvironment: raw.sideDataList?.compactMap(\.ambientViewingEnvironment).first,
            rotationDegrees: rotation,
            isVFR: isVFR,
            hasBFrames: (raw.hasBFrames ?? 0) > 0,
            extradataHash: raw.extradataHash
        )
    }

    private static func buildAudioStream(from raw: RawStream, fallbackDuration: CMTime, fallbackStart: CMTime) -> AudioStreamInfo {
        let timeBase = raw.timeBase.flatMap(Rational.init(parsing:))
        let startTime = parseCMTime(secondsString: raw.startTime) ?? fallbackStart
        let duration = parseCMTime(secondsString: raw.duration)
            ?? (fallbackDuration > .zero ? fallbackDuration : nil)

        return AudioStreamInfo(
            index: raw.index,
            codecName: raw.codecName ?? "unknown",
            codecLongName: raw.codecLongName,
            sampleRate: raw.sampleRate.flatMap { Int($0) },
            channels: raw.channels,
            channelLayout: raw.channelLayout,
            timeBase: timeBase,
            startTime: startTime,
            duration: duration,
            bitRate: raw.bitRate.flatMap { Int64($0) },
            language: raw.tags?.language,
            title: raw.tags?.title,
            bitDepth: raw.bitsPerRawSample.flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
                ?? raw.bitsPerSample.flatMap { $0 > 0 ? $0 : nil },
            sampleFormat: raw.sampleFormat,
            profile: raw.profile,
            extradataHash: raw.extradataHash
        )
    }

    private static func parseCMTime(secondsString: String?) -> CMTime? {
        guard let secondsString,
              let seconds = Double(secondsString),
              let micros = Int64(exactly: (seconds * 1_000_000).rounded()) else {
            return nil
        }
        return CMTime(value: micros, timescale: 1_000_000)
    }

    private static func inferBitDepth(bitsPerRawSample: String?, pixelFormat: String?) -> Int? {
        if let raw = bitsPerRawSample, let depth = Int(raw), depth > 0 {
            return depth
        }
        guard let pix = pixelFormat?.lowercased() else { return nil }
        if pix.contains("12le") || pix.contains("12be") || pix.contains("p212") || pix.contains("p012") {
            return 12
        }
        if pix.contains("10le") || pix.contains("10be") || pix.contains("p010") || pix.contains("p210") {
            return 10
        }
        if pix.contains("yuv420p") || pix.contains("yuv422p") || pix.contains("yuvj") || pix.contains("nv12") {
            return 8
        }
        return nil
    }

    private static func inferHDRFormat(colorTransfer: String?, sideDataList: [RawSideData]?) -> HDRFormat {
        if let sideDataList {
            for item in sideDataList {
                let typeLower = (item.sideDataType ?? "").lowercased()
                if typeLower.contains("dovi") || typeLower.contains("dolby vision") {
                    return .dolbyVision
                }
            }
        }
        switch colorTransfer?.lowercased() {
        case "smpte2084":
            return .hdr10
        case "arib-std-b67":
            return .hlg
        default:
            return .sdr
        }
    }

    public static func parseFirstFrameHDRSideData(jsonData: Data) -> (hdrMetadata: HDRMetadata?, hasDolbyVision: Bool) {
        guard let decoded = try? JSONDecoder().decode(RawFrameSideDataOutput.self, from: jsonData),
              let sideDataList = decoded.frames?.first?.sideDataList else {
            return (nil, false)
        }
        let hasDolbyVision = sideDataList.contains { item in
            let typeLower = (item.sideDataType ?? "").lowercased()
            return typeLower.contains("dovi") || typeLower.contains("dolby vision")
        }
        return (parseHDRMetadata(from: sideDataList), hasDolbyVision)
    }

    private static func parseHDRMetadata(from sideDataList: [RawSideData]?) -> HDRMetadata? {
        guard let sideDataList, !sideDataList.isEmpty else { return nil }
        var maxCLL: Int?
        var maxFALL: Int?
        var mdlMax: Double?
        var mdlMin: Double?
        var isHDR10Plus = false

        for item in sideDataList {
            let typeLower = (item.sideDataType ?? "").lowercased()
            if typeLower.contains("content light level") {
                if let cll = item.maxContent, cll > 0 {
                    maxCLL = cll
                }
                if let fall = item.maxAverage, fall > 0 {
                    maxFALL = fall
                }
            } else if typeLower.contains("mastering display") {
                if let rawMax = item.maxLuminance,
                   let parsed = parseLuminanceValue(rawMax),
                   parsed > 0 {
                    mdlMax = parsed
                }
                if let rawMin = item.minLuminance,
                   let parsed = parseLuminanceValue(rawMin),
                   parsed >= 0 {
                    mdlMin = parsed
                }
            } else if typeLower.contains("hdr10+") || typeLower.contains("smpte2094-40") {
                isHDR10Plus = true
            }
        }

        let meta = HDRMetadata(
            maxContentLightLevel: maxCLL,
            maxFrameAverageLightLevel: maxFALL,
            masteringDisplayMaxLuminance: mdlMax,
            masteringDisplayMinLuminance: mdlMin,
            isHDR10Plus: isHDR10Plus
        )
        return (meta.hasLuminanceInfo || meta.isHDR10Plus) ? meta : nil
    }

    private static func parseLuminanceValue(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let rational = Rational(parsing: trimmed), rational.denominator != 0 {
            return rational.doubleValue
        }
        return Double(trimmed)
    }

    private static func inferRotation(sideDataList: [RawSideData]?, tags: RawTags?) -> Int {
        if let sideDataList {
            for item in sideDataList {
                if let rot = item.rotation {
                    return rot
                }
            }
        }
        if let rotateTag = tags?.rotate, let rot = Int(rotateTag) {
            return rot
        }
        return 0
    }

    private static func inferIsVFR(rFrameRate: Rational?, avgFrameRate: Rational?) -> Bool {
        guard let r = rFrameRate, let avg = avgFrameRate,
              r.doubleValue > 0, avg.doubleValue > 0 else {
            return false
        }
        let rVal = r.doubleValue
        let avgVal = avg.doubleValue
        if rVal > 120 && avgVal <= 65 {
            return true
        }
        let diffRatio = abs(rVal - avgVal) / max(rVal, avgVal)
        return diffRatio > 0.02
    }
}

// MARK: - Decodable ffprobe JSON models

private struct RawSubtitlePackets: Decodable {
    struct Packet: Decodable {
        let streamIndex: Int
        let pts: String?
        let dts: String?
        let duration: String?

        enum CodingKeys: String, CodingKey {
            case streamIndex = "stream_index"
            case pts = "pts_time"
            case dts = "dts_time"
            case duration = "duration_time"
        }
    }

    let packets: [Packet]
}

private struct RawProbeOutput: Decodable {
    let streams: [RawStream]?
    let format: RawFormat?
    let chapters: [RawChapter]?
}

private struct RawChapter: Decodable {
    let id: Int?
    let startTime: String?
    let endTime: String?
    let tags: RawTags?

    enum CodingKeys: String, CodingKey {
        case id
        case startTime = "start_time"
        case endTime = "end_time"
        case tags
    }
}

private struct RawFormat: Decodable {
    let formatName: String?
    let formatLongName: String?
    let startTime: String?
    let duration: String?
    let size: String?
    let bitRate: String?
    let tags: [String: String]?

    enum CodingKeys: String, CodingKey {
        case formatName = "format_name"
        case formatLongName = "format_long_name"
        case startTime = "start_time"
        case duration
        case size
        case bitRate = "bit_rate"
        case tags
    }
}

private struct RawStream: Decodable {
    let index: Int
    let codecName: String?
    let codecLongName: String?
    let codecType: String?
    let codecTagString: String?
    let profile: String?
    let level: Int?
    let width: Int?
    let height: Int?
    let sampleAspectRatio: String?
    let pixFmt: String?
    let bitsPerRawSample: String?
    let bitsPerSample: Int?
    let sampleFormat: String?
    let extradataHash: String?
    let hasBFrames: Int?
    let rFrameRate: String?
    let avgFrameRate: String?
    let timeBase: String?
    let startTime: String?
    let duration: String?
    let colorSpace: String?
    let colorTransfer: String?
    let colorPrimaries: String?
    let colorRange: String?
    let sampleRate: String?
    let channels: Int?
    let channelLayout: String?
    let bitRate: String?
    let disposition: RawDisposition?
    let tags: RawTags?
    let sideDataList: [RawSideData]?

    enum CodingKeys: String, CodingKey {
        case index
        case codecName = "codec_name"
        case codecLongName = "codec_long_name"
        case codecType = "codec_type"
        case codecTagString = "codec_tag_string"
        case profile
        case level
        case width
        case height
        case sampleAspectRatio = "sample_aspect_ratio"
        case pixFmt = "pix_fmt"
        case bitsPerRawSample = "bits_per_raw_sample"
        case bitsPerSample = "bits_per_sample"
        case sampleFormat = "sample_fmt"
        case extradataHash = "extradata_hash"
        case hasBFrames = "has_b_frames"
        case rFrameRate = "r_frame_rate"
        case avgFrameRate = "avg_frame_rate"
        case timeBase = "time_base"
        case startTime = "start_time"
        case duration
        case colorSpace = "color_space"
        case colorTransfer = "color_transfer"
        case colorPrimaries = "color_primaries"
        case colorRange = "color_range"
        case sampleRate = "sample_rate"
        case channels
        case channelLayout = "channel_layout"
        case bitRate = "bit_rate"
        case disposition
        case tags
        case sideDataList = "side_data_list"
    }
}

private struct RawDisposition: Decodable {
    let attachedPic: Int?

    enum CodingKeys: String, CodingKey {
        case attachedPic = "attached_pic"
    }
}

private struct RawTags: Decodable {
    let values: [String: String]

    var language: String? { values["language"] }
    var title: String? { values["title"] }
    var rotate: String? { values["rotate"] }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode([String: String].self)
        var normalized: [String: String] = [:]
        for (key, value) in raw {
            normalized[key.lowercased()] = value
        }
        values = normalized
    }
}

private struct RawFrameSideDataOutput: Decodable {
    struct Frame: Decodable {
        let sideDataList: [RawSideData]?

        enum CodingKeys: String, CodingKey {
            case sideDataList = "side_data_list"
        }
    }

    let frames: [Frame]?
}

private struct RawSideData: Decodable {
    let sideDataType: String?
    let rotation: Int?
    let maxContent: Int?
    let maxAverage: Int?
    let maxLuminance: String?
    let minLuminance: String?
    let dolbyVisionConfiguration: DolbyVisionConfiguration?
    let ambientViewingEnvironment: AmbientViewingEnvironment?

    enum CodingKeys: String, CodingKey {
        case sideDataType = "side_data_type"
        case rotation
        case maxContent = "max_content"
        case maxAverage = "max_average"
        case maxLuminance = "max_luminance"
        case minLuminance = "min_luminance"
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        sideDataType = try fields.decodeIfPresent(String.self, forKey: .sideDataType)
        rotation = try fields.decodeIfPresent(Int.self, forKey: .rotation)
        maxContent = try fields.decodeIfPresent(Int.self, forKey: .maxContent)
        maxAverage = try fields.decodeIfPresent(Int.self, forKey: .maxAverage)
        maxLuminance = try fields.decodeIfPresent(String.self, forKey: .maxLuminance)
        minLuminance = try fields.decodeIfPresent(String.self, forKey: .minLuminance)

        switch sideDataType?.lowercased() {
        case "dovi configuration record", "dolby vision configuration record":
            dolbyVisionConfiguration = try? DolbyVisionConfiguration(from: decoder)
            ambientViewingEnvironment = nil
        case "ambient viewing environment":
            dolbyVisionConfiguration = nil
            ambientViewingEnvironment = try? AmbientViewingEnvironment(from: decoder)
        default:
            dolbyVisionConfiguration = nil
            ambientViewingEnvironment = nil
        }
    }
}
