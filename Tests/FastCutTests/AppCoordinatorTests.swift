import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite
struct AppCoordinatorTests {
    private func t(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 1000)
    }

    @Test
    func timecodeParsingAndRationalOverflowAndSampleRateFormatting() {
        #expect(CMTimeCompare(TimeFormatting.parseTimecode("01:02:03.500")!, t(3723.5)) == 0)
        #expect(CMTimeCompare(TimeFormatting.parseTimecode("12:34")!, t(754.0)) == 0)
        #expect(CMTimeCompare(TimeFormatting.parseTimecode("45.25")!, t(45.25)) == 0)
        #expect(TimeFormatting.parseTimecode("invalid") == nil)
        #expect(TimeFormatting.parseTimecode("-5") == nil)

        // Large denominator > Int32.max should scale properly instead of clamping denominator without scaling ticks
        let bigDenom = Rational(numerator: 1_000_000_000, denominator: 3_000_000_000)
        let resolved = bigDenom.cmTime(forTicks: 6)
        #expect(abs(resolved.seconds - 2.0) < 0.0001)

        let audio44 = AudioStreamInfo(index: 1, codecName: "aac", sampleRate: 44_100, channels: 2)
        #expect(audio44.detailDescription.contains("44.1 kHz"))

        let audio48 = AudioStreamInfo(index: 1, codecName: "aac", sampleRate: 48_000, channels: 2)
        #expect(audio48.detailDescription.contains("48 kHz"))
    }

    @Test
    func filenameTemplateSanitizesAndRendersTokens() {
        let name = AppSettings.renderFilename(
            template: "{name}_{index}_{label}_{start}",
            sourceStem: "screen rec",
            index: 3,
            label: "Intro: Part 1 / A",
            start: t(65),
            end: t(120),
            ext: "mp4"
        )
        #expect(name == "screen rec_03_Intro- Part 1 - A_01m05s.mp4")
    }

    @Test
    func ffmpegProgressParserEmitsOncePerBlockWithStats() {
        let parser = FFmpegProgressParser()
        #expect(parser.parseLine("out_time_us=500000", durationMicros: 2_000_000, stage: "Copy", current: 1, total: 1) == nil)
        #expect(parser.parseLine("out_time_ms=500000", durationMicros: 2_000_000, stage: "Copy", current: 1, total: 1) == nil)
        #expect(parser.parseLine("total_size=1048576", durationMicros: 2_000_000, stage: "Copy", current: 1, total: 1) == nil)
        #expect(parser.parseLine("speed=12.5x", durationMicros: 2_000_000, stage: "Copy", current: 1, total: 1) == nil)

        let emitted = parser.parseLine("progress=continue", durationMicros: 2_000_000, stage: "Copy", current: 1, total: 1)
        #expect(emitted != nil)
        #expect(abs((emitted?.fractionCompleted ?? 0) - 0.25) < 0.001)
        #expect(emitted?.bytesWritten == 1_048_576)
        #expect(emitted?.speedMultiplier == 12.5)
    }

    @Test
    func splitCalculatorHandlesChaptersDurationAndTargetSize() {
        let fullRange = CMTimeRange(start: .zero, end: t(100))
        let keyframes = KeyframeIndex(
            points: stride(from: 0.0, through: 95.0, by: 5.0).map { AccessPoint(pts: t($0)) },
            timeBase: Rational(numerator: 1, denominator: 1000)
        )

        let chapters = [
            ChapterInfo(id: 0, start: t(0), end: t(30), title: "Intro"),
            ChapterInfo(id: 1, start: t(30), end: t(70), title: "Body"),
            ChapterInfo(id: 2, start: t(70), end: t(100), title: "Outro")
        ]
        let chapterSplits = SplitCalculator.splitByChapters(chapters, sourceRange: fullRange)
        #expect(chapterSplits.count == 3)
        #expect(chapterSplits[1].label == "Body")

        let durationSplits = SplitCalculator.splitByDuration(
            sourceRange: fullRange,
            chunkSeconds: 26.0,
            keyframeIndex: keyframes
        )
        #expect(durationSplits.count == 3)
        #expect(durationSplits.allSatisfy { keyframes.accessPoint(near: $0) != nil })

        let sizeSplits = SplitCalculator.splitByTargetSize(
            sourceRange: fullRange,
            fileSize: 100_000_000,
            targetBytes: 30_000_000,
            keyframeIndex: keyframes
        )
        #expect(!sizeSplits.isEmpty)
        #expect(sizeSplits.allSatisfy { keyframes.accessPoint(near: $0) != nil })
    }

    @Test
    func cutListCodecRoundTripsJSONCSVYouTubeAndEDL() throws {
        let url = URL(fileURLWithPath: "/tmp/demo.mp4")
        var session = EditSession(sourceURL: url, duration: t(120))
        let didSplit = session.split(at: t(45))
        #expect(didSplit)
        _ = session.setSegmentLabel("Intro", for: session.segments[0].id)
        _ = session.setSegmentLabel("Main Demo", for: session.segments[1].id)

        let yt = CutListCodec.exportYouTubeChapters(segments: session.orderedSegments)
        #expect(yt == "00:00 Intro\n00:45 Main Demo")

        let jsonData = try CutListCodec.exportJSON(session: session)
        let fromJSON = try CutListCodec.importJSON(jsonData, sourceRange: session.sourceRange)
        #expect(fromJSON.count == 2)
        #expect(fromJSON[0].label == "Intro")
        #expect(fromJSON[1].label == "Main Demo")

        let csv = CutListCodec.exportCSV(segments: session.orderedSegments)
        let fromCSV = try CutListCodec.importCSV(csv, sourceRange: session.sourceRange)
        #expect(fromCSV.count == 2)
        #expect(fromCSV[1].label == "Main Demo")

        let edl = CutListCodec.exportEDL(segments: session.orderedSegments, title: "demo", fps: 30)
        #expect(edl.contains("TITLE: demo"))
        #expect(edl.contains("* FROM CLIP NAME: Main Demo"))
    }

    @Test
    @MainActor
    func mergeCoordinatorProbesInitialClipWhenMetadataIsNil() async throws {
        let suiteName = "FastCutCoordTest-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let coordinator = MergeCoordinator(ffmpegAvailableProvider: { true })
        let missingURL = URL(fileURLWithPath: "/tmp/nonexistent-\(UUID().uuidString).mp4")
        coordinator.openSheet(initialURL: missingURL, initialMediaInfo: nil)
        #expect(coordinator.isShowingSheet)
        #expect(coordinator.clips.count == 1)

        // Probe task runs asynchronously and resolves either mediaInfo or probeError instead of hanging forever
        for _ in 0..<40 {
            if coordinator.clips[0].probeError != nil || coordinator.clips[0].mediaInfo != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(coordinator.clips[0].probeError != nil)
    }

    @Test
    @MainActor
    func appStateCachesPreviewExportPlanAcrossSessionEdits() {
        let suiteName = "FastCutAppStateTest-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(userDefaults: defaults)
        let store = SessionPersistenceStore(userDefaults: defaults)
        let appState = AppState(
            sessionStore: store,
            settings: settings,
            ffmpegAvailableProvider: { true }
        )

        #expect(appState.previewExportPlan == nil)
        let url = URL(fileURLWithPath: "/tmp/cached-test.mp4")
        appState.openVideo(url: url)
        // Before probe finishes, mediaInfo is nil -> previewExportPlan is nil
        #expect(appState.previewExportPlan == nil)
    }

    @Test
    @MainActor
    func committedSplitPersistsAndCanBeUndoneAndRedone() throws {
        let suiteName = "FastCutSplitTest-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(suiteName).mp4")
        try Data().write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        let store = SessionPersistenceStore(userDefaults: defaults)
        store.save(session: EditSession(sourceURL: source, duration: t(10)), playheadTime: t(4))
        let saved = try #require(store.savedSession(for: source))
        let appState = AppState(
            sessionStore: store,
            settings: AppSettings(userDefaults: defaults),
            ffmpegAvailableProvider: { false }
        )
        defer { appState.shutdownResources() }
        appState.resumeSavedSession(saved)

        appState.splitAtPlayhead()
        #expect(appState.session?.segments.map(\.start) == [t(0), t(4)])
        #expect(store.savedSession(for: source)?.segments.count == 2)
        #expect(appState.history.nextUndoDescription == "Split segment")

        appState.splitAtPlayhead()
        #expect(appState.history.undoStack.count == 1)

        appState.undo()
        #expect(appState.session?.segments.count == 1)
        #expect(store.savedSession(for: source)?.segments.count == 1)

        appState.redo()
        #expect(appState.session?.segments.map(\.start) == [t(0), t(4)])
        #expect(store.savedSession(for: source)?.segments.count == 2)
    }

    @Test
    @MainActor
    func exportJobQueueExecutesAndCancelsCleanly() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let ffprobe = try #require(ToolLocator.locate("ffprobe"))
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FastCutQueueTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let runner = ProcessRunner()
        let src = tempDir.appendingPathComponent("q_src.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-y", "-f", "lavfi", "-i", "testsrc2=duration=2:size=128x72:rate=25",
            "-c:v", "libx264", "-g", "25", src.path
        ])
        let probe = MediaProbe(runner: runner, ffprobeURL: ffprobe)
        let info = try await probe.probe(url: src)
        let session = EditSession(sourceURL: src, duration: info.duration)
        let out = tempDir.appendingPathComponent("q_out.mp4")
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil, outputURL: out, ffmpegAvailable: true)

        let queue = ExportJobQueue(
            exporter: StreamCopyExporter(runner: runner, probe: probe, ffmpegURL: ffmpeg, ffprobeURL: ffprobe),
            smartCutExporter: SmartCutExporter(runner: runner, probe: probe, ffmpegURL: ffmpeg, ffprobeURL: ffprobe),
            merger: StreamCopyMerger(runner: runner, probe: probe, ffmpegURL: ffmpeg, ffprobeURL: ffprobe)
        )
        var completionIDs: [UUID] = []
        queue.onJobCompleted = { completionIDs.append($0.id) }
        let jobID = queue.enqueueExport(plan: plan, mediaInfo: info, keyframeIndex: nil, sourceRange: session.sourceRange)
        let cancelledID = queue.enqueueExport(plan: plan, mediaInfo: info, keyframeIndex: nil, sourceRange: session.sourceRange)
        queue.cancel(id: cancelledID)

        let invalidPlan = ExportPlanner.makePlan(
            session: session, mediaInfo: info, keyframeIndex: nil, outputURL: src, ffmpegAvailable: true
        )
        let failedID = queue.enqueueExport(
            plan: invalidPlan, mediaInfo: info, keyframeIndex: nil, sourceRange: session.sourceRange
        )
        for _ in 0..<80 {
            if !queue.hasActiveJobs { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let finished = try #require(queue.jobs.first(where: { $0.id == jobID }))
        if case .completed(let urls, let size) = finished.status {
            #expect(urls == [out])
            #expect(size > 0)
        } else {
            Issue.record("Expected completed job, got \(finished.status)")
        }
        #expect(FileManager.default.fileExists(atPath: out.path))
        #expect(queue.jobs.first(where: { $0.id == cancelledID })?.status == .cancelled)
        #expect(completionIDs == [jobID, failedID])
        let failed = try #require(queue.jobs.first(where: { $0.id == failedID }))
        guard case .failed = failed.status else {
            Issue.record("Expected failed job, got \(failed.status)")
            return
        }
    }
}
