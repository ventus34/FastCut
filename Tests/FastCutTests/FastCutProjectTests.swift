import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite
final class FastCutProjectTests {
    private let tempDir: URL
    private let suiteName: String
    private let defaults: UserDefaults
    private let store: SessionPersistenceStore

    init() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FastCutProjectTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        suiteName = "FastCutProjectTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        store = SessionPersistenceStore(userDefaults: defaults)
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func t(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 1000)
    }

    @Test
    @MainActor
    func saveAndReopenProjectIndependentlyAndAcrossMovedFolderWithRelativePaths() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let ffprobe = try #require(ToolLocator.locate("ffprobe"))
        let runner = ProcessRunner()
        let probe = MediaProbe(runner: runner, ffprobeURL: ffprobe)

        // 1. Create folder A with source video, external audio, external subtitle, and project file
        let folderA = tempDir.appendingPathComponent("ProjectFolderA", isDirectory: true)
        let mediaSub = folderA.appendingPathComponent("Media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaSub, withIntermediateDirectories: true)

        let sourceA = mediaSub.appendingPathComponent("clip.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-y", "-f", "lavfi", "-i", "testsrc2=duration=6:size=160x90:rate=25",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=6:sample_rate=48000",
            "-f", "lavfi", "-i", "sine=frequency=880:duration=6:sample_rate=48000",
            "-map", "0:v:0", "-map", "1:a:0", "-map", "2:a:0",
            "-c:v", "libx264", "-g", "25", "-c:a", "aac",
            sourceA.path
        ])
        let extAudioA = mediaSub.appendingPathComponent("dub.m4a")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-y", "-f", "lavfi", "-i", "sine=frequency=523:duration=6:sample_rate=48000",
            "-c:a", "aac", extAudioA.path
        ])
        let extSubA = mediaSub.appendingPathComponent("captions.srt")
        try Data("1\n00:00:00,000 --> 00:00:02,000\nHello\n\n".utf8).write(to: extSubA)

        let projectURLA = folderA.appendingPathComponent("edit.fastcut")

        let app1 = AppState(
            mediaProbe: probe,
            sessionStore: store,
            settings: AppSettings(userDefaults: defaults),
            diskCache: nil
        )
        defer { app1.shutdownResources() }
        app1.openVideo(url: sourceA)
        for _ in 0..<80 {
            if app1.mediaInfo != nil && !app1.isProbing { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        // Configure edits: split at 2s & 4s, reorder C-A-B, labels, A/B, playhead, tracks, transforms, export settings
        app1.playbackController.seek(to: t(2))
        app1.splitAtPlayhead()
        app1.playbackController.seek(to: t(4))
        app1.splitAtPlayhead()
        let segs = try #require(app1.session?.segments)
        #expect(segs.count == 3)
        app1.setSegmentLabel("Intro", for: segs[0].id)
        app1.setSegmentLabel("Mid", for: segs[1].id)
        app1.setSegmentLabel("End", for: segs[2].id)
        app1.moveSegmentOrder(id: segs[2].id, by: -1)
        app1.moveSegmentOrder(id: segs[2].id, by: -1) // End, Intro, Mid
        app1.setMarkAInteractive(t(1))
        app1.setMarkBInteractive(t(3))
        app1.rotateClockwise()
        app1.setStripMetadata(true)
        app1.toggleAudioStream(1)
        app1.selectAudioStream(streamIndex: 2)
        app1.setExternalAudio(url: extAudioA)
        app1.setReplaceSourceAudioWithExternal(true)
        app1.setExternalSubtitle(url: extSubA)
        app1.export.operation = .separateSegments
        app1.export.mode = .smartCutExperimental
        app1.export.selectedOutputContainer = .mkv
        app1.export.segmentFilenameTemplateOverride = "{name}_{index}_{label}"
        app1.playbackController.seek(to: t(2.5))

        try app1.saveProject(to: projectURLA)
        #expect(FileManager.default.fileExists(atPath: projectURLA.path))

        // Verify relative paths were stored
        let rawSaved = try FastCutProjectCodec.load(from: projectURLA)
        #expect(rawSaved.formatVersion == FastCutProject.currentFormatVersion)
        #expect(rawSaved.source.relativePath == "Media/clip.mp4")
        #expect(rawSaved.externalAudio?.relativePath == "Media/dub.m4a")
        #expect(rawSaved.externalSubtitle?.relativePath == "Media/captions.srt")

        // 2. Clear recent sessions history AND move entire folder to FolderB
        store.clear()
        store.removeRecentSession(path: sourceA.standardizedFileURL.path)
        #expect(store.loadRecentSessions().isEmpty)

        let folderB = tempDir.appendingPathComponent("MovedLocation/ProjectFolderB", isDirectory: true)
        try FileManager.default.createDirectory(at: folderB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: folderA, to: folderB)
        let projectURLB = folderB.appendingPathComponent("edit.fastcut")
        let movedSource = folderB.appendingPathComponent("Media/clip.mp4").standardizedFileURL

        let app2 = AppState(
            mediaProbe: probe,
            sessionStore: store,
            settings: AppSettings(userDefaults: defaults),
            diskCache: nil
        )
        defer { app2.shutdownResources() }

        let opened = app2.openProject(url: projectURLB)
        #expect(opened)
        for _ in 0..<80 {
            if app2.mediaInfo != nil && !app2.isProbing && !app2.export.isProbingExternalAudio { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let restored = try #require(app2.session)
        #expect(restored.sourceURL.standardizedFileURL == movedSource)
        #expect(restored.orderedSegments.map(\.label) == ["End", "Intro", "Mid"])
        #expect(restored.markA == t(1))
        #expect(restored.markB == t(3))
        #expect(restored.rotationDeltaDegrees == -90)
        #expect(restored.stripMetadata == true)
        #expect(restored.selectedAudioStreamIndices == [2])
        #expect(app2.activeAudioStreamIndex == 2)
        #expect(restored.replaceSourceAudioWithExternal == true)
        #expect(restored.externalAudioURL?.standardizedFileURL == folderB.appendingPathComponent("Media/dub.m4a").standardizedFileURL)
        #expect(restored.externalSubtitleURL?.standardizedFileURL == folderB.appendingPathComponent("Media/captions.srt").standardizedFileURL)
        #expect(app2.export.operation == .separateSegments)
        #expect(app2.export.mode == .smartCutExperimental)
        #expect(app2.export.selectedOutputContainer == .mkv)
        #expect(app2.export.segmentFilenameTemplateOverride == "{name}_{index}_{label}")
        #expect(app2.projectWarningBanner == nil)
    }

    @Test
    @MainActor
    func handlesMissingRelinkModifiedSourceCorruptedAndUnsupportedVersions() throws {
        let source = tempDir.appendingPathComponent("orig.mp4")
        let relinked = tempDir.appendingPathComponent("relinked.mp4")
        let extSub = tempDir.appendingPathComponent("missing.srt")
        try Data("orig-bytes".utf8).write(to: source)
        try Data("orig-bytes".utf8).write(to: relinked)
        try Data("1\n00:00:00,000 --> 00:00:01,000\nHi\n".utf8).write(to: extSub)

        var session = EditSession(sourceURL: source, duration: t(10))
        session.externalSubtitleURL = extSub
        let projectURL = tempDir.appendingPathComponent("test.fastcut")
        let project = FastCutProject.from(
            session: session,
            playheadTime: t(2),
            activeAudioStreamIndex: nil,
            exportOperation: .singleFile,
            exportMode: .streamCopy,
            outputContainer: .mp4,
            segmentFilenameTemplateOverride: nil,
            projectURL: projectURL
        )
        try FastCutProjectCodec.save(project, to: projectURL)

        // 1. Modify source -> opens with warning banner
        try Data("orig-bytes-modified-size".utf8).write(to: source)
        let appMod = AppState(sessionStore: store, settings: AppSettings(userDefaults: defaults), diskCache: nil)
        defer { appMod.shutdownResources() }
        #expect(appMod.openProject(url: projectURL))
        #expect(appMod.projectWarningBanner?.contains("changed") == true)

        // 2. Remove source and missing external subtitle -> cancel returns false; relink succeeds with external missing warning
        try FileManager.default.removeItem(at: source)
        try FileManager.default.removeItem(at: extSub)
        let appMissing = AppState(sessionStore: store, settings: AppSettings(userDefaults: defaults), diskCache: nil)
        defer { appMissing.shutdownResources() }
        #expect(appMissing.openProject(url: projectURL, relinkSource: { _ in nil }) == false)
        #expect(appMissing.openProject(
            url: projectURL,
            relinkSource: { _ in relinked },
            relinkExternalSubtitle: { _ in nil }
        ) == true)
        #expect(appMissing.session?.sourceURL == relinked.standardizedFileURL)
        #expect(appMissing.session?.externalSubtitleURL == nil)
        #expect(appMissing.projectWarningBanner?.contains("missing") == true)

        // 3. Corrupted JSON & unsupported version errors
        let badData = Data("{ not valid json".utf8)
        #expect(throws: FastCutProjectError.self) {
            _ = try FastCutProjectCodec.decode(badData)
        }
        let futureJSON = Data("""
        {
          "formatVersion": 99,
          "createdAt": "2026-01-01T00:00:00Z",
          "updatedAt": "2026-01-01T00:00:00Z",
          "source": { "absolutePath": "/tmp/a.mp4" },
          "sourceStart": { "value": 0, "timescale": 600 },
          "sourceDuration": { "value": 6000, "timescale": 600 },
          "segments": [],
          "playheadTime": { "value": 0, "timescale": 600 },
          "includeCompatibleSubtitles": true,
          "rotationDeltaDegrees": 0,
          "stripMetadata": false,
          "replaceSourceAudioWithExternal": false,
          "exportSettings": { "operation": "singleFile", "mode": "streamCopy", "outputContainer": "mp4" }
        }
        """.utf8)
        #expect(throws: FastCutProjectError.unsupportedVersion(99)) {
            _ = try FastCutProjectCodec.decode(futureJSON)
        }
    }
}
