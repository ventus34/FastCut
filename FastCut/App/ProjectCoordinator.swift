import AppKit
import CoreMedia
import Foundation
import Observation
import UniformTypeIdentifiers

@Observable
@MainActor
public final class ProjectCoordinator {
    public struct LoadedProjectOutcome {
        public let sourceURL: URL
        public let restoredSession: EditSession
        public let playheadTime: CMTime
        public let activeAudioStreamIndex: Int?
        public let operation: ExportOperation
        public let mode: ExportMode
        public let outputContainer: OutputContainer?
        public let segmentFilenameTemplateOverride: String?
        public let audioConversion: AudioConversionSettings?
        public let projectURL: URL
        public let createdAt: Date
        public let warningBanner: String?
        public let toastMessage: String
        public let loadedCompilation: LoadedCompilationOutcome?

        public init(
            sourceURL: URL,
            restoredSession: EditSession,
            playheadTime: CMTime,
            activeAudioStreamIndex: Int?,
            operation: ExportOperation,
            mode: ExportMode,
            outputContainer: OutputContainer?,
            segmentFilenameTemplateOverride: String?,
            audioConversion: AudioConversionSettings?,
            projectURL: URL,
            createdAt: Date,
            warningBanner: String?,
            toastMessage: String,
            loadedCompilation: LoadedCompilationOutcome? = nil
        ) {
            self.sourceURL = sourceURL
            self.restoredSession = restoredSession
            self.playheadTime = playheadTime
            self.activeAudioStreamIndex = activeAudioStreamIndex
            self.operation = operation
            self.mode = mode
            self.outputContainer = outputContainer
            self.segmentFilenameTemplateOverride = segmentFilenameTemplateOverride
            self.audioConversion = audioConversion
            self.projectURL = projectURL
            self.createdAt = createdAt
            self.warningBanner = warningBanner
            self.toastMessage = toastMessage
            self.loadedCompilation = loadedCompilation
        }
    }

    public struct LoadedCompilationOutcome {
        public let clips: [CompilationClip]
        public let activeClipIndex: Int
        public let folderURL: URL?
        public let sortMode: CompilationSortMode
        public let exportMode: CompilationExportMode
        public let chapterMode: CompilationChapterMode
        public let outputContainer: OutputContainer
        public let normalization: CompilationNormalizationSettings
    }

    public private(set) var currentProjectURL: URL?
    public private(set) var currentProjectCreatedAt: Date?
    public var warningBanner: String?
    public private(set) var lastCutListImportNotice: String?

    private let snapshotExporter: SnapshotExporter

    public init(snapshotExporter: SnapshotExporter = SnapshotExporter()) {
        self.snapshotExporter = snapshotExporter
    }

    public func reset(
        projectURL: URL? = nil,
        createdAt: Date? = nil,
        warningBanner: String? = nil
    ) {
        self.currentProjectURL = projectURL
        self.currentProjectCreatedAt = createdAt
        self.warningBanner = warningBanner
        self.lastCutListImportNotice = nil
    }

    public func saveProject(
        session: EditSession,
        playheadTime: CMTime,
        activeAudioStreamIndex: Int?,
        exportOperation: ExportOperation,
        exportMode: ExportMode,
        outputContainer: OutputContainer,
        segmentFilenameTemplateOverride: String?,
        audioConversion: AudioConversionSettings? = nil,
        to url: URL
    ) throws -> URL {
        let standardized = url.standardizedFileURL
        let preservedCreatedAt = (currentProjectURL?.standardizedFileURL == standardized ? currentProjectCreatedAt : nil) ?? Date()
        let project = FastCutProject.from(
            session: session,
            playheadTime: playheadTime,
            activeAudioStreamIndex: activeAudioStreamIndex,
            exportOperation: exportOperation,
            exportMode: exportMode,
            outputContainer: outputContainer,
            segmentFilenameTemplateOverride: segmentFilenameTemplateOverride,
            audioConversion: audioConversion,
            projectURL: standardized,
            createdAt: preservedCreatedAt
        )
        try FastCutProjectCodec.save(project, to: standardized)
        currentProjectURL = standardized
        currentProjectCreatedAt = preservedCreatedAt
        return standardized
    }

    public func saveCompilationProject(
        clips: [CompilationClip],
        activeClipID: UUID?,
        sourceFolderURL: URL?,
        sortMode: CompilationSortMode,
        exportMode: CompilationExportMode,
        chapterMode: CompilationChapterMode,
        outputContainer: OutputContainer,
        normalization: CompilationNormalizationSettings,
        to url: URL
    ) throws -> URL {
        let standardized = url.standardizedFileURL
        let preservedCreatedAt = (currentProjectURL?.standardizedFileURL == standardized ? currentProjectCreatedAt : nil) ?? Date()
        let project = FastCutProject.fromCompilation(
            clips: clips,
            activeClipID: activeClipID,
            sourceFolderURL: sourceFolderURL,
            sortMode: sortMode,
            exportMode: exportMode,
            chapterMode: chapterMode,
            outputContainer: outputContainer,
            normalization: normalization,
            projectURL: standardized,
            createdAt: preservedCreatedAt
        )
        try FastCutProjectCodec.save(project, to: standardized)
        currentProjectURL = standardized
        currentProjectCreatedAt = preservedCreatedAt
        return standardized
    }

    public func pickSaveCompilationProjectURL(folderURL: URL?, firstClipURL: URL?) -> URL? {
        let stem = currentProjectURL?.deletingPathExtension().lastPathComponent
            ?? folderURL?.lastPathComponent
            ?? firstClipURL?.deletingPathExtension().lastPathComponent
            ?? "compilation"
        let panel = NSSavePanel()
        panel.directoryURL = currentProjectURL?.deletingLastPathComponent()
            ?? folderURL
            ?? firstClipURL?.deletingLastPathComponent()
        panel.nameFieldStringValue = "\(stem).fastcut"
        if let ut = UTType(filenameExtension: "fastcut") {
            panel.allowedContentTypes = [ut]
        }
        panel.canCreateDirectories = true
        panel.prompt = "Save Project"
        panel.message = "Save FastCut compilation project (.fastcut)"
        guard panel.runModal() == .OK, let destURL = panel.url else { return nil }
        return destURL.pathExtension.lowercased() == "fastcut"
            ? destURL
            : destURL.appendingPathExtension("fastcut")
    }

    public func pickSaveProjectURL(session: EditSession) -> URL? {
        let stem = currentProjectURL?.deletingPathExtension().lastPathComponent
            ?? session.sourceURL.deletingPathExtension().lastPathComponent
        let panel = NSSavePanel()
        panel.directoryURL = currentProjectURL?.deletingLastPathComponent()
            ?? session.sourceURL.deletingLastPathComponent()
        panel.nameFieldStringValue = "\(stem).fastcut"
        if let ut = UTType(filenameExtension: "fastcut") {
            panel.allowedContentTypes = [ut]
        }
        panel.canCreateDirectories = true
        panel.prompt = "Save Project"
        panel.message = "Save FastCut project (.fastcut) independently of recent sessions"
        guard panel.runModal() == .OK, let destURL = panel.url else { return nil }
        return destURL.pathExtension.lowercased() == "fastcut"
            ? destURL
            : destURL.appendingPathExtension("fastcut")
    }

    public func pickOpenProjectURL() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.json]
        if let ut = UTType(filenameExtension: "fastcut") {
            types.insert(ut, at: 0)
        }
        panel.allowedContentTypes = types
        panel.message = "Select a .fastcut project file"
        panel.prompt = "Open Project"
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    public func loadProject(
        url: URL,
        supportedVideoExtensions: [String],
        relinkSource: ((String) -> URL?)? = nil,
        relinkExternalAudio: ((String) -> URL?)? = nil,
        relinkExternalSubtitle: ((String) -> URL?)? = nil,
        onErrorToast: (String) -> Void
    ) -> LoadedProjectOutcome? {
        let standardizedProjectURL = url.standardizedFileURL
        let project: FastCutProject
        do {
            project = try FastCutProjectCodec.load(from: standardizedProjectURL)
        } catch {
            onErrorToast(error.localizedDescription)
            return nil
        }

        if let compDTO = project.compilation, !compDTO.clips.isEmpty {
            var warnings: [String] = []
            var restoredClips: [CompilationClip] = []
            for clipDTO in compDTO.clips {
                let resolvedClipURL: URL
                var isMissing = false
                var offlineRef: ProjectFileReference? = nil
                switch clipDTO.source.resolve(relativeTo: standardizedProjectURL) {
                case .available(let found):
                    resolvedClipURL = found
                case .modified(let found):
                    resolvedClipURL = found
                    warnings.append("“\(found.lastPathComponent)” changed since project save.")
                case .missing(let expectedName, let originalPath):
                    if let relinked = relinkSource?(expectedName) {
                        resolvedClipURL = relinked.standardizedFileURL
                        warnings.append("Relinked “\(expectedName)”.")
                    } else {
                        // Preserve offline clip and all its edits instead of silently dropping it on next save.
                        resolvedClipURL = URL(fileURLWithPath: originalPath).standardizedFileURL
                        isMissing = true
                        offlineRef = clipDTO.source
                        warnings.append("“\(expectedName)” is offline — locate or exclude it before exporting.")
                    }
                }

                var resolvedExtAudio: URL? = nil
                var offlineExtAudio: ProjectFileReference?
                if let extAudioRef = clipDTO.externalAudio {
                    switch extAudioRef.resolve(relativeTo: standardizedProjectURL) {
                    case .available(let found):
                        resolvedExtAudio = found
                    case .modified(let found):
                        resolvedExtAudio = found
                        warnings.append("External audio “\(found.lastPathComponent)” changed since project save.")
                    case .missing(let expectedName, let originalPath):
                        if let relinked = relinkExternalAudio?(expectedName) {
                            resolvedExtAudio = relinked.standardizedFileURL
                        } else {
                            resolvedExtAudio = URL(fileURLWithPath: originalPath).standardizedFileURL
                            offlineExtAudio = extAudioRef
                            warnings.append("External audio “\(expectedName)” for “\(resolvedClipURL.lastPathComponent)” is offline — locate or remove it.")
                        }
                    }
                }

                var resolvedExtSub: URL? = nil
                var offlineExtSub: ProjectFileReference?
                if let extSubRef = clipDTO.externalSubtitle {
                    switch extSubRef.resolve(relativeTo: standardizedProjectURL) {
                    case .available(let found):
                        resolvedExtSub = found
                    case .modified(let found):
                        resolvedExtSub = found
                        warnings.append("External subtitle “\(found.lastPathComponent)” changed since project save.")
                    case .missing(let expectedName, let originalPath):
                        if let relinked = relinkExternalSubtitle?(expectedName) {
                            resolvedExtSub = relinked.standardizedFileURL
                        } else {
                            resolvedExtSub = URL(fileURLWithPath: originalPath).standardizedFileURL
                            offlineExtSub = extSubRef
                            warnings.append("External subtitles “\(expectedName)” for “\(resolvedClipURL.lastPathComponent)” are offline — locate or remove them.")
                        }
                    }
                }

                restoredClips.append(FastCutProject.restoreCompilationClip(
                    from: clipDTO,
                    resolvedURL: resolvedClipURL,
                    resolvedExternalAudioURL: resolvedExtAudio,
                    resolvedExternalSubtitleURL: resolvedExtSub,
                    isMissing: isMissing,
                    offlineSourceReference: offlineRef,
                    offlineExternalAudioReference: offlineExtAudio,
                    offlineExternalSubtitleReference: offlineExtSub
                ))
            }
            guard !restoredClips.isEmpty else {
                onErrorToast("No clips found in this compilation project.")
                return nil
            }
            let savedActiveIdx = min(max(0, compDTO.activeClipIndex), restoredClips.count - 1)
            let clampedActiveIdx = restoredClips[savedActiveIdx].isMissing
                ? (restoredClips.firstIndex(where: { !$0.isMissing }) ?? savedActiveIdx)
                : savedActiveIdx
            let activeClip = restoredClips[clampedActiveIdx]
            let resolvedFolder: URL? = compDTO.folderReference.flatMap { ref in
                switch ref.resolve(relativeTo: standardizedProjectURL) {
                case .available(let u), .modified(let u): return u
                case .missing: return nil
                }
            }
            let banner = warnings.isEmpty ? nil : warnings.joined(separator: " ")
            let compOutcome = LoadedCompilationOutcome(
                clips: restoredClips,
                activeClipIndex: clampedActiveIdx,
                folderURL: resolvedFolder,
                sortMode: compDTO.resolvedSortMode,
                exportMode: compDTO.resolvedExportMode,
                chapterMode: compDTO.resolvedChapterMode,
                outputContainer: compDTO.resolvedContainer,
                normalization: compDTO.normalization
            )
            let fallbackSession = activeClip.session ?? EditSession(sourceURL: activeClip.url, duration: .zero)
            return LoadedProjectOutcome(
                sourceURL: activeClip.url,
                restoredSession: fallbackSession,
                playheadTime: activeClip.playheadTime,
                activeAudioStreamIndex: nil,
                operation: .singleFile,
                mode: .streamCopy,
                outputContainer: compDTO.resolvedContainer,
                segmentFilenameTemplateOverride: nil,
                audioConversion: nil,
                projectURL: standardizedProjectURL,
                createdAt: project.createdAt,
                warningBanner: banner,
                toastMessage: warnings.isEmpty
                    ? "Opened compilation: \(standardizedProjectURL.lastPathComponent) (\(restoredClips.count) clips)"
                    : "Opened compilation with warnings",
                loadedCompilation: compOutcome
            )
        }

        var warnings: [String] = []
        let resolvedSourceURL: URL
        switch project.source.resolve(relativeTo: standardizedProjectURL) {
        case .available(let found):
            resolvedSourceURL = found
        case .modified(let found):
            resolvedSourceURL = found
            warnings.append("Source video “\(found.lastPathComponent)” changed since this project was saved — verify cut points.")
        case .missing(let expectedName, _):
            let relinked: URL?
            if let relinkSource {
                relinked = relinkSource(expectedName)
            } else {
                relinked = promptRelinkFile(
                    title: "Locate Missing Source Video",
                    message: "FastCut could not find “\(expectedName)”. Locate the moved source video to open this project.",
                    extensions: supportedVideoExtensions
                )
            }
            if let relinked {
                resolvedSourceURL = relinked.standardizedFileURL
                warnings.append("Relinked source video to “\(relinked.lastPathComponent)”.")
            } else {
                onErrorToast("Cancelled opening project: missing source “\(expectedName)”")
                return nil
            }
        }

        var resolvedExtAudio: URL? = nil
        if let extAudioRef = project.externalAudio {
            switch extAudioRef.resolve(relativeTo: standardizedProjectURL) {
            case .available(let found):
                resolvedExtAudio = found
            case .modified(let found):
                resolvedExtAudio = found
                warnings.append("External audio “\(found.lastPathComponent)” changed since project save.")
            case .missing(let expectedName, _):
                let relinked: URL?
                if let relinkExternalAudio {
                    relinked = relinkExternalAudio(expectedName)
                } else {
                    relinked = promptRelinkOptionalFile(
                        title: "Missing External Audio",
                        message: "External audio “\(expectedName)” could not be found. Locate it or continue without external audio.",
                        extensions: ["m4a", "mp3", "wav", "aiff", "opus", "flac", "ac3", "eac3", "mka", "aac"]
                    )
                }
                if let relinked {
                    resolvedExtAudio = relinked.standardizedFileURL
                } else {
                    warnings.append("External audio “\(expectedName)” was missing and removed from the session.")
                }
            }
        }

        var resolvedExtSub: URL? = nil
        if let extSubRef = project.externalSubtitle {
            switch extSubRef.resolve(relativeTo: standardizedProjectURL) {
            case .available(let found):
                resolvedExtSub = found
            case .modified(let found):
                resolvedExtSub = found
                warnings.append("External subtitle “\(found.lastPathComponent)” changed since project save.")
            case .missing(let expectedName, _):
                let relinked: URL?
                if let relinkExternalSubtitle {
                    relinked = relinkExternalSubtitle(expectedName)
                } else {
                    relinked = promptRelinkOptionalFile(
                        title: "Missing External Subtitle",
                        message: "External subtitle “\(expectedName)” could not be found. Locate it or continue without external subtitles.",
                        extensions: ["srt", "vtt", "ass", "ssa"]
                    )
                }
                if let relinked {
                    resolvedExtSub = relinked.standardizedFileURL
                } else {
                    warnings.append("External subtitle “\(expectedName)” was missing and removed from the session.")
                }
            }
        }

        let restoredSession = project.toEditSession(
            resolvedSourceURL: resolvedSourceURL,
            resolvedExternalAudioURL: resolvedExtAudio,
            resolvedExternalSubtitleURL: resolvedExtSub
        )

        let banner = warnings.isEmpty ? nil : warnings.joined(separator: " ")
        let toast = warnings.isEmpty
            ? "Opened project: \(standardizedProjectURL.lastPathComponent)"
            : "Opened project with warnings"

        return LoadedProjectOutcome(
            sourceURL: resolvedSourceURL,
            restoredSession: restoredSession,
            playheadTime: project.playheadTime.cmTime,
            activeAudioStreamIndex: project.activePreviewAudioStreamIndex,
            operation: project.exportSettings.resolvedOperation,
            mode: project.exportSettings.resolvedMode,
            outputContainer: project.exportSettings.resolvedContainer,
            segmentFilenameTemplateOverride: project.exportSettings.segmentFilenameTemplateOverride,
            audioConversion: project.exportSettings.audioConversion,
            projectURL: standardizedProjectURL,
            createdAt: project.createdAt,
            warningBanner: banner,
            toastMessage: toast
        )
    }

    public func exportSnapshot(
        sourceURL: URL,
        at time: CMTime,
        format: SnapshotFormat,
        defaultOutputDirectoryURL: URL?,
        isAVPlayerPlayable: Bool,
        rotationDeltaDegrees: Int,
        onComplete: @escaping @MainActor (String, Bool) -> Void
    ) {
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        let defaultName = "\(stem)_frame.\(format.fileExtension)"

        let panel = NSSavePanel()
        panel.directoryURL = defaultOutputDirectoryURL ?? sourceURL.deletingLastPathComponent()
        panel.nameFieldStringValue = defaultName
        panel.allowedContentTypes = [format.utType]
        panel.canCreateDirectories = true
        panel.prompt = "Save Snapshot"
        panel.message = "Save current frame as \(format.displayName)"

        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        Task { @MainActor [snapshotExporter] in
            do {
                try await snapshotExporter.exportSnapshot(
                    from: sourceURL,
                    at: time,
                    to: destURL,
                    format: format,
                    isAVPlayerPlayable: isAVPlayerPlayable,
                    rotationDeltaDegrees: rotationDeltaDegrees
                )
                onComplete("Saved snapshot: \(destURL.lastPathComponent)", false)
            } catch {
                onComplete("Snapshot failed: \(error.localizedDescription)", true)
            }
        }
    }

    public func copyYouTubeChapters(session: EditSession) -> String {
        let text = CutListCodec.exportYouTubeChapters(segments: session.orderedSegments)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        return "Copied YouTube chapters (\(session.orderedSegments.count) entries)"
    }

    public func exportCutList(
        session: EditSession,
        format: CutListExportFormat,
        fps: Double
    ) -> (toast: String, isError: Bool)? {
        let stem = session.sourceURL.deletingPathExtension().lastPathComponent
        let panel = NSSavePanel()
        panel.directoryURL = session.sourceURL.deletingLastPathComponent()
        panel.nameFieldStringValue = "\(stem)_cuts.\(format.fileExtension)"
        if let ut = UTType(filenameExtension: format.fileExtension) {
            panel.allowedContentTypes = [ut]
        }
        panel.prompt = "Export Cut List"
        guard panel.runModal() == .OK, let destURL = panel.url else { return nil }

        do {
            let data: Data
            switch format {
            case .json:
                data = try CutListCodec.exportJSON(session: session)
            case .csv:
                data = Data(CutListCodec.exportCSV(segments: session.orderedSegments).utf8)
            case .edl:
                data = Data(CutListCodec.exportEDL(segments: session.orderedSegments, title: stem, fps: fps).utf8)
            }
            try data.write(to: destURL, options: .atomic)
            return ("Exported \(destURL.lastPathComponent)", false)
        } catch {
            return ("Export failed: \(error.localizedDescription)", true)
        }
    }

    public func parseCutListData(
        _ data: Data,
        fileExtension: String,
        sourceRange: CMTimeRange
    ) throws -> CutListImportResult {
        let result: CutListImportResult
        if fileExtension.lowercased() == "json" {
            result = try CutListCodec.importJSONCutList(data, sourceRange: sourceRange)
        } else {
            let text = String(decoding: data, as: UTF8.self)
            result = try CutListCodec.importCSVCutList(text, sourceRange: sourceRange)
        }
        var notices: [String] = []
        if !result.overlapMerges.isEmpty {
            notices.append(result.overlapMerges.map(\.description).joined(separator: "\n"))
        }
        if result.clampedRowCount > 0 {
            notices.append("\(result.clampedRowCount) row(s) were trimmed to fit within media bounds.")
        }
        if result.discardedRowCount > 0 {
            notices.append("\(result.discardedRowCount) invalid or out-of-range row(s) were skipped.")
        }
        lastCutListImportNotice = notices.isEmpty ? nil : notices.joined(separator: "\n")
        return result
    }

    public func pickAndImportCutList(
        applyResult: (Data, String) throws -> CutListImportResult
    ) -> (toast: String, isError: Bool)? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.json, .commaSeparatedText, .plainText]
        if let csv = UTType(filenameExtension: "csv") { types.append(csv) }
        panel.allowedContentTypes = types
        panel.prompt = "Import Cut List"
        guard panel.runModal() == .OK, let fileURL = panel.url else { return nil }

        do {
            let data = try Data(contentsOf: fileURL)
            let result = try applyResult(data, fileURL.pathExtension)
            if !result.overlapMerges.isEmpty || result.clampedRowCount > 0 || result.discardedRowCount > 0 {
                let alert = NSAlert()
                alert.messageText = result.overlapMerges.isEmpty
                    ? "Cut List Adjusted During Import"
                    : "Overlapping Cut List Ranges Merged"
                var lines: [String] = []
                if !result.overlapMerges.isEmpty {
                    lines.append("FastCut keeps a single non-overlapping timeline track, so overlapping input rows were merged:")
                    lines.append(contentsOf: result.overlapMerges.map { "• \($0.description)" })
                }
                if result.clampedRowCount > 0 {
                    lines.append("• \(result.clampedRowCount) row(s) were clamped to the media duration.")
                }
                if result.discardedRowCount > 0 {
                    lines.append("• \(result.discardedRowCount) invalid or out-of-range row(s) were discarded.")
                }
                if result.hasCustomOrder {
                    lines.append("Assembly order from the file was preserved.")
                }
                alert.informativeText = lines.joined(separator: "\n")
                alert.alertStyle = .informational
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
            return nil
        } catch {
            return (error.localizedDescription, true)
        }
    }

    private func promptRelinkFile(title: String, message: String, extensions: [String]) -> URL? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Locate File…")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return runRelinkPanel(prompt: "Locate", extensions: extensions)
    }

    private func promptRelinkOptionalFile(title: String, message: String, extensions: [String]) -> URL? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Locate File…")
        alert.addButton(withTitle: "Continue Without")
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return runRelinkPanel(prompt: "Locate", extensions: extensions)
    }

    private func runRelinkPanel(prompt: String, extensions: [String]) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let types = extensions.compactMap { UTType(filenameExtension: $0) }
        if !types.isEmpty {
            panel.allowedContentTypes = types
        }
        panel.prompt = prompt
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }
}
