import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite
final class CompilationTests {
    private let tempDir: URL
    private let suiteName: String
    private let defaults: UserDefaults
    private let store: SessionPersistenceStore

    init() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CompilationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        suiteName = "CompilationTests-\(UUID().uuidString)"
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

    private func makeMockClip(
        name: String,
        codec: String = "h264",
        width: Int = 1920,
        height: Int = 1080,
        pixFmt: String = "yuv420p",
        fps: Int64 = 30,
        rotationDegrees: Int = 0,
        videoTimescale: Int64 = 90_000,
        audioRate: Int? = 48_000,
        channels: Int? = 2,
        durationSec: Double = 10,
        fileSize: Int64 = 10_000_000,
        creationDate: Date? = nil,
        isIncluded: Bool = true,
        session: EditSession? = nil
    ) -> CompilationClip {
        let url = tempDir.appendingPathComponent(name)
        let video = VideoStreamInfo(
            index: 0,
            codecName: codec,
            width: width,
            height: height,
            pixelFormat: pixFmt,
            bitDepth: 8,
            rFrameRate: Rational(numerator: fps, denominator: 1),
            avgFrameRate: Rational(numerator: fps, denominator: 1),
            timeBase: Rational(numerator: 1, denominator: videoTimescale),
            rotationDegrees: rotationDegrees
        )
        let audios: [AudioStreamInfo]
        if let audioRate, let channels {
            audios = [AudioStreamInfo(
                index: 1,
                codecName: "aac",
                sampleRate: audioRate,
                channels: channels,
                timeBase: Rational(numerator: 1, denominator: 48_000)
            )]
        } else {
            audios = []
        }
        let info = MediaInfo(
            url: url,
            formatName: "mp4",
            fileSize: fileSize,
            duration: t(durationSec),
            videoStreams: [video],
            audioStreams: audios,
            metadata: MediaMetadata(creationDate: creationDate)
        )
        return CompilationClip(
            url: url,
            isIncluded: isIncluded,
            mediaInfo: info,
            session: session,
            recordedDate: creationDate
        )
    }

    @Test
    func folderScannerNaturalSortsPrefersVideoAndSkipsHidden() throws {
        let folder = tempDir.appendingPathComponent("Vacation", isDirectory: true)
        let sub = folder.appendingPathComponent("Sub", isDirectory: true)
        let tempSub = folder.appendingPathComponent(".fastcut-temp", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempSub, withIntermediateDirectories: true)

        for name in ["clip10.mp4", "clip2.mov", "clip1.mp4", ".hidden.mp4", "notes.txt", "sound.mp3"] {
            try Data("x".utf8).write(to: folder.appendingPathComponent(name))
        }
        try Data("x".utf8).write(to: sub.appendingPathComponent("clip3.mp4"))
        try Data("x".utf8).write(to: tempSub.appendingPathComponent("ignored.mp4"))

        let nonRecursive = FolderScanner.scanMediaURLs(from: [folder], includeSubdirectories: false)
        #expect(nonRecursive.map(\.lastPathComponent) == ["clip1.mp4", "clip2.mov", "clip10.mp4"])

        let recursive = FolderScanner.scanMediaURLs(from: [folder], includeSubdirectories: true)
        #expect(recursive.map(\.lastPathComponent) == ["clip1.mp4", "clip2.mov", "clip3.mp4", "clip10.mp4"])
        #expect(FolderScanner.containsDirectory([folder]))

        let audioOnlyFolder = tempDir.appendingPathComponent("AudioOnly", isDirectory: true)
        try FileManager.default.createDirectory(at: audioOnlyFolder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: audioOnlyFolder.appendingPathComponent("track2.mp3"))
        try Data("x".utf8).write(to: audioOnlyFolder.appendingPathComponent("track1.mp3"))
        let audioScan = FolderScanner.scanMediaURLs(from: [audioOnlyFolder])
        #expect(audioScan.map(\.lastPathComponent) == ["track1.mp3", "track2.mp3"])
    }

    @Test
    func mediaProbeParsesCreationDates() {
        #expect(MediaProbe.parseCreationDate("2026-07-14T10:15:30.500Z") != nil)
        #expect(MediaProbe.parseCreationDate("2026-07-14T10:15:30Z") != nil)
        #expect(MediaProbe.parseCreationDate("2026-07-14T12:15:30+0200") != nil)
        #expect(MediaProbe.parseCreationDate("2026-07-14 10:15:30") != nil)
        #expect(MediaProbe.parseCreationDate("invalid-date") == nil)
    }

    @Test
    func plannerValidatesCompatibilityRotationFixAndMajorityResolution() {
        let clip1 = makeMockClip(name: "a.mp4", width: 1920, height: 1080, fps: 30, durationSec: 10, fileSize: 10_000)
        var s2 = EditSession(sourceURL: tempDir.appendingPathComponent("b.mp4"), duration: t(10))
        s2.removeRange(CMTimeRange(start: t(5), end: t(10)))
        var clip2 = makeMockClip(name: "b.mp4", width: 1920, height: 1080, fps: 30, durationSec: 10, fileSize: 10_000, session: s2)
        let pending = CompilationPlanner.makePlan(
            clips: [clip1, clip2], outputURL: tempDir.appendingPathComponent("out.mp4"),
            exportMode: .streamCopy, ffmpegAvailable: true
        )
        #expect(!pending.canExportStreamCopy)
        clip2.keyframeIndex = KeyframeIndex(
            points: [AccessPoint(pts: .zero), AccessPoint(pts: t(5))],
            timeBase: Rational(numerator: 1, denominator: 90_000)
        )

        let okPlan = CompilationPlanner.makePlan(
            clips: [clip1, clip2],
            outputURL: tempDir.appendingPathComponent("out.mp4"),
            exportMode: .streamCopy,
            ffmpegAvailable: true
        )
        #expect(okPlan.canExportStreamCopy)
        #expect(okPlan.canExport)
        #expect(abs(okPlan.totalDuration.seconds - 15.0) < 0.01)
        #expect(okPlan.estimatedOutputBytes == 15_000)

        // Rotated clip fails stream copy, user rotating -90 fixes it
        let rotated = makeMockClip(name: "c.mp4", width: 1920, height: 1080, rotationDegrees: 90)
        let badPlan = CompilationPlanner.makePlan(
            clips: [clip1, rotated],
            outputURL: tempDir.appendingPathComponent("out.mp4"),
            exportMode: .streamCopy,
            ffmpegAvailable: true
        )
        #expect(!badPlan.canExportStreamCopy)
        #expect(!badPlan.canExport)
        #expect(badPlan.incompatibleClipIDs.contains(rotated.id))

        // Normalize mode allows mixed clip and matches majority (1920x1080 @ 30fps)
        let normalizePlan = CompilationPlanner.makePlan(
            clips: [clip1, clip2, rotated],
            outputURL: tempDir.appendingPathComponent("out.mp4"),
            exportMode: .normalizeEncode,
            normalization: CompilationNormalizationSettings(codec: .hevc, resolutionPreset: .autoMatchMajority, fpsPreset: .autoMatchMajority, aspectPolicy: .fit),
            ffmpegAvailable: true
        )
        #expect(normalizePlan.canExport)
        #expect(normalizePlan.resolvedTargetWidth == 1920)
        #expect(normalizePlan.resolvedTargetHeight == 1080)
        #expect(normalizePlan.resolvedTargetFPS == 30.0)

        // Fix rotation via user session delta
        var fixRotSession = EditSession(sourceURL: rotated.url, duration: t(10))
        fixRotSession.rotationDeltaDegrees = -90
        let fixedRot = makeMockClip(name: "c.mp4", width: 1920, height: 1080, rotationDegrees: 90, session: fixRotSession)
        let fixedPlan = CompilationPlanner.makePlan(
            clips: [clip1, fixedRot],
            outputURL: tempDir.appendingPathComponent("out.mp4"),
            exportMode: .streamCopy,
            ffmpegAvailable: true
        )
        #expect(fixedPlan.canExportStreamCopy)

        // Output overwrite protection
        let overwritePlan = CompilationPlanner.makePlan(
            clips: [clip1, clip2],
            outputURL: clip1.url,
            exportMode: .streamCopy,
            ffmpegAvailable: true
        )
        #expect(!overwritePlan.canExport)
        #expect(!overwritePlan.generalBlockingIssues.isEmpty)

        // Zero segments removed blocks export
        var emptySegSession = EditSession(sourceURL: clip2.url, duration: t(10))
        emptySegSession.segments = []
        let emptyClip = makeMockClip(name: "empty.mp4", session: emptySegSession)
        let emptyPlan = CompilationPlanner.makePlan(
            clips: [clip1, emptyClip],
            outputURL: tempDir.appendingPathComponent("out.mp4"),
            exportMode: .streamCopy,
            ffmpegAvailable: true
        )
        #expect(!emptyPlan.canExport)
    }

    @Test
    func chapterMetadataAndNormalizeArgumentsGeneration() {
        let day1 = MediaProbe.parseCreationDate("2026-07-14T10:00:00Z")!
        let day1Later = MediaProbe.parseCreationDate("2026-07-14T18:00:00Z")!
        let day2 = MediaProbe.parseCreationDate("2026-07-15T09:00:00Z")!

        let c1 = makeMockClip(name: "Day1_A=1#test.mp4", creationDate: day1)
        let c2 = makeMockClip(name: "Day1_B.mp4", creationDate: day1Later)
        let c3 = makeMockClip(name: "Day2_A.mp4", creationDate: day2)

        let perClip = CompilationExporter.buildChapterEntries(
            for: [c1, c2, c3],
            pieceDurations: [5.0, 7.0, 4.0],
            mode: .perClip
        )
        #expect(perClip.count == 3)
        let meta = CompilationExporter.buildFFMetadataChapters(entries: perClip)
        #expect(meta.contains(";FFMETADATA1"))
        #expect(meta.contains("START=0"))
        #expect(meta.contains("END=5000"))
        #expect(meta.contains("START=5000"))
        #expect(meta.contains("END=12000"))
        #expect(meta.contains("Day1_A\\=1\\#test"))

        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let perDay = CompilationExporter.buildChapterEntries(
            for: [c1, c2, c3],
            pieceDurations: [5.0, 7.0, 4.0],
            mode: .perDay,
            calendar: utcCal
        )
        #expect(perDay.count == 2)
        #expect(perDay[0].title == "2026-07-14")
        #expect(abs(perDay[0].durationSeconds - 12.0) < 0.001)
        #expect(perDay[1].title == "2026-07-15")

        let noAudioArgs = CompilationExporter.normalizeSegmentArguments(
            sourceURL: c1.url,
            outputURL: tempDir.appendingPathComponent("norm.mp4"),
            segmentRange: CMTimeRange(start: t(1), duration: t(3)),
            targetWidth: 1280,
            targetHeight: 720,
            targetFPS: 30,
            aspectPolicy: .fit,
            userRotationDeltaDegrees: -90,
            selectedAudioStreamIndices: [],
            stripMetadata: true,
            codec: .hevc,
            quality: 65,
            useHardwareEncoder: true
        )
        #expect(noAudioArgs.contains("anullsrc=channel_layout=stereo:sample_rate=48000"))
        #expect(noAudioArgs.contains("hevc_videotoolbox"))
        #expect(noAudioArgs.joined(separator: " ").contains("transpose=1"))
        #expect(noAudioArgs.joined(separator: " ").contains("pad=1280:720"))
        #expect(noAudioArgs.contains("-map_metadata"))
        #expect(noAudioArgs.contains("bt709"))

        let fillArgs = CompilationExporter.normalizeSegmentArguments(
            sourceURL: c1.url,
            outputURL: tempDir.appendingPathComponent("norm2.mp4"),
            segmentRange: CMTimeRange(start: .zero, duration: t(2)),
            targetWidth: 1920,
            targetHeight: 1080,
            targetFPS: 60,
            aspectPolicy: .fill,
            selectedAudioStreamIndices: [2],
            codec: .h264,
            quality: 60,
            useHardwareEncoder: false
        )
        #expect(fillArgs.contains("libx264"))
        #expect(fillArgs.joined(separator: " ").contains("crop=1920:1080"))
        #expect(fillArgs.contains("0:2"))
    }

    @Test
    func streamCopyCompilationExportWithTrimmedAndMultiSegmentClipsAndChapters() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let ffprobe = try #require(ToolLocator.locate("ffprobe"))
        let runner = ProcessRunner()
        let probe = MediaProbe(runner: runner, ffprobeURL: ffprobe)
        let exporter = CompilationExporter(runner: runner, probe: probe, ffmpegURL: ffmpeg, ffprobeURL: ffprobe)

        let clipAURL = tempDir.appendingPathComponent("01_beach.mp4")
        let clipBURL = tempDir.appendingPathComponent("02_mountain.mp4")
        for (url, freq) in [(clipAURL, 440), (clipBURL, 660)] {
            _ = try await runner.run(executableURL: ffmpeg, arguments: [
                "-nostdin", "-y",
                "-f", "lavfi", "-i", "testsrc2=duration=6:size=320x180:rate=25",
                "-f", "lavfi", "-i", "sine=frequency=\(freq):duration=6:sample_rate=48000",
                "-c:v", "libx264", "-g", "25", "-pix_fmt", "yuv420p",
                "-c:a", "aac", "-ar", "48000", "-ac", "2",
                url.path
            ])
        }

        let infoA = try await probe.probe(url: clipAURL, includeAudioPackets: false)
        let infoB = try await probe.probe(url: clipBURL, includeAudioPackets: false)

        // Clip A: untrimmed (6s)
        let clipA = CompilationClip(url: clipAURL, isIncluded: true, mediaInfo: infoA)

        // Clip B: keep [0..2] and [4..6] (4s total)
        var sessionB = EditSession(sourceURL: clipBURL, duration: infoB.duration, startTime: infoB.startTime)
        sessionB.removeRange(CMTimeRange(start: t(2), end: t(4)))
        let indexB = try await KeyframeIndex.build(for: clipBURL, mediaInfo: infoB, runner: runner, ffprobeURL: ffprobe)
        let clipB = CompilationClip(url: clipBURL, isIncluded: true, mediaInfo: infoB, keyframeIndex: indexB, session: sessionB)

        let outputURL = tempDir.appendingPathComponent("vacation_streamcopy.mp4")
        let plan = CompilationPlanner.makePlan(
            clips: [clipA, clipB],
            outputURL: outputURL,
            exportMode: .streamCopy,
            chapterMode: .perClip,
            ffmpegAvailable: true
        )
        #expect(plan.canExportStreamCopy)

        let result = try await exporter.export(plan: plan) { _ in }
        #expect(FileManager.default.fileExists(atPath: result.outputURL.path))
        let outInfo = try await probe.probe(url: result.outputURL, includeAudioPackets: false)
        #expect(outInfo.primaryVideo?.codecName == "h264")
        #expect(outInfo.primaryVideo?.width == 320)
        #expect(outInfo.primaryVideo?.height == 180)
        #expect(outInfo.chapters.count == 2)
        #expect(outInfo.duration.seconds > 8.5 && outInfo.duration.seconds < 11.5)
    }

    @Test
    func normalizeCompilationExportCombinesMixedResolutionAndMissingAudio() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let ffprobe = try #require(ToolLocator.locate("ffprobe"))
        let runner = ProcessRunner()
        let probe = MediaProbe(runner: runner, ffprobeURL: ffprobe)
        let exporter = CompilationExporter(runner: runner, probe: probe, ffmpegURL: ffmpeg, ffprobeURL: ffprobe)

        // Landscape with audio
        let landscapeURL = tempDir.appendingPathComponent("land.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-y",
            "-f", "lavfi", "-i", "testsrc2=duration=3:size=320x180:rate=30",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=3:sample_rate=48000",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-ar", "48000", "-ac", "2",
            landscapeURL.path
        ])

        // Portrait without audio
        let portraitURL = tempDir.appendingPathComponent("port.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-y",
            "-f", "lavfi", "-i", "testsrc2=duration=3:size=180x320:rate=25",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-an",
            portraitURL.path
        ])

        let infoL = try await probe.probe(url: landscapeURL, includeAudioPackets: false)
        let infoP = try await probe.probe(url: portraitURL, includeAudioPackets: false)

        var sessionL = EditSession(sourceURL: landscapeURL, duration: infoL.duration, startTime: infoL.startTime)
        sessionL.removeRange(CMTimeRange(start: t(2), end: t(3)))
        let clipL = CompilationClip(url: landscapeURL, isIncluded: true, mediaInfo: infoL, session: sessionL)
        let clipP = CompilationClip(url: portraitURL, isIncluded: true, mediaInfo: infoP)

        let outputURL = tempDir.appendingPathComponent("vacation_normalized.mp4")
        let plan = CompilationPlanner.makePlan(
            clips: [clipL, clipP],
            outputURL: outputURL,
            exportMode: .normalizeEncode,
            chapterMode: .perClip,
            normalization: CompilationNormalizationSettings(
                codec: .h264,
                resolutionPreset: .autoMatchMajority,
                fpsPreset: .fps30,
                aspectPolicy: .fit,
                quality: 60
            ),
            ffmpegAvailable: true
        )
        #expect(!plan.canExportStreamCopy)
        #expect(plan.canExport)

        let result = try await exporter.export(plan: plan) { _ in }
        #expect(FileManager.default.fileExists(atPath: result.outputURL.path))
        let outInfo = try await probe.probe(url: result.outputURL, includeAudioPackets: false)
        #expect(outInfo.primaryVideo?.width == 320)
        #expect(outInfo.primaryVideo?.height == 180)
        #expect(outInfo.primaryAudio != nil)
        #expect(outInfo.chapters.count == 2)
        #expect(outInfo.duration.seconds > 4.5 && outInfo.duration.seconds < 5.6)
    }

    @Test
    @MainActor
    func compilationProjectRoundTripAndPerClipEditing() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let ffprobe = try #require(ToolLocator.locate("ffprobe"))
        let runner = ProcessRunner()
        let probe = MediaProbe(runner: runner, ffprobeURL: ffprobe)

        let folder = tempDir.appendingPathComponent("Trip2026", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let c1 = folder.appendingPathComponent("01.mp4")
        let c2 = folder.appendingPathComponent("02.mp4")
        for url in [c1, c2] {
            _ = try await runner.run(executableURL: ffmpeg, arguments: [
                "-nostdin", "-y",
                "-f", "lavfi", "-i", "testsrc2=duration=4:size=160x90:rate=25",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=4:sample_rate=48000",
                "-c:v", "libx264", "-g", "25", "-c:a", "aac",
                url.path
            ])
        }

        let app1 = AppState(
            mediaProbe: probe,
            sessionStore: store,
            settings: AppSettings(userDefaults: defaults),
            diskCache: nil
        )
        defer { app1.shutdownResources() }

        app1.openCompilation(urls: [folder], folderURL: folder)
        for _ in 0..<100 {
            if !app1.compilation.isProbingAny && app1.mediaInfo != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(app1.compilation.isActive)
        #expect(app1.compilation.clips.count == 2)

        // Trim clip 1
        app1.playbackController.seek(to: t(1))
        app1.trimStartToPlayhead()
        #expect(app1.compilation.clips[0].isEdited)

        // Switch to clip 2 and exclude it
        let secondID = app1.compilation.clips[1].id
        app1.selectCompilationClip(id: secondID)
        for _ in 0..<80 {
            if app1.mediaInfo != nil && !app1.isProbing { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        app1.toggleCurrentClipIncluded()
        #expect(app1.compilation.clips[1].isIncluded == false)

        // Save compilation project
        app1.compilation.chapterMode = .perClip
        let projectURL = folder.appendingPathComponent("trip.fastcut")
        try app1.saveProject(to: projectURL)

        let raw = try FastCutProjectCodec.load(from: projectURL)
        #expect(raw.formatVersion == FastCutProject.currentFormatVersion)
        #expect(raw.compilation?.clips.count == 2)
        #expect(raw.compilation?.clips[0].source.relativePath == "01.mp4")

        // Reopen in fresh AppState
        let app2 = AppState(
            mediaProbe: probe,
            sessionStore: store,
            settings: AppSettings(userDefaults: defaults),
            diskCache: nil
        )
        defer { app2.shutdownResources() }

        #expect(app2.openProject(url: projectURL))
        for _ in 0..<100 {
            if !app2.compilation.isProbingAny && app2.mediaInfo != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(app2.compilation.isActive)
        #expect(app2.compilation.clips.count == 2)
        #expect(app2.compilation.clips[0].isEdited)
        #expect(app2.compilation.clips[1].isIncluded == false)
        #expect(app2.compilation.chapterMode == .perClip)
    }

    // MARK: - Review Regression Tests

    @Test
    func reviewTimescaleMatchesTrimmedAndUntrimmedMP4s() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let ffprobe = try #require(ToolLocator.locate("ffprobe"))
        let runner = ProcessRunner()
        let probe = MediaProbe(runner: runner, ffprobeURL: ffprobe)
        let exporter = CompilationExporter(runner: runner, probe: probe, ffmpegURL: ffmpeg, ffprobeURL: ffprobe)

        let a = tempDir.appendingPathComponent("tb_a.mp4")
        let b = tempDir.appendingPathComponent("tb_b.mp4")
        for url in [a, b] {
            _ = try await runner.run(executableURL: ffmpeg, arguments: [
                "-nostdin", "-y",
                "-f", "lavfi", "-i", "testsrc2=duration=4:size=320x180:rate=30",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=4:sample_rate=48000",
                "-c:v", "libx264", "-g", "30", "-pix_fmt", "yuv420p",
                "-video_track_timescale", "600",
                "-c:a", "aac", "-ar", "48000", "-ac", "2",
                url.path
            ])
        }
        let infoA = try await probe.probe(url: a, includeAudioPackets: false)
        let infoB = try await probe.probe(url: b, includeAudioPackets: false)
        var sB = EditSession(sourceURL: b, duration: infoB.duration, startTime: .zero)
        sB.removeRange(CMTimeRange(start: t(2), end: infoB.duration))
        let indexB = try await KeyframeIndex.build(for: b, mediaInfo: infoB, runner: runner, ffprobeURL: ffprobe)

        let out = tempDir.appendingPathComponent("tb_out.mp4")
        let plan = CompilationPlanner.makePlan(
            clips: [
                CompilationClip(url: a, mediaInfo: infoA),
                CompilationClip(url: b, mediaInfo: infoB, keyframeIndex: indexB, session: sB)
            ],
            outputURL: out,
            exportMode: .streamCopy,
            ffmpegAvailable: true
        )
        #expect(plan.canExportStreamCopy)
        let result = try await exporter.export(plan: plan) { _ in }
        let outInfo = try await probe.probe(url: result.outputURL, includeAudioPackets: false)
        #expect(outInfo.duration.seconds > 5.2 && outInfo.duration.seconds < 6.8)
        if let vDur = outInfo.primaryVideo?.duration {
            #expect(vDur.seconds > 5.2 && vDur.seconds < 6.8)
        }
        if let aDur = outInfo.primaryAudio?.duration {
            #expect(aDur.seconds > 5.2 && aDur.seconds < 6.8)
        }
    }

    @Test
    func reviewMissingSecondFileFailsExportWithoutPublishingPartialFile() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let ffprobe = try #require(ToolLocator.locate("ffprobe"))
        let runner = ProcessRunner()
        let probe = MediaProbe(runner: runner, ffprobeURL: ffprobe)
        let exporter = CompilationExporter(runner: runner, probe: probe, ffmpegURL: ffmpeg, ffprobeURL: ffprobe)

        let a = tempDir.appendingPathComponent("miss_a.mp4")
        let b = tempDir.appendingPathComponent("miss_b.mp4")
        for url in [a, b] {
            _ = try await runner.run(executableURL: ffmpeg, arguments: [
                "-nostdin", "-y",
                "-f", "lavfi", "-i", "testsrc2=duration=4:size=320x180:rate=25",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=4:sample_rate=48000",
                "-c:v", "libx264", "-g", "25", "-pix_fmt", "yuv420p",
                "-c:a", "aac", "-ar", "48000", "-ac", "2",
                url.path
            ])
        }
        let infoA = try await probe.probe(url: a, includeAudioPackets: false)
        let infoB = try await probe.probe(url: b, includeAudioPackets: false)
        let out = tempDir.appendingPathComponent("miss_out.mp4")
        let plan = CompilationPlanner.makePlan(
            clips: [CompilationClip(url: a, mediaInfo: infoA), CompilationClip(url: b, mediaInfo: infoB)],
            outputURL: out,
            exportMode: .streamCopy,
            ffmpegAvailable: true
        )
        #expect(plan.canExport)

        try FileManager.default.removeItem(at: b)
        do {
            _ = try await exporter.export(plan: plan) { _ in }
            Issue.record("Expected export to fail when second clip is missing")
        } catch {
            #expect(!FileManager.default.fileExists(atPath: out.path))
        }
    }

    @Test
    @MainActor
    func reviewQueueRetryPreservesTrimmedDurationAndChapters() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let ffprobe = try #require(ToolLocator.locate("ffprobe"))
        let runner = ProcessRunner()
        let probe = MediaProbe(runner: runner, ffprobeURL: ffprobe)

        let a = tempDir.appendingPathComponent("q_a.mp4")
        let b = tempDir.appendingPathComponent("q_b.mp4")
        for url in [a, b] {
            _ = try await runner.run(executableURL: ffmpeg, arguments: [
                "-nostdin", "-y",
                "-f", "lavfi", "-i", "testsrc2=duration=4:size=320x180:rate=25",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=4:sample_rate=48000",
                "-c:v", "libx264", "-g", "25", "-pix_fmt", "yuv420p",
                "-c:a", "aac", "-ar", "48000", "-ac", "2",
                url.path
            ])
        }
        let infoA = try await probe.probe(url: a, includeAudioPackets: false)
        let infoB = try await probe.probe(url: b, includeAudioPackets: false)
        var sB = EditSession(sourceURL: b, duration: infoB.duration, startTime: .zero)
        sB.removeRange(CMTimeRange(start: t(2), end: infoB.duration))
        let indexB = try await KeyframeIndex.build(for: b, mediaInfo: infoB, runner: runner, ffprobeURL: ffprobe)

        let out = tempDir.appendingPathComponent("q_out.mp4")
        let plan = CompilationPlanner.makePlan(
            clips: [
                CompilationClip(url: a, mediaInfo: infoA),
                CompilationClip(url: b, mediaInfo: infoB, keyframeIndex: indexB, session: sB)
            ],
            outputURL: out,
            exportMode: .streamCopy,
            chapterMode: .perClip,
            ffmpegAvailable: true
        )
        let queueURL = tempDir.appendingPathComponent("queue.json")
        let queue = ExportJobQueue(storageURL: queueURL, autoStartRecoveredQueued: false, mediaProbe: probe, diskCache: nil)
        let jobID = queue.enqueueCompilation(plan: plan)
        await queue.cancelAllAndWait()

        queue.retry(id: jobID)
        for _ in 0..<200 {
            if let job = queue.jobs.first(where: { $0.id == jobID }), !job.status.isActive {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        let job = try #require(queue.jobs.first(where: { $0.id == jobID }))
        guard case .completed(let urls, _) = job.status, let resultURL = urls.first else {
            Issue.record("Expected retried compilation job to complete, got \(job.status)")
            return
        }
        let outInfo = try await probe.probe(url: resultURL, includeAudioPackets: false)
        #expect(outInfo.chapters.count == 2)
        #expect(outInfo.duration.seconds > 5.2 && outInfo.duration.seconds < 6.8)
    }

    @Test
    func reviewRemovedGapWithinSingleGOPWarnsAndReflectsRealDuration() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let ffprobe = try #require(ToolLocator.locate("ffprobe"))
        let runner = ProcessRunner()
        let probe = MediaProbe(runner: runner, ffprobeURL: ffprobe)

        let singleGOP = tempDir.appendingPathComponent("one_gop.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-y",
            "-f", "lavfi", "-i", "testsrc2=duration=4:size=320x180:rate=25",
            "-c:v", "libx264", "-g", "250", "-keyint_min", "250", "-sc_threshold", "0", "-pix_fmt", "yuv420p",
            singleGOP.path
        ])
        let info = try await probe.probe(url: singleGOP, includeAudioPackets: false)
        let kf = try await KeyframeIndex.build(for: singleGOP, mediaInfo: info, runner: runner, ffprobeURL: ffprobe)
        var s = EditSession(sourceURL: singleGOP, duration: info.duration, startTime: .zero)
        s.removeRange(CMTimeRange(start: t(1), end: t(3)))

        let plan = CompilationPlanner.makePlan(
            clips: [CompilationClip(url: singleGOP, mediaInfo: info, keyframeIndex: kf, session: s)],
            outputURL: tempDir.appendingPathComponent("one_gop_out.mp4"),
            exportMode: .streamCopy,
            ffmpegAvailable: true
        )
        #expect(plan.warnings.contains(where: { $0.shortBadge == "GOP Collapse" }))
        #expect(plan.totalDuration.seconds > 3.5)
    }

    @Test
    func reviewNonzeroStartTimeNormalizesFullDuration() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let ffprobe = try #require(ToolLocator.locate("ffprobe"))
        let runner = ProcessRunner()
        let probe = MediaProbe(runner: runner, ffprobeURL: ffprobe)
        let exporter = CompilationExporter(runner: runner, probe: probe, ffmpegURL: ffmpeg, ffprobeURL: ffprobe)

        let shifted = tempDir.appendingPathComponent("shifted.ts")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-y",
            "-f", "lavfi", "-i", "testsrc2=duration=4:size=320x180:rate=25",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=4:sample_rate=48000",
            "-output_ts_offset", "2.0",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-ar", "48000", "-ac", "2",
            shifted.path
        ])
        let info = try await probe.probe(url: shifted, includeAudioPackets: false)
        // Test even when session uses info.startTime (defensive check)
        let s = EditSession(sourceURL: shifted, duration: info.duration, startTime: info.startTime)
        let out = tempDir.appendingPathComponent("shifted_out.mp4")
        let plan = CompilationPlanner.makePlan(
            clips: [CompilationClip(url: shifted, mediaInfo: info, session: s)],
            outputURL: out,
            exportMode: .normalizeEncode,
            normalization: CompilationNormalizationSettings(codec: .h264, resolutionPreset: .autoMatchMajority, fpsPreset: .autoMatchMajority),
            ffmpegAvailable: true
        )
        let result = try await exporter.export(plan: plan) { _ in }
        let outInfo = try await probe.probe(url: result.outputURL, includeAudioPackets: false)
        #expect(outInfo.duration.seconds > 3.5 && outInfo.duration.seconds < 4.5)
    }

    @Test
    func reviewClockwiseRotationProducesPortraitWithWhiteOnTop() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let ffprobe = try #require(ToolLocator.locate("ffprobe"))
        let runner = ProcessRunner()
        let probe = MediaProbe(runner: runner, ffprobeURL: ffprobe)
        let exporter = CompilationExporter(runner: runner, probe: probe, ffmpegURL: ffmpeg, ffprobeURL: ffprobe)

        let src = tempDir.appendingPathComponent("rot_src.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-y",
            "-f", "lavfi", "-i", "color=c=black:s=192x108:r=25:d=1",
            "-vf", "drawbox=x=0:y=0:w=96:h=108:color=white:t=fill",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-an",
            src.path
        ])
        let info = try await probe.probe(url: src, includeAudioPackets: false)
        var s = EditSession(sourceURL: src, duration: info.duration, startTime: .zero)
        s.rotateClockwise() // -90 in FastCut convention

        let out = tempDir.appendingPathComponent("rot_out.mp4")
        let plan = CompilationPlanner.makePlan(
            clips: [CompilationClip(url: src, mediaInfo: info, session: s)],
            outputURL: out,
            exportMode: .normalizeEncode,
            normalization: CompilationNormalizationSettings(codec: .h264, resolutionPreset: .autoMatchMajority, fpsPreset: .autoMatchMajority),
            ffmpegAvailable: true
        )
        #expect(plan.resolvedTargetWidth == 108)
        #expect(plan.resolvedTargetHeight == 192)

        let result = try await exporter.export(plan: plan) { _ in }
        let outInfo = try await probe.probe(url: result.outputURL, includeAudioPackets: false)
        #expect(outInfo.primaryVideo?.width == 108)
        #expect(outInfo.primaryVideo?.height == 192)

        // Extract top-center pixel and bottom-center pixel as raw RGB (use 2x2 crop for yuv420p compatibility)
        let topOut = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-i", result.outputURL.path,
            "-frames:v", "1", "-vf", "crop=2:2:54:20", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"
        ])
        let botOut = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-i", result.outputURL.path,
            "-frames:v", "1", "-vf", "crop=2:2:54:170", "-f", "rawvideo", "-pix_fmt", "rgb24", "pipe:1"
        ])
        #expect((topOut.stdout.first ?? 0) > 200)
        #expect((botOut.stdout.first ?? 255) < 50)
    }

    @Test
    func reviewSelectedAudioTrackExcludesUnselectedTrack() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let ffprobe = try #require(ToolLocator.locate("ffprobe"))
        let runner = ProcessRunner()
        let probe = MediaProbe(runner: runner, ffprobeURL: ffprobe)
        let exporter = CompilationExporter(runner: runner, probe: probe, ffmpegURL: ffmpeg, ffprobeURL: ffprobe)

        let src = tempDir.appendingPathComponent("two_audio.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-y",
            "-f", "lavfi", "-i", "testsrc2=duration=2:size=160x90:rate=25",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=2:sample_rate=48000",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=2",
            "-map", "0:v:0", "-map", "1:a:0", "-map", "2:a:0",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-shortest",
            src.path
        ])
        let info = try await probe.probe(url: src, includeAudioPackets: false)
        let silentTrackIndex = try #require(info.audioStreams.last?.index)
        var s = EditSession(sourceURL: src, duration: info.duration, startTime: .zero)
        s.selectedAudioStreamIndices = [silentTrackIndex]

        let out = tempDir.appendingPathComponent("selected_audio_out.mp4")
        let plan = CompilationPlanner.makePlan(
            clips: [CompilationClip(url: src, mediaInfo: info, session: s)],
            outputURL: out,
            exportMode: .normalizeEncode,
            normalization: CompilationNormalizationSettings(codec: .h264, resolutionPreset: .autoMatchMajority, fpsPreset: .autoMatchMajority),
            ffmpegAvailable: true
        )
        let result = try await exporter.export(plan: plan) { _ in }
        let vol = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-i", result.outputURL.path, "-af", "volumedetect", "-f", "null", "-"
        ])
        #expect(vol.stderr.contains("max_volume: -inf dB") || vol.stderr.contains("max_volume: -91."))
    }

    @Test
    func reviewStripMetadataRemovesLocationOnSingleSegmentNormalize() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let ffprobe = try #require(ToolLocator.locate("ffprobe"))
        let runner = ProcessRunner()
        let probe = MediaProbe(runner: runner, ffprobeURL: ffprobe)
        let exporter = CompilationExporter(runner: runner, probe: probe, ffmpegURL: ffmpeg, ffprobeURL: ffprobe)

        let src = tempDir.appendingPathComponent("gps_src.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-y",
            "-f", "lavfi", "-i", "testsrc2=duration=2:size=160x90:rate=25",
            "-metadata", "location=+52.2297+21.0122/",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-an",
            src.path
        ])
        let info = try await probe.probe(url: src, includeAudioPackets: false)
        var s = EditSession(sourceURL: src, duration: info.duration, startTime: .zero)
        s.stripMetadata = true

        let out = tempDir.appendingPathComponent("gps_stripped.mp4")
        let plan = CompilationPlanner.makePlan(
            clips: [CompilationClip(url: src, mediaInfo: info, session: s)],
            outputURL: out,
            exportMode: .normalizeEncode,
            normalization: CompilationNormalizationSettings(codec: .h264, resolutionPreset: .autoMatchMajority, fpsPreset: .autoMatchMajority),
            ffmpegAvailable: true
        )
        let result = try await exporter.export(plan: plan) { _ in }
        let tags = try await runner.run(executableURL: ffprobe, arguments: [
            "-v", "error", "-show_entries", "format_tags", "-of", "json", result.outputURL.path
        ])
        let tagText = String(decoding: tags.stdout, as: UTF8.self)
        #expect(!tagText.contains("52.2297"))
        #expect(!tagText.lowercased().contains("\"location\""))
    }

    @Test
    @MainActor
    func reviewProjectSafetyOfflineEmptyExternalTracksAndMergeOrder() async throws {
        let a = tempDir.appendingPathComponent("A.mp4")
        let b = tempDir.appendingPathComponent("B.mp4")
        let c = tempDir.appendingPathComponent("C.mp4")
        let wav = tempDir.appendingPathComponent("dub.wav")
        let srt = tempDir.appendingPathComponent("sub.srt")
        for url in [a, b, c, wav, srt] {
            try Data("bytes".utf8).write(to: url)
        }

        // 1. Preserves Merge order [B, A]
        let app = AppState(sessionStore: store, settings: AppSettings(userDefaults: defaults), diskCache: nil)
        defer { app.shutdownResources() }
        app.openCompilation(urls: [b, a], folderURL: tempDir, preserveOrder: true)
        #expect(app.compilation.clips.map(\.url.lastPathComponent) == ["B.mp4", "A.mp4"])
        #expect(app.compilation.sortMode == .manual)

        // 2. Exit compilation detaches projectURL so Save cannot overwrite compilation
        let projURL = tempDir.appendingPathComponent("comp.fastcut")
        var sessionA = EditSession(sourceURL: a, duration: t(5))
        sessionA.externalAudioURL = wav
        sessionA.replaceSourceAudioWithExternal = true
        sessionA.externalSubtitleURL = srt
        var sessionB = EditSession(sourceURL: b, duration: t(5))
        sessionB.segments = [] // intentionally emptied!
        let clipA = CompilationClip(url: a, isIncluded: true, session: sessionA)
        let clipB = CompilationClip(url: b, isIncluded: false, session: sessionB)
        _ = app.compilation.restoreFromProject(
            clips: [clipA, clipB],
            activeClipIndex: 0,
            folderURL: tempDir,
            sortMode: .manual,
            exportMode: .streamCopy,
            chapterMode: .none,
            outputContainer: .mp4,
            normalization: CompilationNormalizationSettings()
        )
        try app.saveProject(to: projURL)
        #expect(app.currentProjectURL == projURL.standardizedFileURL)

        // Opening standalone video C closes compilation cleanly
        app.openVideo(url: c)
        #expect(!app.compilation.isActive)
        #expect(app.currentProjectURL == nil)

        // Reopen with clip B deleted -> offline placeholder preserved + external tracks + empty segments
        try FileManager.default.removeItem(at: b)
        let app2 = AppState(sessionStore: store, settings: AppSettings(userDefaults: defaults), diskCache: nil)
        defer { app2.shutdownResources() }
        #expect(app2.openProject(url: projURL))
        #expect(app2.compilation.clips.count == 2)
        #expect(app2.compilation.clips[0].session?.externalAudioURL == wav.standardizedFileURL)
        #expect(app2.compilation.clips[0].session?.replaceSourceAudioWithExternal == true)
        #expect(app2.compilation.clips[0].session?.externalSubtitleURL == srt.standardizedFileURL)
        #expect(app2.compilation.clips[1].isMissing == true)
        #expect(app2.compilation.clips[1].session?.segments.isEmpty == true)

        // Resaving keeps offline clip B in file
        try app2.saveProject(to: projURL)
        let resaved = try FastCutProjectCodec.load(from: projURL)
        #expect(resaved.compilation?.clips.count == 2)
        #expect(resaved.compilation?.clips[1].segments.isEmpty == true)

        // Exiting compilation detaches currentProjectURL
        app2.closeCompilationWorkspace()
        #expect(app2.currentProjectURL == nil)
    }

    @Test
    func reviewHDRWarningAndMixedMediaBlocked() {
        let hdrClip = makeMockClip(name: "hdr.mov", codec: "hevc", pixFmt: "yuv420p10le")
        let hdrVideo = VideoStreamInfo(
            index: 0, codecName: "hevc", width: 1920, height: 1080, pixelFormat: "yuv420p10le",
            bitDepth: 10, rFrameRate: Rational(numerator: 30, denominator: 1), avgFrameRate: Rational(numerator: 30, denominator: 1),
            timeBase: Rational(numerator: 1, denominator: 90_000), hdrFormat: .hdr10
        )
        let hdrInfo = MediaInfo(
            url: hdrClip.url, formatName: "mov", fileSize: 10_000, duration: t(5),
            videoStreams: [hdrVideo], audioStreams: []
        )
        let normPlan = CompilationPlanner.makePlan(
            clips: [CompilationClip(url: hdrClip.url, mediaInfo: hdrInfo)],
            outputURL: tempDir.appendingPathComponent("hdr_out.mp4"),
            exportMode: .normalizeEncode,
            ffmpegAvailable: true
        )
        #expect(normPlan.warnings.contains(where: { $0.shortBadge == "HDR→8-bit" }))

        let audioOnlyURL = tempDir.appendingPathComponent("song.mp3")
        let audioInfo = MediaInfo(
            url: audioOnlyURL, formatName: "mp3", fileSize: 1000, duration: t(5),
            videoStreams: [],
            audioStreams: [AudioStreamInfo(index: 0, codecName: "mp3", sampleRate: 44100, channels: 2)]
        )
        let audioClip = CompilationClip(url: audioOnlyURL, mediaInfo: audioInfo)
        let mixedNorm = CompilationPlanner.makePlan(
            clips: [CompilationClip(url: hdrClip.url, mediaInfo: hdrInfo), audioClip],
            outputURL: tempDir.appendingPathComponent("mixed.mp4"),
            exportMode: .normalizeEncode,
            ffmpegAvailable: true
        )
        #expect(!mixedNorm.canExport)

        let audioOnlyNorm = CompilationPlanner.makePlan(
            clips: [audioClip],
            outputURL: tempDir.appendingPathComponent("audio.mp4"),
            exportMode: .normalizeEncode,
            ffmpegAvailable: true
        )
        #expect(!audioOnlyNorm.canExport)
    }
}
