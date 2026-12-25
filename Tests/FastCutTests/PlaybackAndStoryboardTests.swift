import AVFoundation
import CoreMedia
import CryptoKit
import Darwin
import Foundation
import Testing
@testable import FastCut

@Suite("PlaybackAndStoryboardTests")
struct PlaybackAndStoryboardTests {
    private static func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func currentRSSMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }

    private static func sha256Hex(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Generates an MKV fixture containing H.264 video, 2 audio tracks (eng + pol), and an embedded SRT subtitle track.
    private static func generateMKVWithAudioAndSubtitles(at url: URL, srtURL: URL, durationSec: Double = 6.0) async throws {
        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let srtContent = """
        1
        00:00:00,200 --> 00:00:02,500
        First MKV Subtitle Line

        2
        00:00:02,800 --> 00:00:05,500
        Second MKV Subtitle Line
        """
        try srtContent.write(to: srtURL, atomically: true, encoding: .utf8)

        let runner = ProcessRunner()
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=\(durationSec)",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=\(durationSec)",
            "-f", "lavfi", "-i", "sine=f=880:r=48000:d=\(durationSec)",
            "-i", srtURL.path,
            "-map", "0:v:0", "-map", "1:a:0", "-map", "2:a:0", "-map", "3:s:0",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "25",
            "-c:a", "aac", "-b:a", "96k",
            "-c:s", "srt",
            "-metadata:s:a:0", "language=eng",
            "-metadata:s:a:1", "language=pol",
            "-metadata:s:s:0", "language=eng",
            url.path
        ])
    }

    private static func generateWebMVP9Opus(at url: URL, durationSec: Double = 4.0) async throws {
        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let runner = ProcessRunner()
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=480x270:rate=25:duration=\(durationSec)",
            "-f", "lavfi", "-i", "sine=f=520:r=48000:d=\(durationSec)",
            "-c:v", "libvpx-vp9", "-crf", "32", "-b:v", "0", "-deadline", "realtime", "-cpu-used", "6", "-g", "25",
            "-c:a", "libopus", "-b:a", "64k",
            url.path
        ])
    }

    private static func generateMPEGTS(at url: URL, durationSec: Double = 4.0) async throws {
        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let runner = ProcessRunner()
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=480x270:rate=25:duration=\(durationSec)",
            "-f", "lavfi", "-i", "sine=f=600:r=48000:d=\(durationSec)",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "25",
            "-c:a", "aac", "-b:a", "96k",
            url.path
        ])
    }

    /// Reads 1 RGB frame at `timeSec` via ffmpeg and returns average (R, G, B) in 0...255.
    private static func dominantRGB(of url: URL, atSeconds timeSec: Double) async throws -> (r: Double, g: Double, b: Double) {
        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let runner = ProcessRunner()
        let out = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-v", "error",
            "-ss", String(format: "%.3f", timeSec),
            "-i", url.path,
            "-frames:v", "1",
            "-vf", "scale=16:16",
            "-pix_fmt", "rgb24",
            "-f", "rawvideo",
            "pipe:1"
        ])
        let bytes = [UInt8](out.stdout)
        #expect(bytes.count >= 16 * 16 * 3)
        var rSum = 0.0
        var gSum = 0.0
        var bSum = 0.0
        let count = Double(bytes.count / 3)
        for i in stride(from: 0, to: bytes.count - 2, by: 3) {
            rSum += Double(bytes[i])
            gSum += Double(bytes[i + 1])
            bSum += Double(bytes[i + 2])
        }
        return (rSum / count, gSum / count, bSum / count)
    }

    // MARK: - 04.1 Playback Backend Architecture Evaluation & Benchmark

    @MainActor
    @Test
    func evaluationBenchmarkMKVWebMTSAndLibMPVProbe() async throws {
        let tempDir = try Self.makeTempDir("fastcut-041-eval")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srtURL = tempDir.appendingPathComponent("subs.srt")
        let mkvURL = tempDir.appendingPathComponent("sample.mkv")
        let webmURL = tempDir.appendingPathComponent("sample.webm")
        let tsURL = tempDir.appendingPathComponent("sample.ts")

        try await Self.generateMKVWithAudioAndSubtitles(at: mkvURL, srtURL: srtURL, durationSec: 5.0)
        try await Self.generateWebMVP9Opus(at: webmURL, durationSec: 4.0)
        try await Self.generateMPEGTS(at: tsURL, durationSec: 4.0)

        let mpvProbe = LibMPVProbe.detectInstalledLibrary()
        #expect(!mpvProbe.reason.isEmpty)

        let probe = MediaProbe()
        let engine = FFmpegContinuousPlaybackEngine()
        defer { engine.shutdown() }

        let frameExtractor = FramePreviewExtractor()
        let rssBefore = Self.currentRSSMB()
        var metricsReport: [String] = ["LIBMPV_AVAILABLE=\(mpvProbe.isAvailable) (\(mpvProbe.reason))"]

        for (label, url) in [("MKV_H264", mkvURL), ("WEBM_VP9", webmURL), ("TS_H264", tsURL)] {
            let info = try await probe.probe(url: url)
            #expect(!info.isAVPlayerNativelyPlayable)

            let loadStart = CFAbsoluteTimeGetCurrent()
            let loaded = await engine.load(mediaInfo: info, initialTime: .zero, audioStreamIndex: info.primaryAudio?.index)
            let loadMs = (CFAbsoluteTimeGetCurrent() - loadStart) * 1000.0
            #expect(loaded)
            #expect(engine.diagnostics.tempDiskBytes == 0)

            engine.play()
            try await Task.sleep(for: .milliseconds(200))

            let seekStart = CFAbsoluteTimeGetCurrent()
            let seeked = await engine.seekAndWait(to: CMTime(seconds: 2.0, preferredTimescale: 600))
            let seekMs = (CFAbsoluteTimeGetCurrent() - seekStart) * 1000.0
            #expect(seeked)
            #expect(abs(engine.currentTime.seconds - 2.0) <= 0.25)

            // Baseline comparison: single-frame extractor latency
            let feStart = CFAbsoluteTimeGetCurrent()
            let feData = try? await frameExtractor.extractFrameData(url: url, at: CMTime(seconds: 1.5, preferredTimescale: 600))
            let feMs = (CFAbsoluteTimeGetCurrent() - feStart) * 1000.0
            #expect(feData != nil)

            metricsReport.append(String(
                format: "%@: startupMs=%.1f seekMs=%.1f framesDecoded=%d frameExtractorMs=%.1f tempDiskBytes=%lld avSyncDeltaMs=%.1f",
                label,
                loadMs,
                seekMs,
                engine.diagnostics.framesDecoded,
                feMs,
                engine.diagnostics.tempDiskBytes,
                engine.diagnostics.lastAVSyncDeltaMs ?? 0
            ))
            engine.shutdown()
            #expect(engine.diagnostics.activeChildPIDs.isEmpty)
        }

        // Measure temporary MOV remux footprint vs continuous engine (0 bytes)
        let mkvInfo = try await probe.probe(url: mkvURL)
        #expect(PreviewRemuxer.canRemuxForNativePreview(mkvInfo))
        let remuxStart = CFAbsoluteTimeGetCurrent()
        let movPreview = try await PreviewRemuxer().createPreviewMOV(for: mkvInfo)
        defer { try? FileManager.default.removeItem(at: movPreview) }
        let remuxMs = (CFAbsoluteTimeGetCurrent() - remuxStart) * 1000.0
        let remuxSize = (try FileManager.default.attributesOfItem(atPath: movPreview.path)[.size] as? NSNumber)?.int64Value ?? 0
        #expect(remuxSize > 0)

        let rssAfter = Self.currentRSSMB()
        metricsReport.append(String(
            format: "REMUX_BASELINE_MKV: remuxMs=%.1f tempDiskBytes=%lld rssDeltaMB=%.1f",
            remuxMs,
            remuxSize,
            max(0, rssAfter - rssBefore)
        ))
        print("04.1_EVAL_METRICS:\n" + metricsReport.joined(separator: "\n"))
    }

    // MARK: - 04.2 Continuous Playback Controller, Tracks, Subtitles, Cleanup & Source Safety

    @MainActor
    @Test
    func continuousPlaybackMKVWebMTSSubtitlesRatesStepAndZeroLeaks() async throws {
        let tempDir = try Self.makeTempDir("fastcut-042-playback")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srtURL = tempDir.appendingPathComponent("captions.srt")
        let mkvURL = tempDir.appendingPathComponent("continuous.mkv")
        let webmURL = tempDir.appendingPathComponent("continuous.webm")
        let tsURL = tempDir.appendingPathComponent("continuous.ts")

        try await Self.generateMKVWithAudioAndSubtitles(at: mkvURL, srtURL: srtURL, durationSec: 6.0)
        try await Self.generateWebMVP9Opus(at: webmURL, durationSec: 4.0)
        try await Self.generateMPEGTS(at: tsURL, durationSec: 4.0)

        let mkvHashBefore = try Self.sha256Hex(of: mkvURL)
        let webmHashBefore = try Self.sha256Hex(of: webmURL)
        let tsHashBefore = try Self.sha256Hex(of: tsURL)

        let suiteName = "FastCutPlaybackTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(userDefaults: defaults, diskCache: nil)
        settings.nonNativePlaybackPreference = .continuousEngine

        let state = AppState(
            sessionStore: SessionPersistenceStore(userDefaults: defaults),
            settings: settings,
            exportQueue: ExportJobQueue(storageURL: nil, diskCache: nil),
            presetStore: PresetStore(storageURL: tempDir.appendingPathComponent("presets.json")),
            diskCache: nil
        )
        defer { state.shutdownResources() }

        // Open MKV -> must use ffmpegContinuous without creating ANY temporary .mov remux
        state.openVideo(url: mkvURL)
        for _ in 0..<120 {
            if state.mediaInfo != nil && state.playbackController.backendKind == .ffmpegContinuous && state.playbackController.status == .ready {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(state.playbackController.backendKind == .ffmpegContinuous)
        #expect(state.playbackController.status == .ready)
        #expect(!state.playbackController.isPreviewOnly)
        #expect(state.playbackController.continuousEngine.diagnostics.tempDiskBytes == 0)

        // Check audio tracks (eng + pol) and subtitle tracks (embedded SRT + Off)
        #expect(state.playbackController.availableAudioOptions.count == 2)
        #expect(state.playbackController.availableSubtitleTracks.contains { $0.streamIndex != nil })

        // Select embedded SRT subtitle and seek to 1.0s & 3.5s
        let embeddedCandidate = state.playbackController.availableSubtitleTracks.first { $0.streamIndex != nil }
        let embeddedSub = try #require(embeddedCandidate)
        _ = await state.playbackController.continuousEngine.seekAndWait(to: CMTime(seconds: 1.0, preferredTimescale: 600))
        state.playbackController.selectSubtitleTrack(id: embeddedSub.id)
        for _ in 0..<60 {
            if state.playbackController.activeSubtitleText != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(state.playbackController.activeSubtitleText?.contains("First MKV Subtitle Line") == true)

        _ = await state.playbackController.continuousEngine.seekAndWait(to: CMTime(seconds: 3.5, preferredTimescale: 600))
        for _ in 0..<40 {
            if state.playbackController.activeSubtitleText?.contains("Second MKV Subtitle Line") == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(state.playbackController.activeSubtitleText?.contains("Second MKV Subtitle Line") == true)

        // Frame stepping & playback rates & audio switching
        let beforeStep = state.playbackController.currentTime.seconds
        state.playbackController.stepFrames(1)
        try await Task.sleep(for: .milliseconds(150))
        #expect(state.playbackController.currentTime.seconds >= beforeStep)

        state.setPlaybackRate(2.0)
        #expect(state.playbackController.playbackRate == 2.0)
        state.selectPreviewAudioTrack(at: 1)
        #expect(state.playbackController.selectedPreviewAudioIndex == 1)

        // Switch to WebM and MPEG-TS -> continuous playback succeeds on all
        for url in [webmURL, tsURL] {
            state.openVideo(url: url)
            for _ in 0..<120 {
                if state.sourceURL?.standardizedFileURL == url.standardizedFileURL,
                   state.playbackController.backendKind == .ffmpegContinuous,
                   state.playbackController.status == .ready {
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(state.playbackController.backendKind == .ffmpegContinuous)
            #expect(state.playbackController.status == .ready)
        }

        // SubtitleParser unit checks for WebVTT, ASS, SRT & bitmap argument generation
        let vttCues = SubtitleParser.parseWebVTT("WEBVTT\n\n00:00:01.000 --> 00:00:02.500\n<b>Hello VTT</b>")
        #expect(vttCues.count == 1)
        #expect(vttCues[0].text == "Hello VTT")

        let assURL = tempDir.appendingPathComponent("sample.ass")
        let assContent = """
        [Script Info]
        ScriptType: v4.00+

        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,2,2,10,10,10,1

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.50,0:00:03.00,Default,,0,0,0,,Line 1\\NLine 2
        """
        try assContent.write(to: assURL, atomically: true, encoding: .utf8)
        let assCues = try await SubtitleParser.loadCues(fromExternalURL: assURL)
        #expect(assCues.count == 1)
        #expect(assCues[0].text == "Line 1\nLine 2")

        let bitmapArgs = FFmpegContinuousPlaybackEngine.videoDecodeArguments(
            url: mkvURL,
            startTime: .zero,
            width: 640,
            height: 360,
            fps: 25,
            bitmapSubtitleStreamIndex: 2,
            useHardwareAccel: false
        )
        #expect(bitmapArgs.contains("-filter_complex"))
        #expect(bitmapArgs.joined(separator: " ").contains("[0:v:0][0:2]overlay"))

        // Shutdown cleans up all child PIDs without modifying source files
        state.shutdownResources()
        #expect(state.playbackController.continuousEngine.diagnostics.activeChildPIDs.isEmpty)
        #expect(try Self.sha256Hex(of: mkvURL) == mkvHashBefore)
        #expect(try Self.sha256Hex(of: webmURL) == webmHashBefore)
        #expect(try Self.sha256Hex(of: tsURL) == tsHashBefore)
    }

    // MARK: - 04.3 Visual Storyboard C-A-B Reordering, Undo/Redo, Selection Sync & Export

    @MainActor
    @Test
    func storyboardCABReorderingUndoSelectionProjectRoundTripAndExportOrder() async throws {
        let tempDir = try Self.makeTempDir("fastcut-043-storyboard")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let runner = ProcessRunner()

        // Generate 6s H.264 clip: [0..2s) PURE RED (A), [2..4s) PURE GREEN (B), [4..6s) PURE BLUE (C), 2s closed GOPs
        let srcURL = tempDir.appendingPathComponent("rgb_abc.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "color=red:s=320x180:r=25:d=2",
            "-f", "lavfi", "-i", "color=lime:s=320x180:r=25:d=2",
            "-f", "lavfi", "-i", "color=blue:s=320x180:r=25:d=2",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=6",
            "-filter_complex", "[0:v][1:v][2:v]concat=n=3:v=1:a=0[v]",
            "-map", "[v]", "-map", "3:a",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "50", "-keyint_min", "50", "-sc_threshold", "0",
            "-c:a", "aac", "-b:a", "96k",
            srcURL.path
        ])

        let suiteName = "FastCutStoryboardTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(
            sessionStore: SessionPersistenceStore(userDefaults: defaults),
            settings: AppSettings(userDefaults: defaults, diskCache: nil),
            exportQueue: ExportJobQueue(storageURL: nil, diskCache: nil),
            presetStore: PresetStore(storageURL: tempDir.appendingPathComponent("p.json")),
            diskCache: nil
        )
        defer { state.shutdownResources() }

        state.openVideo(url: srcURL)
        for _ in 0..<100 {
            if state.mediaInfo != nil && state.session != nil && !state.isIndexingKeyframes { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(state.keyframeIndex != nil)

        // Split at 2s and 4s -> A=[0,2), B=[2,4), C=[4,6)
        state.scrub(to: CMTime(seconds: 2.0, preferredTimescale: 600))
        state.splitAtPlayhead()
        state.scrub(to: CMTime(seconds: 4.0, preferredTimescale: 600))
        state.splitAtPlayhead()
        #expect(state.session?.segments.count == 3)

        state.toggleStoryboard()
        #expect(state.isShowingStoryboard)

        let idA = state.session!.segments[0].id
        let idB = state.session!.segments[1].id
        let idC = state.session!.segments[2].id

        // Move C (index 2) to index 0 -> order becomes C - A - B!
        state.reorderSegment(id: idC, toIndex: 0)
        #expect(state.session?.orderedSegments.map(\.id) == [idC, idA, idB])
        #expect(state.selectedSegmentID == idC)
        #expect(state.history.canUndo)

        // Selection sync via adjacent segment navigation
        state.selectAdjacentSegment(delta: 1)
        #expect(state.selectedSegmentID == idA)
        #expect(abs(state.currentTime.seconds - 0.0) < 0.1)

        // Undo & redo restore chronological A-B-C then C-A-B
        state.undo()
        #expect(state.session?.orderedSegments.map(\.id) == [idA, idB, idC])
        state.redo()
        #expect(state.session?.orderedSegments.map(\.id) == [idC, idA, idB])

        // Save and reload .fastcut project preserving C-A-B order
        let projectURL = tempDir.appendingPathComponent("storyboard.fastcut")
        try state.saveProject(to: projectURL)

        let reloadedState = AppState(
            sessionStore: SessionPersistenceStore(userDefaults: defaults),
            settings: AppSettings(userDefaults: defaults, diskCache: nil),
            exportQueue: ExportJobQueue(storageURL: nil, diskCache: nil),
            presetStore: PresetStore(storageURL: tempDir.appendingPathComponent("p2.json")),
            diskCache: nil
        )
        defer { reloadedState.shutdownResources() }
        reloadedState.openProject(url: projectURL)
        for _ in 0..<100 {
            if reloadedState.mediaInfo != nil && reloadedState.session != nil && !reloadedState.isIndexingKeyframes { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        // Saved projects assign fresh segment UUIDs while preserving the exact C-A-B segment order ([4s..6s), [0s..2s), [2s..4s)).
        #expect(reloadedState.session?.orderedSegments.map { Int($0.start.seconds.rounded()) } == [4, 0, 2])
        #expect(reloadedState.session?.hasCustomOrder == true)

        // Export and verify actual output frames are Blue (t~1s), Red (t~3s), Green (t~5s)
        let exportedURL = tempDir.appendingPathComponent("exported_cab.mp4")
        let plan = ExportPlanner.makePlan(
            session: reloadedState.session!,
            mediaInfo: reloadedState.mediaInfo!,
            keyframeIndex: reloadedState.keyframeIndex,
            outputURL: exportedURL,
            ffmpegAvailable: true
        )
        #expect(plan.canExport)
        _ = try await StreamCopyExporter().export(
            plan: plan,
            sourceRange: reloadedState.session!.sourceRange,
            sourceMediaInfo: reloadedState.mediaInfo!,
            onProgress: { _ in }
        )

        let cFrame = try await Self.dominantRGB(of: exportedURL, atSeconds: 1.0)
        let aFrame = try await Self.dominantRGB(of: exportedURL, atSeconds: 3.0)
        let bFrame = try await Self.dominantRGB(of: exportedURL, atSeconds: 5.0)
        #expect(cFrame.b > 150 && cFrame.r < 60 && cFrame.g < 60) // C = Blue
        #expect(aFrame.r > 150 && aFrame.g < 60 && aFrame.b < 60) // A = Red
        #expect(bFrame.g > 150 && bFrame.r < 60 && bFrame.b < 60) // B = Green
    }

    @Test @MainActor
    func rationalFrameRatePreservesNTSCAndSubtitleParserHandlesCP1250() async throws {
        let ntscVideo = VideoStreamInfo(
            index: 0,
            codecName: "h264",
            width: 1920,
            height: 1080,
            rFrameRate: Rational(numerator: 24_000, denominator: 1001),
            avgFrameRate: Rational(numerator: 24_000, denominator: 1001),
            timeBase: Rational(numerator: 1, denominator: 24_000)
        )
        let resolvedRate = FFmpegContinuousPlaybackEngine.resolvedPreviewFrameRate(for: ntscVideo)
        #expect(resolvedRate == Rational(numerator: 24_000, denominator: 1001))
        let ntscArgs = FFmpegContinuousPlaybackEngine.videoDecodeArguments(
            url: URL(fileURLWithPath: "/tmp/ntsc.mkv"),
            startTime: .zero,
            width: 1280,
            height: 720,
            fps: resolvedRate.doubleValue,
            bitmapSubtitleStreamIndex: nil,
            useHardwareAccel: false,
            frameRate: resolvedRate
        )
        #expect(ntscArgs.joined(separator: " ").contains("fps=24000/1001"))

        // Windows-1250 Polish SRT subtitle file
        let tempDir = try Self.makeTempDir("fastcut-cp1250-srt")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let srtURL = tempDir.appendingPathComponent("polish_cp1250.srt")
        let sampleText = "1\r\n00:00:01,000 --> 00:00:03,000\r\nZażółć gęślą jaźń\r\n"
        let cp1250Data = try #require(sampleText.data(using: .windowsCP1250))
        try cp1250Data.write(to: srtURL)

        let cues = try await SubtitleParser.loadCues(fromExternalURL: srtURL)
        #expect(cues.count == 1)
        let cue = try #require(cues.first)
        #expect(cue.text == "Zażółć gęślą jaźń")
    }

    @Test @MainActor
    func timelineScrubResumesOnlyWhenRequestedAndPreviouslyPlaying() async throws {
        guard let ffmpeg = ToolLocator.locate("ffmpeg") else { return }
        let tempDir = try Self.makeTempDir("fastcut-scrub-resume")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcURL = tempDir.appendingPathComponent("clip.mp4")
        _ = try await ProcessRunner().run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "color=black:s=160x90:r=25:d=4",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=4",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "25",
            "-c:a", "aac", "-b:a", "96k",
            srcURL.path
        ])

        let suiteName = "FastCutScrubResume-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(
            sessionStore: SessionPersistenceStore(userDefaults: defaults),
            settings: AppSettings(userDefaults: defaults, diskCache: nil),
            exportQueue: ExportJobQueue(storageURL: nil, diskCache: nil),
            presetStore: PresetStore(storageURL: tempDir.appendingPathComponent("p.json")),
            diskCache: nil
        )
        defer { state.shutdownResources() }

        state.openVideo(url: srcURL)
        for _ in 0..<100 {
            if state.playbackController.status == .ready && state.mediaInfo != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(state.playbackController.status == .ready)

        // 1. Paused before scrub -> remains paused after finishScrub()
        state.playbackController.pause()
        #expect(!state.playbackController.isPlaying)
        state.beginScrub(resumeIfPlaying: true)
        state.scrub(to: CMTime(seconds: 1.0, preferredTimescale: 600), coalescing: true)
        state.finishScrub()
        #expect(!state.playbackController.isPlaying)

        // 2. Playing before scrub with resumeIfPlaying: true -> resumes after finishScrub()
        state.playbackController.play()
        #expect(state.playbackController.isPlaying)
        state.beginScrub(resumeIfPlaying: true)
        #expect(!state.playbackController.isPlaying)
        state.scrub(to: CMTime(seconds: 2.0, preferredTimescale: 600), coalescing: true)
        state.finishScrub()
        #expect(state.playbackController.isPlaying)

        // 3. Playing before handle drag (resumeIfPlaying: false) -> remains paused after finishScrub()
        state.beginScrub(resumeIfPlaying: false)
        state.scrub(to: CMTime(seconds: 1.5, preferredTimescale: 600), coalescing: true)
        state.finishScrub()
        #expect(!state.playbackController.isPlaying)
    }
}
