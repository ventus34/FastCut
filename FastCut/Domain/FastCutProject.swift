import CoreMedia
import Foundation

public enum FastCutProjectError: Error, LocalizedError, Sendable, Equatable {
    case unreadableFile(String)
    case corruptedProject(String)
    case unsupportedVersion(Int)
    case invalidData(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile(let detail):
            return "Could not read project file: \(detail)"
        case .corruptedProject(let detail):
            return "Corrupted FastCut project file: \(detail)"
        case .unsupportedVersion(let version):
            return "Unsupported project format version \(version). Update FastCut to open this file."
        case .invalidData(let detail):
            return "Invalid project data: \(detail)"
        }
    }
}

public enum ProjectFileResolution: Equatable, Sendable {
    case available(URL)
    case modified(URL)
    case missing(expectedName: String, originalPath: String)
}

public struct ProjectFileReference: Codable, Equatable, Sendable {
    public let relativePath: String?
    public let absolutePath: String
    public let fileSize: Int64?
    public let modificationTimeInterval: TimeInterval?

    public init(
        relativePath: String?,
        absolutePath: String,
        fileSize: Int64?,
        modificationTimeInterval: TimeInterval?
    ) {
        self.relativePath = relativePath
        self.absolutePath = absolutePath
        self.fileSize = fileSize
        self.modificationTimeInterval = modificationTimeInterval
    }

    public static func make(for fileURL: URL, relativeTo projectURL: URL) -> ProjectFileReference {
        let standardizedFile = fileURL.standardizedFileURL
        let attrs = try? FileManager.default.attributesOfItem(atPath: standardizedFile.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970
        let rel = Self.computeRelativePath(from: projectURL.deletingLastPathComponent(), to: standardizedFile)
        return ProjectFileReference(
            relativePath: rel,
            absolutePath: standardizedFile.path,
            fileSize: size,
            modificationTimeInterval: mtime
        )
    }

    public func resolve(relativeTo projectURL: URL) -> ProjectFileResolution {
        let fm = FileManager.default
        if let relativePath, !relativePath.isEmpty {
            let relCandidate = projectURL
                .deletingLastPathComponent()
                .appendingPathComponent(relativePath)
                .standardizedFileURL
            if fm.fileExists(atPath: relCandidate.path) {
                return verifyAttributes(at: relCandidate)
            }
        }

        let absCandidate = URL(fileURLWithPath: absolutePath).standardizedFileURL
        if fm.fileExists(atPath: absCandidate.path) {
            return verifyAttributes(at: absCandidate)
        }

        return .missing(
            expectedName: absCandidate.lastPathComponent,
            originalPath: absolutePath
        )
    }

    /// Keep a missing file's original identity when moving the project document.
    func rebased(relativeTo projectURL: URL) -> ProjectFileReference {
        let target = URL(fileURLWithPath: absolutePath)
        return ProjectFileReference(
            relativePath: Self.computeRelativePath(from: projectURL.deletingLastPathComponent(), to: target),
            absolutePath: absolutePath, fileSize: fileSize,
            modificationTimeInterval: modificationTimeInterval
        )
    }

    private func verifyAttributes(at url: URL) -> ProjectFileResolution {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return .available(url)
        }
        if let savedSize = fileSize {
            let currentSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            if currentSize != savedSize {
                return .modified(url)
            }
        }
        if let savedMtime = modificationTimeInterval {
            let currentMtime = ((attrs[.modificationDate] as? Date) ?? Date.distantPast).timeIntervalSince1970
            if abs(currentMtime - savedMtime) >= 0.5 {
                return .modified(url)
            }
        }
        return .available(url)
    }

    public static func computeRelativePath(from baseDirectory: URL, to targetFile: URL) -> String? {
        let baseComps = baseDirectory.standardizedFileURL.pathComponents
        let targetComps = targetFile.standardizedFileURL.pathComponents
        guard !baseComps.isEmpty, !targetComps.isEmpty else { return nil }

        // Keep different external volumes distinct
        let baseIsExternal = baseComps.count >= 3 && baseComps[1] == "Volumes"
        let targetIsExternal = targetComps.count >= 3 && targetComps[1] == "Volumes"
        if baseIsExternal || targetIsExternal {
            if baseComps.prefix(3) != targetComps.prefix(3) {
                return nil
            }
        }

        var commonCount = 0
        while commonCount < min(baseComps.count, targetComps.count)
                && baseComps[commonCount] == targetComps[commonCount] {
            commonCount += 1
        }
        guard commonCount >= 1 else { return nil }

        let upCount = baseComps.count - commonCount
        let downComps = targetComps.dropFirst(commonCount)
        let parts = Array(repeating: "..", count: upCount) + downComps
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }
}

public struct ProjectExportSettingsDTO: Codable, Equatable, Sendable {
    public let operation: String
    public let mode: String
    public let outputContainer: String
    public let segmentFilenameTemplateOverride: String?
    public let audioConversion: AudioConversionSettings?

    public init(
        operation: ExportOperation,
        mode: ExportMode,
        outputContainer: OutputContainer,
        segmentFilenameTemplateOverride: String?,
        audioConversion: AudioConversionSettings? = nil
    ) {
        self.operation = operation.rawValue
        self.mode = mode.rawValue
        self.outputContainer = outputContainer.rawValue
        self.segmentFilenameTemplateOverride = segmentFilenameTemplateOverride
        self.audioConversion = audioConversion
    }

    public var resolvedOperation: ExportOperation {
        ExportOperation(rawValue: operation) ?? .singleFile
    }

    public var resolvedMode: ExportMode {
        ExportMode(rawValue: mode) ?? .streamCopy
    }

    public var resolvedContainer: OutputContainer? {
        OutputContainer(rawValue: outputContainer)
    }
}

public struct CompilationClipProjectDTO: Codable, Equatable, Sendable {
    public let source: ProjectFileReference
    public let isIncluded: Bool
    public let sourceStart: RationalCMTimeDTO
    public let sourceDuration: RationalCMTimeDTO
    public let segments: [SavedSegmentDTO]
    public let segmentOrderIndices: [Int]?
    public let markA: RationalCMTimeDTO?
    public let markB: RationalCMTimeDTO?
    public let playheadTime: RationalCMTimeDTO
    public let selectedAudioStreamIndices: [Int]?
    public let includeCompatibleSubtitles: Bool
    public let rotationDeltaDegrees: Int
    public let stripMetadata: Bool
    public let hasExplicitSegments: Bool?
    public let externalAudio: ProjectFileReference?
    public let replaceSourceAudioWithExternal: Bool?
    public let externalSubtitle: ProjectFileReference?

    public init(
        source: ProjectFileReference,
        isIncluded: Bool,
        sourceStart: RationalCMTimeDTO,
        sourceDuration: RationalCMTimeDTO,
        segments: [SavedSegmentDTO],
        segmentOrderIndices: [Int]?,
        markA: RationalCMTimeDTO?,
        markB: RationalCMTimeDTO?,
        playheadTime: RationalCMTimeDTO,
        selectedAudioStreamIndices: [Int]?,
        includeCompatibleSubtitles: Bool,
        rotationDeltaDegrees: Int,
        stripMetadata: Bool,
        hasExplicitSegments: Bool? = nil,
        externalAudio: ProjectFileReference? = nil,
        replaceSourceAudioWithExternal: Bool? = nil,
        externalSubtitle: ProjectFileReference? = nil
    ) {
        self.source = source
        self.isIncluded = isIncluded
        self.sourceStart = sourceStart
        self.sourceDuration = sourceDuration
        self.segments = segments
        self.segmentOrderIndices = segmentOrderIndices
        self.markA = markA
        self.markB = markB
        self.playheadTime = playheadTime
        self.selectedAudioStreamIndices = selectedAudioStreamIndices
        self.includeCompatibleSubtitles = includeCompatibleSubtitles
        self.rotationDeltaDegrees = rotationDeltaDegrees
        self.stripMetadata = stripMetadata
        self.hasExplicitSegments = hasExplicitSegments
        self.externalAudio = externalAudio
        self.replaceSourceAudioWithExternal = replaceSourceAudioWithExternal
        self.externalSubtitle = externalSubtitle
    }
}

public struct CompilationProjectDTO: Codable, Equatable, Sendable {
    public let folderReference: ProjectFileReference?
    public let clips: [CompilationClipProjectDTO]
    public let activeClipIndex: Int
    public let sortMode: String
    public let exportMode: String
    public let chapterMode: String
    public let outputContainer: String
    public let normalization: CompilationNormalizationSettings

    public init(
        folderReference: ProjectFileReference?,
        clips: [CompilationClipProjectDTO],
        activeClipIndex: Int,
        sortMode: CompilationSortMode,
        exportMode: CompilationExportMode,
        chapterMode: CompilationChapterMode,
        outputContainer: OutputContainer,
        normalization: CompilationNormalizationSettings
    ) {
        self.folderReference = folderReference
        self.clips = clips
        self.activeClipIndex = activeClipIndex
        self.sortMode = sortMode.rawValue
        self.exportMode = exportMode.rawValue
        self.chapterMode = chapterMode.rawValue
        self.outputContainer = outputContainer.rawValue
        self.normalization = normalization
    }

    public var resolvedSortMode: CompilationSortMode {
        CompilationSortMode(rawValue: sortMode) ?? .manual
    }

    public var resolvedExportMode: CompilationExportMode {
        CompilationExportMode(rawValue: exportMode) ?? .streamCopy
    }

    public var resolvedChapterMode: CompilationChapterMode {
        CompilationChapterMode(rawValue: chapterMode) ?? .none
    }

    public var resolvedContainer: OutputContainer {
        OutputContainer(rawValue: outputContainer) ?? .mp4
    }
}

public struct FastCutProject: Codable, Equatable, Sendable {
    public static let currentFormatVersion = 2

    public let formatVersion: Int
    public let createdAt: Date
    public let updatedAt: Date
    public let source: ProjectFileReference
    public let sourceStart: RationalCMTimeDTO
    public let sourceDuration: RationalCMTimeDTO
    public let segments: [SavedSegmentDTO]
    public let segmentOrderIndices: [Int]?
    public let markA: RationalCMTimeDTO?
    public let markB: RationalCMTimeDTO?
    public let playheadTime: RationalCMTimeDTO
    public let selectedAudioStreamIndices: [Int]?
    public let activePreviewAudioStreamIndex: Int?
    public let includeCompatibleSubtitles: Bool
    public let rotationDeltaDegrees: Int
    public let stripMetadata: Bool
    public let externalAudio: ProjectFileReference?
    public let replaceSourceAudioWithExternal: Bool
    public let externalSubtitle: ProjectFileReference?
    public let exportSettings: ProjectExportSettingsDTO
    public let compilation: CompilationProjectDTO?

    public init(
        formatVersion: Int = FastCutProject.currentFormatVersion,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        source: ProjectFileReference,
        sourceStart: RationalCMTimeDTO,
        sourceDuration: RationalCMTimeDTO,
        segments: [SavedSegmentDTO],
        segmentOrderIndices: [Int]?,
        markA: RationalCMTimeDTO?,
        markB: RationalCMTimeDTO?,
        playheadTime: RationalCMTimeDTO,
        selectedAudioStreamIndices: [Int]?,
        activePreviewAudioStreamIndex: Int?,
        includeCompatibleSubtitles: Bool,
        rotationDeltaDegrees: Int,
        stripMetadata: Bool,
        externalAudio: ProjectFileReference?,
        replaceSourceAudioWithExternal: Bool,
        externalSubtitle: ProjectFileReference?,
        exportSettings: ProjectExportSettingsDTO,
        compilation: CompilationProjectDTO? = nil
    ) {
        self.formatVersion = formatVersion
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.source = source
        self.sourceStart = sourceStart
        self.sourceDuration = sourceDuration
        self.segments = segments
        self.segmentOrderIndices = segmentOrderIndices
        self.markA = markA
        self.markB = markB
        self.playheadTime = playheadTime
        self.selectedAudioStreamIndices = selectedAudioStreamIndices
        self.activePreviewAudioStreamIndex = activePreviewAudioStreamIndex
        self.includeCompatibleSubtitles = includeCompatibleSubtitles
        self.rotationDeltaDegrees = rotationDeltaDegrees
        self.stripMetadata = stripMetadata
        self.externalAudio = externalAudio
        self.replaceSourceAudioWithExternal = replaceSourceAudioWithExternal
        self.externalSubtitle = externalSubtitle
        self.exportSettings = exportSettings
        self.compilation = compilation
    }

    public static func from(
        session: EditSession,
        playheadTime: CMTime,
        activeAudioStreamIndex: Int?,
        exportOperation: ExportOperation,
        exportMode: ExportMode,
        outputContainer: OutputContainer,
        segmentFilenameTemplateOverride: String?,
        audioConversion: AudioConversionSettings? = nil,
        projectURL: URL,
        createdAt: Date = Date(),
        compilation: CompilationProjectDTO? = nil
    ) -> FastCutProject {
        let orderIndices: [Int]?
        if session.hasCustomOrder {
            let indexMap = Dictionary(uniqueKeysWithValues: session.segments.enumerated().map { ($0.element.id, $0.offset) })
            orderIndices = session.orderedSegments.compactMap { indexMap[$0.id] }
        } else {
            orderIndices = nil
        }

        return FastCutProject(
            formatVersion: currentFormatVersion,
            createdAt: createdAt,
            updatedAt: Date(),
            source: ProjectFileReference.make(for: session.sourceURL, relativeTo: projectURL),
            sourceStart: RationalCMTimeDTO(session.sourceRange.start),
            sourceDuration: RationalCMTimeDTO(session.sourceRange.duration),
            segments: session.segments.map(SavedSegmentDTO.init),
            segmentOrderIndices: orderIndices,
            markA: session.markA.map(RationalCMTimeDTO.init),
            markB: session.markB.map(RationalCMTimeDTO.init),
            playheadTime: RationalCMTimeDTO(playheadTime),
            selectedAudioStreamIndices: session.selectedAudioStreamIndices.map { Array($0).sorted() },
            activePreviewAudioStreamIndex: activeAudioStreamIndex,
            includeCompatibleSubtitles: session.includeCompatibleSubtitles,
            rotationDeltaDegrees: session.rotationDeltaDegrees,
            stripMetadata: session.stripMetadata,
            externalAudio: session.externalAudioURL.map { ProjectFileReference.make(for: $0, relativeTo: projectURL) },
            replaceSourceAudioWithExternal: session.replaceSourceAudioWithExternal,
            externalSubtitle: session.externalSubtitleURL.map { ProjectFileReference.make(for: $0, relativeTo: projectURL) },
            exportSettings: ProjectExportSettingsDTO(
                operation: exportOperation,
                mode: exportMode,
                outputContainer: outputContainer,
                segmentFilenameTemplateOverride: segmentFilenameTemplateOverride,
                audioConversion: audioConversion
            ),
            compilation: compilation
        )
    }

    public static func fromCompilation(
        clips: [CompilationClip],
        activeClipID: UUID?,
        sourceFolderURL: URL?,
        sortMode: CompilationSortMode,
        exportMode: CompilationExportMode,
        chapterMode: CompilationChapterMode,
        outputContainer: OutputContainer,
        normalization: CompilationNormalizationSettings,
        projectURL: URL,
        createdAt: Date = Date()
    ) -> FastCutProject {
        let clipDTOs: [CompilationClipProjectDTO] = clips.map { clip in
            let session = clip.session
            let segments: [SavedSegmentDTO]
            let orderIndices: [Int]?
            if let session {
                segments = session.segments.map(SavedSegmentDTO.init)
                if session.hasCustomOrder {
                    let indexMap = Dictionary(uniqueKeysWithValues: session.segments.enumerated().map { ($0.element.id, $0.offset) })
                    orderIndices = session.orderedSegments.compactMap { indexMap[$0.id] }
                } else {
                    orderIndices = nil
                }
            } else if clip.originalDuration > .zero {
                let seg = VideoSegment(sourceRange: CMTimeRange(start: .zero, duration: clip.originalDuration))
                segments = [SavedSegmentDTO(seg)]
                orderIndices = nil
            } else {
                segments = []
                orderIndices = nil
            }
            let sourceRef: ProjectFileReference
            if clip.isMissing, let offlineRef = clip.offlineSourceReference {
                sourceRef = offlineRef.rebased(relativeTo: projectURL)
            } else {
                sourceRef = ProjectFileReference.make(for: clip.url, relativeTo: projectURL)
            }
            func trackReference(_ url: URL?, offline: ProjectFileReference?) -> ProjectFileReference? {
                guard let url else { return nil }
                if let offline, URL(fileURLWithPath: offline.absolutePath).standardizedFileURL == url.standardizedFileURL {
                    return offline.rebased(relativeTo: projectURL)
                }
                return ProjectFileReference.make(for: url, relativeTo: projectURL)
            }
            return CompilationClipProjectDTO(
                source: sourceRef,
                isIncluded: clip.isIncluded,
                sourceStart: RationalCMTimeDTO(session?.sourceRange.start ?? .zero),
                sourceDuration: RationalCMTimeDTO(session?.sourceRange.duration ?? clip.originalDuration),
                segments: segments,
                segmentOrderIndices: orderIndices,
                markA: session?.markA.map(RationalCMTimeDTO.init),
                markB: session?.markB.map(RationalCMTimeDTO.init),
                playheadTime: RationalCMTimeDTO(clip.playheadTime),
                selectedAudioStreamIndices: session?.selectedAudioStreamIndices.map { Array($0).sorted() },
                includeCompatibleSubtitles: session?.includeCompatibleSubtitles ?? true,
                rotationDeltaDegrees: session?.rotationDeltaDegrees ?? 0,
                stripMetadata: session?.stripMetadata ?? false,
                hasExplicitSegments: session != nil,
                externalAudio: trackReference(session?.externalAudioURL, offline: clip.offlineExternalAudioReference),
                replaceSourceAudioWithExternal: session?.replaceSourceAudioWithExternal,
                externalSubtitle: trackReference(session?.externalSubtitleURL, offline: clip.offlineExternalSubtitleReference)
            )
        }

        let activeIdx = activeClipID.flatMap { id in clips.firstIndex(where: { $0.id == id }) } ?? 0
        let clampedActiveIdx = clips.isEmpty ? 0 : min(max(0, activeIdx), clips.count - 1)
        let activeClip = clips.isEmpty ? nil : clips[clampedActiveIdx]
        let activeSession = activeClip?.session ?? activeClip.map {
            EditSession(sourceURL: $0.url, duration: $0.originalDuration)
        } ?? EditSession(sourceURL: projectURL, duration: .zero)

        let compDTO = CompilationProjectDTO(
            folderReference: sourceFolderURL.map { ProjectFileReference.make(for: $0, relativeTo: projectURL) },
            clips: clipDTOs,
            activeClipIndex: clampedActiveIdx,
            sortMode: sortMode,
            exportMode: exportMode,
            chapterMode: chapterMode,
            outputContainer: outputContainer,
            normalization: normalization
        )

        return from(
            session: activeSession,
            playheadTime: activeClip?.playheadTime ?? .zero,
            activeAudioStreamIndex: nil,
            exportOperation: .singleFile,
            exportMode: .streamCopy,
            outputContainer: outputContainer,
            segmentFilenameTemplateOverride: nil,
            audioConversion: nil,
            projectURL: projectURL,
            createdAt: createdAt,
            compilation: compDTO
        )
    }

    public static func restoreCompilationClip(
        from dto: CompilationClipProjectDTO,
        resolvedURL: URL,
        resolvedExternalAudioURL: URL? = nil,
        resolvedExternalSubtitleURL: URL? = nil,
        isMissing: Bool = false,
        offlineSourceReference: ProjectFileReference? = nil,
        offlineExternalAudioReference: ProjectFileReference? = nil,
        offlineExternalSubtitleReference: ProjectFileReference? = nil
    ) -> CompilationClip {
        let start = dto.sourceStart.cmTime
        let duration = dto.sourceDuration.cmTime
        var session = EditSession(sourceURL: resolvedURL, duration: duration, startTime: start)
        let shouldRestoreSegments = duration > .zero && (dto.hasExplicitSegments ?? true)
        if shouldRestoreSegments {
            let restoredSegments = dto.segments.map { VideoSegment(sourceRange: $0.cmTimeRange, label: $0.label) }
            session.segments = EditSession.normalize(restoredSegments, within: session.sourceRange, mergeAdjacent: false)
            if let orderIndices = dto.segmentOrderIndices, !orderIndices.isEmpty, session.segments.count > 1 {
                let reorderedIds = orderIndices.compactMap { idx in
                    (idx >= 0 && idx < session.segments.count) ? session.segments[idx].id : nil
                }
                if !reorderedIds.isEmpty {
                    session.reorderSegments(ids: reorderedIds)
                }
            }
        }
        session.markA = dto.markA?.cmTime.clamped(to: session.sourceRange)
        session.markB = dto.markB?.cmTime.clamped(to: session.sourceRange)
        session.selectedAudioStreamIndices = dto.selectedAudioStreamIndices.map(Set.init)
        session.includeCompatibleSubtitles = dto.includeCompatibleSubtitles
        session.rotationDeltaDegrees = EditSession.normalizeRotation(dto.rotationDeltaDegrees)
        session.stripMetadata = dto.stripMetadata
        session.externalAudioURL = resolvedExternalAudioURL ?? dto.externalAudio.map {
            URL(fileURLWithPath: $0.absolutePath).standardizedFileURL
        }
        session.replaceSourceAudioWithExternal = session.externalAudioURL != nil && (dto.replaceSourceAudioWithExternal ?? false)
        session.externalSubtitleURL = resolvedExternalSubtitleURL ?? dto.externalSubtitle.map {
            URL(fileURLWithPath: $0.absolutePath).standardizedFileURL
        }
        return CompilationClip(
            url: resolvedURL,
            isIncluded: dto.isIncluded,
            probeError: isMissing ? "Source file unavailable (offline)" : nil,
            session: duration > .zero || dto.hasExplicitSegments == true
                || session.externalAudioURL != nil || session.externalSubtitleURL != nil ? session : nil,
            playheadTime: dto.playheadTime.cmTime,
            recordedDate: isMissing ? nil : FolderScanner.fallbackFileDate(for: resolvedURL),
            isMissing: isMissing,
            offlineSourceReference: offlineSourceReference,
            offlineExternalAudioReference: offlineExternalAudioReference,
            offlineExternalSubtitleReference: offlineExternalSubtitleReference
        )
    }

    public func toEditSession(
        resolvedSourceURL: URL,
        resolvedExternalAudioURL: URL?,
        resolvedExternalSubtitleURL: URL?
    ) -> EditSession {
        var session = EditSession(
            sourceURL: resolvedSourceURL,
            duration: sourceDuration.cmTime,
            startTime: sourceStart.cmTime
        )
        let restoredSegments = segments.map { VideoSegment(sourceRange: $0.cmTimeRange, label: $0.label) }
        session.segments = EditSession.normalize(restoredSegments, within: session.sourceRange, mergeAdjacent: false)
        if let segmentOrderIndices, !segmentOrderIndices.isEmpty, session.segments.count > 1 {
            let reorderedIds = segmentOrderIndices.compactMap { idx in
                (idx >= 0 && idx < session.segments.count) ? session.segments[idx].id : nil
            }
            if !reorderedIds.isEmpty {
                session.reorderSegments(ids: reorderedIds)
            }
        }
        session.markA = markA?.cmTime.clamped(to: session.sourceRange)
        session.markB = markB?.cmTime.clamped(to: session.sourceRange)
        session.selectedAudioStreamIndices = selectedAudioStreamIndices.map(Set.init)
        session.includeCompatibleSubtitles = includeCompatibleSubtitles
        session.rotationDeltaDegrees = EditSession.normalizeRotation(rotationDeltaDegrees)
        session.stripMetadata = stripMetadata
        session.externalAudioURL = resolvedExternalAudioURL
        session.replaceSourceAudioWithExternal = resolvedExternalAudioURL != nil && replaceSourceAudioWithExternal
        session.externalSubtitleURL = resolvedExternalSubtitleURL
        return session
    }
}

public struct FastCutProjectCodec: Sendable {
    private struct VersionProbe: Decodable {
        let formatVersion: Int
    }

    public static func encode(_ project: FastCutProject) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(project)
    }

    public static func save(_ project: FastCutProject, to url: URL) throws {
        let data = try encode(project)
        try data.write(to: url, options: .atomic)
    }

    public static func decode(_ data: Data) throws -> FastCutProject {
        let probe: VersionProbe
        do {
            probe = try JSONDecoder().decode(VersionProbe.self, from: data)
        } catch {
            throw FastCutProjectError.corruptedProject(error.localizedDescription)
        }

        guard probe.formatVersion >= 1, probe.formatVersion <= FastCutProject.currentFormatVersion else {
            throw FastCutProjectError.unsupportedVersion(probe.formatVersion)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let project: FastCutProject
        do {
            project = try decoder.decode(FastCutProject.self, from: data)
        } catch {
            throw FastCutProjectError.corruptedProject(error.localizedDescription)
        }

        guard !project.source.absolutePath.isEmpty else {
            throw FastCutProjectError.invalidData("Project has an empty source path.")
        }
        return project
    }

    public static func load(from url: URL) throws -> FastCutProject {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw FastCutProjectError.unreadableFile(error.localizedDescription)
        }
        return try decode(data)
    }
}
