import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite
final class SessionPersistenceTests {
    private let tempDir: URL
    private let suiteName: String
    private let defaults: UserDefaults
    private let store: SessionPersistenceStore

    init() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FastCutPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        suiteName = "FastCutPersistence-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        store = SessionPersistenceStore(userDefaults: defaults)
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }

    @Test
    func roundTripPreservesRationalSegmentsAndMarkers() throws {
        let file = tempDir.appendingPathComponent("clip.mp4")
        try Data("dummy-video-bytes".utf8).write(to: file)

        var session = EditSession(
            sourceURL: file,
            duration: CMTime(value: 300_300, timescale: 24_000)
        )
        let removed = session.removeRange(CMTimeRange(
            start: CMTime(value: 100_100, timescale: 24_000),
            end: CMTime(value: 200_200, timescale: 24_000)
        ))
        #expect(removed)
        session.setMarkA(CMTime(value: 24_000, timescale: 24_000))
        session.selectedAudioStreamIndices = [1]
        session.includeCompatibleSubtitles = false

        let playhead = CMTime(value: 48_000, timescale: 24_000)
        store.save(session: session, playheadTime: playhead)

        let availability = store.loadAvailability()
        guard case .available(let saved) = availability else {
            Issue.record("Expected .available session, got \(availability)")
            return
        }

        let restored = saved.toEditSession()
        #expect(restored.segments.count == 2)
        #expect(CMTimeCompare(restored.segments[0].end, CMTime(value: 100_100, timescale: 24_000)) == 0)
        #expect(CMTimeCompare(restored.segments[1].start, CMTime(value: 200_200, timescale: 24_000)) == 0)
        #expect(restored.markA == CMTime(value: 24_000, timescale: 24_000))
        #expect(restored.selectedAudioStreamIndices == [1])
        #expect(restored.includeCompatibleSubtitles == false)
        #expect(CMTimeCompare(saved.playheadTime.cmTime, playhead) == 0)
    }

    @Test
    func restoringAgainstShorterMediaClampsSavedEditsAndMarks() throws {
        let file = tempDir.appendingPathComponent("changed.mp4")
        try Data("original".utf8).write(to: file)
        var session = EditSession(sourceURL: file, duration: CMTime(value: 8, timescale: 1))
        _ = session.removeRange(CMTimeRange(start: CMTime(value: 1, timescale: 1), duration: CMTime(value: 2, timescale: 1)))
        session.setMarkB(CMTime(value: 6, timescale: 1))
        store.save(session: session, playheadTime: CMTime(value: 7, timescale: 1))
        try Data("short".utf8).write(to: file)
        guard case .sourceModified(let saved) = store.loadAvailability() else {
            Issue.record("Expected to detect the replacement")
            return
        }
        let restored = saved.toEditSession().withSourceDuration(CMTime(value: 4, timescale: 1))
        #expect(restored.duration.seconds == 4)
        #expect(restored.segments.map { $0.end.seconds } == [1, 4])
        #expect(restored.markB?.seconds == 4)
    }

    @Test
    func detectsModifiedAndMissingSourceFiles() throws {
        let file = tempDir.appendingPathComponent("clip.mov")
        try Data("initial".utf8).write(to: file)

        let session = EditSession(sourceURL: file, duration: CMTime(seconds: 10, preferredTimescale: 600))
        store.save(session: session, playheadTime: .zero)

        // Modify file size
        try Data("initial-plus-more-bytes".utf8).write(to: file)
        let modifiedState = store.loadAvailability()
        if case .sourceModified = modifiedState {
            // expected
        } else {
            Issue.record("Expected .sourceModified, got \(modifiedState)")
        }

        // Delete file
        try FileManager.default.removeItem(at: file)
        let missingState = store.loadAvailability()
        if case .sourceMissing = missingState {
            // expected
        } else {
            Issue.record("Expected .sourceMissing, got \(missingState)")
        }
    }

    @Test
    func preservesLabelsOrderRotationAndRecentHistoryCap() throws {
        var urls: [URL] = []
        for idx in 1...12 {
            let file = tempDir.appendingPathComponent("vid_\(idx).mp4")
            try Data("bytes-\(idx)".utf8).write(to: file)
            urls.append(file)
            var session = EditSession(sourceURL: file, duration: CMTime(seconds: 10, preferredTimescale: 1000))
            _ = session.split(at: CMTime(seconds: 5, preferredTimescale: 1000))
            _ = session.setSegmentLabel("First", for: session.segments[0].id)
            _ = session.setSegmentLabel("Second", for: session.segments[1].id)
            _ = session.moveSegmentOrder(id: session.segments[1].id, by: -1)
            session.rotateClockwise()
            session.stripMetadata = true
            store.save(session: session, playheadTime: CMTime(seconds: 3, preferredTimescale: 1000))
        }

        let recent = store.loadRecentSessions()
        #expect(recent.count == 10)
        #expect(recent.first?.sourceURL.lastPathComponent == "vid_12.mp4")

        let restored = recent[0].toEditSession()
        #expect(restored.orderedSegments.map(\.label) == ["Second", "First"])
        #expect(restored.rotationDeltaDegrees == -90)
        #expect(restored.stripMetadata == true)

        store.removeRecentSession(path: urls[11].standardizedFileURL.path)
        #expect(store.loadRecentSessions().count == 9)
    }

    @Test
    func decodesLegacyV1SessionWithoutNewFields() throws {
        let legacyJSON = """
        {
          "sourcePath": "/tmp/legacy.mp4",
          "fileSize": 100,
          "modificationTimeInterval": 1000.0,
          "sourceStart": { "value": 0, "timescale": 600 },
          "sourceDuration": { "value": 6000, "timescale": 600 },
          "segments": [{ "start": { "value": 0, "timescale": 600 }, "duration": { "value": 3000, "timescale": 600 } }],
          "playheadTime": { "value": 600, "timescale": 600 },
          "includeCompatibleSubtitles": true,
          "savedAt": 0
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(SavedSession.self, from: legacyJSON)
        let session = decoded.toEditSession()
        #expect(session.segments.count == 1)
        #expect(session.segments[0].label == nil)
        #expect(session.rotationDeltaDegrees == 0)
        #expect(session.stripMetadata == false)
    }
}
