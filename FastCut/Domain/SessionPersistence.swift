import CoreMedia
import Foundation

public struct RationalCMTimeDTO: Codable, Equatable, Sendable {
    public let value: Int64
    public let timescale: Int32

    public init(value: Int64, timescale: Int32) {
        self.value = value
        self.timescale = timescale
    }

    public init(_ time: CMTime) {
        if time.isValidNumeric {
            self.value = time.value
            self.timescale = time.timescale
        } else {
            self.value = 0
            self.timescale = 600
        }
    }

    public var cmTime: CMTime {
        CMTime(value: value, timescale: max(1, timescale))
    }
}

public struct SavedSegmentDTO: Codable, Equatable, Sendable {
    public let start: RationalCMTimeDTO
    public let duration: RationalCMTimeDTO
    public let label: String?

    public init(start: RationalCMTimeDTO, duration: RationalCMTimeDTO, label: String? = nil) {
        self.start = start
        self.duration = duration
        self.label = label
    }

    public init(_ segment: VideoSegment) {
        self.start = RationalCMTimeDTO(segment.start)
        self.duration = RationalCMTimeDTO(segment.duration)
        self.label = segment.label
    }

    public var cmTimeRange: CMTimeRange {
        CMTimeRange(start: start.cmTime, duration: duration.cmTime)
    }

    enum CodingKeys: String, CodingKey {
        case start, duration, label
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        start = try container.decode(RationalCMTimeDTO.self, forKey: .start)
        duration = try container.decode(RationalCMTimeDTO.self, forKey: .duration)
        label = try container.decodeIfPresent(String.self, forKey: .label)
    }
}

public struct SavedSession: Codable, Equatable, Sendable, Identifiable {
    public var id: String { sourcePath }
    public let sourcePath: String
    public let fileSize: Int64
    public let modificationTimeInterval: TimeInterval
    public let sourceStart: RationalCMTimeDTO
    public let sourceDuration: RationalCMTimeDTO
    public let segments: [SavedSegmentDTO]
    public let segmentOrderIndices: [Int]?
    public let markA: RationalCMTimeDTO?
    public let markB: RationalCMTimeDTO?
    public let playheadTime: RationalCMTimeDTO
    public let selectedAudioStreamIndices: [Int]?
    public let includeCompatibleSubtitles: Bool
    public let rotationDeltaDegrees: Int?
    public let stripMetadata: Bool?
    public let savedAt: Date

    public var sourceURL: URL {
        URL(fileURLWithPath: sourcePath)
    }

    public init(
        sourcePath: String,
        fileSize: Int64,
        modificationTimeInterval: TimeInterval,
        sourceStart: RationalCMTimeDTO,
        sourceDuration: RationalCMTimeDTO,
        segments: [SavedSegmentDTO],
        segmentOrderIndices: [Int]? = nil,
        markA: RationalCMTimeDTO?,
        markB: RationalCMTimeDTO?,
        playheadTime: RationalCMTimeDTO,
        selectedAudioStreamIndices: [Int]?,
        includeCompatibleSubtitles: Bool,
        rotationDeltaDegrees: Int? = nil,
        stripMetadata: Bool? = nil,
        savedAt: Date
    ) {
        self.sourcePath = sourcePath
        self.fileSize = fileSize
        self.modificationTimeInterval = modificationTimeInterval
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
        self.savedAt = savedAt
    }

    enum CodingKeys: String, CodingKey {
        case sourcePath, fileSize, modificationTimeInterval, sourceStart, sourceDuration
        case segments, segmentOrderIndices, markA, markB, playheadTime
        case selectedAudioStreamIndices, includeCompatibleSubtitles
        case rotationDeltaDegrees, stripMetadata, savedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sourcePath = try c.decode(String.self, forKey: .sourcePath)
        fileSize = try c.decode(Int64.self, forKey: .fileSize)
        modificationTimeInterval = try c.decode(TimeInterval.self, forKey: .modificationTimeInterval)
        sourceStart = try c.decode(RationalCMTimeDTO.self, forKey: .sourceStart)
        sourceDuration = try c.decode(RationalCMTimeDTO.self, forKey: .sourceDuration)
        segments = try c.decode([SavedSegmentDTO].self, forKey: .segments)
        segmentOrderIndices = try c.decodeIfPresent([Int].self, forKey: .segmentOrderIndices)
        markA = try c.decodeIfPresent(RationalCMTimeDTO.self, forKey: .markA)
        markB = try c.decodeIfPresent(RationalCMTimeDTO.self, forKey: .markB)
        playheadTime = try c.decode(RationalCMTimeDTO.self, forKey: .playheadTime)
        selectedAudioStreamIndices = try c.decodeIfPresent([Int].self, forKey: .selectedAudioStreamIndices)
        includeCompatibleSubtitles = try c.decodeIfPresent(Bool.self, forKey: .includeCompatibleSubtitles) ?? true
        rotationDeltaDegrees = try c.decodeIfPresent(Int.self, forKey: .rotationDeltaDegrees)
        stripMetadata = try c.decodeIfPresent(Bool.self, forKey: .stripMetadata)
        savedAt = try c.decode(Date.self, forKey: .savedAt)
    }

    public func toEditSession() -> EditSession {
        var session = EditSession(
            sourceURL: sourceURL,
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
        session.rotationDeltaDegrees = EditSession.normalizeRotation(rotationDeltaDegrees ?? 0)
        session.stripMetadata = stripMetadata ?? false
        return session
    }
}

public enum SessionAvailability: Equatable, Sendable {
    case none
    case available(SavedSession)
    case sourceModified(SavedSession)
    case sourceMissing(SavedSession)
}

public final class SessionPersistenceStore: @unchecked Sendable {
    private static let defaultsKey = "FastCut.lastSession.v1"
    private static let recentDefaultsKey = "FastCut.recentSessions.v1"
    private static let maxRecentCount = 10

    private let userDefaults: UserDefaults

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    public func save(session: EditSession, playheadTime: CMTime) {
        let url = session.sourceURL.standardizedFileURL
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return
        }

        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modDate = (attrs[.modificationDate] as? Date) ?? Date.distantPast

        let orderIndices: [Int]?
        if session.hasCustomOrder {
            let indexMap = Dictionary(uniqueKeysWithValues: session.segments.enumerated().map { ($0.element.id, $0.offset) })
            orderIndices = session.orderedSegments.compactMap { indexMap[$0.id] }
        } else {
            orderIndices = nil
        }

        let dto = SavedSession(
            sourcePath: url.path,
            fileSize: size,
            modificationTimeInterval: modDate.timeIntervalSince1970,
            sourceStart: RationalCMTimeDTO(session.sourceRange.start),
            sourceDuration: RationalCMTimeDTO(session.sourceRange.duration),
            segments: session.segments.map(SavedSegmentDTO.init),
            segmentOrderIndices: orderIndices,
            markA: session.markA.map(RationalCMTimeDTO.init),
            markB: session.markB.map(RationalCMTimeDTO.init),
            playheadTime: RationalCMTimeDTO(playheadTime),
            selectedAudioStreamIndices: session.selectedAudioStreamIndices.map { Array($0).sorted() },
            includeCompatibleSubtitles: session.includeCompatibleSubtitles,
            rotationDeltaDegrees: session.rotationDeltaDegrees != 0 ? session.rotationDeltaDegrees : nil,
            stripMetadata: session.stripMetadata ? true : nil,
            savedAt: Date()
        )

        if let data = try? JSONEncoder().encode(dto) {
            userDefaults.set(data, forKey: Self.defaultsKey)
        }

        var recent = loadRecentSessions().filter { $0.sourcePath != url.path }
        recent.insert(dto, at: 0)
        if recent.count > Self.maxRecentCount {
            recent = Array(recent.prefix(Self.maxRecentCount))
        }
        if let recentData = try? JSONEncoder().encode(recent) {
            userDefaults.set(recentData, forKey: Self.recentDefaultsKey)
        }
    }

    public func loadAvailability() -> SessionAvailability {
        guard let data = userDefaults.data(forKey: Self.defaultsKey),
              let saved = try? JSONDecoder().decode(SavedSession.self, from: data) else {
            return .none
        }
        return availability(for: saved)
    }

    public func availability(for saved: SavedSession) -> SessionAvailability {
        let fm = FileManager.default
        guard fm.fileExists(atPath: saved.sourcePath),
              let attrs = try? fm.attributesOfItem(atPath: saved.sourcePath) else {
            return .sourceMissing(saved)
        }

        let currentSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let currentMtime = ((attrs[.modificationDate] as? Date) ?? Date.distantPast).timeIntervalSince1970
        let mtimeMatches = abs(currentMtime - saved.modificationTimeInterval) < 0.5

        if currentSize != saved.fileSize || !mtimeMatches {
            return .sourceModified(saved)
        }

        return .available(saved)
    }

    public func loadRecentSessions() -> [SavedSession] {
        guard let data = userDefaults.data(forKey: Self.recentDefaultsKey),
              let list = try? JSONDecoder().decode([SavedSession].self, from: data) else {
            if let data = userDefaults.data(forKey: Self.defaultsKey),
               let last = try? JSONDecoder().decode(SavedSession.self, from: data) {
                return [last]
            }
            return []
        }
        return list
    }

    public func savedSession(for url: URL) -> SavedSession? {
        let path = url.standardizedFileURL.path
        return loadRecentSessions().first { $0.sourcePath == path }
    }

    public func removeRecentSession(path: String) {
        let filtered = loadRecentSessions().filter { $0.sourcePath != path }
        if let recentData = try? JSONEncoder().encode(filtered) {
            userDefaults.set(recentData, forKey: Self.recentDefaultsKey)
        }
        if let data = userDefaults.data(forKey: Self.defaultsKey),
           let last = try? JSONDecoder().decode(SavedSession.self, from: data),
           last.sourcePath == path {
            userDefaults.removeObject(forKey: Self.defaultsKey)
        }
    }

    public func clear() {
        userDefaults.removeObject(forKey: Self.defaultsKey)
    }
}
