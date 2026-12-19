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
            case .bit24: return "pcm_s24be"
            case .bit32Float: return "pcm_f32be"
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
    private static let mp3SampleRates: Set<Int> = [
        8_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000
    ]
    private static let aacSampleRates: Set<Int> = [
        7_350, 8_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100,
        48_000, 64_000, 88_200, 96_000
    ]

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
        if let sourceRate, let supported = supportedSampleRates, !supported.contains(sourceRate) {
            return supported.sorted().min(by: { abs($0 - sourceRate) < abs($1 - sourceRate) })
        }
        return sourceRate
    }

    /// Ogg Opus always exposes a 48 kHz decoding clock, regardless of the encoder input rate.
    public func expectedDecodedSampleRate(sourceRate: Int?) -> Int? {
        format == .opus ? 48_000 : resolvedSampleRate(sourceRate: sourceRate)
    }

    private var supportedSampleRates: Set<Int>? {
        switch format {
        case .mp3: return Self.mp3SampleRates
        case .aac: return Self.aacSampleRates
        case .opus: return Self.opusSupportedSampleRates
        default: return nil
        }
    }

    func encoderName(hasLibVorbis: Bool) -> String {
        switch format {
        case .mp3: return "libmp3lame"
        case .opus: return "libopus"
        case .ogg: return hasLibVorbis ? "libvorbis" : "vorbis"
        default: return expectedProbeCodecName
        }
    }

    func validationErrors(for streams: [AudioStreamInfo], encoders: Set<String>?) -> [String] {
        var errors: [String] = []
        if streams.count > 1 && !AudioExtractContainer.supportsMultipleAudioStreams(format.fileExtension) {
            errors.append("\(format.displayName) can contain only one audio track. Select one track or choose a multi-track format such as M4A.")
        }
        let hasLibVorbis = encoders?.contains("libvorbis") == true
        let encoder = encoderName(hasLibVorbis: hasLibVorbis)
        if let encoders, !encoders.contains(encoder) {
            errors.append("The installed FFmpeg does not provide the \(encoder) encoder for \(format.displayName).")
        }
        if let explicit = sampleRate.hertz, let supported = supportedSampleRates,
           format != .opus, !supported.contains(explicit) {
            errors.append("\(format.displayName) does not support \(sampleRate.displayName). Choose a compatible sample rate.")
        }

        for stream in streams {
            let count = channels.channelCount ?? stream.channels
            let track = "Audio track #\(stream.index)"
            if let count {
                if format == .mp3 && count > 2 {
                    errors.append("\(track): MP3 supports mono or stereo. Choose a downmix.")
                }
                if format == .ogg, encoders != nil, !hasLibVorbis, count != 2 {
                    errors.append("\(track): the installed native Vorbis encoder requires stereo. Choose Stereo or install FFmpeg with libvorbis.")
                }
                if [.aac, .alac, .flac, .opus].contains(format) && count > 8 {
                    errors.append("\(track): \(format.displayName) supports at most eight channels. Choose a downmix.")
                }
            }
            if format == .mp3, bitrateMode == .cbr,
               let rate = resolvedSampleRate(sourceRate: stream.sampleRate) {
                let allowed = rate >= 32_000
                    ? [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
                    : [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
                if !allowed.contains(bitrateKbps) {
                    errors.append("\(track): \(bitrateKbps) kbps is unavailable for MP3 at \(rate) Hz.")
                }
            }
            if format == .aac, bitrateMode == .cbr, let count,
               let rate = resolvedSampleRate(sourceRate: stream.sampleRate),
               Double(bitrateKbps) * 1_000.0 > Double(rate) * Double(count) * 6.0 {
                errors.append("\(track): \(bitrateKbps) kbps exceeds the AAC encoder's limit for \(rate) Hz and \(count) channel(s).")
            }
        }
        if format == .flac && !(0...8).contains(flacCompressionLevel) {
            errors.append("FLAC compression must be between 0 and 8.")
        }
        if !fadeInSeconds.isFinite || !fadeOutSeconds.isFinite || fadeInSeconds < 0 || fadeOutSeconds < 0 {
            errors.append("Fade durations must be finite and nonnegative.")
        }
        if loudnessNormalization.enabled {
            let ln = loudnessNormalization
            if !(-40.0 ... -5.0).contains(ln.targetLUFS) ||
                !(-9.0 ... 0.0).contains(ln.truePeakDBTP) ||
                !(1.0 ... 20.0).contains(ln.loudnessRangeLU) {
                errors.append("Loudness normalization targets are outside the supported EBU R128 filter ranges.")
            }
        }
        return errors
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
            parts.append(pcmBitDepth.displayName)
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
        let inputStreams = streams.isEmpty ? [AudioStreamInfo(index: 0, codecName: "unknown")] : streams
        return inputStreams.reduce(0.0) { total, stream in
            let sourceRate = stream.sampleRate ?? 48_000
            let sr = Double(resolvedSampleRate(sourceRate: sourceRate) ?? sourceRate)
            let ch = Double(channels.channelCount ?? stream.channels ?? 2)
            let bitrate: Double
            switch format {
            case .mp3, .aac, .ogg:
                bitrate = Double(bitrateMode == .cbr ? bitrateKbps : vbrQuality.approximateKbps) * 1_000.0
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
                bitrate = Double(kbps) * 1_000.0
            case .wav, .aiff:
                bitrate = sr * ch * Double(pcmBitDepth.rawValue)
            case .flac, .alac:
                bitrate = sr * ch * Double(max(16, stream.bitDepth ?? 24)) * 0.58
            }
            return total + bitrate
        }
    }
}
