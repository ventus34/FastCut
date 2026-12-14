import CoreMedia
import Foundation
import Observation

@Observable
@MainActor
public final class AppSettings {
    public enum Keys {
        public static let customFFmpegPath = "FastCut.settings.customFFmpegPath"
        public static let customFFprobePath = "FastCut.settings.customFFprobePath"
        public static let jumpSecondsStep = "FastCut.settings.jumpSecondsStep"
        public static let snapToKeyframes = "FastCut.settings.snapToKeyframes"
        public static let singleFileTemplate = "FastCut.settings.singleFileTemplate"
        public static let segmentFileTemplate = "FastCut.settings.segmentFileTemplate"
        public static let defaultOutputDirectoryPath = "FastCut.settings.defaultOutputDirectoryPath"
        public static let revealInFinderAfterExport = "FastCut.settings.revealInFinderAfterExport"
        public static let autoRemuxPreviewForMKV = "FastCut.settings.autoRemuxPreviewForMKV"
        public static let nonNativePlaybackPreference = "FastCut.settings.nonNativePlaybackPreference"
        public static let showWaveform = "FastCut.settings.showWaveform"
        public static let diskCacheLimitMB = "FastCut.settings.diskCacheLimitMB"
    }

    private let userDefaults: UserDefaults
    private let diskCache: MediaDiskCache?

    public var customFFmpegPath: String {
        didSet { userDefaults.set(customFFmpegPath, forKey: Keys.customFFmpegPath) }
    }
    public var customFFprobePath: String {
        didSet { userDefaults.set(customFFprobePath, forKey: Keys.customFFprobePath) }
    }
    public var jumpSecondsStep: Double {
        didSet { userDefaults.set(jumpSecondsStep, forKey: Keys.jumpSecondsStep) }
    }
    public var snapToKeyframes: Bool {
        didSet { userDefaults.set(snapToKeyframes, forKey: Keys.snapToKeyframes) }
    }
    public var singleFileTemplate: String {
        didSet { userDefaults.set(singleFileTemplate, forKey: Keys.singleFileTemplate) }
    }
    public var segmentFileTemplate: String {
        didSet { userDefaults.set(segmentFileTemplate, forKey: Keys.segmentFileTemplate) }
    }
    public var defaultOutputDirectoryPath: String {
        didSet { userDefaults.set(defaultOutputDirectoryPath, forKey: Keys.defaultOutputDirectoryPath) }
    }
    public var revealInFinderAfterExport: Bool {
        didSet { userDefaults.set(revealInFinderAfterExport, forKey: Keys.revealInFinderAfterExport) }
    }
    public var autoRemuxPreviewForMKV: Bool {
        didSet { userDefaults.set(autoRemuxPreviewForMKV, forKey: Keys.autoRemuxPreviewForMKV) }
    }
    public var nonNativePlaybackPreference: NonNativePlaybackPreference {
        didSet {
            userDefaults.set(nonNativePlaybackPreference.rawValue, forKey: Keys.nonNativePlaybackPreference)
            let remuxFlag = (nonNativePlaybackPreference == .temporaryMOVRemux)
            if autoRemuxPreviewForMKV != remuxFlag {
                autoRemuxPreviewForMKV = remuxFlag
            }
        }
    }
    public var showWaveform: Bool {
        didSet { userDefaults.set(showWaveform, forKey: Keys.showWaveform) }
    }
    public var diskCacheLimitMB: Int {
        didSet {
            let clamped = max(16, min(4096, diskCacheLimitMB))
            if clamped != diskCacheLimitMB {
                diskCacheLimitMB = clamped
                return
            }
            userDefaults.set(clamped, forKey: Keys.diskCacheLimitMB)
            let bytes = Int64(clamped) * 1024 * 1024
            if let diskCache {
                Task {
                    await diskCache.setMaxBytes(bytes)
                }
            }
        }
    }

    public init(userDefaults: UserDefaults = .standard, diskCache: MediaDiskCache? = .shared) {
        self.userDefaults = userDefaults
        self.diskCache = diskCache
        self.customFFmpegPath = userDefaults.string(forKey: Keys.customFFmpegPath) ?? ""
        self.customFFprobePath = userDefaults.string(forKey: Keys.customFFprobePath) ?? ""
        let step = userDefaults.double(forKey: Keys.jumpSecondsStep)
        self.jumpSecondsStep = step > 0 ? step : 5.0
        self.snapToKeyframes = userDefaults.object(forKey: Keys.snapToKeyframes) as? Bool ?? false
        let singleTmpl = userDefaults.string(forKey: Keys.singleFileTemplate)
        self.singleFileTemplate = (singleTmpl?.isEmpty == false) ? singleTmpl! : "{name}_cut"
        let segTmpl = userDefaults.string(forKey: Keys.segmentFileTemplate)
        self.segmentFileTemplate = (segTmpl?.isEmpty == false) ? segTmpl! : "{name}_part{index}"
        self.defaultOutputDirectoryPath = userDefaults.string(forKey: Keys.defaultOutputDirectoryPath) ?? ""
        self.revealInFinderAfterExport = userDefaults.object(forKey: Keys.revealInFinderAfterExport) as? Bool ?? false
        let resolvedPref: NonNativePlaybackPreference
        if let rawPref = userDefaults.string(forKey: Keys.nonNativePlaybackPreference),
           let pref = NonNativePlaybackPreference(rawValue: rawPref) {
            resolvedPref = pref
        } else {
            resolvedPref = .continuousEngine
        }
        self.nonNativePlaybackPreference = resolvedPref
        self.autoRemuxPreviewForMKV = userDefaults.object(forKey: Keys.autoRemuxPreviewForMKV) as? Bool
            ?? (resolvedPref == .temporaryMOVRemux)
        self.showWaveform = userDefaults.object(forKey: Keys.showWaveform) as? Bool ?? true
        let cachedMB = userDefaults.integer(forKey: Keys.diskCacheLimitMB)
        let resolvedMB = cachedMB > 0 ? max(16, min(4096, cachedMB)) : 256
        self.diskCacheLimitMB = resolvedMB
        let bytes = Int64(resolvedMB) * 1024 * 1024
        if let diskCache {
            Task {
                await diskCache.setMaxBytes(bytes)
            }
        }
    }

    public func resetToDefaults() {
        customFFmpegPath = ""
        customFFprobePath = ""
        jumpSecondsStep = 5.0
        snapToKeyframes = false
        singleFileTemplate = "{name}_cut"
        segmentFileTemplate = "{name}_part{index}"
        defaultOutputDirectoryPath = ""
        revealInFinderAfterExport = false
        nonNativePlaybackPreference = .continuousEngine
        autoRemuxPreviewForMKV = false
        showWaveform = true
        diskCacheLimitMB = 256
    }

    public var defaultOutputDirectoryURL: URL? {
        let trimmed = defaultOutputDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: trimmed, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
    }

    public nonisolated static func renderFilename(
        template: String,
        sourceStem: String,
        index: Int?,
        label: String?,
        start: CMTime?,
        end: CMTime?,
        ext: String
    ) -> String {
        let sanitizedLabel = sanitizeComponent(label ?? "")
        let trimmedTemplate = template.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTemplate = trimmedTemplate.isEmpty
            ? (index != nil ? "{name}_part{index}" : "{name}_cut")
            : trimmedTemplate

        var rendered = effectiveTemplate
        rendered = rendered.replacingOccurrences(of: "{name}", with: sourceStem)
        if let index {
            rendered = rendered.replacingOccurrences(of: "{index}", with: String(format: "%02d", index))
            rendered = rendered.replacingOccurrences(of: "{num}", with: "\(index)")
        } else {
            rendered = rendered.replacingOccurrences(of: "{index}", with: "")
            rendered = rendered.replacingOccurrences(of: "{num}", with: "")
        }

        if effectiveTemplate.contains("{label}") {
            rendered = rendered.replacingOccurrences(of: "{label}", with: sanitizedLabel)
        } else if !sanitizedLabel.isEmpty {
            rendered += "_\(sanitizedLabel)"
        }

        if let start {
            let startTag = formatCompactTime(start)
            rendered = rendered.replacingOccurrences(of: "{start}", with: startTag)
        } else {
            rendered = rendered.replacingOccurrences(of: "{start}", with: "")
        }
        if let end {
            let endTag = formatCompactTime(end)
            rendered = rendered.replacingOccurrences(of: "{end}", with: endTag)
        } else {
            rendered = rendered.replacingOccurrences(of: "{end}", with: "")
        }

        var cleaned = sanitizeComponent(rendered)
        cleaned = cleaned.replacingOccurrences(of: "__+", with: "_", options: .regularExpression)
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "_-. "))
        if cleaned.isEmpty {
            if let index {
                cleaned = String(format: "%@_part%02d", sourceStem, index)
            } else {
                cleaned = "\(sourceStem)_cut"
            }
        }
        if ext.isEmpty {
            return cleaned
        }
        return "\(cleaned).\(ext)"
    }

    private nonisolated static func formatCompactTime(_ time: CMTime) -> String {
        guard time.isValidNumeric else { return "00m00s" }
        let totalSec = max(0, Int(time.seconds.rounded()))
        let h = totalSec / 3600
        let m = (totalSec % 3600) / 60
        let s = totalSec % 60
        if h > 0 {
            return String(format: "%02dh%02dm%02ds", h, m, s)
        }
        return String(format: "%02dm%02ds", m, s)
    }

    private nonisolated static func sanitizeComponent(_ input: String) -> String {
        let replaced = input
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\0", with: "")
        let collapsed = replaced.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
