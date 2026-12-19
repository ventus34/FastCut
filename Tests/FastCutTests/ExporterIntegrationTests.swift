import CoreMedia
import CryptoKit
import Foundation
import Testing
@testable import FastCut

@Suite
final class ExporterIntegrationTests {
    private let tempDir: URL
    private let ffmpegURL: URL
    private let ffprobeURL: URL
    private let runner = ProcessRunner()
    private let probe: MediaProbe
    private let exporter: StreamCopyExporter
    private let smartCutExporter: SmartCutExporter
    private let merger: StreamCopyMerger
    private let frameExtractor: FramePreviewExtractor

    init() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FastCutIntegration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        ffmpegURL = try #require(ToolLocator.locate("ffmpeg"), "ffmpeg must be installed to run integration tests")
        ffprobeURL = try #require(ToolLocator.locate("ffprobe"), "ffprobe must be installed to run integration tests")
        probe = MediaProbe(runner: runner, ffprobeURL: ffprobeURL)
        exporter = StreamCopyExporter(runner: runner, probe: probe, ffmpegURL: ffmpegURL, ffprobeURL: ffprobeURL)
        smartCutExporter = SmartCutExporter(runner: runner, probe: probe, ffmpegURL: ffmpegURL, ffprobeURL: ffprobeURL)
        merger = StreamCopyMerger(runner: runner, probe: probe, ffmpegURL: ffmpegURL, ffprobeURL: ffprobeURL)
        frameExtractor = FramePreviewExtractor(runner: runner, ffmpegURL: ffmpegURL)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Helpers

    private func generateFixture(args: [String]) async throws {
        _ = try await runner.run(executableURL: ffmpegURL, arguments: ["-nostdin", "-hide_banner", "-y"] + args)
    }

    private func verifyDecodeClean(url: URL) async throws {
        _ = try await runner.run(
            executableURL: ffmpegURL,
            arguments: ["-nostdin", "-v", "error", "-i", url.path, "-f", "null", "-"]
        )
    }

    private func videoFrameHashes(in url: URL, noAutoRotate: Bool = false) async throws -> [String] {
        var args = ["-nostdin", "-v", "error", "-xerror"]
        if noAutoRotate {
            args.append("-noautorotate")
        }
        args += ["-i", url.path, "-map", "0:v:0", "-fps_mode", "passthrough", "-f", "framemd5", "-"]
        let output = try await runner.run(
            executableURL: ffmpegURL,
            arguments: args
        )
        return String(decoding: output.stdout, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line in
            guard !line.hasPrefix("#") else { return nil }
            return line.split(separator: ",").last?.trimmingCharacters(in: .whitespaces)
        }
    }

    private func sha256(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - V0.1 Core Stream Copy Tests

    @Test
    @MainActor
    func timelineEndSelectionDoesNotRestoreRemovedFrames() async throws {
        let source = tempDir.appendingPathComponent("fractional-end.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc2=size=128x128:rate=24",
            "-frames:v", "121", "-c:v", "libx264", "-g", "48", "-sc_threshold", "0",
            source.path
        ])
        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)
        var session = EditSession(sourceURL: source, duration: info.duration)
        let timelineEnd = TimelineView.sourceTime(at: 500, width: 500, in: session.sourceRange)
        #expect(timelineEnd == session.sourceRange.end)
        session.setMarkA(CMTime(value: 2, timescale: 1))
        session.setMarkB(timelineEnd)
        let removed = session.removeSelection()
        #expect(removed)

        let output = tempDir.appendingPathComponent("without-tail.mp4")
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: index,
                                          outputURL: output, ffmpegAvailable: true)
        #expect(plan.plannedSegments.count == 1)
        _ = try await exporter.export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        let expected = try await videoFrameHashes(in: source).prefix(48)
        let actual = try await videoFrameHashes(in: output)
        #expect(actual == Array(expected))
    }

    @Test
    func streamCopyKeepsALACPacketCrossingTheCutStart() async throws {
        let source = tempDir.appendingPathComponent("alac.mov")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc2=duration=5:size=192x128:rate=25",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=5:sample_rate=48000",
            "-c:v", "libx264", "-g", "25", "-sc_threshold", "0", "-c:a", "alac",
            source.path
        ])
        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)

        func audioPackets(_ url: URL) async throws -> [(start: Double, duration: Double, hash: String)] {
            let result = try await runner.run(executableURL: ffprobeURL, arguments: [
                "-v", "error", "-select_streams", "a:0", "-show_packets", "-show_data_hash", "sha256",
                "-show_entries", "packet=pts_time,duration_time,data_hash", "-of", "json", url.path
            ])
            struct Packet: Decodable {
                let pts_time: String
                let duration_time: String
                let data_hash: String
            }
            struct PacketList: Decodable { let packets: [Packet] }
            let packetList = try JSONDecoder().decode(PacketList.self, from: result.stdout)
            return packetList.packets.compactMap { packet in
                guard let start = Double(packet.pts_time), let duration = Double(packet.duration_time) else { return nil }
                return (start, duration, packet.data_hash)
            }
        }

        let originalPackets = try await audioPackets(source)
        let overlappingPacket = try #require(originalPackets.first { $0.start < 3 && $0.start + $0.duration > 3 })
        var session = EditSession(sourceURL: source, duration: info.duration)
        func keep(_ start: Int64, _ end: Int64) {
            session.setMarkA(CMTime(value: start, timescale: 1))
            session.setMarkB(CMTime(value: end, timescale: 1))
            let kept = session.keepSelection()
            #expect(kept)
        }
        keep(3, 4)
        for joined in [false, true] {
            if joined { keep(1, 2) }
            let output = tempDir.appendingPathComponent("alac-trim-\(joined).mov")
            let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: index,
                                              outputURL: output, ffmpegAvailable: true)
            let result = try await exporter.export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
            let audio = try #require(result.verifiedMediaInfo.primaryAudio)
            let video = try #require(result.verifiedMediaInfo.primaryVideo)
            #expect(abs(audio.startTime.seconds) < 0.001)
            #expect(abs(video.startTime.seconds) < 0.001)
            let copiedPackets = try await audioPackets(output)
            #expect(copiedPackets.contains { $0.hash == overlappingPacket.hash })
            if !joined {
                let first = try #require(copiedPackets.first)
                #expect(first.hash == overlappingPacket.hash)
                #expect(first.start < 0 && first.start + first.duration > 0)
            }
        }
    }

    @Test
    func h264AACClosedGOPSingleTrimAndMultiSegmentCut() async throws {
        let source = tempDir.appendingPathComponent("h264_closed.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc=duration=6:size=640x360:rate=30",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=6:sample_rate=48000",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-bf", "0",
            "-g", "30", "-keyint_min", "30", "-sc_threshold", "0",
            "-c:a", "aac", "-b:a", "128k",
            source.path
        ])

        let sourceHashBefore = try sha256(of: source)
        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)

        #expect(info.primaryVideo?.codecName == "h264")
        #expect(info.audioStreams.count == 1)
        #expect(index.points.count == 6)

        // 1. Single-segment trim [1s, 5s)
        var singleSession = EditSession(sourceURL: source, duration: info.duration)
        singleSession.removeRange(CMTimeRange(start: .zero, end: CMTime(seconds: 1, preferredTimescale: 1000)))
        singleSession.removeRange(CMTimeRange(start: CMTime(seconds: 5, preferredTimescale: 1000), end: info.duration))

        let singleOut = tempDir.appendingPathComponent("single_trim.mp4")
        let singlePlan = ExportPlanner.makePlan(
            session: singleSession,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: singleOut,
            ffmpegAvailable: true
        )
        #expect(singlePlan.canExport)
        #expect(!singlePlan.requiresConcatenation)

        let singleResult = try await exporter.export(plan: singlePlan, sourceRange: singleSession.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(singleResult.verifiedMediaInfo.primaryVideo?.codecName == "h264")
        #expect(singleResult.verifiedMediaInfo.audioStreams.count == 1)
        #expect(abs(singleResult.verifiedMediaInfo.duration.seconds - 4.0) < 0.15)
        try await verifyDecodeClean(url: singleOut)

        // 2. Multi-segment cut: remove [2s, 4s) -> keep [0, 2s) + [4s, 6s)
        var multiSession = EditSession(sourceURL: source, duration: info.duration)
        multiSession.removeRange(CMTimeRange(
            start: CMTime(seconds: 2, preferredTimescale: 1000),
            end: CMTime(seconds: 4, preferredTimescale: 1000)
        ))

        let multiOut = tempDir.appendingPathComponent("multi_cut.mp4")
        let multiPlan = ExportPlanner.makePlan(
            session: multiSession,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: multiOut,
            ffmpegAvailable: true
        )
        #expect(multiPlan.canExport)
        #expect(multiPlan.requiresConcatenation)

        let multiResult = try await exporter.export(plan: multiPlan, sourceRange: multiSession.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(multiResult.verifiedMediaInfo.primaryVideo?.codecName == "h264")
        #expect(multiResult.verifiedMediaInfo.audioStreams.count == 1)
        #expect(abs(multiResult.verifiedMediaInfo.duration.seconds - 4.0) < 0.2)
        try await verifyDecodeClean(url: multiOut)

        #expect(try sha256(of: source) == sourceHashBefore)
    }

    @Test
    func h264WithBFramesMultiCut() async throws {
        let source = tempDir.appendingPathComponent("h264_bframes.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc=duration=6:size=640x360:rate=30",
            "-f", "lavfi", "-i", "sine=frequency=523:duration=6:sample_rate=48000",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-bf", "2",
            "-g", "30", "-keyint_min", "30", "-sc_threshold", "0",
            "-c:a", "aac",
            source.path
        ])

        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)
        #expect(info.primaryVideo?.hasBFrames == true)

        var session = EditSession(sourceURL: source, duration: info.duration)
        session.removeRange(CMTimeRange(
            start: CMTime(seconds: 1.8, preferredTimescale: 1000),
            end: CMTime(seconds: 4.2, preferredTimescale: 1000)
        ))

        let out = tempDir.appendingPathComponent("h264_bframes_cut.mp4")
        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: out,
            ffmpegAvailable: true
        )
        #expect(plan.canExport)
        #expect(plan.warnings.contains { $0.code == "b_frames_open_gop_note" })
        #expect(plan.plannedSegments.count == 2)

        let result = try await exporter.export(plan: plan, sourceRange: session.sourceRange) { _ in }
        #expect(result.verifiedMediaInfo.primaryVideo?.codecName == "h264")
        let sourceFrames = try await videoFrameHashes(in: source)
        let outputFrames = try await videoFrameHashes(in: out)
        #expect(outputFrames == Array(sourceFrames.prefix(60)) + Array(sourceFrames.suffix(60)))
    }

    @Test
    func transportStreamCutUsesTheSameClockAsThePlayhead() async throws {
        let source = tempDir.appendingPathComponent("source.ts")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc2=duration=6:size=128x72:rate=25",
            "-c:v", "libx264", "-bf", "0", "-g", "25", "-sc_threshold", "0", source.path
        ])
        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)
        #expect(info.startTime.seconds > 0)
        #expect(index.points.first?.pts.seconds == 0)
        let output = tempDir.appendingPathComponent("cut.mkv")

        var early = EditSession(sourceURL: source, duration: info.duration)
        early.setMarkA(CMTime(value: 4, timescale: 10))
        early.setMarkB(CMTime(value: 12, timescale: 10))
        early.keepOnlySelection()
        let earlyPlan = ExportPlanner.makePlan(session: early, mediaInfo: info, keyframeIndex: index,
                                              outputURL: output, ffmpegAvailable: true)
        #expect(earlyPlan.canExport)
        #expect(earlyPlan.plannedSegments.first?.actualRange.start.seconds == 0)

        var session = EditSession(sourceURL: source, duration: info.duration)
        session.setMarkA(CMTime(value: 2, timescale: 1))
        session.setMarkB(CMTime(value: 4, timescale: 1))
        session.keepOnlySelection()
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: index,
                                         outputURL: output, ffmpegAvailable: true)
        _ = try await exporter.export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        let sourceFrames = try await videoFrameHashes(in: source)
        let outputFrames = try await videoFrameHashes(in: output)
        #expect(outputFrames == Array(sourceFrames[50..<100]))
    }

    @Test
    func audioExtractionCopiesOnlyPacketsWithinAnInteriorSelection() async throws {
        let source = tempDir.appendingPathComponent("audio-with-long-gops.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc2=duration=6:size=128x72:rate=25",
            "-f", "lavfi", "-i", "sine=frequency=446:duration=6:sample_rate=48000",
            "-c:v", "libx264", "-bf", "0", "-g", "25", "-sc_threshold", "0", "-c:a", "aac", source.path
        ])
        let info = try await probe.probe(url: source)
        let output = tempDir.appendingPathComponent("interior.m4a")
        var session = EditSession(sourceURL: source, duration: info.duration)
        session.setMarkA(CMTime(value: 245, timescale: 100))
        session.setMarkB(CMTime(value: 435, timescale: 100))
        session.keepOnlySelection()
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil, outputURL: output,
                                         ffmpegAvailable: true, operation: .extractAudio)
        _ = try await exporter.export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }

        struct Packet: Decodable {
            let pts_time: String
            let duration_time: String
            let data_hash: String
        }
        struct Probe: Decodable { let packets: [Packet] }
        func audioPackets(_ url: URL) async throws -> [Packet] {
        let result = try await runner.run(
            executableURL: ffprobeURL,
            arguments: ["-v", "error", "-select_streams", "a:0", "-show_packets", "-show_data_hash", "md5",
                        "-show_entries", "packet=pts_time,duration_time,data_hash", "-of", "json", url.path]
        )
        return try JSONDecoder().decode(Probe.self, from: result.stdout).packets
    }
    let expected = try await audioPackets(source).filter { packet in
            guard let time = Double(packet.pts_time), let duration = Double(packet.duration_time) else { return false }
            return time >= 2.45 && time + duration <= 4.35
        }
        let extracted = try await audioPackets(output)
        #expect(!expected.isEmpty)
        #expect(extracted.map(\.data_hash) == expected.map(\.data_hash))
    }

    @Test
    func hevc10BitHLGPreservesColorTagsAndBitDepth() async throws {
        let source = tempDir.appendingPathComponent("hevc_hlg.mov")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc2=duration=4:size=640x360:rate=30",
            "-c:v", "libx265", "-pix_fmt", "yuv420p10le",
            "-tag:v", "hvc1",
            "-x265-params", "keyint=30:min-keyint=30:scenecut=0:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc",
            "-color_primaries", "bt2020",
            "-color_trc", "arib-std-b67",
            "-colorspace", "bt2020nc",
            source.path
        ])

        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)

        #expect(info.primaryVideo?.codecName == "hevc")
        #expect(info.primaryVideo?.bitDepth == 10)
        #expect(info.primaryVideo?.hdrFormat == .hlg)

        var session = EditSession(sourceURL: source, duration: info.duration)
        session.removeRange(CMTimeRange(start: .zero, end: CMTime(seconds: 1, preferredTimescale: 1000)))

        let out = tempDir.appendingPathComponent("hevc_hlg_cut.mov")
        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: out,
            ffmpegAvailable: true
        )
        #expect(plan.canExport)

        let result = try await exporter.export(plan: plan, sourceRange: session.sourceRange) { _ in }
        let outVideo = try #require(result.verifiedMediaInfo.primaryVideo)
        #expect(outVideo.codecName == "hevc")
        #expect(outVideo.bitDepth == 10)
        #expect(outVideo.hdrFormat == .hlg)
        try await verifyDecodeClean(url: out)
    }

    @Test
    func dolbyVisionHeaderSurvivesJoinedSeparateAndRemuxExports() async throws {
        let source = tempDir.appendingPathComponent("dolby.mov")
        let withoutDolbyVision = tempDir.appendingPathComponent("without-dolby.mov")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc2=duration=4:size=192x128:rate=12",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=4:sample_rate=48000",
            "-c:v", "libx265", "-pix_fmt", "yuv420p10le", "-tag:v", "hvc1",
            "-x265-params", "open-gop=0:keyint=12:min-keyint=12:scenecut=0",
            "-color_primaries", "bt2020", "-color_trc", "arib-std-b67", "-colorspace", "bt2020nc",
            "-c:a", "aac",
            source.path
        ])
        try FileManager.default.copyItem(at: source, to: withoutDolbyVision)

        // A synthetic decoder record exercises container metadata without media from a real recording.
        let config = try JSONDecoder().decode(DolbyVisionConfiguration.self, from: Data("""
            { "dv_version_major": 1, "dv_version_minor": 0, "dv_profile": 8, "dv_level": 4,
              "rpu_present_flag": 0, "el_present_flag": 0, "bl_present_flag": 1,
              "dv_bl_signal_compatibility_id": 4 }
            """.utf8))
        let ambient = try JSONDecoder().decode(AmbientViewingEnvironment.self, from: Data("""
            { "ambient_illuminance": "3140000/10000", "ambient_light_x": "15635/50000",
              "ambient_light_y": "16450/50000" }
            """.utf8))
        let fixtureMetadata = VideoStreamInfo(
            index: 0, codecName: "hevc", width: 192, height: 128,
            timeBase: Rational(numerator: 1, denominator: 12), hdrFormat: .dolbyVision,
            dolbyVisionConfiguration: config, ambientViewingEnvironment: ambient
        )
        try StreamCopyHDR.restoreMOVMetadata(in: source, video: fixtureMetadata)

        let info = try await probe.probe(url: source)
        let sourceVideo = try #require(info.primaryVideo)
        #expect(sourceVideo.dolbyVisionConfiguration?.profile == 8)
        #expect(sourceVideo.dolbyVisionConfiguration?.compatibilityID == 4)
        #expect(sourceVideo.ambientViewingEnvironment == ambient)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)
        var session = EditSession(sourceURL: source, duration: info.duration)
        session.removeRange(CMTimeRange(start: CMTime(value: 1, timescale: 1), duration: CMTime(value: 1, timescale: 1)))

        for (operation, container): (ExportOperation, OutputContainer) in [
            (.singleFile, .mov), (.singleFile, .mp4), (.separateSegments, .mov), (.remuxOnly, .m4v)
        ] {
            let plan = ExportPlanner.makePlan(
                session: session,
                mediaInfo: info,
                keyframeIndex: index,
                outputURL: tempDir.appendingPathComponent("dolby-\(operation.rawValue).\(container.fileExtension)"),
                ffmpegAvailable: true,
                operation: operation,
                outputContainer: container
            )
            #expect(plan.canExport)
            #expect(plan.plannedSegments.count == (operation == .remuxOnly ? 1 : 2))
            let result = try await exporter.export(plan: plan, sourceRange: session.sourceRange) { _ in }
            for url in result.outputURLs {
                let output = try await probe.probe(url: url)
                let video = try #require(output.primaryVideo)
                #expect(video.hdrFormat == .dolbyVision)
                #expect(video.codecTag == "hvc1")
                #expect(video.dolbyVisionConfiguration == sourceVideo.dolbyVisionConfiguration)
                #expect(video.ambientViewingEnvironment == sourceVideo.ambientViewingEnvironment)
                #expect(video.startTime.seconds < 0.09)
                #expect((output.primaryAudio?.startTime.seconds ?? 1) < 0.09)
                try await verifyDecodeClean(url: url)
            }
        }

        let otherInfo = try await probe.probe(url: withoutDolbyVision)
        let clips = [info, otherInfo].map { MergeClip(url: $0.url, mediaInfo: $0) }
        let mergeOutput = tempDir.appendingPathComponent("mixed-hdr.mp4")
        for orderedClips in [clips, Array(clips.reversed())] {
            let plan = MergePlanner.makePlan(clips: orderedClips, outputURL: mergeOutput, ffmpegAvailable: true)
            #expect(plan.blockingIssues.contains { $0.clipIndex == 1 && $0.message.contains("HDR format") })
            await #expect(throws: StreamCopyExportError.self) {
                _ = try await merger.merge(plan: plan) { _ in }
            }
        }
        #expect(!FileManager.default.fileExists(atPath: mergeOutput.path))
    }

    @Test
    func movWithRotationAndNoAudioPreservesMetadata() async throws {
        let raw = tempDir.appendingPathComponent("raw_rot.mov")
        let source = tempDir.appendingPathComponent("rotated_no_audio.mov")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc=duration=4:size=360x640:rate=30",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "30",
            raw.path
        ])
        try await generateFixture(args: [
            "-display_rotation", "90", "-i", raw.path,
            "-c", "copy",
            source.path
        ])

        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)
        #expect(info.audioStreams.isEmpty)
        #expect(abs(info.primaryVideo?.rotationDegrees ?? 0) == 90)

        var session = EditSession(sourceURL: source, duration: info.duration)
        session.removeRange(CMTimeRange(start: CMTime(seconds: 3, preferredTimescale: 1000), end: info.duration))

        let out = tempDir.appendingPathComponent("rotated_out.mov")
        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: out,
            ffmpegAvailable: true
        )
        #expect(plan.canExport)

        let result = try await exporter.export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(result.verifiedMediaInfo.audioStreams.isEmpty)
        #expect(abs(result.verifiedMediaInfo.primaryVideo?.rotationDegrees ?? 0) == 90)
        try await verifyDecodeClean(url: out)
    }

    @Test
    func multiAudioStreamsAreAllPreserved() async throws {
        let source = tempDir.appendingPathComponent("dual_audio.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc=duration=4:size=640x360:rate=30",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=4:sample_rate=48000",
            "-f", "lavfi", "-i", "sine=frequency=880:duration=4:sample_rate=48000",
            "-map", "0:v:0", "-map", "1:a:0", "-map", "2:a:0",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "30",
            "-c:a", "aac",
            source.path
        ])

        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)
        #expect(info.audioStreams.count == 2)

        var session = EditSession(sourceURL: source, duration: info.duration)
        session.removeRange(CMTimeRange(
            start: CMTime(seconds: 1, preferredTimescale: 1000),
            end: CMTime(seconds: 2, preferredTimescale: 1000)
        ))

        let out = tempDir.appendingPathComponent("dual_audio_cut.mp4")
        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: out,
            ffmpegAvailable: true
        )
        #expect(plan.canExport)

        let result = try await exporter.export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(result.verifiedMediaInfo.audioStreams.count == 2)
        try await verifyDecodeClean(url: out)
    }

    @Test
    func unicodePathsWithSpacesAndQuotesExportCleanlyWithoutTempLeaks() async throws {
        let subDir = tempDir.appendingPathComponent("Nagrania z '26", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let source = subDir.appendingPathComponent("środek test 'clip'.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc=duration=4:size=320x240:rate=30",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "30",
            source.path
        ])

        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)

        var session = EditSession(sourceURL: source, duration: info.duration)
        session.removeRange(CMTimeRange(
            start: CMTime(seconds: 1, preferredTimescale: 1000),
            end: CMTime(seconds: 2, preferredTimescale: 1000)
        ))

        let out = subDir.appendingPathComponent("środek test 'clip'_cut.mp4")
        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: out,
            ffmpegAvailable: true
        )

        let result = try await exporter.export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(FileManager.default.fileExists(atPath: result.outputURL.path))
        try await verifyDecodeClean(url: out)

        let contents = try FileManager.default.contentsOfDirectory(atPath: subDir.path)
        let leftoverTemps = contents.filter { $0.hasPrefix(".fastcut-tmp-") }
        #expect(leftoverTemps.isEmpty)
    }

    // MARK: - V0.2 & V0.3 Extended Operations Tests

    @Test
    func mkvStreamCopyPreviewFrameAndRemuxToMP4() async throws {
        let source = tempDir.appendingPathComponent("sample.mkv")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc=duration=5:size=640x360:rate=30",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=5:sample_rate=48000",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-bf", "0",
            "-g", "30", "-keyint_min", "30", "-sc_threshold", "0",
            "-c:a", "aac",
            source.path
        ])

        let info = try await probe.probe(url: source)
        #expect(!info.isAVPlayerNativelyPlayable)
        #expect(info.isSupportedForStreamCopy)

        // On-demand PNG frame preview for MKV
        let frameData = try await frameExtractor.extractFrameData(url: source, at: CMTime(seconds: 2.0, preferredTimescale: 600))
        #expect(frameData.count > 100)
        // PNG magic bytes: 89 50 4E 47
        #expect(Array(frameData.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])

        // 1. Multi-cut MKV -> MKV
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)
        var session = EditSession(sourceURL: source, duration: info.duration)
        session.removeRange(CMTimeRange(start: CMTime(seconds: 2, preferredTimescale: 1000), end: CMTime(seconds: 3, preferredTimescale: 1000)))

        let mkvOut = tempDir.appendingPathComponent("trimmed.mkv")
        let mkvPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: mkvOut,
            ffmpegAvailable: true,
            operation: .singleFile,
            outputContainer: .mkv
        )
        #expect(mkvPlan.canExport)
        let mkvResult = try await exporter.export(plan: mkvPlan, sourceRange: session.sourceRange) { _ in }
        #expect(abs(mkvResult.verifiedMediaInfo.duration.seconds - 4.0) < 0.25)
        try await verifyDecodeClean(url: mkvOut)

        // 2. Lossless Remux MKV -> MP4
        let remuxOut = tempDir.appendingPathComponent("remuxed.mp4")
        let remuxPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: remuxOut,
            ffmpegAvailable: true,
            operation: .remuxOnly,
            outputContainer: .mp4
        )
        #expect(remuxPlan.canExport)
        let remuxResult = try await exporter.export(plan: remuxPlan, sourceRange: session.sourceRange) { _ in }
        #expect(remuxResult.verifiedMediaInfo.primaryVideo?.codecName == "h264")
        #expect(abs(remuxResult.verifiedMediaInfo.duration.seconds - 5.0) < 0.2)
        try await verifyDecodeClean(url: remuxOut)
    }

    @Test
    func separateSegmentsAndLosslessAudioExtraction() async throws {
        let source = tempDir.appendingPathComponent("multi_ops.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc=duration=6:size=640x360:rate=30",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=6:sample_rate=48000",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-bf", "0",
            "-g", "30", "-keyint_min", "30", "-sc_threshold", "0",
            "-c:a", "aac",
            source.path
        ])

        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)

        var session = EditSession(sourceURL: source, duration: info.duration)
        session.removeRange(CMTimeRange(start: CMTime(seconds: 2, preferredTimescale: 1000), end: CMTime(seconds: 4, preferredTimescale: 1000)))

        // 1. Separate segments
        let segDir = tempDir.appendingPathComponent("segments_out", isDirectory: true)
        try FileManager.default.createDirectory(at: segDir, withIntermediateDirectories: true)

        let sepPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: segDir,
            ffmpegAvailable: true,
            operation: .separateSegments,
            outputContainer: .mp4
        )
        #expect(sepPlan.canExport)
        let sepResult = try await exporter.export(plan: sepPlan, sourceRange: session.sourceRange) { _ in }
        #expect(sepResult.outputURLs.count == 2)
        for segURL in sepResult.outputURLs {
            #expect(FileManager.default.fileExists(atPath: segURL.path))
            try await verifyDecodeClean(url: segURL)
        }
        let repeatPlan = ExportPlanner.makePlan(
            session: session, mediaInfo: info, keyframeIndex: index, outputURL: segDir,
            ffmpegAvailable: true, operation: .separateSegments, outputContainer: .mp4
        )
        #expect(!repeatPlan.canExport)
        #expect(repeatPlan.blockingIssues.contains(.destinationExists(sepResult.outputURLs[0])))
        let before = try sepResult.outputURLs.map(sha256)
        // A plan made before the files appeared must also fail at execution time.
        await #expect(throws: StreamCopyExportError.self) {
            _ = try await exporter.export(plan: sepPlan, sourceRange: session.sourceRange) { _ in }
        }
        #expect(try sepResult.outputURLs.map(sha256) == before)

        // 2. Lossless Audio Extraction (.m4a)
        let audioOut = tempDir.appendingPathComponent("extracted.m4a")
        let audioPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: audioOut,
            ffmpegAvailable: true,
            operation: .extractAudio
        )
        #expect(audioPlan.canExport)
        let audioResult = try await exporter.export(plan: audioPlan, sourceRange: session.sourceRange) { _ in }
        #expect(audioResult.verifiedMediaInfo.videoStreams.isEmpty)
        #expect(audioResult.verifiedMediaInfo.audioStreams.count == 1)
        #expect(audioResult.verifiedMediaInfo.audioStreams[0].codecName == "aac")
        try await verifyDecodeClean(url: audioOut)
    }

    @Test
    func streamCopyMergeJoinsCompatibleClipsWithUnicodePaths() async throws {
        let clip1 = tempDir.appendingPathComponent("część '1'.mp4")
        let clip2 = tempDir.appendingPathComponent("część '2'.mp4")
        for (url, freq) in [(clip1, 440), (clip2, 660)] {
            try await generateFixture(args: [
                "-f", "lavfi", "-i", "testsrc=duration=2:size=640x360:rate=30",
                "-f", "lavfi", "-i", "sine=frequency=\(freq):duration=2:sample_rate=48000",
                "-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "30",
                "-c:a", "aac",
                url.path
            ])
        }

        let info1 = try await probe.probe(url: clip1)
        let info2 = try await probe.probe(url: clip2)
        let mergedOut = tempDir.appendingPathComponent("połączony 'film'.mp4")

        let plan = MergePlanner.makePlan(
            clips: [MergeClip(url: clip1, mediaInfo: info1), MergeClip(url: clip2, mediaInfo: info2)],
            outputURL: mergedOut,
            ffmpegAvailable: true
        )
        #expect(plan.canMerge)

        let result = try await merger.merge(plan: plan) { _ in }
        #expect(abs(result.verifiedMediaInfo.duration.seconds - 4.0) < 0.2)
        #expect(result.verifiedMediaInfo.audioStreams.count == 1)
        try await verifyDecodeClean(url: mergedOut)
    }

    @Test
    func experimentalSmartCutReencodesOnlyBoundariesAndDecodesCleanly() async throws {
        let source = tempDir.appendingPathComponent("smartcut_src.mp4")
        // 6s video with 2s GOP (keyframes at 0, 2, 4s)
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc=duration=6:size=640x360:rate=30",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=6:sample_rate=48000",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-bf", "0",
            "-g", "60", "-keyint_min", "60", "-sc_threshold", "0",
            "-c:a", "aac", "-b:a", "192k",
            source.path
        ])

        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)

        // Keep [1.5s, 4.5s) -> crosses keyframes at 2s and 4s!
        var session = EditSession(sourceURL: source, duration: info.duration)
        session.removeRange(CMTimeRange(start: .zero, end: CMTime(seconds: 1.5, preferredTimescale: 1000)))
        session.removeRange(CMTimeRange(start: CMTime(seconds: 4.5, preferredTimescale: 1000), end: info.duration))

        let out = tempDir.appendingPathComponent("smartcut_out.mp4")
        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: out,
            ffmpegAvailable: true,
            operation: .singleFile,
            mode: .smartCutExperimental,
            outputContainer: .mp4
        )
        #expect(plan.canExport)
        #expect(plan.smartCutSummary != nil)

        let result = try await smartCutExporter.export(
            plan: plan,
            mediaInfo: info,
            keyframeIndex: index,
            sourceRange: session.sourceRange
        ) { _ in }

        #expect(abs(result.verifiedMediaInfo.duration.seconds - 3.0) < 0.2)
        #expect(result.verifiedMediaInfo.primaryVideo?.codecName == "h264")
        #expect(result.verifiedMediaInfo.audioStreams.count == 1)
        try await verifyDecodeClean(url: out)
    }

    @Test
    func smartCutPreservesRotationAndClipsSubtitlesAcrossBoundaryPieces() async throws {
        let raw = tempDir.appendingPathComponent("unrotated.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc2=duration=4:size=128x72:rate=25",
            "-c:v", "libx264", "-bf", "0", "-g", "25", "-sc_threshold", "0", raw.path
        ])
        let text = tempDir.appendingPathComponent("captions.srt")
        try "1\n00:00:00,800 --> 00:00:02,800\nAcross the cut\n".write(to: text, atomically: true, encoding: .utf8)
        let source = tempDir.appendingPathComponent("rotated.mp4")
        try await generateFixture(args: [
            "-display_rotation", "90", "-i", raw.path, "-i", text.path,
            "-map", "0:v:0", "-map", "1:s:0", "-c:v", "copy", "-c:s", "mov_text", source.path
        ])
        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)
        #expect(info.primaryVideo?.rotationDegrees == 90)
        var session = EditSession(sourceURL: source, duration: info.duration)
        let wanted = [
            CMTimeRange(start: CMTime(value: 7, timescale: 10), end: CMTime(value: 13, timescale: 10)),
            CMTimeRange(start: CMTime(value: 25, timescale: 10), end: CMTime(value: 33, timescale: 10))
        ]
        session.segments = wanted.map { VideoSegment(sourceRange: $0) }
        let output = tempDir.appendingPathComponent("portrait_cut.mp4")
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: index,
                                         outputURL: output, ffmpegAvailable: true, mode: .smartCutExperimental)
        let result = try await smartCutExporter.export(plan: plan, mediaInfo: info, keyframeIndex: index,
                                                      sourceRange: session.sourceRange) { _ in }
        #expect(result.verifiedMediaInfo.primaryVideo?.rotationDegrees == 90)
        #expect(result.verifiedMediaInfo.primaryVideo?.width == 128)
        #expect(result.verifiedMediaInfo.primaryVideo?.height == 72)
        let subtitles = try await runner.run(executableURL: ffmpegURL, arguments: [
            "-nostdin", "-v", "error", "-i", output.path, "-map", "0:s:0", "-f", "srt", "pipe:1"
        ])
        let srt = String(decoding: subtitles.stdout, as: UTF8.self)
        #expect(srt.contains("00:00:00,100 --> 00:00:00,900"))
        #expect(srt.components(separatedBy: "Across the cut").count == 2)

        session.segments.append(VideoSegment(sourceRange: CMTimeRange(
            start: CMTime(value: 34, timescale: 10), end: CMTime(value: 38, timescale: 10)
        )))
        let parts = tempDir.appendingPathComponent("portrait_parts", isDirectory: true)
        let partsPlan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: index,
                                              outputURL: parts, ffmpegAvailable: true,
                                              operation: .separateSegments, mode: .smartCutExperimental)
        let partsResult = try await smartCutExporter.export(plan: partsPlan, mediaInfo: info, keyframeIndex: index,
                                                           sourceRange: session.sourceRange) { _ in }
        var subtitleCounts: [Int] = []
        for url in partsResult.outputURLs {
            let part = try await probe.probe(url: url)
            #expect(part.primaryVideo?.rotationDegrees == 90)
            subtitleCounts.append(part.auxiliaryStreams.filter { $0.codecType == "subtitle" }.count)
        }
        #expect(subtitleCounts == [1, 1, 0])
    }

    @Test
    func hevcOpenGOPDetectionEmitsWarningOnOpenGOPCut() async throws {
        let source = tempDir.appendingPathComponent("hevc_opengop.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc=duration=5:size=320x240:rate=30",
            "-c:v", "libx265", "-pix_fmt", "yuv420p", "-tag:v", "hvc1",
            "-x265-params", "open-gop=1:keyint=30:min-keyint=30:scenecut=0:bframes=3",
            source.path
        ])

        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)
        #expect(index.points.count >= 4)
        #expect(index.hasOpenGOP)

        if let openPoint = index.points.first(where: { $0.safety == .openGOPWithLeadingFrames }) {
            var session = EditSession(sourceURL: source, duration: info.duration)
            let cutTime = CMTimeAdd(openPoint.pts, CMTime(seconds: 0.1, preferredTimescale: 1000))
            session.removeRange(CMTimeRange(start: .zero, end: cutTime))

            let out = tempDir.appendingPathComponent("hevc_opengop_cut.mp4")
            let plan = ExportPlanner.makePlan(
                session: session,
                mediaInfo: info,
                keyframeIndex: index,
                outputURL: out,
                ffmpegAvailable: true
            )
            #expect(plan.canExport)
            #expect(plan.warnings.contains { $0.code == "open_gop_cut" })
        }
    }

    @Test
    func hevcOpenGOPEndCutWorksAfterAnEditList() async throws {
        let original = tempDir.appendingPathComponent("open.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc2=duration=6:size=160x96:rate=30",
            "-c:v", "libx265", "-pix_fmt", "yuv420p", "-tag:v", "hvc1",
            "-x265-params", "open-gop=1:keyint=30:min-keyint=30:scenecut=0:bframes=3:b-adapt=0",
            original.path
        ])
        let source = tempDir.appendingPathComponent("with-edit-list.mp4")
        try await generateFixture(args: ["-ss", "0.4", "-i", original.path, "-c", "copy", source.path])
        let packets = try await runner.run(executableURL: ffprobeURL, arguments: [
            "-v", "error", "-select_streams", "v:0", "-show_entries", "packet=flags", "-of", "csv=p=0", source.path
        ])
        #expect(String(decoding: packets.stdout, as: UTF8.self).contains("KD"))

        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)
        var session = EditSession(sourceURL: source, duration: info.duration)
        let requestedEnd = CMTime(value: 21, timescale: 10)
        session.setMarkA(.zero)
        session.setMarkB(requestedEnd)
        let kept = session.keepSelection()
        #expect(kept)
        let output = tempDir.appendingPathComponent("trimmed-open.mp4")
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: index,
                                          outputURL: output, ffmpegAvailable: true)
        let segment = try #require(plan.plannedSegments.first)
        #expect(segment.actualRange.end >= requestedEnd)
        #expect(segment.actualRange.end.seconds < 2.7)
        _ = try await exporter.export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        let sourceFrames = try await videoFrameHashes(in: source)
        let outputFrames = try await videoFrameHashes(in: output)
        #expect(outputFrames.count == Int((segment.actualRange.duration.seconds * 30).rounded()))
        #expect(outputFrames == Array(sourceFrames.prefix(outputFrames.count)))
    }

    @Test
    func smartCutH264WithBFramesAndHighProfileMultiCut() async throws {
        let source = tempDir.appendingPathComponent("smartcut_bframes.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc=duration=6:size=640x360:rate=30",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=6:sample_rate=48000",
            "-c:v", "libx264", "-profile:v", "high", "-pix_fmt", "yuv420p", "-bf", "2",
            "-g", "60", "-keyint_min", "60", "-sc_threshold", "0",
            "-c:a", "aac", "-b:a", "192k",
            source.path
        ])

        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)
        #expect(info.primaryVideo?.hasBFrames == true)

        // Multi-cut removing middle [1.5s, 3.5s) -> kept [0, 1.5s) + [3.5s, 6.0s) = 4.0s
        var session = EditSession(sourceURL: source, duration: info.duration)
        session.removeRange(CMTimeRange(
            start: CMTime(seconds: 1.5, preferredTimescale: 1000),
            end: CMTime(seconds: 3.5, preferredTimescale: 1000)
        ))

        let out = tempDir.appendingPathComponent("smartcut_bframes_multi.mp4")
        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: out,
            ffmpegAvailable: true,
            operation: .singleFile,
            mode: .smartCutExperimental,
            outputContainer: .mp4
        )
        #expect(plan.canExport)

        let result = try await smartCutExporter.export(
            plan: plan,
            mediaInfo: info,
            keyframeIndex: index,
            sourceRange: session.sourceRange
        ) { _ in }

        #expect(abs(result.verifiedMediaInfo.duration.seconds - 4.0) < 0.25)
        #expect(result.verifiedMediaInfo.primaryVideo?.codecName == "h264")
        #expect(result.verifiedMediaInfo.audioStreams.count == 1)
        try await verifyDecodeClean(url: out)
    }

    @Test
    func smartCutHEVC8BitSDRWithBFramesDecodesCleanly() async throws {
        let source = tempDir.appendingPathComponent("smartcut_hevc.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc=duration=6:size=640x360:rate=30",
            "-f", "lavfi", "-i", "sine=frequency=523:duration=6:sample_rate=48000",
            "-c:v", "libx265", "-pix_fmt", "yuv420p", "-tag:v", "hvc1",
            "-x265-params", "open-gop=0:keyint=60:min-keyint=60:scenecut=0:bframes=2",
            "-c:a", "aac", "-b:a", "192k",
            source.path
        ])

        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)

        var session = EditSession(sourceURL: source, duration: info.duration)
        session.removeRange(CMTimeRange(start: .zero, end: CMTime(seconds: 1.5, preferredTimescale: 1000)))
        session.removeRange(CMTimeRange(start: CMTime(seconds: 4.5, preferredTimescale: 1000), end: info.duration))

        let out = tempDir.appendingPathComponent("smartcut_hevc_out.mp4")
        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: out,
            ffmpegAvailable: true,
            operation: .singleFile,
            mode: .smartCutExperimental,
            outputContainer: .mp4
        )
        #expect(plan.canExport)

        let result = try await smartCutExporter.export(
            plan: plan,
            mediaInfo: info,
            keyframeIndex: index,
            sourceRange: session.sourceRange
        ) { _ in }

        #expect(abs(result.verifiedMediaInfo.duration.seconds - 3.0) < 0.25)
        #expect(result.verifiedMediaInfo.primaryVideo?.codecName == "hevc")
        #expect(result.verifiedMediaInfo.audioStreams.count == 1)
        try await verifyDecodeClean(url: out)
    }

    // MARK: - Tier 1 & Tier 2 + Bug Fix Integration Tests

    @Test
    func smartCutPreservesHeterogeneousMultiAudioAndHEVCToMKV() async throws {
        let source = tempDir.appendingPathComponent("hetero_multi_audio.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc=duration=6:size=320x240:rate=30",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=6:sample_rate=48000",
            "-f", "lavfi", "-i", "sine=frequency=660:duration=6:sample_rate=44100",
            "-map", "0:v:0", "-map", "1:a:0", "-map", "2:a:0",
            "-c:v", "libx265", "-pix_fmt", "yuv420p", "-tag:v", "hvc1",
            "-x265-params", "open-gop=0:keyint=60:min-keyint=60:scenecut=0:bframes=0",
            "-c:a:0", "aac", "-ac:a:0", "2", "-ar:a:0", "48000", "-b:a:0", "160k",
            "-c:a:1", "aac", "-ac:a:1", "1", "-ar:a:1", "44100", "-b:a:1", "96k",
            source.path
        ])

        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)
        #expect(info.audioStreams.count == 2)
        #expect(info.audioStreams[0].channels == 2)
        #expect(info.audioStreams[1].channels == 1)
        #expect(info.audioStreams[1].sampleRate == 44_100)

        var session = EditSession(sourceURL: source, duration: info.duration)
        session.removeRange(CMTimeRange(start: .zero, end: CMTime(seconds: 1.5, preferredTimescale: 1000)))
        session.removeRange(CMTimeRange(start: CMTime(seconds: 4.5, preferredTimescale: 1000), end: info.duration))

        let outMKV = tempDir.appendingPathComponent("smartcut_hevc_hetero.mkv")
        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: outMKV,
            ffmpegAvailable: true,
            operation: .singleFile,
            mode: .smartCutExperimental,
            outputContainer: .mkv
        )
        #expect(plan.canExport)

        let result = try await smartCutExporter.export(
            plan: plan,
            mediaInfo: info,
            keyframeIndex: index,
            sourceRange: session.sourceRange
        ) { _ in }

        #expect(result.verifiedMediaInfo.audioStreams.count == 2)
        #expect(result.verifiedMediaInfo.audioStreams[0].channels == 2)
        #expect(result.verifiedMediaInfo.audioStreams[0].sampleRate == 48_000)
        #expect(result.verifiedMediaInfo.audioStreams[1].channels == 1)
        #expect(result.verifiedMediaInfo.audioStreams[1].sampleRate == 44_100)
        try await verifyDecodeClean(url: outMKV)
    }

    @Test
    func losslessRotationStripMetadataReorderedConcatAndCustomLabels() async throws {
        let source = tempDir.appendingPathComponent("meta_src.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc2=duration=4:size=192x128:rate=25",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=4:sample_rate=48000",
            "-metadata", "location=+37.3318-122.0312/",
            "-metadata", "comment=secret-camera-tag",
            "-c:v", "libx264", "-bf", "0", "-g", "25", "-sc_threshold", "0",
            "-c:a", "aac",
            source.path
        ])

        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)
        var session = EditSession(sourceURL: source, duration: info.duration)
        let didSplit = session.split(at: CMTime(seconds: 2, preferredTimescale: 1000))
        let l1 = session.setSegmentLabel("FirstPart", for: session.segments[0].id)
        let l2 = session.setSegmentLabel("SecondPart", for: session.segments[1].id)
        #expect(didSplit)
        #expect(l1)
        #expect(l2)

        // 1. Separate segments with custom labels & template
        let partsDir = tempDir.appendingPathComponent("labeled_parts", isDirectory: true)
        try FileManager.default.createDirectory(at: partsDir, withIntermediateDirectories: true)
        let partsPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: partsDir,
            ffmpegAvailable: true,
            operation: .separateSegments,
            outputContainer: .mp4,
            segmentFilenameTemplate: "{index}_{label}"
        )
        #expect(partsPlan.canExport)
        let partsRes = try await exporter.export(plan: partsPlan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(partsRes.outputURLs.map(\.lastPathComponent) == ["01_FirstPart.mp4", "02_SecondPart.mp4"])

        // 2. Reordered single-file concat + rotation + strip metadata
        let moved = session.moveSegmentOrder(id: session.segments[1].id, by: -1)
        #expect(moved)
        session.rotateCounterClockwise() // +90
        session.stripMetadata = true

        let reorderedOut = tempDir.appendingPathComponent("reordered_rot_stripped.mp4")
        let reorderedPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: reorderedOut,
            ffmpegAvailable: true
        )
        #expect(reorderedPlan.canExport)
        let res = try await exporter.export(plan: reorderedPlan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(res.verifiedMediaInfo.primaryVideo?.rotationDegrees == 90)
        try await verifyDecodeClean(url: reorderedOut)

        // Verify custom metadata tags were stripped
        let fmtProbe = try await runner.run(
            executableURL: ffprobeURL,
            arguments: ["-v", "error", "-show_entries", "format_tags", "-of", "json", reorderedOut.path]
        )
        let jsonStr = String(decoding: fmtProbe.stdout, as: UTF8.self)
        #expect(!jsonStr.contains("secret-camera-tag"))
        #expect(!jsonStr.contains("37.3318"))

        // Verify frame order is [2s..4s) followed by [0s..2s) (disable autorotate so display_rotation metadata doesn't change pixel MD5)
        let srcFrames = try await videoFrameHashes(in: source, noAutoRotate: true)
        let outFrames = try await videoFrameHashes(in: reorderedOut, noAutoRotate: true)
        #expect(outFrames == Array(srcFrames.suffix(50)) + Array(srcFrames.prefix(50)))
    }

    @Test
    func externalAudioReplacementAndExternalSubtitlesMuxLosslessly() async throws {
        let source = tempDir.appendingPathComponent("ext_base.mp4")
        let extAudio = tempDir.appendingPathComponent("ext_voice.m4a")
        let extSubs = tempDir.appendingPathComponent("ext_subs.srt")

        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc2=duration=4:size=320x240:rate=25",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=4:sample_rate=48000",
            "-c:v", "libx264", "-bf", "0", "-g", "25", "-sc_threshold", "0", "-c:a", "aac",
            source.path
        ])
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "sine=frequency=880:duration=5:sample_rate=48000",
            "-c:a", "aac", "-b:a", "128k",
            extAudio.path
        ])
        try "1\n00:00:00,500 --> 00:00:02,500\nExternal Caption\n".write(to: extSubs, atomically: true, encoding: .utf8)

        let info = try await probe.probe(url: source)
        let extAudioInfo = try await probe.probe(url: extAudio)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)

        var session = EditSession(sourceURL: source, duration: info.duration)
        session.externalAudioURL = extAudio
        session.replaceSourceAudioWithExternal = true
        session.externalSubtitleURL = extSubs

        let out = tempDir.appendingPathComponent("with_ext_tracks.mp4")
        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: index,
            outputURL: out,
            ffmpegAvailable: true,
            externalAudioInfo: extAudioInfo
        )
        #expect(plan.canExport)

        let result = try await exporter.export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(result.verifiedMediaInfo.audioStreams.count == 1)
        #expect(result.verifiedMediaInfo.auxiliaryStreams.contains { $0.codecType == "subtitle" })
        try await verifyDecodeClean(url: out)
    }

    @Test
    func waveformDetectionSnapshotPreviewRemuxAndChapterProbeWorkOnRealFixtures() async throws {
        let source = tempDir.appendingPathComponent("chapters_detect.mp4")
        let mkvSource = tempDir.appendingPathComponent("preview_src.mkv")
        let metaFile = tempDir.appendingPathComponent("chapters.txt")
        let ffmeta = """
        ;FFMETADATA1
        [CHAPTER]
        TIMEBASE=1/1000
        START=0
        END=1000
        title=Silence Intro
        [CHAPTER]
        TIMEBASE=1/1000
        START=1000
        END=3000
        title=Main Content
        [CHAPTER]
        TIMEBASE=1/1000
        START=3000
        END=4000
        title=Outro
        """
        try ffmeta.write(to: metaFile, atomically: true, encoding: .utf8)

        // 0-1s black+silence, 1-3s testsrc2+sine, 3-4s black+silence + embedded chapters
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "color=c=black:s=160x90:r=25:d=1",
            "-f", "lavfi", "-i", "testsrc2=s=160x90:r=25:d=2",
            "-f", "lavfi", "-i", "color=c=black:s=160x90:r=25:d=1",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=1",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=2",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=1",
            "-i", metaFile.path,
            "-filter_complex", "[0:v][1:v][2:v]concat=n=3:v=1:a=0[v];[3:a][4:a][5:a]concat=n=3:v=0:a=1[a]",
            "-map", "[v]", "-map", "[a]", "-map_metadata", "6",
            "-c:v", "libx264", "-g", "25", "-c:a", "aac",
            source.path
        ])
        try await generateFixture(args: ["-i", source.path, "-c", "copy", mkvSource.path])

        // 1. Chapters probe
        let info = try await probe.probe(url: source)
        #expect(info.chapters.count == 3)
        #expect(info.chapters[1].title == "Main Content")

        // 2. Waveform
        let wfGen = WaveformGenerator(runner: runner, ffmpegURL: ffmpegURL)
        let waveform = await wfGen.generate(for: source, audioStreamIndex: 1, duration: info.duration, bucketCount: 40)
        #expect(waveform != nil)
        #expect(waveform?.peaks.count == 40)
        // Middle buckets have tone (~0.09-0.12 for default sine), edge buckets are silent (<0.01)
        #expect((waveform?.peaks[20] ?? 0) > 0.05)
        #expect((waveform?.peaks[2] ?? 1) < 0.01)

        // 3. MediaDetector (silence, black frames, scene changes)
        let detector = MediaDetector(runner: runner, ffmpegURL: ffmpegURL)
        let silence = try await detector.detectSilence(
            url: source,
            duration: info.duration,
            audioStreamIndex: info.primaryAudio?.index,
            noiseDB: -35,
            minDuration: 0.5
        )
        #expect(silence.ranges.count == 2)
        let black = try await detector.detectBlackFrames(url: source, duration: info.duration, minDuration: 0.4, pixelThreshold: 0.1)
        #expect(black.ranges.count == 2)
        let scenes = try await detector.detectSceneChanges(url: source, duration: info.duration, threshold: 12.0)
        #expect(scenes.splitPoints.count >= 2)

        // 4. SnapshotExporter (PNG)
        let snapOut = tempDir.appendingPathComponent("snap.png")
        let snapExporter = SnapshotExporter(runner: runner, ffmpegURL: ffmpegURL)
        try await snapExporter.exportSnapshot(
            from: source,
            at: CMTime(seconds: 2.0, preferredTimescale: 600),
            to: snapOut,
            format: .png,
            isAVPlayerPlayable: true
        )
        let snapData = try Data(contentsOf: snapOut)
        #expect(Array(snapData.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])

        // 5. PreviewRemuxer (MKV -> MOV)
        let mkvInfo = try await probe.probe(url: mkvSource)
        #expect(PreviewRemuxer.canRemuxForNativePreview(mkvInfo))
        let remuxer = PreviewRemuxer(runner: runner, ffmpegURL: ffmpegURL)
        let tempMov = try await remuxer.createPreviewMOV(for: mkvInfo)
        defer { try? FileManager.default.removeItem(at: tempMov) }
        let movInfo = try await probe.probe(url: tempMov)
        #expect(movInfo.isAVPlayerNativelyPlayable)
    }

    @Test
    func cutListCABOrderExportsMatchingFrameSequence() async throws {
        let source = tempDir.appendingPathComponent("cab_src.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc2=duration=6:size=160x90:rate=25",
            "-c:v", "libx264", "-bf", "0", "-g", "25", "-keyint_min", "25", "-sc_threshold", "0",
            source.path
        ])
        let info = try await probe.probe(url: source)
        let index = try await KeyframeIndex.build(for: source, mediaInfo: info, runner: runner, ffprobeURL: ffprobeURL)
        let sourceHashes = try await videoFrameHashes(in: source)
        #expect(sourceHashes.count == 150)

        var session = EditSession(sourceURL: source, duration: info.duration)
        let sp1 = session.split(at: CMTime(seconds: 2, preferredTimescale: 1000))
        let sp2 = session.split(at: CMTime(seconds: 4, preferredTimescale: 1000))
        #expect(sp1 && sp2)
        // Segments: A [0,2), B [2,4), C [4,6) -> reorder to C - A - B
        let segA = session.segments[0]
        let segB = session.segments[1]
        let segC = session.segments[2]
        let lbA = session.setSegmentLabel("Alpha", for: segA.id)
        let lbB = session.setSegmentLabel("Beta", for: segB.id)
        let lbC = session.setSegmentLabel("Gamma", for: segC.id)
        #expect(lbA && lbB && lbC)
        session.reorderSegments(ids: [segC.id, segA.id, segB.id])

        let jsonData = try CutListCodec.exportJSON(session: session)
        let csvText = CutListCodec.exportCSV(segments: session.orderedSegments)

        let expectedHashes = Array(sourceHashes[100..<150]) + Array(sourceHashes[0..<50]) + Array(sourceHashes[50..<100])

        for (tag, result) in [
            ("json", try CutListCodec.importJSONCutList(jsonData, sourceRange: session.sourceRange)),
            ("csv", try CutListCodec.importCSVCutList(csvText, sourceRange: session.sourceRange))
        ] {
            var importedSession = EditSession(sourceURL: source, duration: info.duration)
            importedSession.applyImportedCutList(result)
            #expect(importedSession.orderedSegments.map(\.label) == ["Gamma", "Alpha", "Beta"])

            let out = tempDir.appendingPathComponent("cab_\(tag).mp4")
            let plan = ExportPlanner.makePlan(
                session: importedSession,
                mediaInfo: info,
                keyframeIndex: index,
                outputURL: out,
                ffmpegAvailable: true
            )
            #expect(plan.canExport)
            #expect(plan.usesCustomOrder)
            _ = try await exporter.export(plan: plan, sourceRange: importedSession.sourceRange, sourceMediaInfo: info) { _ in }
            try await verifyDecodeClean(url: out)
            let outHashes = try await videoFrameHashes(in: out)
            #expect(outHashes == expectedHashes)
        }
    }

    @Test
    @MainActor
    func dualAudioTrackSilenceDetectionMatchesSelectedStreamAndRejectsStaleScan() async throws {
        let source = tempDir.appendingPathComponent("dual_silence.mp4")
        // Track 1 (stream 1): tone [0,1), silence [1,3), tone [3,6)
        // Track 2 (stream 2): tone [0,4), silence [4,5.8), tone [5.8,6)
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc2=duration=6:size=160x90:rate=25",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=1",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=2",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=3",
            "-f", "lavfi", "-i", "sine=f=660:r=48000:d=4",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=1.8",
            "-f", "lavfi", "-i", "sine=f=660:r=48000:d=0.2",
            "-filter_complex", "[1:a][2:a][3:a]concat=n=3:v=0:a=1[a1];[4:a][5:a][6:a]concat=n=3:v=0:a=1[a2]",
            "-map", "0:v:0", "-map", "[a1]", "-map", "[a2]",
            "-c:v", "libx264", "-g", "25", "-c:a", "aac",
            source.path
        ])

        let info = try await probe.probe(url: source)
        #expect(info.audioStreams.count == 2)
        let stream1 = info.audioStreams[0].index
        let stream2 = info.audioStreams[1].index

        let detector = MediaDetector(runner: runner, ffmpegURL: ffmpegURL)
        let res1 = try await detector.detectSilence(
            url: source, duration: info.duration, audioStreamIndex: stream1, noiseDB: -35, minDuration: 0.5
        )
        #expect(res1.audioStreamIndex == stream1)
        #expect(res1.ranges.count == 1)
        #expect(abs(res1.ranges[0].start.seconds - 1.0) < 0.15)
        #expect(abs(res1.ranges[0].end.seconds - 3.0) < 0.15)

        let res2 = try await detector.detectSilence(
            url: source, duration: info.duration, audioStreamIndex: stream2, noiseDB: -35, minDuration: 0.5
        )
        #expect(res2.audioStreamIndex == stream2)
        #expect(res2.ranges.count == 1)
        #expect(abs(res2.ranges[0].start.seconds - 4.0) < 0.15)
        #expect(abs(res2.ranges[0].end.seconds - 5.8) < 0.2)

        // Verify AppState invalidates stale silence detection when switching audio track
        let suiteName = "FastCutDualAudioCoord-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let appState = AppState(
            mediaProbe: probe,
            sessionStore: SessionPersistenceStore(userDefaults: defaults),
            settings: AppSettings(userDefaults: defaults, diskCache: nil),
            mediaDetector: detector,
            diskCache: nil
        )
        defer { appState.shutdownResources() }
        appState.openVideo(url: source)
        for _ in 0..<80 {
            if appState.mediaInfo != nil && !appState.isProbing { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(appState.activeAudioStreamIndex == stream1)
        appState.runDetection(kind: .silence, noiseDB: -35, minDuration: 0.5)
        for _ in 0..<80 {
            if !appState.isDetecting && appState.pendingDetectionResult != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(appState.pendingDetectionResult?.audioStreamIndex == stream1)

        // Switch to track 2 -> stale scan from track 1 must be cleared!
        appState.selectAudioStream(streamIndex: stream2)
        #expect(appState.activeAudioStreamIndex == stream2)
        #expect(appState.pendingDetectionResult == nil)
    }

    @Test
    func joinFrameExtractorResolvesPacketTimestampsOnCFRAndVFRAndComparesEncodedOutput() async throws {
        // 1. CFR fixture: 6s @ 25fps, remove [2, 4) -> join at output 2.0s
        let cfrSrc = tempDir.appendingPathComponent("join_cfr.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc2=duration=6:size=320x180:rate=25",
            "-c:v", "libx264", "-bf", "0", "-g", "25", "-keyint_min", "25", "-sc_threshold", "0",
            cfrSrc.path
        ])
        let cfrInfo = try await probe.probe(url: cfrSrc)
        let cfrIndex = try await KeyframeIndex.build(for: cfrSrc, mediaInfo: cfrInfo, runner: runner, ffprobeURL: ffprobeURL)
        var session = EditSession(sourceURL: cfrSrc, duration: cfrInfo.duration)
        let removedMid = session.removeRange(CMTimeRange(start: CMTime(seconds: 2, preferredTimescale: 1000), end: CMTime(seconds: 4, preferredTimescale: 1000)))
        #expect(removedMid)
        let cfrOut = tempDir.appendingPathComponent("join_cfr_out.mp4")
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: cfrInfo, keyframeIndex: cfrIndex, outputURL: cfrOut, ffmpegAvailable: true)
        _ = try await exporter.export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: cfrInfo) { _ in }
        try await verifyDecodeClean(url: cfrOut)

        let joins = JoinInspectorPlanner.joins(session: session, plan: plan, keyframeIndex: cfrIndex, mode: .exportPreview)
        let join = try #require(joins.first)
        #expect(abs(join.outputJoinTime.seconds - 2.0) < 0.05)

        let joinExtractor = JoinFrameExtractor(runner: runner, ffmpegURL: ffmpegURL, ffprobeURL: ffprobeURL)
        let planFrames = await joinExtractor.extractJoinPair(
            url: cfrSrc,
            mediaStartTime: cfrInfo.startTime,
            leftEnd: join.actualLeftEnd,
            rightStart: join.actualRightStart,
            leftRange: join.leftRange,
            rightRange: join.rightRange,
            nominalFrameDuration: CMTime(value: 1, timescale: 25),
            isAVPlayerPlayable: true
        )
        #expect(planFrames.usedPacketTimestamps)
        #expect(abs(planFrames.beforeCutPTS.seconds - 1.96) < 0.02)
        #expect(abs(planFrames.afterCutPTS.seconds - 4.0) < 0.02)
        #expect(planFrames.beforeImage != nil)
        #expect(planFrames.afterImage != nil)

        let encodedFrames = await joinExtractor.extractJoinPair(
            url: cfrOut,
            mediaStartTime: .zero,
            leftEnd: join.outputJoinTime,
            rightStart: join.outputJoinTime,
            leftRange: CMTimeRange(start: .zero, end: join.outputJoinTime),
            rightRange: CMTimeRange(start: join.outputJoinTime, end: CMTime(seconds: 4, preferredTimescale: 1000)),
            nominalFrameDuration: CMTime(value: 1, timescale: 25),
            isAVPlayerPlayable: true
        )
        #expect(encodedFrames.usedPacketTimestamps)
        #expect(abs(encodedFrames.beforeCutPTS.seconds - 1.96) < 0.02)
        #expect(abs(encodedFrames.afterCutPTS.seconds - 2.0) < 0.02)
        #expect(encodedFrames.beforeImage != nil)
        #expect(encodedFrames.afterImage != nil)

        // 2. VFR fixture: 20fps first 2s + 50fps next 2s concatenated into one MP4 -> PTS spacing changes across the cut
        let vfrSrc = tempDir.appendingPathComponent("join_vfr.mp4")
        try await generateFixture(args: [
            "-f", "lavfi", "-i", "testsrc2=duration=2:size=160x90:rate=20",
            "-f", "lavfi", "-i", "testsrc2=duration=2:size=160x90:rate=50",
            "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0[v]",
            "-map", "[v]", "-fps_mode", "vfr", "-c:v", "libx264", "-g", "20",
            vfrSrc.path
        ])
        let vfrResolved = await joinExtractor.resolveBoundaryFrameTimestamps(
            url: vfrSrc,
            mediaStartTime: .zero,
            leftEnd: CMTime(seconds: 2.0, preferredTimescale: 1000),
            rightStart: CMTime(seconds: 2.0, preferredTimescale: 1000),
            leftRange: CMTimeRange(start: .zero, end: CMTime(seconds: 2.0, preferredTimescale: 1000)),
            rightRange: CMTimeRange(start: CMTime(seconds: 2.0, preferredTimescale: 1000), end: CMTime(seconds: 4.0, preferredTimescale: 1000)),
            nominalFrameDuration: CMTime(value: 1, timescale: 30)
        )
        #expect(vfrResolved.usedPackets)
        // 20fps last frame before 2.0s is at 1.95s (NOT 1.967s from nominal 30fps!)
        #expect(abs(vfrResolved.beforeCutPTS.seconds - 1.95) < 0.015)
        #expect(abs(vfrResolved.afterCutPTS.seconds - 2.0) < 0.015)
    }
}
