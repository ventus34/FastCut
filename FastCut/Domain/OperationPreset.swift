import Foundation
import Observation

public enum MissingLanguagePolicy: String, CaseIterable, Identifiable, Codable, Sendable {
    case blockExport
    case warnAndSkipAudio
    case warnAndKeepFirst

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .blockExport: return "Block if missing"
        case .warnAndSkipAudio: return "Warn & omit audio"
        case .warnAndKeepFirst: return "Warn & keep first track"
        }
    }
}

public enum SubtitleSelectionRule: String, CaseIterable, Identifiable, Codable, Sendable {
    case copyCompatible
    case omitAll

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .copyCompatible: return "Copy compatible subtitles"
        case .omitAll: return "Omit all subtitles"
        }
    }
}

public enum AudioTrackSelectionRule: Codable, Equatable, Sendable {
    case all
    case first
    case none
    case languages([String])

    private enum CodingKeys: String, CodingKey {
        case kind
        case languages
    }

    private enum Kind: String, Codable {
        case all
        case first
        case none
        case languages
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(Kind.self, forKey: .kind)
        switch kind {
        case .all:
            self = .all
        case .first:
            self = .first
        case .none:
            self = .none
        case .languages:
            self = .languages(try c.decode([String].self, forKey: .languages))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .all:
            try c.encode(Kind.all, forKey: .kind)
        case .first:
            try c.encode(Kind.first, forKey: .kind)
        case .none:
            try c.encode(Kind.none, forKey: .kind)
        case .languages(let langs):
            try c.encode(Kind.languages, forKey: .kind)
            try c.encode(langs, forKey: .languages)
        }
    }

    public var displaySummary: String {
        switch self {
        case .all:
            return "All audio tracks"
        case .first:
            return "First audio track"
        case .none:
            return "No audio (mute)"
        case .languages(let langs):
            let cleaned = langs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return cleaned.isEmpty ? "All audio tracks" : "Languages: \(cleaned.joined(separator: ", "))"
        }
    }

    public func resolve(
        in mediaInfo: MediaInfo,
        missingPolicy: MissingLanguagePolicy = .blockExport
    ) -> AudioTrackResolution {
        let streams = mediaInfo.audioStreams
        switch self {
        case .all:
            return AudioTrackResolution(
                selectedIndices: Set(streams.map(\.index)),
                matchedLanguages: [],
                missingLanguages: [],
                warningMessage: nil,
                isBlocking: false
            )
        case .first:
            if let first = streams.first {
                return AudioTrackResolution(
                    selectedIndices: [first.index],
                    matchedLanguages: [],
                    missingLanguages: [],
                    warningMessage: nil,
                    isBlocking: false
                )
            }
            return AudioTrackResolution(
                selectedIndices: [],
                matchedLanguages: [],
                missingLanguages: [],
                warningMessage: "Source file has no audio streams.",
                isBlocking: false
            )
        case .none:
            return AudioTrackResolution(
                selectedIndices: [],
                matchedLanguages: [],
                missingLanguages: [],
                warningMessage: nil,
                isBlocking: false
            )
        case .languages(let rawLanguages):
            let requested = rawLanguages
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !requested.isEmpty else {
                return AudioTrackSelectionRule.all.resolve(in: mediaInfo, missingPolicy: missingPolicy)
            }

            if streams.isEmpty {
                let msg = "No audio streams present to match requested language(s): \(requested.joined(separator: ", "))."
                return AudioTrackResolution(
                    selectedIndices: [],
                    matchedLanguages: [],
                    missingLanguages: requested,
                    warningMessage: msg,
                    isBlocking: missingPolicy == .blockExport
                )
            }

            var selected = Set<Int>()
            var matched: [String] = []
            var missing: [String] = []

            for req in requested {
                let normalizedReq = Self.normalizeLanguageCode(req)
                let matchingStreams = streams.filter { stream in
                    if let lang = stream.language, Self.normalizeLanguageCode(lang) == normalizedReq {
                        return true
                    }
                    if let title = stream.title, Self.normalizeLanguageCode(title) == normalizedReq {
                        return true
                    }
                    return false
                }
                if matchingStreams.isEmpty {
                    missing.append(req)
                } else {
                    matched.append(req)
                    for s in matchingStreams {
                        selected.insert(s.index)
                    }
                }
            }

            if missing.isEmpty {
                return AudioTrackResolution(
                    selectedIndices: selected,
                    matchedLanguages: matched,
                    missingLanguages: [],
                    warningMessage: nil,
                    isBlocking: false
                )
            }

            let missingText = missing.joined(separator: ", ")
            let availableDesc = streams.map { stream in
                let lang = stream.language ?? "und"
                return "#\(stream.index) (\(lang))"
            }.joined(separator: ", ")

            if !selected.isEmpty {
                let msg = "Requested audio language(s) [\(missingText)] not found (available: \(availableDesc)); keeping matched track(s)."
                return AudioTrackResolution(
                    selectedIndices: selected,
                    matchedLanguages: matched,
                    missingLanguages: missing,
                    warningMessage: msg,
                    isBlocking: missingPolicy == .blockExport && matched.isEmpty
                )
            }

            switch missingPolicy {
            case .blockExport:
                return AudioTrackResolution(
                    selectedIndices: [],
                    matchedLanguages: [],
                    missingLanguages: missing,
                    warningMessage: "No matching audio track for language(s) [\(missingText)] (available: \(availableDesc)).",
                    isBlocking: true
                )
            case .warnAndSkipAudio:
                return AudioTrackResolution(
                    selectedIndices: [],
                    matchedLanguages: [],
                    missingLanguages: missing,
                    warningMessage: "Missing audio language(s) [\(missingText)] (available: \(availableDesc)); exporting without audio.",
                    isBlocking: false
                )
            case .warnAndKeepFirst:
                let fallback = streams.first.map { Set([$0.index]) } ?? []
                return AudioTrackResolution(
                    selectedIndices: fallback,
                    matchedLanguages: [],
                    missingLanguages: missing,
                    warningMessage: "Missing audio language(s) [\(missingText)] (available: \(availableDesc)); falling back to first audio track.",
                    isBlocking: false
                )
            }
        }
    }

    public static func normalizeLanguageCode(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        let base = cleaned.split(separator: "-").first.map(String.init) ?? cleaned
        return languageAliases[base] ?? base
    }

    private static let languageAliases: [String: String] = [
        "en": "eng", "eng": "eng", "english": "eng",
        "pl": "pol", "pol": "pol", "polish": "pol", "polski": "pol",
        "de": "deu", "deu": "deu", "ger": "deu", "german": "deu", "deutsch": "deu",
        "fr": "fra", "fra": "fra", "fre": "fra", "french": "fra",
        "es": "spa", "spa": "spa", "spanish": "spa",
        "it": "ita", "ita": "ita", "italian": "ita",
        "pt": "por", "por": "por", "portuguese": "por",
        "ru": "rus", "rus": "rus", "russian": "rus",
        "uk": "ukr", "ukr": "ukr", "ukrainian": "ukr",
        "ja": "jpn", "jpn": "jpn", "japanese": "jpn",
        "zh": "zho", "zho": "zho", "chi": "zho", "chinese": "zho",
        "ko": "kor", "kor": "kor", "korean": "kor",
        "nl": "nld", "nld": "nld", "dut": "nld", "dutch": "nld",
        "sv": "swe", "swe": "swe", "swedish": "swe",
        "no": "nor", "nor": "nor", "nob": "nor", "nno": "nor", "norwegian": "nor",
        "da": "dan", "dan": "dan", "danish": "dan",
        "fi": "fin", "fin": "fin", "finnish": "fin",
        "cs": "ces", "ces": "ces", "cze": "ces", "czech": "ces",
        "tr": "tur", "tur": "tur", "turkish": "tur",
        "ar": "ara", "ara": "ara", "arabic": "ara",
        "hi": "hin", "hin": "hin", "hindi": "hin"
    ]
}

public struct AudioTrackResolution: Equatable, Sendable {
    public let selectedIndices: Set<Int>
    public let matchedLanguages: [String]
    public let missingLanguages: [String]
    public let warningMessage: String?
    public let isBlocking: Bool

    public init(
        selectedIndices: Set<Int>,
        matchedLanguages: [String],
        missingLanguages: [String],
        warningMessage: String?,
        isBlocking: Bool
    ) {
        self.selectedIndices = selectedIndices
        self.matchedLanguages = matchedLanguages
        self.missingLanguages = missingLanguages
        self.warningMessage = warningMessage
        self.isBlocking = isBlocking
    }
}

public struct OperationPreset: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var operation: ExportOperation
    public var mode: ExportMode
    public var outputContainer: OutputContainer?
    public var audioRule: AudioTrackSelectionRule
    public var missingLanguagePolicy: MissingLanguagePolicy
    public var subtitleRule: SubtitleSelectionRule
    public var stripMetadata: Bool
    public var rotationDeltaDegrees: Int
    public var outputDirectoryPath: String
    public var filenameTemplate: String
    public var trimStartSeconds: Double
    public var trimEndSeconds: Double
    public var splitChunkSeconds: Double?
    public var removeEdgeBlackFrames: Bool
    public var audioConversion: AudioConversionSettings?

    public init(
        id: UUID = UUID(),
        name: String,
        operation: ExportOperation = .singleFile,
        mode: ExportMode = .streamCopy,
        outputContainer: OutputContainer? = nil,
        audioRule: AudioTrackSelectionRule = .all,
        missingLanguagePolicy: MissingLanguagePolicy = .blockExport,
        subtitleRule: SubtitleSelectionRule = .copyCompatible,
        stripMetadata: Bool = false,
        rotationDeltaDegrees: Int = 0,
        outputDirectoryPath: String = "",
        filenameTemplate: String = "{name}_cut",
        trimStartSeconds: Double = 0,
        trimEndSeconds: Double = 0,
        splitChunkSeconds: Double? = nil,
        removeEdgeBlackFrames: Bool = false,
        audioConversion: AudioConversionSettings? = nil
    ) {
        self.id = id
        self.name = name
        self.operation = operation
        self.mode = mode
        self.outputContainer = outputContainer
        self.audioRule = audioRule
        self.missingLanguagePolicy = missingLanguagePolicy
        self.subtitleRule = subtitleRule
        self.stripMetadata = stripMetadata
        self.rotationDeltaDegrees = EditSession.normalizeRotation(rotationDeltaDegrees)
        self.outputDirectoryPath = outputDirectoryPath
        self.filenameTemplate = filenameTemplate
        self.trimStartSeconds = max(0, trimStartSeconds)
        self.trimEndSeconds = max(0, trimEndSeconds)
        self.splitChunkSeconds = splitChunkSeconds
        self.removeEdgeBlackFrames = removeEdgeBlackFrames
        self.audioConversion = audioConversion
    }

    public var outputDirectoryURL: URL? {
        let trimmed = outputDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
    }

    public static var builtInDefaults: [OperationPreset] {
        [
            OperationPreset(
                name: "Clean Remux (MP4, Strip Metadata)",
                operation: .remuxOnly,
                mode: .streamCopy,
                outputContainer: .mp4,
                audioRule: .all,
                missingLanguagePolicy: .warnAndKeepFirst,
                subtitleRule: .copyCompatible,
                stripMetadata: true,
                filenameTemplate: "{name}_clean"
            ),
            OperationPreset(
                name: "Extract Audio Only",
                operation: .extractAudio,
                mode: .streamCopy,
                outputContainer: nil,
                audioRule: .first,
                missingLanguagePolicy: .blockExport,
                subtitleRule: .omitAll,
                stripMetadata: false,
                filenameTemplate: "{name}_audio"
            ),
            OperationPreset(
                name: "English Audio + MKV Stream Copy",
                operation: .singleFile,
                mode: .streamCopy,
                outputContainer: .mkv,
                audioRule: .languages(["eng"]),
                missingLanguagePolicy: .blockExport,
                subtitleRule: .copyCompatible,
                stripMetadata: false,
                filenameTemplate: "{name}_eng"
            ),
            OperationPreset(
                name: "Split into 60s Parts",
                operation: .separateSegments,
                mode: .streamCopy,
                outputContainer: nil,
                audioRule: .all,
                missingLanguagePolicy: .warnAndKeepFirst,
                subtitleRule: .copyCompatible,
                stripMetadata: false,
                filenameTemplate: "{name}_part{index}",
                splitChunkSeconds: 60
            )
        ]
    }
}

public struct PresetApplicationOutcome: Equatable, Sendable {
    public let preset: OperationPreset
    public let audioResolution: AudioTrackResolution
    public let warnings: [String]
    public let blockingReason: String?

    public var hasWarnings: Bool { !warnings.isEmpty }
    public var canRun: Bool { blockingReason == nil }
}

@Observable
@MainActor
public final class PresetStore {
    public nonisolated static var defaultStorageURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("FastCut", isDirectory: true)
            .appendingPathComponent("presets.json")
    }

    public private(set) var presets: [OperationPreset] = []
    private let storageURL: URL?

    public init(storageURL: URL? = PresetStore.defaultStorageURL, seedDefaultsIfEmpty: Bool = true) {
        self.storageURL = storageURL
        load(seedDefaultsIfEmpty: seedDefaultsIfEmpty)
    }

    @discardableResult
    public func create(_ preset: OperationPreset) -> OperationPreset {
        var resolved = preset
        let trimmed = resolved.name.trimmingCharacters(in: .whitespacesAndNewlines)
        resolved.name = trimmed.isEmpty ? "Untitled Preset" : trimmed
        presets.append(resolved)
        save()
        return resolved
    }

    public func update(_ preset: OperationPreset) {
        guard let idx = presets.firstIndex(where: { $0.id == preset.id }) else { return }
        var resolved = preset
        let trimmed = resolved.name.trimmingCharacters(in: .whitespacesAndNewlines)
        resolved.name = trimmed.isEmpty ? presets[idx].name : trimmed
        presets[idx] = resolved
        save()
    }

    public func rename(id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = presets.firstIndex(where: { $0.id == id }) else { return }
        presets[idx].name = trimmed
        save()
    }

    @discardableResult
    public func duplicate(id: UUID) -> OperationPreset? {
        guard let existing = presets.first(where: { $0.id == id }) else { return nil }
        let copy = OperationPreset(
            id: UUID(),
            name: "\(existing.name) Copy",
            operation: existing.operation,
            mode: existing.mode,
            outputContainer: existing.outputContainer,
            audioRule: existing.audioRule,
            missingLanguagePolicy: existing.missingLanguagePolicy,
            subtitleRule: existing.subtitleRule,
            stripMetadata: existing.stripMetadata,
            rotationDeltaDegrees: existing.rotationDeltaDegrees,
            outputDirectoryPath: existing.outputDirectoryPath,
            filenameTemplate: existing.filenameTemplate,
            trimStartSeconds: existing.trimStartSeconds,
            trimEndSeconds: existing.trimEndSeconds,
            splitChunkSeconds: existing.splitChunkSeconds,
            removeEdgeBlackFrames: existing.removeEdgeBlackFrames,
            audioConversion: existing.audioConversion
        )
        presets.append(copy)
        save()
        return copy
    }

    public func delete(id: UUID) {
        presets.removeAll { $0.id == id }
        save()
    }

    private func load(seedDefaultsIfEmpty: Bool) {
        if let storageURL,
           FileManager.default.fileExists(atPath: storageURL.path),
           let data = try? Data(contentsOf: storageURL) {
            let decoder = JSONDecoder()
            if let loaded = try? decoder.decode([OperationPreset].self, from: data) {
                presets = loaded
                return
            }
        }
        if seedDefaultsIfEmpty {
            presets = OperationPreset.builtInDefaults
            save()
        }
    }

    private func save() {
        guard let storageURL else { return }
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(presets) else { return }
        try? data.write(to: storageURL, options: .atomic)
    }
}
