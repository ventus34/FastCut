import Foundation

public enum AudioOutputFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case mp3
    case aac
    case flac
    case wav
    case opus
    case alac
    case ogg
    case aiff

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .mp3: return "mp3"
        case .aac: return "m4a"
        case .flac: return "flac"
        case .wav: return "wav"
        case .opus: return "opus"
        case .alac: return "m4a"
        case .ogg: return "ogg"
        case .aiff: return "aiff"
        }
    }

    public var displayName: String {
        switch self {
        case .mp3: return "MP3"
        case .aac: return "AAC (M4A)"
        case .flac: return "FLAC"
        case .wav: return "WAV"
        case .opus: return "Opus"
        case .alac: return "ALAC (M4A)"
        case .ogg: return "OGG (Vorbis)"
        case .aiff: return "AIFF"
        }
    }

    public var shortName: String {
        rawValue.uppercased()
    }

    public var isLossy: Bool {
        switch self {
        case .mp3, .aac, .opus, .ogg:
            return true
        case .flac, .wav, .alac, .aiff:
            return false
        }
    }

    public var isPCM: Bool {
        self == .wav || self == .aiff
    }

    public var supportsCoverArt: Bool {
        switch self {
        case .mp3, .aac, .flac, .alac, .aiff:
            return true
        case .wav, .opus, .ogg:
            return false
        }
    }

    public func expectedProbeCodecName(pcmBitDepth: AudioPCMBitDepth) -> String {
        switch self {
        case .mp3: return "mp3"
        case .aac: return "aac"
        case .flac: return "flac"
        case .wav:
            switch pcmBitDepth {
            case .bit16: return "pcm_s16le"
            case .bit24: return "pcm_s24le"
            case .bit32Float: return "pcm_f32le"
            }
        case .opus: return "opus"
        case .alac: return "alac"
        case .ogg: return "vorbis"
        case .aiff:
            switch pcmBitDepth {
            case .bit16: return "pcm_s16be"
            case .bit24, .bit32Float: return "pcm_s24be"
            }
        }
    }
}

public enum AudioBitrateMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case cbr
    case vbr

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .cbr: return "CBR"
        case .vbr: return "VBR"
        }
    }
}

public enum AudioVBRQuality: String, CaseIterable, Identifiable, Codable, Sendable {
    case high
    case medium
    case compact

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .high: return "High"
        case .medium: return "Balanced"
        case .compact: return "Compact"
        }
    }

    public var approximateKbps: Int {
        switch self {
        case .high: return 245
        case .medium: return 190
        case .compact: return 130
        }
    }
}

public enum AudioSampleRateOption: Int, CaseIterable, Identifiable, Codable, Sendable {
    case source = 0
    case hz16000 = 16_000
    case hz24000 = 24_000
    case hz44100 = 44_100
    case hz48000 = 48_000
    case hz96000 = 96_000

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .source: return "Keep Source"
        case .hz16000: return "16 kHz"
        case .hz24000: return "24 kHz"
        case .hz44100: return "44.1 kHz"
        case .hz48000: return "48 kHz"
        case .hz96000: return "96 kHz"
        }
    }

    public var hertz: Int? {
        self == .source ? nil : rawValue
    }
}

public enum AudioChannelOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case source
    case stereo
    case mono

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .source: return "Keep Source"
        case .stereo: return "Stereo (2ch)"
        case .mono: return "Mono (1ch)"
        }
    }

    public var channelCount: Int? {
        switch self {
        case .source: return nil
        case .stereo: return 2
        case .mono: return 1
        }
    }
}

public enum AudioPCMBitDepth: Int, CaseIterable, Identifiable, Codable, Sendable {
    case bit16 = 16
    case bit24 = 24
    case bit32Float = 32

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .bit16: return "16-bit"
        case .bit24: return "24-bit"
        case .bit32Float: return "32-bit float"
        }
    }
}

public enum AudioLoudnessPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case streaming
    case podcast
    case broadcast
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .streaming: return "Streaming (-14 LUFS)"
        case .podcast: return "Podcast (-16 LUFS)"
        case .broadcast: return "Broadcast (-23 LUFS)"
        case .custom: return "Custom"
        }
    }

    public var targetLUFS: Double? {
        switch self {
        case .streaming: return -14.0
        case .podcast: return -16.0
        case .broadcast: return -23.0
        case .custom: return nil
        }
    }

    public var truePeakDBTP: Double? {
        switch self {
        case .streaming: return -1.0
        case .podcast: return -1.5
        case .broadcast: return -2.0
        case .custom: return nil
        }
    }

    public static func match(targetLUFS: Double, truePeakDBTP: Double) -> AudioLoudnessPreset {
        if abs(targetLUFS - (-14.0)) < 0.05 && abs(truePeakDBTP - (-1.0)) < 0.05 {
            return .streaming
        }
        if abs(targetLUFS - (-16.0)) < 0.05 && abs(truePeakDBTP - (-1.5)) < 0.05 {
            return .podcast
        }
        if abs(targetLUFS - (-23.0)) < 0.05 && abs(truePeakDBTP - (-2.0)) < 0.05 {
            return .broadcast
        }
        return .custom
    }
}

public struct AudioLoudnessNormalization: Equatable, Codable, Sendable {
    public var enabled: Bool
    public var targetLUFS: Double
    public var truePeakDBTP: Double
    public var loudnessRangeLU: Double

    public init(
        enabled: Bool = false,
        targetLUFS: Double = -16.0,
        truePeakDBTP: Double = -1.5,
        loudnessRangeLU: Double = 11.0
    ) {
        self.enabled = enabled
        self.targetLUFS = min(-5.0, max(-40.0, targetLUFS))
        self.truePeakDBTP = min(0.0, max(-9.0, truePeakDBTP))
        self.loudnessRangeLU = min(20.0, max(1.0, loudnessRangeLU))
    }

    public var preset: AudioLoudnessPreset {
        get { AudioLoudnessPreset.match(targetLUFS: targetLUFS, truePeakDBTP: truePeakDBTP) }
        set {
            if let lufs = newValue.targetLUFS, let tp = newValue.truePeakDBTP {
                targetLUFS = lufs
                truePeakDBTP = tp
            }
        }
    }
}

public struct AudioConversionSettings: Equatable, Codable, Sendable {
    public static let bitratePresetsKbps: [Int] = [64, 96, 128, 160, 192, 256, 320]
    public static let opusSupportedSampleRates: Set<Int> = [8_000, 12_000, 16_000, 24_000, 48_000]

    public var format: AudioOutputFormat
    public var bitrateMode: AudioBitrateMode
    public var bitrateKbps: Int
    public var vbrQuality: AudioVBRQuality
    public var sampleRate: AudioSampleRateOption
    public var channels: AudioChannelOption
    public var pcmBitDepth: AudioPCMBitDepth
    public var flacCompressionLevel: Int
    public var preserveCoverArt: Bool
    public var loudnessNormalization: AudioLoudnessNormalization
    public var fadeInSeconds: Double
    public var fadeOutSeconds: Double

    public init(
        format: AudioOutputFormat = .mp3,
        bitrateMode: AudioBitrateMode = .cbr,
        bitrateKbps: Int = 192,
        vbrQuality: AudioVBRQuality = .high,
        sampleRate: AudioSampleRateOption = .source,
        channels: AudioChannelOption = .source,
        pcmBitDepth: AudioPCMBitDepth = .bit16,
        flacCompressionLevel: Int = 5,
        preserveCoverArt: Bool = true,
        loudnessNormalization: AudioLoudnessNormalization = .init(),
        fadeInSeconds: Double = 0.0,
        fadeOutSeconds: Double = 0.0
    ) {
        self.format = format
        self.bitrateMode = bitrateMode
        self.bitrateKbps = min(320, max(32, bitrateKbps))
        self.vbrQuality = vbrQuality
        self.sampleRate = sampleRate
        self.channels = channels
        self.pcmBitDepth = pcmBitDepth
        self.flacCompressionLevel = min(8, max(0, flacCompressionLevel))
        self.preserveCoverArt = preserveCoverArt
        self.loudnessNormalization = loudnessNormalization
        self.fadeInSeconds = max(0.0, fadeInSeconds)
        self.fadeOutSeconds = max(0.0, fadeOutSeconds)
    }

    public var expectedProbeCodecName: String {
        format.expectedProbeCodecName(pcmBitDepth: pcmBitDepth)
    }

    public var requiresOpusResampleTo48k: Bool {
        format == .opus && (sampleRate == .hz44100 || sampleRate == .hz96000)
    }

    public func resolvedSampleRate(sourceRate: Int?) -> Int? {
        if let explicit = sampleRate.hertz {
            if format == .opus && !Self.opusSupportedSampleRates.contains(explicit) {
                return 48_000
            }
            return explicit
        }
        if format == .opus {
            if let sourceRate, Self.opusSupportedSampleRates.contains(sourceRate) {
                return sourceRate
            }
            return 48_000
        }
        if loudnessNormalization.enabled {
            return sourceRate
        }
        return nil
    }

    public var hasFilters: Bool {
        loudnessNormalization.enabled || fadeInSeconds > 0 || fadeOutSeconds > 0
    }

    public var shortDescription: String {
        var parts = [format.displayName]
        if format.isLossy {
            if bitrateMode == .cbr {
                parts.append("\(bitrateKbps) kbps")
            } else {
                parts.append("VBR \(vbrQuality.displayName)")
            }
        } else if format.isPCM {
            let depth = (format == .aiff && pcmBitDepth == .bit32Float) ? .bit24 : pcmBitDepth
            parts.append(depth.displayName)
        } else if format == .flac {
            parts.append("Level \(flacCompressionLevel)")
        }
        if let sr = sampleRate.hertz {
            parts.append(sr % 1000 == 0 ? "\(sr / 1000) kHz" : String(format: "%.1f kHz", Double(sr) / 1000.0))
        }
        if let ch = channels.channelCount {
            parts.append(ch == 1 ? "Mono" : "Stereo")
        }
        if loudnessNormalization.enabled {
            parts.append(String(format: "%.0f LUFS", loudnessNormalization.targetLUFS))
        }
        return parts.joined(separator: " · ")
    }

    public func estimatedBitrateBps(source streams: [AudioStreamInfo]) -> Double {
        let count = Double(max(1, streams.count))
        let firstRate = streams.first?.sampleRate ?? 48_000
        let sr = Double(resolvedSampleRate(sourceRate: firstRate) ?? firstRate)
        let ch = Double(channels.channelCount ?? streams.first?.channels ?? 2)

        let perStreamBps: Double
        switch format {
        case .mp3, .aac, .ogg:
            perStreamBps = Double(bitrateMode == .cbr ? bitrateKbps : vbrQuality.approximateKbps) * 1_000.0
        case .opus:
            let kbps: Int
            if bitrateMode == .cbr {
                kbps = bitrateKbps
            } else {
                switch vbrQuality {
                case .high: kbps = 192
                case .medium: kbps = 128
                case .compact: kbps = 96
                }
            }
            perStreamBps = Double(kbps) * 1_000.0
        case .wav:
            perStreamBps = sr * ch * Double(pcmBitDepth.rawValue)
        case .aiff:
            let effectiveBits = pcmBitDepth == .bit32Float ? 24 : pcmBitDepth.rawValue
            perStreamBps = sr * ch * Double(effectiveBits)
        case .flac, .alac:
            perStreamBps = sr * ch * 16.0 * 0.58
        }
        return perStreamBps * count
    }
}
