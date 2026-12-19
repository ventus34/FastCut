import CoreMedia
import Foundation
import Testing
@testable import FastCut

/// Compilation regressions using short synthetic media and temporary projects.
@Suite final class CompilationReliabilityTests {
    private let directory: URL
    private let suiteName = "FastCut-CompilationReliability-\(UUID())"
    private lazy var defaults = UserDefaults(suiteName: suiteName)!
    private let ffmpeg: URL
    private let runner = ProcessRunner()
    private let probe = MediaProbe()

    init() throws {
        ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("FastCut-CompilationReliability-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    private func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 1000)
    }

    private func makeClip(
        _ name: String, duration: Double = 4,
        audio: Bool = true, audioFirst: Bool = false,
        timescale: Int = 48000, gop: Int = 25,
        creation: String? = nil
    ) async throws -> CompilationClip {
        let url = directory.appendingPathComponent(name)
        var args = [
            "-nostdin", "-v", "error", "-y",
            "-f", "lavfi", "-i", "testsrc2=duration=\(duration):size=192x108:rate=25"
        ]
        if audio {
            args += ["-f", "lavfi", "-i", "sine=frequency=440:duration=\(duration):sample_rate=48000"]
            args += audioFirst ? ["-map", "1:a", "-map", "0:v"] : ["-map", "0:v", "-map", "1:a"]
        } else {
            args += ["-map", "0:v", "-an"]
        }
        args += ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "\(gop)", "-sc_threshold", "0", "-video_track_timescale", "\(timescale)"]
        if audio { args += ["-c:a", "aac", "-ar", "48000", "-ac", "2"] }
        if let creation { args += ["-metadata", "creation_time=\(creation)"] }
        args += [url.path]
        _ = try await runner.run(executableURL: ffmpeg, arguments: args)
        let info = try await probe.probe(url: url, includeAudioPackets: false)
        return CompilationClip(url: url, mediaInfo: info, session: EditSession(sourceURL: url, duration: info.duration))
    }

    private func plan(
        _ clips: [CompilationClip], name: String = "out.mp4",
        mode: CompilationExportMode = .streamCopy, codec: NormalizationCodec = .h264,
        chapters: CompilationChapterMode = .none
    ) -> CompilationExportPlan {
        CompilationPlanner.makePlan(
            clips: clips, outputURL: directory.appendingPathComponent(name),
            exportMode: mode, chapterMode: chapters,
            normalization: .init(codec: codec),
            ffmpegAvailable: true
        )
    }

    @Test func shortClipDisappearsAfterAssemblyCheck() async throws {
        let a = try await makeClip("first.mp4", duration: 3, audio: false)
        let b = try await makeClip("second.mp4", duration: 0.24, audio: false)
        let p = plan([a, b])
        try #require(p.canExport)
        let parked = directory.appendingPathComponent("parked.mp4")
        let marker = Data("existing destination".utf8)
        try marker.write(to: p.outputURL)
        do {
            let result = try await CompilationExporter().export(plan: p) { progress in
                if progress.stageDescription.hasPrefix("Assembling 2 piece") {
                    try? FileManager.default.moveItem(at: b.url, to: parked)
                }
            }
            print("late-missing planned", p.totalDuration.seconds, "actual", result.verifiedMediaInfo.duration.seconds, "moved", FileManager.default.fileExists(atPath: parked.path))
            Issue.record("Export succeeded despite losing a source clip during assembly")
        } catch {
            print("late-missing rejected", error)
        }
        #expect(FileManager.default.fileExists(atPath: parked.path))
        #expect(try Data(contentsOf: p.outputURL) == marker)
    }

    @Test func normalizedPieceShortenedSincePlanning() async throws {
        let a = try await makeClip("a.mp4")
        let b = try await makeClip("b.mp4")
        let p = plan([a, b], mode: .normalizeEncode)
        try #require(p.canExport)
        // Simulate a source changed after it was probed (for example an incompletely copied file).
        _ = try await makeClip("b.mp4", duration: 1)
        do {
            _ = try await CompilationExporter().export(plan: p) { _ in }
            Issue.record("Export accepted a source that changed after planning")
        } catch {
            #expect(!FileManager.default.fileExists(atPath: p.outputURL.path))
        }
    }

    @Test func pendingIndexMustNotSilentlyExpandCuts() async throws {
        var a = try await makeClip("gap.mp4", audio: false, gop: 250)
        a.session?.removeRange(CMTimeRange(start: time(1), end: time(3)))
        let p = plan([a])
        #expect(!p.canExport)
        #expect(p.generalBlockingIssues.contains { $0.contains("verified keyframes") })
        a.keyframeIndex = try await KeyframeIndex.build(for: a.url, mediaInfo: try #require(a.mediaInfo))
        let verifiedPlan = plan([a])
        try #require(verifiedPlan.canExport)
        #expect(verifiedPlan.warnings.contains { $0.shortBadge == "GOP Collapse" })
        #expect(abs(verifiedPlan.totalDuration.seconds - 4.0) < 0.1)
        let result = try await CompilationExporter().export(plan: verifiedPlan) { _ in }
        #expect(abs(result.verifiedMediaInfo.duration.seconds - verifiedPlan.totalDuration.seconds) < 0.2)
    }

    @Test func hdrNormalizationReallyOutputsSDR() async throws {
        let hdrURL = directory.appendingPathComponent("pq.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=duration=1:size=192x108:rate=25",
            "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-preset", "ultrafast", "-tag:v", "hvc1",
            "-x265-params", "colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc",
            "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc", hdrURL.path
        ])
        let hdrInfo = try await probe.probe(url: hdrURL, includeAudioPackets: false)
        try #require(hdrInfo.primaryVideo?.hdrFormat == .hdr10)
        try #require(hdrInfo.primaryVideo?.bitDepth == 10)
        let hdr = CompilationClip(url: hdrURL, mediaInfo: hdrInfo)
        let sdr = try await makeClip("sdr.mp4", duration: 1, audio: false)
        let help = try await runner.run(executableURL: ffmpeg, arguments: ["-hide_banner", "-h", "filter=scale"])
        let canToneMap = (String(decoding: help.stdout, as: UTF8.self) + help.stderr).contains("perceptual")
        if !canToneMap {
            let p = plan([hdr], mode: .normalizeEncode)
            do {
                _ = try await CompilationExporter().export(plan: p) { _ in }
                Issue.record("HDR export without a supported tone mapper should fail safely")
            } catch {
                #expect(!FileManager.default.fileExists(atPath: p.outputURL.path))
            }
            return
        }
        for codec in [NormalizationCodec.hevc, .h264] {
            for (idx, clips) in [[hdr], [hdr, sdr], [sdr, hdr]].enumerated() {
                let p = plan(clips, name: "norm-\(codec.rawValue)-\(idx).mp4", mode: .normalizeEncode, codec: codec)
                try #require(p.canExport)
                let result = try await CompilationExporter().export(plan: p) { _ in }
                let video = try #require(result.verifiedMediaInfo.primaryVideo)
                print("HDR", codec, "order", idx, "output", video.hdrFormat, video.bitDepth as Any, video.colorTransfer as Any, video.colorPrimaries as Any, video.colorSpace as Any)
                #expect(video.hdrFormat == .sdr && video.colorTransfer == "bt709" && video.colorPrimaries == "bt709")
            }
        }
    }

    @Test func hlgAndSDRNormalizeIntoMKVWithoutColorChangesBetweenClips() async throws {
        let hlgURL = directory.appendingPathComponent("hlg.mov")
        let help = try await runner.run(executableURL: ffmpeg, arguments: ["-hide_banner", "-h", "filter=scale"])
        guard (String(decoding: help.stdout, as: UTF8.self) + help.stderr).contains("perceptual") else { return }
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=duration=2:size=192x108:rate=25",
            "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-preset", "ultrafast", "-tag:v", "hvc1",
            "-x265-params", "colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc",
            "-color_primaries", "bt2020", "-color_trc", "arib-std-b67", "-colorspace", "bt2020nc", hlgURL.path
        ])
        let hlgInfo = try await probe.probe(url: hlgURL, includeAudioPackets: false)
        try #require(hlgInfo.primaryVideo?.hdrFormat == .hlg)
        let hlg = CompilationClip(url: hlgURL, mediaInfo: hlgInfo)
        let sdr = try await makeClip("sdr.mp4", duration: 1)
        let p = plan([hlg, sdr], name: "normalized.mkv", mode: .normalizeEncode, codec: .hevc, chapters: .perClip)
        try #require(p.canExport)
        let result = try await CompilationExporter().export(plan: p) { _ in }
        let video = try #require(result.verifiedMediaInfo.primaryVideo)
        #expect(video.hdrFormat == .sdr && video.colorTransfer == "bt709" && video.colorPrimaries == "bt709")
        #expect(result.verifiedMediaInfo.chapters.count == 2)
        #expect(abs(result.verifiedMediaInfo.duration.seconds - 3) < 0.3)
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-xerror", "-i", result.outputURL.path, "-f", "null", "-"
        ])
    }

    @Test func streamCopyKeepsCompatibleDolbyVisionMetadataWhenRemovingTimecodeTracks() async throws {
        let source = directory.appendingPathComponent("dv.mov")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=duration=4:size=192x128:rate=25",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=4:sample_rate=48000",
            "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-tag:v", "hvc1",
            "-x265-params", "open-gop=0:keyint=25:min-keyint=25:scenecut=0:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc",
            "-color_primaries", "bt2020", "-color_trc", "arib-std-b67", "-colorspace", "bt2020nc",
            "-c:a", "aac", "-timecode", "00:00:00:00", source.path
        ])
        // A synthetic compatible Dolby Vision record for the HLG base layer.
        let configuration = try JSONDecoder().decode(DolbyVisionConfiguration.self, from: Data("""
            { "dv_version_major": 1, "dv_version_minor": 0, "dv_profile": 8, "dv_level": 4,
              "rpu_present_flag": 0, "el_present_flag": 0, "bl_present_flag": 1,
              "dv_bl_signal_compatibility_id": 4 }
            """.utf8))
        let ambient = try JSONDecoder().decode(AmbientViewingEnvironment.self, from: Data("""
            { "ambient_illuminance": "3140000/10000", "ambient_light_x": "15635/50000",
              "ambient_light_y": "16450/50000" }
            """.utf8))
        try StreamCopyHDR.restoreMOVMetadata(in: source, video: VideoStreamInfo(
            index: 0, codecName: "hevc", width: 192, height: 128,
            timeBase: Rational(numerator: 1, denominator: 25),
            hdrFormat: .dolbyVision, dolbyVisionConfiguration: configuration, ambientViewingEnvironment: ambient
        ))
        let secondURL = directory.appendingPathComponent("dv-copy.mov")
        try FileManager.default.copyItem(at: source, to: secondURL)
        let info = try await probe.probe(url: source, includeAudioPackets: false)
        let secondInfo = try await probe.probe(url: secondURL, includeAudioPackets: false)
        try #require(info.primaryVideo?.hdrFormat == .dolbyVision)
        try #require(!info.auxiliaryStreams.isEmpty)
        let first = CompilationClip(url: source, mediaInfo: info)
        var session = EditSession(sourceURL: secondURL, duration: secondInfo.duration)
        session.trimEnd(to: time(2))
        let index = try await KeyframeIndex.build(for: secondURL, mediaInfo: secondInfo)
        let second = CompilationClip(url: secondURL, mediaInfo: secondInfo, keyframeIndex: index, session: session)
        let p = plan([first, second], name: "lossless.mov")
        try #require(p.canExport)
        let result = try await CompilationExporter().export(plan: p) { _ in }
        #expect(abs(result.verifiedMediaInfo.duration.seconds - 6) < 0.3)
        #expect(result.verifiedMediaInfo.primaryVideo?.dolbyVisionConfiguration == info.primaryVideo?.dolbyVisionConfiguration)
        #expect(result.verifiedMediaInfo.primaryVideo?.ambientViewingEnvironment == info.primaryVideo?.ambientViewingEnvironment)
        #expect(result.verifiedMediaInfo.primaryVideo?.bitDepth == 10)
        #expect(result.verifiedMediaInfo.auxiliaryStreams.isEmpty)

        let help = try await runner.run(executableURL: ffmpeg, arguments: ["-hide_banner", "-h", "filter=scale"])
        if (String(decoding: help.stdout, as: UTF8.self) + help.stderr).contains("perceptual") {
            let normalized = plan([first], name: "dv-sdr.mp4", mode: .normalizeEncode, codec: .hevc)
            try #require(normalized.canExport)
            let converted = try await CompilationExporter().export(plan: normalized) { _ in }
            #expect(converted.verifiedMediaInfo.primaryVideo?.hdrFormat == .sdr)
            #expect(converted.verifiedMediaInfo.primaryVideo?.colorPrimaries == "bt709")
            #expect(converted.verifiedMediaInfo.primaryVideo?.dolbyVisionConfiguration == nil)
        }
    }

    private func silentWave() async throws -> URL {
        let url = directory.appendingPathComponent("silence.wav")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=4", url.path
        ])
        return url
    }

    @Test func normalizedCompilationMustHonorExternalAudioReplacement() async throws {
        var a = try await makeClip("a.mp4")
        a.session?.externalAudioURL = try await silentWave()
        a.session?.replaceSourceAudioWithExternal = true
        let p = plan([a], mode: .normalizeEncode)
        try #require(p.canExport)
        let result = try await CompilationExporter().export(plan: p) { _ in }
        let audio = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-i", result.outputURL.path,
            "-map", "0:a:0", "-c:a", "pcm_s16le", "-f", "s16le", "pipe:1"
        ])
        let peak = audio.stdout.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int16.self).map { abs(Int($0)) }.max() ?? 0
        }
        print("replacing sound with silence: decoded peak", peak, "warnings", p.warnings.map(\.shortBadge))
        #expect(peak < 50)
    }

    @Test func externalAudioSpansMultipleKeptSegmentsAndPadsWithSilence() async throws {
        var a = try await makeClip("source.mp4")
        let audioURL = directory.appendingPathComponent("external.wav")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono:d=1",
            "-f", "lavfi", "-i", "sine=frequency=880:duration=1:sample_rate=48000",
            "-filter_complex", "[0:a][1:a]concat=n=2:v=0:a=1[a]", "-map", "[a]", audioURL.path
        ])
        a.session?.removeRange(CMTimeRange(start: time(1), end: time(2)))
        a.session?.externalAudioURL = audioURL
        a.session?.replaceSourceAudioWithExternal = true
        #expect(!plan([a]).canExport)
        let p = plan([a], mode: .normalizeEncode)
        try #require(p.canExport)
        let result = try await CompilationExporter().export(plan: p) { _ in }
        #expect(abs(result.verifiedMediaInfo.duration.seconds - 3) < 0.2)
        func audioPeak(at offset: String) async throws -> Int {
            let audio = try await runner.run(executableURL: ffmpeg, arguments: [
                "-nostdin", "-v", "error", "-ss", offset, "-i", result.outputURL.path,
                "-t", "0.3", "-map", "0:a:0", "-c:a", "pcm_s16le", "-f", "s16le", "pipe:1"
            ])
            try #require(!audio.stdout.isEmpty)
            return audio.stdout.withUnsafeBytes { bytes in
                bytes.bindMemory(to: Int16.self).map { abs(Int($0)) }.max() ?? 0
            }
        }
        #expect(try await audioPeak(at: "0.25") < 50)
        #expect(try await audioPeak(at: "1.25") > 500)
        #expect(try await audioPeak(at: "2.50") < 50)
    }

    @Test func normalizationMixesOriginalAndExternalAudioWhenRequested() async throws {
        var a = try await makeClip("original.mp4", duration: 1)
        let external = directory.appendingPathComponent("second.wav")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=880:duration=1:sample_rate=48000", external.path
        ])
        a.session?.externalAudioURL = external
        let p = plan([a], mode: .normalizeEncode)
        try #require(p.canExport)
        let result = try await CompilationExporter().export(plan: p) { _ in }
        let audio = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-ss", "0.25", "-i", result.outputURL.path,
            "-t", "0.25", "-map", "0:a:0", "-ac", "1", "-ar", "48000", "-c:a", "pcm_s16le", "-f", "s16le", "pipe:1"
        ])
        let samples = audio.stdout.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        try #require(!samples.isEmpty)
        func magnitude(at frequency: Double) -> Double {
            let step = 2 * Double.pi * frequency / 48_000
            var real = 0.0
            var imaginary = 0.0
            for (index, sample) in samples.enumerated() {
                let phase = Double(index) * step
                real += Double(sample) * cos(phase)
                imaginary += Double(sample) * sin(phase)
            }
            return hypot(real, imaginary) / Double(samples.count)
        }
        #expect(magnitude(at: 440) > 100)
        #expect(magnitude(at: 880) > 100)
    }

    @MainActor private func makeApp() -> AppState {
        AppState(sessionStore: SessionPersistenceStore(userDefaults: defaults),
                 settings: AppSettings(userDefaults: defaults),
                 exportQueue: ExportJobQueue(storageURL: nil, autoStartRecoveredQueued: false, diskCache: nil),
                 diskCache: nil)
    }

    @MainActor private func saveCompilation(_ clips: [CompilationClip], to url: URL, sort: CompilationSortMode = .manual) throws {
        _ = try ProjectCoordinator().saveCompilationProject(
            clips: clips, activeClipID: clips.first?.id, sourceFolderURL: directory,
            sortMode: sort, exportMode: .streamCopy, chapterMode: .perClip,
            outputContainer: .mp4, normalization: .init(), to: url
        )
    }

    @MainActor @Test func externalTracksOfflineThenSave() async throws {
        var a = try await makeClip("a.mp4")
        let silence = try await silentWave()
        let subtitle = directory.appendingPathComponent("text.srt")
        try "1\n00:00:00,000 --> 00:00:01,000\nHello\n".write(to: subtitle, atomically: true, encoding: .utf8)
        a.session?.externalAudioURL = silence
        a.session?.replaceSourceAudioWithExternal = true
        a.session?.externalSubtitleURL = subtitle
        let projectURL = directory.appendingPathComponent("trip.fastcut")
        try saveCompilation([a], to: projectURL)
        let backupAudio = directory.appendingPathComponent("silence-parked.wav")
        let backupSubtitle = directory.appendingPathComponent("text-parked.srt")
        try FileManager.default.moveItem(at: silence, to: backupAudio)
        try FileManager.default.moveItem(at: subtitle, to: backupSubtitle)
        let app = makeApp()
        defer { app.shutdownResources() }
        try #require(app.openProject(url: projectURL))
        do {
            try app.saveProject(to: projectURL)
        } catch {
            print("external offline save refused", error)
        }
        let saved = try #require(FastCutProjectCodec.load(from: projectURL).compilation?.clips.first)
        print("external offline saved", saved.externalAudio as Any, saved.externalSubtitle as Any, saved.replaceSourceAudioWithExternal as Any, "banner", app.projectWarningBanner as Any)
        #expect(saved.externalAudio != nil)
        #expect(saved.externalSubtitle != nil)
        #expect(saved.replaceSourceAudioWithExternal == true)

        let id = try #require(app.compilation.activeClipID)
        try #require(app.relinkCompilationExternalTrack(id: id, isAudio: true, to: backupAudio))
        try #require(app.relinkCompilationExternalTrack(id: id, isAudio: false, to: backupSubtitle))
        #expect(app.session?.externalAudioURL == backupAudio)
        #expect(app.session?.replaceSourceAudioWithExternal == true)
        #expect(app.session?.externalSubtitleURL == backupSubtitle)
        try app.saveProject(to: projectURL)
        let relinked = try #require(FastCutProjectCodec.load(from: projectURL).compilation?.clips.first)
        #expect(relinked.externalAudio?.absolutePath == backupAudio.path)
        #expect(relinked.externalSubtitle?.absolutePath == backupSubtitle.path)
        let withSubtitle = plan(app.compilation.clips, mode: .normalizeEncode)
        #expect(!withSubtitle.canExport)
        app.removeCompilationExternalTrack(id: id, isAudio: false)
        #expect(app.session?.externalSubtitleURL == nil)
    }

    @MainActor @Test func offlineClipSaveAsMustNotRelinkToAnUnrelatedFile() async throws {
        let a = try await makeClip("A.mp4")
        let b = try await makeClip("B.mp4")
        let original = directory.appendingPathComponent("trip.fastcut")
        try saveCompilation([a, b], to: original)
        try FileManager.default.moveItem(at: b.url, to: directory.appendingPathComponent("parked.mp4"))
        let newDirectory = directory.appendingPathComponent("different-project", isDirectory: true)
        try FileManager.default.createDirectory(at: newDirectory, withIntermediateDirectories: true)
        let impostor = try await makeClip("different-project/B.mp4", duration: 1)
        let saveAsURL = newDirectory.appendingPathComponent("trip-copy.fastcut")
        let app = makeApp()
        defer { app.shutdownResources() }
        try #require(app.openProject(url: original))
        try #require(app.compilation.clips.count == 2 && app.compilation.clips[1].isMissing)
        try app.saveProject(to: saveAsURL)
        let copy = makeApp()
        defer { copy.shutdownResources() }
        try #require(copy.openProject(url: saveAsURL))
        let restored = try #require(copy.compilation.clips.last)
        print("offline save as relinked", restored.url.path, "missing", restored.isMissing, "impostor", impostor.url.path)
        #expect(restored.isMissing)
        #expect(restored.url == b.url)
    }

    @MainActor @Test func relinkingTheActiveOfflineClipReloadsTheEditor() async throws {
        let a = try await makeClip("A.mp4")
        let projectURL = directory.appendingPathComponent("trip.fastcut")
        try saveCompilation([a], to: projectURL)
        let moved = directory.appendingPathComponent("A-moved.mp4")
        try FileManager.default.moveItem(at: a.url, to: moved)
        let app = makeApp()
        defer { app.shutdownResources() }
        try #require(app.openProject(url: projectURL))
        let clip = try #require(app.compilation.activeClip)
        try #require(clip.isMissing)
        try #require(app.relinkCompilationClip(id: clip.id, to: moved))
        #expect(app.sourceURL == moved)
        for _ in 0..<120 {
            if !app.compilation.isProbingAny { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        app.selectCompilationClip(id: clip.id)
        print("active relink editor source", app.sourceURL as Any, "clip source", app.compilation.activeClip?.url as Any)
        #expect(app.sourceURL == moved)
        #expect(app.session?.sourceURL == moved)
    }

    @MainActor @Test func playCompStartingOnLoadingClipEventuallyPlaysOrReportsFailure() async throws {
        let a = try await makeClip("A.mp4", duration: 5)
        let projectURL = directory.appendingPathComponent("trip.fastcut")
        try saveCompilation([a], to: projectURL)
        let app = makeApp()
        defer { app.shutdownResources() }
        try #require(app.openProject(url: projectURL))
        try #require(app.playbackController.status == .loading)
        app.toggleCompilationPreview()
        for _ in 0..<240 {
            if app.playbackController.isPlaying || !app.isCompilationPreviewActive { break }
            if app.playbackController.status == .ready {
                try await Task.sleep(for: .milliseconds(400))
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        print("Play Comp start loading -> status", app.playbackController.status, "active", app.isCompilationPreviewActive, "playing", app.playbackController.isPlaying)
        #expect(!app.isCompilationPreviewActive || app.playbackController.isPlaying)
    }

    @Test func streamCopyWithDifferentStreamOrderMustNotPublishUndecodableFile() async throws {
        let a = try await makeClip("video-first.mp4", duration: 2)
        let b = try await makeClip("audio-first.mp4", duration: 2, audioFirst: true)
        try #require(a.mediaInfo?.primaryVideo?.index == 0)
        try #require(b.mediaInfo?.primaryVideo?.index == 1)
        let p = plan([a, b])
        try #require(p.canExport)
        let result = try await CompilationExporter().export(plan: p) { _ in }
        #expect(abs(result.verifiedMediaInfo.duration.seconds - 4) < 0.15)
        print("stream order exported", result.verifiedMediaInfo.duration.seconds, "requested", p.totalDuration.seconds)
        // ffprobe can report plausible stream metadata even when the second half cannot be decoded.
        do {
            _ = try await runner.run(executableURL: ffmpeg, arguments: [
                "-nostdin", "-v", "error", "-xerror", "-i", result.outputURL.path,
                "-map", "0:v:0", "-map", "0:a:0", "-f", "null", "-"
            ])
        } catch {
            print("stream order decode failed", error)
            Issue.record("Compilation published undecodable output")
        }
    }

    @MainActor @Test func dateSortingReappliedAfterProbingAndAppend() async throws {
        let a = try await makeClip("A.mp4", creation: "2026-07-14T16:00:00Z")
        let b = try await makeClip("B.mp4", creation: "2026-07-12T10:00:00Z")
        let c = try await makeClip("C.mp4", creation: "2026-07-10T09:00:00Z")
        let coordinator = CompilationCoordinator(diskCache: nil)
        defer { coordinator.shutdown() }
        _ = coordinator.start(urls: [a.url, b.url], folderURL: directory)
        coordinator.applySort(.recordedDateAscending)
        for _ in 0..<120 {
            if !coordinator.isProbingAny && coordinator.clips.first?.url == b.url { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(coordinator.clips.map(\.url) == [b.url, a.url])
        _ = coordinator.append(urls: [c.url])
        for _ in 0..<120 {
            if !coordinator.isProbingAny && coordinator.clips.first?.url == c.url { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        print("date sorted", coordinator.clips.map(\.url.lastPathComponent))
        #expect(coordinator.clips.map(\.url) == [c.url, b.url, a.url])
    }

    @MainActor @Test func restartedQueueRecoversCompilation() async throws {
        let a = try await makeClip("A.mp4")
        var b = try await makeClip("B.mp4")
        b.session?.trimStart(to: time(2))
        let p = plan([a, b], mode: .normalizeEncode, codec: .h264, chapters: .perClip)
        let path = directory.appendingPathComponent("queue.json")
        let first = ExportJobQueue(storageURL: path, autoStartRecoveredQueued: false, diskCache: nil)
        let id = first.enqueueCompilation(plan: p)
        first.cancel(id: id)
        await first.cancelAllAndWait()
        let recovered = ExportJobQueue(storageURL: path, autoStartRecoveredQueued: false, diskCache: nil)
        try #require(recovered.jobs.first?.id == id)
        recovered.retry(id: id)
        for _ in 0..<400 {
            if !recovered.hasActiveJobs { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let job = try #require(recovered.jobs.first)
        guard case .completed = job.status else {
            Issue.record("Recovered job failed: \(job.status)")
            return
        }
        let out = try await probe.probe(url: p.outputURL, includeAudioPackets: false)
        print("recovered queue duration", out.duration.seconds, "chapters", out.chapters.count, "format", out.primaryVideo?.codecName as Any)
        #expect(abs(out.duration.seconds - 6) < 0.3 && out.chapters.count == 2 && out.primaryVideo?.codecName == "h264")
    }

    @MainActor @Test func queuedCompilationDetectsChangedExternalAudio() async throws {
        var a = try await makeClip("A.mp4")
        let audioURL = try await silentWave()
        a.session?.externalAudioURL = audioURL
        a.session?.replaceSourceAudioWithExternal = true
        let p = plan([a], mode: .normalizeEncode)
        try #require(p.canExport)
        let queuePath = directory.appendingPathComponent("audio-queue.json")
        let first = ExportJobQueue(storageURL: queuePath, autoStartRecoveredQueued: false, diskCache: nil)
        let id = first.enqueueCompilation(plan: p)
        first.cancel(id: id)
        await first.cancelAllAndWait()
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=4", audioURL.path
        ])
        let recovered = ExportJobQueue(storageURL: queuePath, autoStartRecoveredQueued: false, diskCache: nil)
        recovered.retry(id: id)
        for _ in 0..<200 {
            if !recovered.hasActiveJobs { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(recovered.jobs.first?.failureReason == .sourceModified)
        #expect(!FileManager.default.fileExists(atPath: p.outputURL.path))
    }

    @Test func webmIsRejectedForHEVCAACNormalization() async throws {
        let source = directory.appendingPathComponent("a.webm")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i", "testsrc2=duration=1:size=192x108:rate=25",
            "-c:v", "libvpx-vp9", "-an", source.path
        ])
        let media = try await probe.probe(url: source, includeAudioPackets: false)
        let p = plan([CompilationClip(url: source, mediaInfo: media)], name: "normalized.webm", mode: .normalizeEncode, codec: .hevc)
        print("WebM normalized with HEVC and AAC canExport", p.canExport, "blocking", p.generalBlockingIssues)
        #expect(!p.canExport)
        if p.canExport {
            do {
                _ = try await CompilationExporter().export(plan: p) { _ in }
            } catch {
                print("WebM actual export error", error)
            }
        }
    }
}
