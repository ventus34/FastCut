import CoreMedia
import Foundation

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

public struct VideoStreamInfo: Equatable, Sendable {
    public let index: Int
    public let codecName: String
    public let codecLongName: String?
    public let codecTag: String?
    public let profile: String?
    public let width: Int
    public let height: Int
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
    public let rotationDegrees: Int
    public let isVFR: Bool
    public let hasBFrames: Bool

    public init(
        index: Int,
        codecName: String,
        codecLongName: String? = nil,
        codecTag: String? = nil,
        profile: String? = nil,
        width: Int,
        height: Int,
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
        rotationDegrees: Int = 0,
        isVFR: Bool = false,
        hasBFrames: Bool = false
    ) {
        self.index = index
        self.codecName = codecName
        self.codecLongName = codecLongName
        self.codecTag = codecTag
        self.profile = profile
        self.width = width
        self.height = height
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
        self.rotationDegrees = rotationDegrees
        self.isVFR = isVFR
        self.hasBFrames = hasBFrames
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
    public let duration: CMTime?
    public let bitRate: Int64?
    public let language: String?
    public let title: String?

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
        title: String? = nil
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
        default: return codecName.uppercased()
        }
    }
}

public struct AuxiliaryStreamInfo: Equatable, Sendable {
    public let index: Int
    public let codecType: String
    public let codecName: String?
    public let codecTag: String?
    public let language: String?
    public let title: String?

    public init(
        index: Int,
        codecType: String,
        codecName: String? = nil,
        codecTag: String? = nil,
        language: String? = nil,
        title: String? = nil
    ) {
        self.index = index
        self.codecType = codecType
        self.codecName = codecName
        self.codecTag = codecTag
        self.language = language
        self.title = title
    }
}

public struct MediaInfo: Equatable, Sendable {
    public static let supportedMVPExtensions: Set<String> = ["mp4", "mov", "m4v"]

    public let url: URL
    public let formatName: String
    public let formatLongName: String?
    public let fileSize: Int64?
    public let startTime: CMTime
    public let duration: CMTime
    public let bitRate: Int64?
    public let videoStreams: [VideoStreamInfo]
    public let audioStreams: [AudioStreamInfo]
    public let auxiliaryStreams: [AuxiliaryStreamInfo]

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
        auxiliaryStreams: [AuxiliaryStreamInfo] = []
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
    }

    public var primaryVideo: VideoStreamInfo? { videoStreams.first }
    public var primaryAudio: AudioStreamInfo? { audioStreams.first }

    public var containerExtension: String {
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty { return ext }
        if formatName.lowercased().contains("mp4") { return "mp4" }
        if formatName.lowercased().contains("mov") { return "mov" }
        return ""
    }

    public var isSupportedContainer: Bool {
        let ext = url.pathExtension.lowercased()
        if Self.supportedMVPExtensions.contains(ext) {
            return true
        }
        let loweredFormat = formatName.lowercased()
        return loweredFormat.contains("mp4") || loweredFormat.contains("mov")
    }

    public var statusBarSummary: String {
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
