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

    public init(start: RationalCMTimeDTO, duration: RationalCMTimeDTO) {
        self.start = start
        self.duration = duration
    }

    public init(_ segment: VideoSegment) {
        self.start = RationalCMTimeDTO(segment.start)
        self.duration = RationalCMTimeDTO(segment.duration)
    }

    public var cmTimeRange: CMTimeRange {
        CMTimeRange(start: start.cmTime, duration: duration.cmTime)
    }
}

public struct SavedSession: Codable, Equatable, Sendable {
    public let sourcePath: String
    public let fileSize: Int64
    public let modificationTimeInterval: TimeInterval
    public let sourceStart: RationalCMTimeDTO
    public let sourceDuration: RationalCMTimeDTO
    public let segments: [SavedSegmentDTO]
    public let markA: RationalCMTimeDTO?
    public let markB: RationalCMTimeDTO?
    public let playheadTime: RationalCMTimeDTO
    public let selectedAudioStreamIndices: [Int]?
    public let includeCompatibleSubtitles: Bool
    public let savedAt: Date

    public var sourceURL: URL {
        URL(fileURLWithPath: sourcePath)
    }

    public func toEditSession() -> EditSession {
        var session = EditSession(
            sourceURL: sourceURL,
            duration: sourceDuration.cmTime,
            startTime: sourceStart.cmTime
        )
        let restoredSegments = segments.map { VideoSegment(sourceRange: $0.cmTimeRange) }
        session.segments = EditSession.normalize(restoredSegments, within: session.sourceRange)
        session.markA = markA?.cmTime.clamped(to: session.sourceRange)
        session.markB = markB?.cmTime.clamped(to: session.sourceRange)
        session.selectedAudioStreamIndices = selectedAudioStreamIndices.map(Set.init)
        session.includeCompatibleSubtitles = includeCompatibleSubtitles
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

        let dto = SavedSession(
            sourcePath: url.path,
            fileSize: size,
            modificationTimeInterval: modDate.timeIntervalSince1970,
            sourceStart: RationalCMTimeDTO(session.sourceRange.start),
            sourceDuration: RationalCMTimeDTO(session.sourceRange.duration),
            segments: session.segments.map(SavedSegmentDTO.init),
            markA: session.markA.map(RationalCMTimeDTO.init),
            markB: session.markB.map(RationalCMTimeDTO.init),
            playheadTime: RationalCMTimeDTO(playheadTime),
            selectedAudioStreamIndices: session.selectedAudioStreamIndices.map { Array($0).sorted() },
            includeCompatibleSubtitles: session.includeCompatibleSubtitles,
            savedAt: Date()
        )

        if let data = try? JSONEncoder().encode(dto) {
            userDefaults.set(data, forKey: Self.defaultsKey)
        }
    }

    public func loadAvailability() -> SessionAvailability {
        guard let data = userDefaults.data(forKey: Self.defaultsKey),
              let saved = try? JSONDecoder().decode(SavedSession.self, from: data) else {
            return .none
        }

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

    public func clear() {
        userDefaults.removeObject(forKey: Self.defaultsKey)
    }
}
