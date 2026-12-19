import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite("SmartCutVerificationTests")
struct SmartCutVerificationTests {
    private static func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private struct PacketEntry: Decodable {
        let codec_type: String?
        let pts_time: String?
        let duration_time: String?
        let flags: String?
        let data_hash: String?
    }

    private struct PacketProbe: Decodable {
        let packets: [PacketEntry]
    }

    private static func probePackets(of url: URL, streamSpecifier: String = "v:0") async throws -> [PacketEntry] {
        guard let ffprobe = ToolLocator.locate("ffprobe") else {
            throw MediaProbeError.ffprobeNotFound
        }
        let result = try await ProcessRunner().run(
            executableURL: ffprobe,
            arguments: [
                "-v", "error",
                "-select_streams", streamSpecifier,
                "-show_packets",
                "-show_data_hash", "md5",
                "-show_entries", "packet=codec_type,pts_time,duration_time,flags,data_hash",
                "-of", "json",
                url.path
            ]
        )
        return try JSONDecoder().decode(PacketProbe.self, from: result.stdout).packets
    }

    private static func verifyFullDecode(_ url: URL, isVFR: Bool = false) async throws {
        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        var args = ["-nostdin", "-hide_banner", "-v", "error", "-i", url.path]
        if isVFR {
            args += ["-fps_mode", "passthrough", "-enc_time_base", "1/1000000"]
        }
        args += ["-f", "null", "-"]
        let result = try await ProcessRunner().run(
            executableURL: ffmpeg,
            arguments: args
        )
        let errText = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(result.exitCode == 0)
        #expect(errText.isEmpty, "FFmpeg full decode reported errors: \(errText)")
    }

    private static func verifyMonotonicPTSAndAVSync(_ url: URL, maxAVDeltaMs: Double = 45.0) async throws {
        let videoPackets = try await probePackets(of: url, streamSpecifier: "v:0")
        let videoPTS = videoPackets.compactMap { $0.pts_time.flatMap(Double.init) }.sorted()
        #expect(!videoPTS.isEmpty)
        for i in 1..<videoPTS.count {
            // Strictly increasing PTS -> no duplicate timestamped boundary frames!
            #expect(videoPTS[i] > videoPTS[i - 1] + 0.0001)
        }

        let audioPackets = (try? await probePackets(of: url, streamSpecifier: "a:0")) ?? []
        let videoEnds = videoPackets.compactMap { p -> Double? in
            guard let pts = p.pts_time.flatMap(Double.init) else { return nil }
            let dur = p.duration_time.flatMap(Double.init) ?? 0
            return pts + dur
        }
        let audioEnds = audioPackets.compactMap { p -> Double? in
            guard let pts = p.pts_time.flatMap(Double.init) else { return nil }
            let dur = p.duration_time.flatMap(Double.init) ?? 0
            return pts + dur
        }
        if let firstAudio = audioPackets.compactMap({ $0.pts_time.flatMap(Double.init) }).min(),
           let firstVideo = videoPTS.first,
           let endAudio = audioEnds.max(),
           let endVideo = videoEnds.max() {
            let startDeltaMs = abs(firstAudio - firstVideo) * 1000.0
            let endDeltaMs = abs(endAudio - endVideo) * 1000.0
            #expect(startDeltaMs <= maxAVDeltaMs, "Start A/V delta \(startDeltaMs)ms exceeds \(maxAVDeltaMs)ms")
            #expect(endDeltaMs <= maxAVDeltaMs, "End A/V delta \(endDeltaMs)ms exceeds \(maxAVDeltaMs)ms")
        }
    }

    @Test
    func smartCutProfileBlocking10BitAndHDRGate() {
        let baseVideo = VideoStreamInfo(
            index: 0,
            codecName: "hevc",
            width: 1920,
            height: 1080,
            bitDepth: 10,
            rFrameRate: Rational(numerator: 30, denominator: 1),
            timeBase: Rational(numerator: 1, denominator: 30000),
            duration: CMTime(seconds: 10, preferredTimescale: 600),
            hdrFormat: .hdr10
        )
        let hdrRes = SmartCutProfile.resolve(video: baseVideo, container: .mp4)
        #expect(hdrRes.profile == nil)
        #expect(hdrRes.blockingReason?.contains("10-bit") == true)

        let hlg10 = VideoStreamInfo(
            index: 0, codecName: "h264", width: 1920, height: 1080,
            bitDepth: 10,
            timeBase: Rational(numerator: 1, denominator: 30000),
            duration: CMTime(seconds: 10, preferredTimescale: 600),
            hdrFormat: .sdr
        )
        #expect(SmartCutProfile.resolve(video: hlg10, container: .mp4).profile == nil)

        let vp9SDR = VideoStreamInfo(
            index: 0, codecName: "vp9", width: 1280, height: 720,
            bitDepth: 8,
            timeBase: Rational(numerator: 1, denominator: 1000),
            duration: CMTime(seconds: 10, preferredTimescale: 600),
            hdrFormat: .sdr
        )
        #expect(SmartCutProfile.resolve(video: vp9SDR, container: .webm).profile == .vp9SDR8Bit)
        #expect(SmartCutProfile.resolve(video: vp9SDR, container: .mkv).profile == .vp9SDR8Bit)
        #expect(SmartCutProfile.resolve(video: vp9SDR, container: .mp4).profile == nil)
    }

    @Test
    func smartCutH264SingleGOPShortVFRBFramesAnd3SegmentCABWithPacketHashProof() async throws {
        let tempDir = try Self.makeTempDir("fastcut-044-h264")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let runner = ProcessRunner()
        let probe = MediaProbe()
        let exporter = SmartCutExporter()

        // 1. H.264 8-bit SDR High Profile + B-frames (9s, 1s closed GOPs) -> test (a) short single-GOP [0.3, 0.9) & (b) 3-segment C-A-B [6.4,8.6)-[0.4,2.6)-[3.4,5.6)
        let h264URL = tempDir.appendingPathComponent("h264_bframes.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=9",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=9",
            "-c:v", "libx264", "-profile:v", "high", "-bf", "2", "-pix_fmt", "yuv420p",
            "-g", "25", "-keyint_min", "25", "-sc_threshold", "0",
            "-c:a", "aac", "-b:a", "128k",
            h264URL.path
        ])

        let info = try await probe.probe(url: h264URL)
        let kf = try await KeyframeIndex.build(for: h264URL, mediaInfo: info)
        let sourceHashes = Set(try await Self.probePackets(of: h264URL).compactMap(\.data_hash))

        // 1a. Short segment strictly inside single GOP [0.2, 0.9)
        var shortSession = EditSession(sourceURL: h264URL, duration: info.duration)
        _ = shortSession.trimStart(to: CMTime(seconds: 0.2, preferredTimescale: 600))
        _ = shortSession.trimEnd(to: CMTime(seconds: 0.9, preferredTimescale: 600))
        let shortOut = tempDir.appendingPathComponent("short_single_gop.mp4")
        let shortPlan = ExportPlanner.makePlan(
            session: shortSession,
            mediaInfo: info,
            keyframeIndex: kf,
            outputURL: shortOut,
            ffmpegAvailable: true,
            mode: .smartCutExperimental
        )
        #expect(shortPlan.canExport)
        let shortResult = try await exporter.export(plan: shortPlan, mediaInfo: info, keyframeIndex: kf, sourceRange: shortSession.sourceRange) { _ in }
        #expect(abs(shortResult.verifiedMediaInfo.duration.seconds - 0.7) <= 0.15)
        try await Self.verifyFullDecode(shortOut)
        try await Self.verifyMonotonicPTSAndAVSync(shortOut)

        // 1b. Multi-segment C-A-B order (3+ joins across non-keyframe boundaries with copied interior cores!)
        var cabSession = EditSession(sourceURL: h264URL, duration: info.duration)
        _ = cabSession.removeRange(CMTimeRange(start: .zero, end: CMTime(seconds: 0.4, preferredTimescale: 600)))
        _ = cabSession.removeRange(CMTimeRange(start: CMTime(seconds: 2.6, preferredTimescale: 600), end: CMTime(seconds: 3.4, preferredTimescale: 600)))
        _ = cabSession.removeRange(CMTimeRange(start: CMTime(seconds: 5.6, preferredTimescale: 600), end: CMTime(seconds: 6.4, preferredTimescale: 600)))
        _ = cabSession.removeRange(CMTimeRange(start: CMTime(seconds: 8.6, preferredTimescale: 600), end: info.duration))
        #expect(cabSession.segments.count == 3)
        let ids = cabSession.segments.map(\.id)
        cabSession.reorderSegments(ids: [ids[2], ids[0], ids[1]])

        let cabOut = tempDir.appendingPathComponent("h264_cab_smart.mp4")
        let cabPlan = ExportPlanner.makePlan(
            session: cabSession,
            mediaInfo: info,
            keyframeIndex: kf,
            outputURL: cabOut,
            ffmpegAvailable: true,
            mode: .smartCutExperimental
        )
        #expect(cabPlan.canExport)
        let cabResult = try await exporter.export(plan: cabPlan, mediaInfo: info, keyframeIndex: kf, sourceRange: cabSession.sourceRange) { _ in }
        let expectedCabDur = 2.2 + 2.2 + 2.2
        #expect(abs(cabResult.verifiedMediaInfo.duration.seconds - expectedCabDur) <= 0.25)
        try await Self.verifyFullDecode(cabOut)
        try await Self.verifyMonotonicPTSAndAVSync(cabOut)

        // Verify bit-identical copied interior video packet hashes match source!
        let cabOutHashes = Set(try await Self.probePackets(of: cabOut).compactMap(\.data_hash))
        let matchedInterior = sourceHashes.intersection(cabOutHashes)
        #expect(matchedInterior.count >= 20)

        // 2. VFR H.264 8-bit SDR fixture (first half 15fps, second half 30fps concatenated with VFR timestamps)
        let p15 = tempDir.appendingPathComponent("p15.mp4")
        let p30 = tempDir.appendingPathComponent("p30.mp4")
        let vfrURL = tempDir.appendingPathComponent("vfr_h264.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=15:duration=3",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=3",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-video_track_timescale", "90000",
            "-c:a", "aac", "-b:a", "96k", p15.path
        ])
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=3",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=3",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "30", "-video_track_timescale", "90000",
            "-c:a", "aac", "-b:a", "96k", p30.path
        ])
        let vfrList = tempDir.appendingPathComponent("vfr.txt")
        try "file '\(p15.path)'\nfile '\(p30.path)'\n".write(to: vfrList, atomically: true, encoding: .utf8)
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y", "-f", "concat", "-safe", "0", "-i", vfrList.path, "-c", "copy", vfrURL.path
        ])

        let vfrInfo = try await probe.probe(url: vfrURL)
        let vfrKF = try await KeyframeIndex.build(for: vfrURL, mediaInfo: vfrInfo)
        var vfrSession = EditSession(sourceURL: vfrURL, duration: vfrInfo.duration)
        _ = vfrSession.trimStart(to: CMTime(seconds: 0.6, preferredTimescale: 600))
        _ = vfrSession.trimEnd(to: CMTime(seconds: 5.4, preferredTimescale: 600))

        let vfrOut = tempDir.appendingPathComponent("vfr_smart.mp4")
        let vfrPlan = ExportPlanner.makePlan(
            session: vfrSession, mediaInfo: vfrInfo, keyframeIndex: vfrKF,
            outputURL: vfrOut, ffmpegAvailable: true, mode: .smartCutExperimental
        )
        #expect(vfrPlan.canExport)
        let vfrResult = try await exporter.export(plan: vfrPlan, mediaInfo: vfrInfo, keyframeIndex: vfrKF, sourceRange: vfrSession.sourceRange) { _ in }
        #expect(abs(vfrResult.verifiedMediaInfo.duration.seconds - 4.8) <= 0.25)
        try await Self.verifyFullDecode(vfrOut, isVFR: true)
        try await Self.verifyMonotonicPTSAndAVSync(vfrOut)
    }

    @Test
    func smartCutHEVCOpenGOPAndVP9MKVWebMVerification() async throws {
        let tempDir = try Self.makeTempDir("fastcut-044-hevc-vp9")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let runner = ProcessRunner()
        let probe = MediaProbe()
        let exporter = SmartCutExporter()

        // 1. HEVC 8-bit SDR Open-GOP with B-frames (open-gop=1, keyint=30, bframes=3)
        let hevcURL = tempDir.appendingPathComponent("hevc_opengop.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=6",
            "-f", "lavfi", "-i", "sine=f=500:r=48000:d=6",
            "-c:v", "libx265", "-tag:v", "hvc1", "-pix_fmt", "yuv420p",
            "-x265-params", "open-gop=1:keyint=30:min-keyint=30:bframes=3:scenecut=0",
            "-c:a", "aac", "-b:a", "96k",
            hevcURL.path
        ])
        let hevcInfo = try await probe.probe(url: hevcURL)
        let hevcKF = try await KeyframeIndex.build(for: hevcURL, mediaInfo: hevcInfo)
        #expect(hevcKF.hasOpenGOP)

        // Trim from start=0 (closed IDR!) to end=4.4s (near open-GOP boundary -> uses endBoundary(atOrBefore:))
        var hevcSession = EditSession(sourceURL: hevcURL, duration: hevcInfo.duration)
        _ = hevcSession.trimEnd(to: CMTime(seconds: 4.4, preferredTimescale: 600))
        let hevcOut = tempDir.appendingPathComponent("hevc_opengop_smart.mp4")
        let hevcPlan = ExportPlanner.makePlan(
            session: hevcSession, mediaInfo: hevcInfo, keyframeIndex: hevcKF,
            outputURL: hevcOut, ffmpegAvailable: true, mode: .smartCutExperimental
        )
        #expect(hevcPlan.canExport)
        // Must have both copied core AND boundary re-encode when openGOPEndBoundary is present
        let hevcSummary = try #require(hevcPlan.smartCutSummary)
        #expect(hevcSummary.streamCopiedDuration.seconds > 2.0)

        let hevcRes = try await exporter.export(plan: hevcPlan, mediaInfo: hevcInfo, keyframeIndex: hevcKF, sourceRange: hevcSession.sourceRange) { _ in }
        #expect(abs(hevcRes.verifiedMediaInfo.duration.seconds - 4.4) <= 0.25)
        try await Self.verifyFullDecode(hevcOut)
        try await Self.verifyMonotonicPTSAndAVSync(hevcOut)

        // 2. VP9 8-bit SDR + Opus in WebM & MKV
        let vp9WebmURL = tempDir.appendingPathComponent("vp9_src.webm")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=6",
            "-f", "lavfi", "-i", "sine=f=600:r=48000:d=6",
            "-c:v", "libvpx-vp9", "-crf", "32", "-b:v", "0", "-deadline", "realtime", "-cpu-used", "6", "-g", "50", "-keyint_min", "50",
            "-c:a", "libopus", "-b:a", "64k",
            vp9WebmURL.path
        ])
        let vp9Info = try await probe.probe(url: vp9WebmURL)
        let vp9KF = try await KeyframeIndex.build(for: vp9WebmURL, mediaInfo: vp9Info)
        let vp9SourceHashes = Set(try await Self.probePackets(of: vp9WebmURL).compactMap(\.data_hash))

        var vp9Session = EditSession(sourceURL: vp9WebmURL, duration: vp9Info.duration)
        _ = vp9Session.trimStart(to: CMTime(seconds: 0.6, preferredTimescale: 600))
        _ = vp9Session.trimEnd(to: CMTime(seconds: 5.4, preferredTimescale: 600))

        // 2a. WebM Smart Cut
        let vp9OutWebm = tempDir.appendingPathComponent("vp9_smart.webm")
        let vp9PlanWebm = ExportPlanner.makePlan(
            session: vp9Session, mediaInfo: vp9Info, keyframeIndex: vp9KF,
            outputURL: vp9OutWebm, ffmpegAvailable: true, mode: .smartCutExperimental, outputContainer: .webm
        )
        #expect(vp9PlanWebm.canExport)
        let vp9WebmRes = try await exporter.export(plan: vp9PlanWebm, mediaInfo: vp9Info, keyframeIndex: vp9KF, sourceRange: vp9Session.sourceRange) { _ in }
        #expect(abs(vp9WebmRes.verifiedMediaInfo.duration.seconds - 4.8) <= 0.25)
        try await Self.verifyFullDecode(vp9OutWebm)
        try await Self.verifyMonotonicPTSAndAVSync(vp9OutWebm)

        let vp9OutHashes = Set(try await Self.probePackets(of: vp9OutWebm).compactMap(\.data_hash))
        #expect(vp9SourceHashes.intersection(vp9OutHashes).count >= 25)

        // 2b. VP9 -> MKV Smart Cut
        let vp9OutMKV = tempDir.appendingPathComponent("vp9_smart.mkv")
        let vp9PlanMKV = ExportPlanner.makePlan(
            session: vp9Session, mediaInfo: vp9Info, keyframeIndex: vp9KF,
            outputURL: vp9OutMKV, ffmpegAvailable: true, mode: .smartCutExperimental, outputContainer: .mkv
        )
        #expect(vp9PlanMKV.canExport)
        let vp9MKVRes = try await exporter.export(plan: vp9PlanMKV, mediaInfo: vp9Info, keyframeIndex: vp9KF, sourceRange: vp9Session.sourceRange) { _ in }
        #expect(abs(vp9MKVRes.verifiedMediaInfo.duration.seconds - 4.8) <= 0.25)
        try await Self.verifyFullDecode(vp9OutMKV)
        try await Self.verifyMonotonicPTSAndAVSync(vp9OutMKV)
    }

    @Test
    func smartCutReorderedCABPreservesMKVSubtitlesInAssemblyOrder() async throws {
        let tempDir = try Self.makeTempDir("fastcut-smartcut-cab-subs")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let runner = ProcessRunner()
        let srtURL = tempDir.appendingPathComponent("src.srt")
        let srt = """
        1
        00:00:00,400 --> 00:00:01,500
        Cue Segment A

        2
        00:00:02,400 --> 00:00:03,500
        Cue Segment B

        3
        00:00:04,400 --> 00:00:05,500
        Cue Segment C
        """
        try srt.write(to: srtURL, atomically: true, encoding: .utf8)

        let mkvURL = tempDir.appendingPathComponent("cab_subs.mkv")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=6",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=6",
            "-i", srtURL.path,
            "-map", "0:v:0", "-map", "1:a:0", "-map", "2:s:0",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "25", "-sc_threshold", "0",
            "-c:a", "aac", "-b:a", "96k",
            "-c:s", "srt",
            mkvURL.path
        ])

        let probe = MediaProbe()
        let info = try await probe.probe(url: mkvURL)
        let kf = try await KeyframeIndex.build(for: mkvURL, mediaInfo: info)

        var session = EditSession(sourceURL: mkvURL, duration: info.duration)
        let didSplit1 = session.split(at: CMTime(seconds: 2.0, preferredTimescale: 600))
        #expect(didSplit1)
        let didSplit2 = session.split(at: CMTime(seconds: 4.0, preferredTimescale: 600))
        #expect(didSplit2)
        let segA = session.segments[0]
        let segB = session.segments[1]
        let segC = session.segments[2]
        // Reorder to C (4..6s) -> A (0..2s) -> B (2..4s) with slight boundary trim so Smart Cut re-encodes boundaries
        session.reorderSegments(ids: [segC.id, segA.id, segB.id])
        let didTrim = session.removeRange(CMTimeRange(
            start: CMTime(seconds: 4.0, preferredTimescale: 600),
            end: CMTime(seconds: 4.2, preferredTimescale: 600)
        ))
        #expect(didTrim)

        let outURL = tempDir.appendingPathComponent("out_cab_subs.mkv")
        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: kf,
            outputURL: outURL,
            ffmpegAvailable: true,
            mode: .smartCutExperimental,
            outputContainer: .mkv
        )
        #expect(plan.canExport)
        #expect(plan.usesCustomOrder)

        let exporter = SmartCutExporter()
        _ = try await exporter.export(plan: plan, mediaInfo: info, keyframeIndex: kf, sourceRange: session.sourceRange) { _ in }
        try await Self.verifyFullDecode(outURL)

        let cues = try await SubtitleParser.extractEmbeddedWebVTTCues(
            from: outURL,
            streamIndex: try #require(try await probe.probe(url: outURL).auxiliaryStreams.first(where: { $0.codecType == "subtitle" })?.index)
        )
        #expect(cues.count == 3)
        #expect(cues[0].text.contains("Cue Segment C"))
        #expect(cues[1].text.contains("Cue Segment A"))
        #expect(cues[2].text.contains("Cue Segment B"))
        #expect(cues[0].start < cues[1].start && cues[1].start < cues[2].start)
    }
}
