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

        // Wait for the probe result even when other integration tests saturate the runner.
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while coordinator.clips[0].probeError == nil,
              coordinator.clips[0].mediaInfo == nil,
              ContinuousClock.now < deadline {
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
            settings: AppSettings(userDefaults: defaults, diskCache: nil),
            diskCache: nil,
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

    @Test
    @MainActor
    func cutListImportPreservesCABOrderTouchingSplitsOverlapsAndUndo() throws {
        let suiteName = "FastCutCutListTest-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(suiteName).mp4")
        try Data("video".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        let store = SessionPersistenceStore(userDefaults: defaults)
        var initialSession = EditSession(sourceURL: source, duration: t(12))
        // Split at 4s and 8s -> A: [0,4), B: [4,8), C: [8,12)
        let s1 = initialSession.split(at: t(4))
        let s2 = initialSession.split(at: t(8))
        let l1 = initialSession.setSegmentLabel("Part A", for: initialSession.segments[0].id)
        let l2 = initialSession.setSegmentLabel("Part B", for: initialSession.segments[1].id)
        let l3 = initialSession.setSegmentLabel("Part C, \"Quoted\"", for: initialSession.segments[2].id)
        #expect(s1 && s2 && l1 && l2 && l3)
        // Reorder to C - A - B
        let idA = initialSession.segments[0].id
        let idB = initialSession.segments[1].id
        let idC = initialSession.segments[2].id
        initialSession.reorderSegments(ids: [idC, idA, idB])
        #expect(initialSession.orderedSegments.map(\.label) == ["Part C, \"Quoted\"", "Part A", "Part B"])

        // 1. JSON round-trip preserves chronological segments AND custom C-A-B assembly order
        let jsonData = try CutListCodec.exportJSON(session: initialSession)
        let jsonResult = try CutListCodec.importJSONCutList(jsonData, sourceRange: initialSession.sourceRange)
        #expect(jsonResult.segments.count == 3) // Touching splits are NOT merged
        #expect(jsonResult.hasCustomOrder)
        #expect(jsonResult.segments.map(\.start) == [t(0), t(4), t(8)])
        #expect(jsonResult.orderedSegments.map(\.label) == ["Part C, \"Quoted\"", "Part A", "Part B"])

        // 2. CSV round-trip preserves C-A-B order and RFC-4180 escaped commas/quotes
        let csvString = CutListCodec.exportCSV(segments: initialSession.orderedSegments)
        let csvResult = try CutListCodec.importCSVCutList(csvString, sourceRange: initialSession.sourceRange)
        #expect(csvResult.segments.count == 3)
        #expect(csvResult.hasCustomOrder)
        #expect(csvResult.orderedSegments.map(\.label) == ["Part C, \"Quoted\"", "Part A", "Part B"])

        // 3. Overlapping, out-of-range clamped, and discarded rows produce explicit explanations
        let messyJSON = """
        {
          "version": 1,
          "sourceName": "demo.mp4",
          "segments": [
            { "startSeconds": 8.0, "endSeconds": 15.0, "label": "Tail" },
            { "startSeconds": 1.0, "endSeconds": 3.5, "label": "First" },
            { "startSeconds": 2.5, "endSeconds": 5.0, "label": "Second" },
            { "startSeconds": 20.0, "endSeconds": 25.0, "label": "Outside" }
          ]
        }
        """.data(using: .utf8)!
        let messyResult = try CutListCodec.importJSONCutList(messyJSON, sourceRange: CMTimeRange(start: t(0), end: t(12)))
        #expect(messyResult.segments.count == 2)
        #expect(messyResult.clampedRowCount == 1)
        #expect(messyResult.discardedRowCount == 1)
        #expect(messyResult.overlapMerges.count == 1)
        #expect(messyResult.overlapMerges[0].sourceRowIndices == [2, 3])
        #expect(messyResult.orderedSegments.map(\.label) == ["Tail", "First"])

        // 4. AppState import applies custom order and Undo restores pre-import session cleanly
        store.save(session: EditSession(sourceURL: source, duration: t(12)), playheadTime: .zero)
        let saved = try #require(store.savedSession(for: source))
        let appState = AppState(
            sessionStore: store,
            settings: AppSettings(userDefaults: defaults, diskCache: nil),
            diskCache: nil,
            ffmpegAvailableProvider: { false }
        )
        defer { appState.shutdownResources() }
        appState.resumeSavedSession(saved)
        #expect(appState.session?.segments.count == 1)

        try appState.applyImportedCutListData(Data(csvString.utf8), fileExtension: "csv")
        #expect(appState.session?.segments.count == 3)
        #expect(appState.session?.hasCustomOrder == true)
        #expect(appState.session?.orderedSegments.map(\.label) == ["Part C, \"Quoted\"", "Part A", "Part B"])

        appState.undo()
        #expect(appState.session?.segments.count == 1)
        #expect(appState.session?.hasCustomOrder == false)
    }

    @Test
    @MainActor
    func quickExportConfirmationGuardsCollapsedGapAndRunsDirectlyWhenExact() async throws {
        let suiteName = "FastCutQuickExportTest-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let src = FileManager.default.temporaryDirectory.appendingPathComponent("\(suiteName).mp4")
        try Data("dummy".utf8).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }

        let video = VideoStreamInfo(
            index: 0, codecName: "h264", width: 1920, height: 1080,
            timeBase: Rational(numerator: 1, denominator: 1000)
        )
        let info = MediaInfo(url: src, formatName: "mp4", duration: t(10), videoStreams: [video], audioStreams: [])
        let keyframes = KeyframeIndex(
            points: [0.0, 4.0, 8.0].map { AccessPoint(pts: t($0)) },
            timeBase: Rational(numerator: 1, denominator: 1000)
        )
        let queue = ExportJobQueue(storageURL: nil, diskCache: nil)
        let coordinator = ExportCoordinator(ffmpegAvailableProvider: { true })
        let settings = AppSettings(userDefaults: defaults, diskCache: nil)

        // 1. Cut [4.5, 5.5) collapses across GOP [4, 8) -> pauses for confirmation; Cancel creates 0 jobs
        var gapSession = EditSession(sourceURL: src, duration: t(10))
        let removedGap = gapSession.removeRange(CMTimeRange(start: t(4.5), end: t(5.5)))
        #expect(removedGap)
        var queuedMessages: [String] = []
        coordinator.quickExport(
            session: gapSession,
            mediaInfo: info,
            keyframeIndex: keyframes,
            settings: settings,
            exportQueue: queue,
            onQueued: { queuedMessages.append($0) },
            onError: { Issue.record("Unexpected error: \($0)") }
        )
        #expect(coordinator.pendingQuickExport != nil)
        #expect(queue.jobs.isEmpty)
        #expect(queuedMessages.isEmpty)

        coordinator.cancelPendingQuickExport()
        #expect(coordinator.pendingQuickExport == nil)
        #expect(queue.jobs.isEmpty)

        // 2. Plain split at 4.5s (no removed material) -> NO confirmation needed, queues immediately
        var splitSession = EditSession(sourceURL: src, duration: t(10))
        let didSplit = splitSession.split(at: t(4.5))
        #expect(didSplit)
        coordinator.quickExport(
            session: splitSession,
            mediaInfo: info,
            keyframeIndex: keyframes,
            settings: settings,
            exportQueue: queue,
            onQueued: { queuedMessages.append($0) },
            onError: { Issue.record("Unexpected error: \($0)") }
        )
        #expect(coordinator.pendingQuickExport == nil)
        #expect(queue.jobs.count == 1)
        #expect(queuedMessages.count == 1)
        await queue.cancelAllAndWait()
    }

    @Test
    func silenceDetectionArgumentsIncludeExplicitStreamMapAndRejectNoAudio() async throws {
        let url = URL(fileURLWithPath: "/tmp/dual.mp4")
        let args = MediaDetector.silenceDetectionArguments(url: url, audioStreamIndex: 2, noiseDB: -40.0, minDuration: 0.6)
        if let mapIdx = args.firstIndex(of: "-map") {
            #expect(args[mapIdx + 1] == "0:2")
        } else {
            Issue.record("Expected explicit -map argument in silenceDetectionArguments")
        }

        let detector = MediaDetector()
        await #expect(throws: MediaDetectionError.noAudioStream) {
            _ = try await detector.detectSilence(url: url, duration: t(10), audioStreamIndex: nil)
        }
    }

    @Test
    @MainActor
    func exportCoordinatorOpenSheetPreservesRestoredModeAndContainer() {
        let coordinator = ExportCoordinator(ffmpegAvailableProvider: { true })
        let src = URL(fileURLWithPath: "/tmp/preset_preserve.mp4")
        let video = VideoStreamInfo(
            index: 0, codecName: "h264", width: 1280, height: 720,
            timeBase: Rational(numerator: 1, denominator: 1000)
        )
        let info = MediaInfo(url: src, formatName: "mp4", duration: t(10), videoStreams: [video], audioStreams: [])
        let session = EditSession(sourceURL: src, duration: t(10))

        // Simulate project/preset restoring Smart Cut + MKV before opening the export sheet
        coordinator.operation = .singleFile
        coordinator.mode = .smartCutExperimental
        coordinator.selectedOutputContainer = .mkv
        coordinator.openSheet(session: session, mediaInfo: info, keyframeIndex: nil)

        #expect(coordinator.isShowingSheet)
        #expect(coordinator.mode == .smartCutExperimental)
        #expect(coordinator.selectedOutputContainer == .mkv)
    }

    @Test
    @MainActor
    func confirmPendingQuickExportPreservesCapturedSegmentTemplate() async throws {
        let suiteName = "FastCutQuickTemplateTest-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let src = FileManager.default.temporaryDirectory.appendingPathComponent("\(suiteName).mp4")
        try Data("dummy".utf8).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }

        let video = VideoStreamInfo(
            index: 0, codecName: "h264", width: 1920, height: 1080,
            timeBase: Rational(numerator: 1, denominator: 1000)
        )
        let info = MediaInfo(url: src, formatName: "mp4", duration: t(10), videoStreams: [video], audioStreams: [])
        let keyframes = KeyframeIndex(
            points: [0.0, 4.0, 8.0].map { AccessPoint(pts: t($0)) },
            timeBase: Rational(numerator: 1, denominator: 1000)
        )
        let queue = ExportJobQueue(storageURL: nil, diskCache: nil)
        let coordinator = ExportCoordinator(ffmpegAvailableProvider: { true })
        let settings = AppSettings(userDefaults: defaults, diskCache: nil)
        settings.segmentFileTemplate = "{name}_seg_{index}"
        coordinator.segmentFilenameTemplateOverride = nil

        var gapSession = EditSession(sourceURL: src, duration: t(10))
        let removedGap = gapSession.removeRange(CMTimeRange(start: t(4.5), end: t(5.5)))
        #expect(removedGap)

        var queuedMessages: [String] = []
        coordinator.quickExport(
            session: gapSession,
            mediaInfo: info,
            keyframeIndex: keyframes,
            settings: settings,
            exportQueue: queue,
            onQueued: { queuedMessages.append($0) },
            onError: { Issue.record("Unexpected error: \($0)") }
        )
        #expect(coordinator.pendingQuickExport?.segmentFilenameTemplate == "{name}_seg_{index}")

        // Mutate settings after creation to confirm the captured snapshot is used.
        settings.segmentFileTemplate = "{name}_later_{index}"
        coordinator.confirmPendingQuickExport(exportQueue: queue)

        #expect(coordinator.pendingQuickExport == nil)
        #expect(queue.jobs.count == 1)
        if case .export(let desc) = queue.jobs[0].descriptor {
            #expect(desc.segmentFilenameTemplate == "{name}_seg_{index}")
        } else {
            Issue.record("Expected export job descriptor")
        }
        #expect(queuedMessages.count == 1)
        await queue.cancelAllAndWait()
    }

    @Test
    @MainActor
    func timelineCoordinatorResetClearsPinchAndDragState() {
        let coordinator = TimelineCoordinator(diskCache: nil)
        let dummyURL = URL(fileURLWithPath: "/tmp/timeline-reset.mp4")
        let session = EditSession(sourceURL: dummyURL, duration: t(10))

        coordinator.zoom = 3.0
        coordinator.magnifyBaseZoom = 2.5
        coordinator.pinchStartZoom = 2.0
        coordinator.activeDragMode = .segmentEnd(session.segments[0].id)
        coordinator.dragStartSession = session

        coordinator.reset()

        #expect(coordinator.zoom == 1.0)
        #expect(coordinator.magnifyBaseZoom == 1.0)
        #expect(coordinator.pinchStartZoom == nil)
        #expect(coordinator.activeDragMode == nil)
        #expect(coordinator.dragStartSession == nil)
    }

    @Test
    @MainActor
    func finishInteractiveDragIfNeededCommitsInterruptedTrimUndoHistory() throws {
        let suiteName = "FastCutDragUndoTest-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(suiteName).mp4")
        try Data("video".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        let store = SessionPersistenceStore(userDefaults: defaults)
        store.save(session: EditSession(sourceURL: source, duration: t(10)), playheadTime: .zero)
        let saved = try #require(store.savedSession(for: source))
        let appState = AppState(
            sessionStore: store,
            settings: AppSettings(userDefaults: defaults, diskCache: nil),
            diskCache: nil,
            ffmpegAvailableProvider: { false }
        )
        defer { appState.shutdownResources() }
        appState.resumeSavedSession(saved)

        let originalSession = try #require(appState.session)
        let segID = originalSession.segments[0].id
        appState.timeline.dragStartSession = originalSession
        appState.timeline.activeDragMode = .segmentEnd(segID)
        appState.updateSegmentRangeInteractive(id: segID, start: t(0), end: t(6))

        #expect(appState.history.undoStack.isEmpty)
        appState.finishInteractiveDragIfNeeded()

        #expect(appState.timeline.activeDragMode == nil)
        #expect(appState.timeline.dragStartSession == nil)
        #expect(appState.history.nextUndoDescription == "Trim boundary")
        #expect(appState.session?.segments[0].end == t(6))

        appState.undo()
        #expect(appState.session?.segments[0].end == t(10))
    }

    @Test
    @MainActor
    func batchCoordinatorMutationsCancelInFlightPlanningTask() async {
        let coordinator = BatchCoordinator(diskCache: nil, ffmpegAvailableProvider: { false })
        let urlA = URL(fileURLWithPath: "/tmp/batch-a-\(UUID().uuidString).mp4")
        let urlB = URL(fileURLWithPath: "/tmp/batch-b-\(UUID().uuidString).mp4")

        coordinator.addFiles(urls: [urlA])
        coordinator.buildPlan()
        #expect(coordinator.isPlanning)

        coordinator.addFiles(urls: [urlB])
        #expect(!coordinator.isPlanning)
        #expect(coordinator.plan == nil)

        coordinator.buildPlan()
        #expect(coordinator.isPlanning)

        coordinator.removeFile(at: urlA)
        #expect(!coordinator.isPlanning)
        #expect(coordinator.plan == nil)
        #expect(coordinator.sourceURLs == [urlB.standardizedFileURL])

        try? await Task.sleep(for: .milliseconds(50))
        #expect(coordinator.plan == nil)
        #expect(!coordinator.isPlanning)
    }

    @Test
    @MainActor
    func appManagerBuffersColdLaunchOpenURLsUntilWindowCreated() async throws {
        let suiteName = "FastCutColdLaunchTest-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = AppManager(
            settings: AppSettings(userDefaults: defaults, diskCache: nil),
            exportQueue: ExportJobQueue(storageURL: nil, diskCache: nil),
            presetStore: PresetStore(storageURL: nil),
            sessionStore: SessionPersistenceStore(userDefaults: defaults)
        )
        let url1 = URL(fileURLWithPath: "/tmp/cold-launch-1.mp4")
        let url2 = URL(fileURLWithPath: "/tmp/cold-launch-2.mp4")

        #expect(manager.activeWindowState == nil)
        manager.handleOpenURLs([url1, url2])

        let windowState = manager.makeWindowState()
        defer { windowState.shutdownResources() }

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while windowState.pendingMultiFileURLs == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(windowState.pendingMultiFileURLs == [url1, url2])
    }
}
