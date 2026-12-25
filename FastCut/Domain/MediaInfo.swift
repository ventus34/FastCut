import CoreMedia
import Foundation

public enum OutputContainer: String, CaseIterable, Identifiable, Codable, Sendable {
    case mp4
    case mov
    case m4v
    case mkv
    case webm

    public var id: String { rawValue }
    public var fileExtension: String { rawValue }

    public var displayName: String {
        rawValue.uppercased()
    }

    public var supportsFaststart: Bool {
        self == .mp4 || self == .m4v
    }

    public var supportedVideoCodecs: Set<String> {
        switch self {
        case .mp4, .m4v:
            return ["h264", "hevc", "h265", "mpeg4", "av1"]
        case .mov:
            return ["h264", "hevc", "h265", "prores", "mpeg4"]
        case .mkv:
            return ["h264", "hevc", "h265", "prores", "mpeg4", "vp8", "vp9", "av1"]
        case .webm:
            return ["vp8", "vp9", "av1"]
        }
    }

    public var supportedAudioCodecs: Set<String> {
        switch self {
        case .mp4, .m4v:
            return ["aac", "ac3", "eac3", "alac", "mp3", "opus"]
        case .mov:
            return ["aac", "alac", "ac3", "eac3", "mp3", "pcm_s16le", "pcm_s24le", "pcm_s16be", "pcm_s24be", "pcm_f32le"]
        case .mkv:
            return ["aac", "ac3", "eac3", "alac", "mp3", "opus", "flac", "vorbis", "dts", "pcm_s16le", "pcm_s24le", "pcm_s16be", "pcm_s24be", "pcm_f32le"]
        case .webm:
            return ["opus", "vorbis"]
        }
    }

    public var supportedSubtitleCodecs: Set<String> {
        switch self {
        case .mp4, .m4v, .mov:
            return ["mov_text", "tx3g"]
        case .mkv:
            return ["subrip", "srt", "ass", "ssa", "webvtt", "hdmv_pgs_subtitle"]
        case .webm:
            return ["webvtt"]
        }
    }
}

public enum AudioExtractContainer: String, Equatable, Sendable {
    case m4a
    case mp3
    case opus
    case flac
    case wav
    case ac3
    case eac3
    case ogg
    case aiff
    case mka
    case mov

    public var fileExtension: String { rawValue }

    public var displayName: String {
        rawValue.uppercased()
    }

    public static func containerSupportsCoverArt(_ ext: String) -> Bool {
        ["mp3", "m4a", "flac", "aiff", "aif"].contains(ext.lowercased())
    }

    public static func supportsMultipleAudioStreams(_ ext: String) -> Bool {
        ["m4a", "mka", "mov", "ogg", "oga", "opus"].contains(ext.lowercased())
    }

    public static func preferred(for audioStreams: [AudioStreamInfo]) -> AudioExtractContainer? {
        guard !audioStreams.isEmpty else { return nil }
        if audioStreams.count > 1 {
            let allMP4Friendly = audioStreams.allSatisfy {
                let c = $0.codecName.lowercased()
                return c == "aac" || c == "alac"
            }
            return allMP4Friendly ? .m4a : .mka
        }

        let codec = audioStreams[0].codecName.lowercased()
        switch codec {
        case "aac", "alac":
            return .m4a
        case "mp3":
            return .mp3
        case "opus":
            return .opus
        case "flac":
            return .flac
        case "ac3":
            return .ac3
        case "eac3":
            return .eac3
        case "vorbis":
            return .ogg
        case "pcm_s16le", "pcm_s24le", "pcm_s32le", "pcm_f32le", "pcm_f64le", "pcm_u8":
            return .wav
        case "pcm_s16be", "pcm_s24be", "pcm_s32be", "pcm_s8", "pcm_f32be", "pcm_f64be":
            return .aiff
        case "dts":
            return .mka
        default:
            return .mka
        }
    }

    public static func isCompatible(codecName: String, containerExtension ext: String) -> Bool {
        let codec = codecName.lowercased()
        switch ext.lowercased() {
        case "mp3": return codec == "mp3"
        case "m4a": return ["aac", "alac"].contains(codec)
        case "aac": return codec == "aac"
        case "flac": return codec == "flac"
        case "wav": return ["pcm_s16le", "pcm_s24le", "pcm_s32le", "pcm_f32le", "pcm_f64le", "pcm_u8"].contains(codec)
        case "aiff", "aif": return ["pcm_s16be", "pcm_s24be", "pcm_s32be", "pcm_s8", "pcm_f32be", "pcm_f64be"].contains(codec)
        case "opus": return codec == "opus"
        case "ogg", "oga": return ["vorbis", "opus", "flac"].contains(codec)
        case "ac3": return codec == "ac3"
        case "eac3": return codec == "eac3"
        case "mka": return true
        case "mov": return OutputContainer.mov.supportedAudioCodecs.contains(codec)
        default: return false
        }
    }
}

public struct MediaMetadata: Equatable, Sendable {
    public static let empty = MediaMetadata()

    public let title: String?
    public let artist: String?
    public let album: String?
    public let albumArtist: String?
    public let date: String?
    public let genre: String?
    public let track: String?
    public let creationDate: Date?

    public init(
        title: String? = nil,
        artist: String? = nil,
        album: String? = nil,
        albumArtist: String? = nil,
        date: String? = nil,
        genre: String? = nil,
        track: String? = nil,
        creationDate: Date? = nil
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.albumArtist = albumArtist
        self.date = date
        self.genre = genre
        self.track = track
        self.creationDate = creationDate
    }

    public var isEmpty: Bool {
        title == nil && artist == nil && album == nil && albumArtist == nil && date == nil && genre == nil && track == nil && creationDate == nil
    }
}

public enum HDRFormat: String, Equatable, Hashable, Sendable {
    case sdr
    case hlg
    case hdr10
    case dolbyVision

    public var badgeText: String? {
        switch self {
        case .sdr: return nil
        case .hlg: return "HLG"
        case .hdr10: return "HDR10"
        case .dolbyVision: return "Dolby Vision"
        }
    }
}

public struct HDRMetadata: Equatable, Sendable {
    public let maxContentLightLevel: Int?
    public let maxFrameAverageLightLevel: Int?
    public let masteringDisplayMaxLuminance: Double?
    public let masteringDisplayMinLuminance: Double?
    public let isHDR10Plus: Bool

    public init(
        maxContentLightLevel: Int? = nil,
        maxFrameAverageLightLevel: Int? = nil,
        masteringDisplayMaxLuminance: Double? = nil,
        masteringDisplayMinLuminance: Double? = nil,
        isHDR10Plus: Bool = false
    ) {
        self.maxContentLightLevel = maxContentLightLevel.flatMap { $0 > 0 ? $0 : nil }
        self.maxFrameAverageLightLevel = maxFrameAverageLightLevel.flatMap { $0 > 0 ? $0 : nil }
        self.masteringDisplayMaxLuminance = masteringDisplayMaxLuminance.flatMap { $0 > 0 ? $0 : nil }
        self.masteringDisplayMinLuminance = masteringDisplayMinLuminance.flatMap { $0 >= 0 ? $0 : nil }
        self.isHDR10Plus = isHDR10Plus
    }

    public var hasLuminanceInfo: Bool {
        maxContentLightLevel != nil || maxFrameAverageLightLevel != nil || masteringDisplayMaxLuminance != nil
    }

    public var peakBrightnessNits: Int? {
        if let maxCLL = maxContentLightLevel, maxCLL > 0 {
            return maxCLL
        }
        if let mdlMax = masteringDisplayMaxLuminance, mdlMax > 0 {
            return Int(mdlMax.rounded())
        }
        return nil
    }

    public func merged(with fallback: HDRMetadata) -> HDRMetadata {
        HDRMetadata(
            maxContentLightLevel: maxContentLightLevel ?? fallback.maxContentLightLevel,
            maxFrameAverageLightLevel: maxFrameAverageLightLevel ?? fallback.maxFrameAverageLightLevel,
            masteringDisplayMaxLuminance: masteringDisplayMaxLuminance ?? fallback.masteringDisplayMaxLuminance,
            masteringDisplayMinLuminance: masteringDisplayMinLuminance ?? fallback.masteringDisplayMinLuminance,
            isHDR10Plus: isHDR10Plus || fallback.isHDR10Plus
        )
    }
}

public struct DolbyVisionConfiguration: Decodable, Equatable, Sendable {
    let versionMajor: UInt8
    let versionMinor: UInt8
    let profile: UInt8
    let level: UInt8
    let rpuPresent: UInt8
    let enhancementLayerPresent: UInt8
    let baseLayerPresent: UInt8
    let compatibilityID: UInt8
    let metadataCompression: String?

    enum CodingKeys: String, CodingKey {
        case versionMajor = "dv_version_major"
        case versionMinor = "dv_version_minor"
        case profile = "dv_profile"
        case level = "dv_level"
        case rpuPresent = "rpu_present_flag"
        case enhancementLayerPresent = "el_present_flag"
        case baseLayerPresent = "bl_present_flag"
        case compatibilityID = "dv_bl_signal_compatibility_id"
        case metadataCompression = "dv_md_compression"
    }
}

public struct AmbientViewingEnvironment: Decodable, Equatable, Sendable {
    let illuminance: String
    let lightX: String
    let lightY: String

    enum CodingKeys: String, CodingKey {
        case illuminance = "ambient_illuminance"
        case lightX = "ambient_light_x"
        case lightY = "ambient_light_y"
    }
}

public struct VideoStreamInfo: Equatable, Sendable {
    public let index: Int
    public let codecName: String
    public let codecLongName: String?
    public let codecTag: String?
    public let profile: String?
    public let level: Int?
    public let width: Int
    public let height: Int
    public let sampleAspectRatio: String?
    public let pixelFormat: String?
    public let bitDepth: Int?
    public let rFrameRate: Rational?
    public let avgFrameRate: Rational?
    public let timeBase: Rational
    public let startTime: CMTime
    public let duration: CMTime?
    public let colorSpace: String?
    public let colorTransfer: String?
    public let colorPrimaries: String?
    public let colorRange: String?
    public let hdrFormat: HDRFormat
    public let hdrMetadata: HDRMetadata?
    public let dolbyVisionConfiguration: DolbyVisionConfiguration?
    public let ambientViewingEnvironment: AmbientViewingEnvironment?
    public let rotationDegrees: Int
    public let isVFR: Bool
    public let hasBFrames: Bool
    public let extradataHash: String?

    public init(
        index: Int,
        codecName: String,
        codecLongName: String? = nil,
        codecTag: String? = nil,
        profile: String? = nil,
        level: Int? = nil,
        width: Int,
        height: Int,
        sampleAspectRatio: String? = nil,
        pixelFormat: String? = nil,
        bitDepth: Int? = nil,
        rFrameRate: Rational? = nil,
        avgFrameRate: Rational? = nil,
        timeBase: Rational,
        startTime: CMTime = .zero,
        duration: CMTime? = nil,
        colorSpace: String? = nil,
        colorTransfer: String? = nil,
        colorPrimaries: String? = nil,
        colorRange: String? = nil,
        hdrFormat: HDRFormat = .sdr,
        hdrMetadata: HDRMetadata? = nil,
        dolbyVisionConfiguration: DolbyVisionConfiguration? = nil,
        ambientViewingEnvironment: AmbientViewingEnvironment? = nil,
        rotationDegrees: Int = 0,
        isVFR: Bool = false,
        hasBFrames: Bool = false,
        extradataHash: String? = nil
    ) {
        self.index = index
        self.codecName = codecName
        self.codecLongName = codecLongName
        self.codecTag = codecTag
        self.profile = profile
        self.level = level
        self.width = width
        self.height = height
        self.sampleAspectRatio = sampleAspectRatio
        self.pixelFormat = pixelFormat
        self.bitDepth = bitDepth
        self.rFrameRate = rFrameRate
        self.avgFrameRate = avgFrameRate
        self.timeBase = timeBase
        self.startTime = startTime
        self.duration = duration
        self.colorSpace = colorSpace
        self.colorTransfer = colorTransfer
        self.colorPrimaries = colorPrimaries
        self.colorRange = colorRange
        self.hdrFormat = hdrFormat
        self.hdrMetadata = hdrMetadata
        self.dolbyVisionConfiguration = dolbyVisionConfiguration
        self.ambientViewingEnvironment = ambientViewingEnvironment
        self.rotationDegrees = rotationDegrees
        self.isVFR = isVFR
        self.hasBFrames = hasBFrames
        self.extradataHash = extradataHash
    }

    public func withHDRMetadata(_ metadata: HDRMetadata?, hdrFormat: HDRFormat? = nil) -> VideoStreamInfo {
        VideoStreamInfo(
            index: index,
            codecName: codecName,
            codecLongName: codecLongName,
            codecTag: codecTag,
            profile: profile,
            level: level,
            width: width,
            height: height,
            sampleAspectRatio: sampleAspectRatio,
            pixelFormat: pixelFormat,
            bitDepth: bitDepth,
            rFrameRate: rFrameRate,
            avgFrameRate: avgFrameRate,
            timeBase: timeBase,
            startTime: startTime,
            duration: duration,
            colorSpace: colorSpace,
            colorTransfer: colorTransfer,
            colorPrimaries: colorPrimaries,
            colorRange: colorRange,
            hdrFormat: hdrFormat ?? self.hdrFormat,
            hdrMetadata: metadata,
            dolbyVisionConfiguration: dolbyVisionConfiguration,
            ambientViewingEnvironment: ambientViewingEnvironment,
            rotationDegrees: rotationDegrees,
            isVFR: isVFR,
            hasBFrames: hasBFrames,
            extradataHash: extradataHash
        )
    }

    public var hdrDisplayLabel: String? {
        switch hdrFormat {
        case .sdr:
            return nil
        case .hlg:
            return "HLG"
        case .hdr10:
            return hdrMetadata?.isHDR10Plus == true ? "HDR10+" : "HDR10"
        case .dolbyVision:
            if let dv = dolbyVisionConfiguration {
                return "Dolby Vision P\(dv.profile)"
            }
            return "Dolby Vision"
        }
    }

    public var colorTransferDisplayName: String? {
        switch colorTransfer?.lowercased() {
        case "smpte2084": return "PQ"
        case "arib-std-b67": return "HLG"
        default: return nil
        }
    }

    public var colorPrimariesDisplayName: String? {
        switch colorPrimaries?.lowercased() {
        case "bt2020": return "BT.2020"
        case "smpte432": return "Display P3"
        case "smpte431": return "DCI-P3"
        case "bt709": return "BT.709"
        default: return nil
        }
    }

    public var hdrStatusFullText: String? {
        guard hdrFormat != .sdr, let label = hdrDisplayLabel else { return nil }
        var parts = [label]
        let hasLuminance = hdrMetadata?.hasLuminanceInfo == true

        if let cll = hdrMetadata?.maxContentLightLevel, cll > 0 {
            parts.append("Peak \(cll) nits")
            if let fall = hdrMetadata?.maxFrameAverageLightLevel, fall > 0 {
                parts.append("Avg \(fall) nits")
            } else if let mdl = hdrMetadata?.masteringDisplayMaxLuminance, mdl > 0 {
                let mdlInt = Int(mdl.rounded())
                if mdlInt != cll {
                    parts.append("Master \(mdlInt) nits")
                }
            }
        } else if let mdl = hdrMetadata?.masteringDisplayMaxLuminance, mdl > 0 {
            parts.append("Master \(Int(mdl.rounded())) nits")
            if let fall = hdrMetadata?.maxFrameAverageLightLevel, fall > 0 {
                parts.append("Avg \(fall) nits")
            }
        } else if let fall = hdrMetadata?.maxFrameAverageLightLevel, fall > 0 {
            parts.append("Avg \(fall) nits")
        }

        if !hasLuminance && hdrFormat != .hlg, let transfer = colorTransferDisplayName {
            parts.append(transfer)
        }
        if let primaries = colorPrimariesDisplayName {
            parts.append(primaries)
        }
        return parts.joined(separator: " · ")
    }

    public var hdrStatusCompactText: String? {
        guard hdrFormat != .sdr, let label = hdrDisplayLabel else { return nil }
        if let peak = hdrMetadata?.peakBrightnessNits {
            return "\(label) · \(peak) nits"
        }
        if let primaries = colorPrimariesDisplayName {
            return "\(label) · \(primaries)"
        }
        return label
    }

    public var hdrTooltipLines: [String] {
        guard hdrFormat != .sdr else { return [] }
        var lines: [String] = []
        if let label = hdrDisplayLabel {
            if hdrFormat == .dolbyVision, let dv = dolbyVisionConfiguration {
                lines.append("HDR: \(label) (Level \(dv.level), Compatibility \(dv.compatibilityID))")
            } else {
                lines.append("HDR: \(label)")
            }
        }
        if let cll = hdrMetadata?.maxContentLightLevel, cll > 0 {
            lines.append("Peak Brightness (MaxCLL): \(cll) nits")
        }
        if let fall = hdrMetadata?.maxFrameAverageLightLevel, fall > 0 {
            lines.append("Max Frame Average (MaxFALL): \(fall) nits")
        }
        if let mdlMax = hdrMetadata?.masteringDisplayMaxLuminance, mdlMax > 0 {
            if let mdlMin = hdrMetadata?.masteringDisplayMinLuminance {
                let minText = String(format: mdlMin < 0.01 && mdlMin > 0 ? "%.4f" : "%.2f", mdlMin)
                let maxText = String(format: "%.0f", mdlMax.rounded())
                lines.append("Mastering Display: \(minText)–\(maxText) nits")
            } else {
                lines.append("Mastering Display Peak: \(Int(mdlMax.rounded())) nits")
            }
        }
        if let transfer = colorTransferDisplayName ?? colorTransfer {
            lines.append("Transfer: \(transfer)")
        }
        if let primaries = colorPrimariesDisplayName ?? colorPrimaries {
            if let space = colorSpace {
                lines.append("Color: \(primaries) / \(space)")
            } else {
                lines.append("Color Primaries: \(primaries)")
            }
        }
        return lines
    }

    public var nominalFPS: Double? {
        if let avg = avgFrameRate, avg.doubleValue > 0 {
            return avg.doubleValue
        }
        if let r = rFrameRate, r.doubleValue > 0 {
            return r.doubleValue
        }
        return nil
    }

    public var displayCodecName: String {
        switch codecName.lowercased() {
        case "hevc", "h265": return "HEVC"
        case "h264", "avc": return "H.264"
        case "prores": return "ProRes"
        case "mpeg4": return "MPEG-4"
        case "av1": return "AV1"
        case "vp9": return "VP9"
        case "vp8": return "VP8"
        default: return codecName.uppercased()
        }
    }

    public var displayDimensions: String {
        let absRot = abs(rotationDegrees) % 360
        if absRot == 90 || absRot == 270 {
            return "\(height) × \(width)"
        }
        return "\(width) × \(height)"
    }
}

public struct AudioStreamInfo: Equatable, Sendable {
    public let index: Int
    public let codecName: String
    public let codecLongName: String?
    public let sampleRate: Int?
    public let channels: Int?
    public let channelLayout: String?
    public let timeBase: Rational?
    public let startTime: CMTime
    public fileprivate(set) var duration: CMTime?
    public let bitRate: Int64?
    public let language: String?
    public let title: String?
    public let bitDepth: Int?
    public let sampleFormat: String?
    public let profile: String?
    public let extradataHash: String?

    public init(
        index: Int,
        codecName: String,
        codecLongName: String? = nil,
        sampleRate: Int? = nil,
        channels: Int? = nil,
        channelLayout: String? = nil,
        timeBase: Rational? = nil,
        startTime: CMTime = .zero,
        duration: CMTime? = nil,
        bitRate: Int64? = nil,
        language: String? = nil,
        title: String? = nil,
        bitDepth: Int? = nil,
        sampleFormat: String? = nil,
        profile: String? = nil,
        extradataHash: String? = nil
    ) {
        self.index = index
        self.codecName = codecName
        self.codecLongName = codecLongName
        self.sampleRate = sampleRate
        self.channels = channels
        self.channelLayout = channelLayout
        self.timeBase = timeBase
        self.startTime = startTime
        self.duration = duration
        self.bitRate = bitRate
        self.language = language
        self.title = title
        self.bitDepth = bitDepth
        self.sampleFormat = sampleFormat
        self.profile = profile
        self.extradataHash = extradataHash
    }

    /// These encoders can trim to a sample boundary while preserving the original PCM values.
    var supportsLosslessSampleTrimming: Bool {
        let codec = codecName.lowercased()
        return codec == "flac" || [
            "pcm_s8", "pcm_u8", "pcm_s16le", "pcm_s16be", "pcm_s24le", "pcm_s24be",
            "pcm_s32le", "pcm_s32be", "pcm_f32le", "pcm_f32be", "pcm_f64le", "pcm_f64be"
        ].contains(codec)
    }

    var packetDurationEstimate: Double {
        let rate = Double(sampleRate ?? 48_000)
        guard rate > 0 else { return 0.06 }
        switch codecName.lowercased() {
        case "mp3": return 1152 / rate
        case "aac": return 1024 / rate
        case "ac3", "eac3": return 1536 / rate
        case "opus": return 0.02
        case "vorbis": return 2048 / rate
        case "alac": return 4096 / rate
        default: return supportsLosslessSampleTrimming ? 1 / rate : 0.06
        }
    }

    public var displayCodecName: String {
        switch codecName.lowercased() {
        case "aac": return "AAC"
        case "pcm_s16le", "pcm_s24le", "pcm_s16be", "pcm_s24be", "pcm_f32le": return "PCM"
        case "ac3": return "AC-3"
        case "eac3": return "E-AC-3"
        case "alac": return "ALAC"
        case "mp3": return "MP3"
        case "opus": return "Opus"
        case "flac": return "FLAC"
        case "vorbis": return "Vorbis"
        case "dts": return "DTS"
        default: return codecName.uppercased()
        }
    }

    public var detailDescription: String {
        var parts = [displayCodecName]
        if let channels {
            parts.append(channels == 1 ? "Mono" : (channels == 2 ? "Stereo" : "\(channels)ch"))
        }
        if let sampleRate {
            if sampleRate % 1000 == 0 {
                parts.append("\(sampleRate / 1000) kHz")
            } else {
                parts.append(String(format: "%.1f kHz", Double(sampleRate) / 1000.0))
            }
        }
        if let language, !language.isEmpty, language != "und" {
            parts.append(language.uppercased())
        }
        return parts.joined(separator: " · ")
    }
}

public struct AuxiliaryStreamInfo: Equatable, Sendable {
    public let index: Int
    public let codecType: String
    public let codecName: String?
    public let codecTag: String?
    public let language: String?
    public let title: String?
    public let isAttachedPic: Bool

    public init(
        index: Int,
        codecType: String,
        codecName: String? = nil,
        codecTag: String? = nil,
        language: String? = nil,
        title: String? = nil,
        isAttachedPic: Bool = false
    ) {
        self.index = index
        self.codecType = codecType
        self.codecName = codecName
        self.codecTag = codecTag
        self.language = language
        self.title = title
        self.isAttachedPic = isAttachedPic
    }
}

public struct ChapterInfo: Identifiable, Equatable, Hashable, Sendable {
    public let id: Int
    public let start: CMTime
    public let end: CMTime
    public let title: String?

    public init(id: Int, start: CMTime, end: CMTime, title: String? = nil) {
        self.id = id
        self.start = start
        self.end = end
        self.title = title
    }

    public static func == (lhs: ChapterInfo, rhs: ChapterInfo) -> Bool {
        lhs.id == rhs.id
            && CMTimeCompare(lhs.start, rhs.start) == 0
            && CMTimeCompare(lhs.end, rhs.end) == 0
            && lhs.title == rhs.title
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(start.value)
        hasher.combine(start.timescale)
        hasher.combine(end.value)
        hasher.combine(end.timescale)
        hasher.combine(title)
    }
}

public struct MediaInfo: Equatable, Sendable {
    public static let supportedAVPlayerExtensions: Set<String> = ["mp4", "mov", "m4v"]
    public static let supportedStreamCopyExtensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm", "ts", "mts"]
    public static let supportedAudioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "wav", "flac", "ogg", "oga", "opus", "aiff", "aif", "mka", "ac3", "eac3", "alac"
    ]
    public static let supportedAVPlayerAudioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "wav", "flac", "aiff", "aif", "ac3"
    ]
    public static let supportedMediaExtensions: Set<String> =
        supportedStreamCopyExtensions.union(supportedAudioExtensions)

    public let url: URL
    public let formatName: String
    public let formatLongName: String?
    public let fileSize: Int64?
    public let startTime: CMTime
    public private(set) var duration: CMTime
    public let bitRate: Int64?
    public private(set) var videoStreams: [VideoStreamInfo]
    public private(set) var audioStreams: [AudioStreamInfo]
    public let auxiliaryStreams: [AuxiliaryStreamInfo]
    public let chapters: [ChapterInfo]
    public let metadata: MediaMetadata
    public private(set) var audioPacketIndex: AudioPacketIndex?
    public internal(set) var fileIdentity: CacheFileIdentity?

    public init(
        url: URL,
        formatName: String,
        formatLongName: String? = nil,
        fileSize: Int64? = nil,
        startTime: CMTime = .zero,
        duration: CMTime,
        bitRate: Int64? = nil,
        videoStreams: [VideoStreamInfo],
        audioStreams: [AudioStreamInfo],
        auxiliaryStreams: [AuxiliaryStreamInfo] = [],
        chapters: [ChapterInfo] = [],
        metadata: MediaMetadata = .empty,
        audioPacketIndex: AudioPacketIndex? = nil,
        fileIdentity: CacheFileIdentity? = nil
    ) {
        self.url = url
        self.formatName = formatName
        self.formatLongName = formatLongName
        self.fileSize = fileSize
        self.startTime = startTime
        self.duration = duration
        self.bitRate = bitRate
        self.videoStreams = videoStreams
        self.audioStreams = audioStreams
        self.auxiliaryStreams = auxiliaryStreams
        self.chapters = chapters
        self.metadata = metadata
        self.audioPacketIndex = audioPacketIndex
        self.fileIdentity = fileIdentity
    }

    public var primaryVideo: VideoStreamInfo? { videoStreams.first }
    public var primaryAudio: AudioStreamInfo? { audioStreams.first }
    public var isAudioOnly: Bool { videoStreams.isEmpty && !audioStreams.isEmpty }
    public var attachedPictureStream: AuxiliaryStreamInfo? { auxiliaryStreams.first(where: \.isAttachedPic) }

    /// Raw ADTS, MP3 and AC-3 demuxers may estimate duration from bitrate.
    /// The packet scan has exact frame timing and includes end-padding metadata.
    var needsPacketDuration: Bool {
        isAudioOnly && ["aac", "mp3", "ac3", "eac3"].contains(formatName.lowercased())
    }

    mutating func applyAudioPacketIndex(_ index: AudioPacketIndex) {
        audioPacketIndex = index
        guard needsPacketDuration, let primary = primaryAudio,
              let measured = index.mediaDuration(stream: primary.index, sourceStart: startTime) else { return }
        duration = measured
        audioStreams[0].duration = measured
    }

    mutating func applyPrimaryVideoHDRMetadata(_ metadata: HDRMetadata, hdrFormat: HDRFormat? = nil) {
        guard !videoStreams.isEmpty else { return }
        let current = videoStreams[0]
        let mergedMetadata = current.hdrMetadata.map { $0.merged(with: metadata) } ?? metadata
        videoStreams[0] = current.withHDRMetadata(mergedMetadata, hdrFormat: hdrFormat)
    }

    func withURL(_ url: URL) -> MediaInfo {
        MediaInfo(
            url: url, formatName: formatName, formatLongName: formatLongName,
            fileSize: fileSize, startTime: startTime, duration: duration, bitRate: bitRate,
            videoStreams: videoStreams, audioStreams: audioStreams, auxiliaryStreams: auxiliaryStreams,
            chapters: chapters, metadata: metadata, audioPacketIndex: audioPacketIndex,
            fileIdentity: CacheFileIdentity.compute(for: url)
        )
    }

    public var containerExtension: String {
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty { return ext }
        let lowered = formatName.lowercased()
        if lowered.contains("matroska") { return "mkv" }
        if lowered.contains("webm") { return "webm" }
        if lowered.contains("mp4") { return "mp4" }
        if lowered.contains("mov") { return "mov" }
        if lowered.contains("mp3") { return "mp3" }
        if lowered.contains("flac") { return "flac" }
        if lowered.contains("wav") { return "wav" }
        if lowered.contains("ogg") { return "ogg" }
        if lowered.contains("aiff") { return "aiff" }
        return ""
    }

    public var isAVPlayerNativelyPlayable: Bool {
        let ext = containerExtension
        if isAudioOnly {
            guard Self.supportedAVPlayerAudioExtensions.contains(ext),
                  let codec = primaryAudio?.codecName.lowercased() else {
                return false
            }
            return [
                "aac", "alac", "mp3", "flac", "ac3", "eac3",
                "pcm_s16le", "pcm_s24le", "pcm_s32le",
                "pcm_s16be", "pcm_s24be", "pcm_f32le", "pcm_u8"
            ].contains(codec)
        }
        guard Self.supportedAVPlayerExtensions.contains(ext),
              let codec = primaryVideo?.codecName.lowercased() else {
            return false
        }
        return ["h264", "hevc", "h265", "prores", "mpeg4"].contains(codec)
    }

    public var isSupportedContainer: Bool {
        isSupportedForStreamCopy
    }

    public var isSupportedForStreamCopy: Bool {
        let ext = containerExtension
        if Self.supportedStreamCopyExtensions.contains(ext) || Self.supportedAudioExtensions.contains(ext) {
            return true
        }
        let lowered = formatName.lowercased()
        return lowered.contains("mp4")
            || lowered.contains("mov")
            || lowered.contains("matroska")
            || lowered.contains("webm")
            || lowered.contains("mpegts")
            || lowered.contains("mp3")
            || lowered.contains("flac")
            || lowered.contains("wav")
            || lowered.contains("ogg")
            || lowered.contains("aiff")
            || lowered.contains("adts")
            || lowered.contains("ac3")
            || lowered.contains("eac3")
    }

    public var defaultOutputContainer: OutputContainer {
        switch containerExtension {
        case "mp4": return .mp4
        case "mov": return .mov
        case "m4v": return .m4v
        case "mkv": return .mkv
        case "webm": return .webm
        case "ts", "mts", "avi": return .mkv
        default: return .mp4
        }
    }

    public var statusBarSummary: String {
        if isAudioOnly, let audio = primaryAudio {
            var parts = ["Audio", audio.detailDescription]
            if let bps = audio.bitRate ?? bitRate, bps > 0 {
                parts.append("\(Int((Double(bps) / 1000.0).rounded())) kbps")
            }
            return parts.joined(separator: " · ")
        }
        guard let v = primaryVideo else { return url.lastPathComponent }
        var parts = [v.displayDimensions, v.displayCodecName]
        if let fps = v.nominalFPS {
            parts.append(TimeFormatting.formatFPS(fps))
        }
        if let depth = v.bitDepth, depth > 8 {
            parts.append("\(depth)-bit")
        }
        if let hdr = v.hdrFormat.badgeText {
            parts.append(hdr)
        }
        if v.isVFR {
            parts.append("VFR")
        }
        return parts.joined(separator: " · ")
    }

    public var statusBarSummaryWithoutHDRBadge: String {
        if isAudioOnly {
            return statusBarSummary
        }
        guard let v = primaryVideo else { return url.lastPathComponent }
        var parts = [v.displayDimensions, v.displayCodecName]
        if let fps = v.nominalFPS {
            parts.append(TimeFormatting.formatFPS(fps))
        }
        if let depth = v.bitDepth, depth > 8 {
            parts.append("\(depth)-bit")
        }
        if v.isVFR {
            parts.append("VFR")
        }
        return parts.joined(separator: " · ")
    }

    public var audioSummary: String {
        if audioStreams.isEmpty {
            return "No Audio"
        }
        if audioStreams.count == 1, let first = primaryAudio {
            return "Audio \(first.displayCodecName)"
        }
        if let first = primaryAudio {
            return "\(audioStreams.count)× Audio \(first.displayCodecName)"
        }
        return "\(audioStreams.count)× Audio"
    }
}
