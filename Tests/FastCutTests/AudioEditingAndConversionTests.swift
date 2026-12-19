import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite("AudioEditingAndConversionTests")
struct AudioEditingAndConversionTests {
    private static func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func generateAudio(
        at url: URL,
        durationSec: Double = 4.0,
        frequency: Int = 440,
        sampleRate: Int = 44_100,
        channels: Int = 2,
        codecArgs: [String],
        coverArtURL: URL? = nil,
        metadata: [String: String] = [:]
    ) async throws {
        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        var args = [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "sine=frequency=\(frequency):sample_rate=\(sampleRate):duration=\(durationSec)"
        ]
        if let coverArtURL {
            args.append(contentsOf: ["-i", coverArtURL.path])
        }
        if let coverArtURL {
            args.append(contentsOf: [
                "-map", "0:a:0",
                "-map", "1:v:0",
                "-c:v", "copy",
                "-disposition:v:0", "attached_pic"
            ])
            _ = coverArtURL
        } else {
            args.append(contentsOf: ["-map", "0:a:0"])
        }
        args.append(contentsOf: ["-ac", "\(channels)"])
        args.append(contentsOf: codecArgs)
        for (k, v) in metadata {
            args.append(contentsOf: ["-metadata", "\(k)=\(v)"])
        }
        args.append(url.path)
        _ = try await ProcessRunner().run(executableURL: ffmpeg, arguments: args)
    }

    private static func generateCoverArtPNG(at url: URL) async throws {
        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        _ = try await ProcessRunner().run(
            executableURL: ffmpeg,
            arguments: [
                "-nostdin", "-hide_banner", "-y",
                "-f", "lavfi", "-i", "color=c=navy:s=128x128:d=1",
                "-frames:v", "1",
                url.path
            ]
        )
    }

    private static func generateSampleMP4(at url: URL, durationSec: Double = 4.0) async throws {
        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        _ = try await ProcessRunner().run(
            executableURL: ffmpeg,
            arguments: [
                "-nostdin", "-hide_banner", "-y",
                "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=\(durationSec)",
                "-f", "lavfi", "-i", "sine=frequency=523:sample_rate=48000:duration=\(durationSec)",
                "-map", "0:v:0", "-map", "1:a:0",
                "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "25",
                "-c:a", "aac", "-b:a", "128k", "-ac", "2",
                url.path
            ]
        )
    }

    private static func verifyDecodesCleanly(_ url: URL) async throws {
        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        _ = try await ProcessRunner().run(
            executableURL: ffmpeg,
            arguments: ["-nostdin", "-hide_banner", "-v", "error", "-xerror", "-i", url.path, "-f", "null", "-"]
        )
    }

    // MARK: - Domain & MediaProbe Unit Tests

    @Test
    func mediaProbeParsesAudioOnlyMetadataAndCoverArt() throws {
        let json = """
        {
          "streams": [
            {
              "index": 0,
              "codec_name": "mp3",
              "codec_type": "audio",
              "sample_rate": "44100",
              "channels": 2,
              "channel_layout": "stereo",
              "bit_rate": "192000",
              "duration": "185.200000"
            },
            {
              "index": 1,
              "codec_name": "png",
              "codec_type": "video",
              "width": 600,
              "height": 600,
              "disposition": { "attached_pic": 1 }
            }
          ],
          "format": {
            "format_name": "mp3",
            "duration": "185.200000",
            "size": "4500000",
            "bit_rate": "194000",
            "tags": {
              "TITLE": "Midnight Signal",
              "artist": "FastCut Studio",
              "ALBUM": "Sessions Vol. 1",
              "date": "2026"
            }
          }
        }
        """.data(using: .utf8)!

        let mp3Info = try MediaProbe.parse(jsonData: json, url: URL(fileURLWithPath: "/tmp/track.mp3"))
        #expect(mp3Info.isAudioOnly)
        #expect(mp3Info.isAVPlayerNativelyPlayable)
        #expect(mp3Info.isSupportedForStreamCopy)
        #expect(mp3Info.attachedPictureStream?.index == 1)
        #expect(mp3Info.metadata.title == "Midnight Signal")
        #expect(mp3Info.metadata.artist == "FastCut Studio")
        #expect(mp3Info.metadata.album == "Sessions Vol. 1")
        #expect(mp3Info.metadata.date == "2026")
        #expect(mp3Info.statusBarSummary.contains("Audio"))
        #expect(mp3Info.statusBarSummary.contains("MP3"))
        #expect(mp3Info.statusBarSummary.contains("192 kbps"))

        let opusInfo = MediaInfo(
            url: URL(fileURLWithPath: "/tmp/voice.opus"),
            formatName: "ogg",
            duration: CMTime(seconds: 10, preferredTimescale: 600),
            videoStreams: [],
            audioStreams: [AudioStreamInfo(index: 0, codecName: "opus", sampleRate: 48_000, channels: 1)]
        )
        #expect(opusInfo.isAudioOnly)
        #expect(!opusInfo.isAVPlayerNativelyPlayable)
        #expect(opusInfo.isSupportedForStreamCopy)
    }

    @Test
    func exportPlannerHandlesAudioStreamCopyAndConversionWarnings() {
        let srcURL = URL(fileURLWithPath: "/tmp/song.mp3")
        let info = MediaInfo(
            url: srcURL,
            formatName: "mp3",
            fileSize: 240_000,
            duration: CMTime(seconds: 10, preferredTimescale: 60_000),
            bitRate: 192_000,
            videoStreams: [],
            audioStreams: [AudioStreamInfo(index: 0, codecName: "mp3", sampleRate: 44_100, channels: 2, bitRate: 192_000)],
            auxiliaryStreams: [AuxiliaryStreamInfo(index: 1, codecType: "attachment", codecName: "png", isAttachedPic: true)]
        )

        var session = EditSession(sourceURL: srcURL, duration: info.duration)
        _ = session.trimStart(to: CMTime(seconds: 2, preferredTimescale: 60_000))
        _ = session.trimEnd(to: CMTime(seconds: 8, preferredTimescale: 60_000))

        // Audio Stream Copy uses audio packet boundaries instead of video keyframes.
        let copyPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: nil,
            outputURL: URL(fileURLWithPath: "/tmp/song_cut.mp3"),
            ffmpegAvailable: true,
            operation: .singleFile,
            mode: .streamCopy
        )
        #expect(copyPlan.canExport)
        #expect(copyPlan.isAudioOnlyOutput)
        #expect(copyPlan.preserveCoverArt)
        #expect(copyPlan.containerExtension == "mp3")
        #expect(abs(copyPlan.plannedOutputDuration.seconds - 6.0) < 0.01)
        #expect(copyPlan.warnings.contains { $0.code == "audio_packet_estimate" })

        // Opus conversion triggers cover art + 48 kHz + loudnorm + fade warnings
        let opusConv = AudioConversionSettings(
            format: .opus,
            bitrateMode: .cbr,
            bitrateKbps: 128,
            sampleRate: .hz44100,
            channels: .mono,
            preserveCoverArt: true,
            loudnessNormalization: AudioLoudnessNormalization(enabled: true, targetLUFS: -16.0, truePeakDBTP: -1.5),
            fadeInSeconds: 4.0,
            fadeOutSeconds: 4.0
        )
        let convPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: nil,
            outputURL: URL(fileURLWithPath: "/tmp/song.opus"),
            ffmpegAvailable: true,
            operation: .singleFile,
            mode: .audioConvert,
            audioConversion: opusConv
        )
        #expect(convPlan.canExport)
        #expect(!convPlan.preserveCoverArt)
        #expect(convPlan.warnings.contains { $0.code == "cover_art_unsupported" })
        #expect(convPlan.warnings.contains { $0.code == "opus_resample_48k" })
        #expect(convPlan.warnings.contains { $0.code == "loudnorm_two_pass" })
        #expect(convPlan.warnings.contains { $0.code == "fade_clamped" })
        #expect((convPlan.estimatedOutputBytes ?? 0) > 0)
    }

    @Test
    func loudnormMeasurementsParserHandlesValidAndInfiniteJSON() {
        let validStderr = """
        [Parsed_loudnorm_2 @ 0x123]
        {
            "input_i" : "-21.40",
            "input_tp" : "-3.20",
            "input_lra" : "6.50",
            "input_thresh" : "-31.50",
            "output_i" : "-16.10",
            "target_offset" : "0.10"
        }
        """
        let parsed = LoudnormMeasurements.parse(fromFFmpegStderr: validStderr)
        #expect(parsed?.inputI == "-21.40")
        #expect(parsed?.targetOffset == "0.10")

        let infStderr = """
        {
            "input_i" : "-inf",
            "input_tp" : "-inf",
            "input_lra" : "0.00",
            "input_thresh" : "-70.00",
            "target_offset" : "inf"
        }
        """
        #expect(LoudnormMeasurements.parse(fromFFmpegStderr: infStderr) == nil)
    }

    // MARK: - FFmpeg Integration Tests

    @Test
    func audioStreamCopyTrimConcatAndCoverArtPreservation() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let tempDir = try Self.makeTempDir("fastcut-audio-copy")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coverURL = tempDir.appendingPathComponent("cover.png")
        try await Self.generateCoverArtPNG(at: coverURL)

        let srcMP3 = tempDir.appendingPathComponent("source.mp3")
        try await Self.generateAudio(
            at: srcMP3,
            durationSec: 6.0,
            codecArgs: ["-c:a", "libmp3lame", "-b:a", "192k", "-id3v2_version", "3"],
            coverArtURL: coverURL,
            metadata: ["title": "Keep Me", "artist": "Test Artist"]
        )

        let probe = MediaProbe()
        let info = try await probe.probe(url: srcMP3)
        #expect(info.isAudioOnly)
        #expect(info.attachedPictureStream != nil)
        #expect(info.metadata.title == "Keep Me")

        // 1. Multi-segment Stream Copy keeping metadata & cover art
        var session = EditSession(sourceURL: srcMP3, duration: info.duration)
        session.segments = [
            VideoSegment(sourceRange: CMTimeRange(start: CMTime(seconds: 0.5, preferredTimescale: 60_000), duration: CMTime(seconds: 1.5, preferredTimescale: 60_000)), label: "intro"),
            VideoSegment(sourceRange: CMTimeRange(start: CMTime(seconds: 3.5, preferredTimescale: 60_000), duration: CMTime(seconds: 1.5, preferredTimescale: 60_000)), label: "outro")
        ]
        let outJoined = tempDir.appendingPathComponent("joined.mp3")
        let joinPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: nil,
            outputURL: outJoined,
            ffmpegAvailable: true,
            operation: .singleFile,
            mode: .streamCopy
        )
        #expect(joinPlan.canExport)
        let exporter = StreamCopyExporter()
        let joinResult = try await exporter.export(plan: joinPlan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        try await Self.verifyDecodesCleanly(outJoined)
        #expect(joinResult.verifiedMediaInfo.isAudioOnly)
        #expect(joinResult.verifiedMediaInfo.primaryAudio?.codecName == "mp3")
        #expect(joinResult.verifiedMediaInfo.attachedPictureStream != nil)
        #expect(joinResult.verifiedMediaInfo.metadata.title == "Keep Me")
        #expect(abs(joinResult.verifiedMediaInfo.duration.seconds - 3.0) < 0.35)

        // 2. Separate segments with stripMetadata == true
        session.stripMetadata = true
        let partsDir = tempDir.appendingPathComponent("parts", isDirectory: true)
        let partsPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: nil,
            outputURL: partsDir,
            ffmpegAvailable: true,
            operation: .separateSegments,
            mode: .streamCopy,
            segmentFilenameTemplate: "{name}_{index}_{label}"
        )
        #expect(partsPlan.canExport)
        #expect(!partsPlan.preserveCoverArt)
        let partsResult = try await exporter.export(plan: partsPlan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(partsResult.outputURLs.count == 2)
        for partURL in partsResult.outputURLs {
            try await Self.verifyDecodesCleanly(partURL)
            let pInfo = try await probe.probe(url: partURL)
            #expect(pInfo.attachedPictureStream == nil)
            #expect(pInfo.metadata.title == nil)
        }
    }

    @Test
    func audioConversionSupportsAllTargetFormatsAndFilters() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let tempDir = try Self.makeTempDir("fastcut-audio-convert")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coverURL = tempDir.appendingPathComponent("cover.png")
        try await Self.generateCoverArtPNG(at: coverURL)

        let srcFLAC = tempDir.appendingPathComponent("master.flac")
        try await Self.generateAudio(
            at: srcFLAC,
            durationSec: 4.0,
            sampleRate: 44_100,
            channels: 2,
            codecArgs: ["-c:a", "flac"],
            coverArtURL: coverURL,
            metadata: ["title": "Master Track", "artist": "Audio Lab"]
        )

        let probe = MediaProbe()
        let info = try await probe.probe(url: srcFLAC)
        let session = EditSession(sourceURL: srcFLAC, duration: info.duration)
        let converter = AudioConverterExporter()

        let cases: [(AudioOutputFormat, AudioConversionSettings, String)] = [
            (.mp3, AudioConversionSettings(format: .mp3, bitrateMode: .cbr, bitrateKbps: 128), "mp3"),
            (.mp3, AudioConversionSettings(format: .mp3, bitrateMode: .vbr, vbrQuality: .medium), "mp3"),
            (.aac, AudioConversionSettings(format: .aac, bitrateMode: .cbr, bitrateKbps: 160), "aac"),
            (.flac, AudioConversionSettings(format: .flac, flacCompressionLevel: 4), "flac"),
            (.wav, AudioConversionSettings(format: .wav, sampleRate: .hz48000, channels: .mono, pcmBitDepth: .bit24), "pcm_s24le"),
            (.opus, AudioConversionSettings(format: .opus, bitrateMode: .vbr, vbrQuality: .medium, sampleRate: .hz44100), "opus"),
            (.alac, AudioConversionSettings(format: .alac), "alac"),
            (.ogg, AudioConversionSettings(format: .ogg, bitrateMode: .cbr, bitrateKbps: 128), "vorbis"),
            (.aiff, AudioConversionSettings(format: .aiff, pcmBitDepth: .bit16), "pcm_s16be")
        ]

        for (idx, (_, settings, expectedCodec)) in cases.enumerated() {
            let outURL = tempDir.appendingPathComponent("out_\(idx).\(settings.format.fileExtension)")
            let plan = ExportPlanner.makePlan(
                session: session,
                mediaInfo: info,
                keyframeIndex: nil,
                outputURL: outURL,
                ffmpegAvailable: true,
                operation: .singleFile,
                mode: .audioConvert,
                audioConversion: settings
            )
            #expect(plan.canExport, "Plan blocked for \(settings.format.displayName): \(plan.blockingIssues)")
            let result = try await converter.export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
            try await Self.verifyDecodesCleanly(outURL)
            #expect(result.verifiedMediaInfo.primaryAudio?.codecName == expectedCodec)
            #expect(result.verifiedMediaInfo.isAudioOnly)
            if settings.format.supportsCoverArt && settings.preserveCoverArt {
                #expect(result.verifiedMediaInfo.attachedPictureStream != nil, "Cover art missing for \(settings.format.displayName)")
            }
        }

        // Verify two-pass EBU R128 loudness normalization + fades preserves source sample rate (not 192 kHz!)
        let lnSettings = AudioConversionSettings(
            format: .flac,
            sampleRate: .source,
            channels: .source,
            loudnessNormalization: AudioLoudnessNormalization(enabled: true, targetLUFS: -16.0, truePeakDBTP: -1.5),
            fadeInSeconds: 0.4,
            fadeOutSeconds: 0.5
        )
        let lnOut = tempDir.appendingPathComponent("normalized.flac")
        let lnPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: nil,
            outputURL: lnOut,
            ffmpegAvailable: true,
            operation: .singleFile,
            mode: .audioConvert,
            audioConversion: lnSettings
        )
        let lnResult = try await converter.export(plan: lnPlan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        try await Self.verifyDecodesCleanly(lnOut)
        #expect(lnResult.verifiedMediaInfo.primaryAudio?.sampleRate == 44_100)
        #expect(abs(lnResult.verifiedMediaInfo.duration.seconds - 4.0) < 0.15)
    }

    @Test
    func videoExtractAudioWithConversion() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let tempDir = try Self.makeTempDir("fastcut-video-to-audio")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mp4URL = tempDir.appendingPathComponent("clip.mp4")
        try await Self.generateSampleMP4(at: mp4URL, durationSec: 4.0)

        let probe = MediaProbe()
        let info = try await probe.probe(url: mp4URL)
        var session = EditSession(sourceURL: mp4URL, duration: info.duration)
        _ = session.trimStart(to: CMTime(seconds: 1.0, preferredTimescale: 60_000))
        _ = session.trimEnd(to: CMTime(seconds: 3.0, preferredTimescale: 60_000))

        let outMP3 = tempDir.appendingPathComponent("clip_audio.mp3")
        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: nil,
            outputURL: outMP3,
            ffmpegAvailable: true,
            operation: .extractAudio,
            mode: .audioConvert,
            audioConversion: AudioConversionSettings(format: .mp3, bitrateKbps: 192, channels: .mono)
        )
        #expect(plan.canExport)
        let result = try await VideoExporter(
            streamCopy: StreamCopyExporter(),
            smartCut: SmartCutExporter()
        ).export(plan: plan, mediaInfo: info, keyframeIndex: nil, sourceRange: session.sourceRange) { _ in }
        try await Self.verifyDecodesCleanly(outMP3)
        #expect(result.verifiedMediaInfo.isAudioOnly)
        #expect(result.verifiedMediaInfo.primaryAudio?.codecName == "mp3")
        #expect(result.verifiedMediaInfo.primaryAudio?.channels == 1)
        #expect(abs(result.verifiedMediaInfo.duration.seconds - 2.0) < 0.25)
    }

    @Test
    func audioMergeValidatesAndJoinsCompatibleClips() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let tempDir = try Self.makeTempDir("fastcut-audio-merge")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let a1 = tempDir.appendingPathComponent("part1.flac")
        let a2 = tempDir.appendingPathComponent("part2.flac")
        let mismatch = tempDir.appendingPathComponent("mismatch.flac")
        try await Self.generateAudio(at: a1, durationSec: 2.0, frequency: 440, sampleRate: 48_000, channels: 2, codecArgs: ["-c:a", "flac"])
        try await Self.generateAudio(at: a2, durationSec: 2.0, frequency: 660, sampleRate: 48_000, channels: 2, codecArgs: ["-c:a", "flac"])
        try await Self.generateAudio(at: mismatch, durationSec: 2.0, frequency: 440, sampleRate: 44_100, channels: 2, codecArgs: ["-c:a", "flac"])

        let probe = MediaProbe()
        let info1 = try await probe.probe(url: a1)
        let info2 = try await probe.probe(url: a2)
        let infoMismatch = try await probe.probe(url: mismatch)

        // Mismatched sample rate is blocked
        let badPlan = MergePlanner.makePlan(
            clips: [MergeClip(url: a1, mediaInfo: info1), MergeClip(url: mismatch, mediaInfo: infoMismatch)],
            outputURL: tempDir.appendingPathComponent("bad.flac"),
            ffmpegAvailable: true
        )
        #expect(!badPlan.canMerge)

        // Matching FLAC clips merge cleanly
        let outMerged = tempDir.appendingPathComponent("merged.flac")
        let goodPlan = MergePlanner.makePlan(
            clips: [MergeClip(url: a1, mediaInfo: info1), MergeClip(url: a2, mediaInfo: info2)],
            outputURL: outMerged,
            ffmpegAvailable: true
        )
        #expect(goodPlan.canMerge)
        let result = try await StreamCopyMerger().merge(plan: goodPlan) { _ in }
        try await Self.verifyDecodesCleanly(outMerged)
        #expect(result.verifiedMediaInfo.url == outMerged)
        #expect(result.verifiedMediaInfo.isAudioOnly)
        #expect(abs(result.verifiedMediaInfo.duration.seconds - 4.0) < 0.25)
    }

    @Test
    func batchAudioConversionAndProjectQueueRoundTrip() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let tempDir = try Self.makeTempDir("fastcut-audio-batch")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let src1 = tempDir.appendingPathComponent("one.wav")
        let src2 = tempDir.appendingPathComponent("two.wav")
        try await Self.generateAudio(at: src1, durationSec: 2.0, codecArgs: ["-c:a", "pcm_s16le"])
        try await Self.generateAudio(at: src2, durationSec: 2.0, codecArgs: ["-c:a", "pcm_s16le"])

        let conv = AudioConversionSettings(format: .flac, channels: .mono, flacCompressionLevel: 3)
        let config = BatchOperationConfig(
            operation: .singleFile,
            mode: .audioConvert,
            outputDirectoryURL: tempDir.appendingPathComponent("out", isDirectory: true),
            filenameTemplate: "{name}_conv",
            audioConversion: conv
        )
        let batchPlan = await BatchPlanner.planBatch(
            urls: [src1, src2],
            config: config,
            diskCache: nil
        )
        #expect(batchPlan.readyCount == 2)
        #expect(batchPlan.items.allSatisfy { $0.plannedOutputURLs.first?.pathExtension == "flac" })

        // Project & Queue Codable round-trip preserves audioConversion
        let firstPlan = try #require(batchPlan.items[0].exportPlan)
        let firstInfo = try #require(batchPlan.items[0].mediaInfo)
        let firstSession = try #require(batchPlan.items[0].session)

        let projectURL = tempDir.appendingPathComponent("audio.fastcut")
        let project = FastCutProject.from(
            session: firstSession,
            playheadTime: .zero,
            activeAudioStreamIndex: 0,
            exportOperation: .singleFile,
            exportMode: .audioConvert,
            outputContainer: .mp4,
            segmentFilenameTemplateOverride: nil,
            audioConversion: conv,
            projectURL: projectURL
        )
        try FastCutProjectCodec.save(project, to: projectURL)
        let loadedProject = try FastCutProjectCodec.load(from: projectURL)
        #expect(loadedProject.exportSettings.resolvedMode == .audioConvert)
        #expect(loadedProject.exportSettings.audioConversion == conv)

        let descriptor = PersistedExportJobDescriptor.make(
            plan: firstPlan,
            mediaInfo: firstInfo,
            sourceRange: firstSession.sourceRange,
            session: firstSession,
            protectExistingDestination: true
        )
        let data = try JSONEncoder().encode(descriptor)
        let decoded = try JSONDecoder().decode(PersistedExportJobDescriptor.self, from: data)
        #expect(decoded.audioConversion == conv)
    }

    @MainActor
    @Test
    func exportJobQueueExecutesRecoveredAudioConversionJob() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let tempDir = try Self.makeTempDir("fastcut-audio-queue")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcWAV = tempDir.appendingPathComponent("input.wav")
        try await Self.generateAudio(at: srcWAV, durationSec: 2.0, sampleRate: 44_100, channels: 2, codecArgs: ["-c:a", "pcm_s16le"])
        let outMP3 = tempDir.appendingPathComponent("queued_out.mp3")

        let info = try await MediaProbe().probe(url: srcWAV)
        let session = EditSession(sourceURL: srcWAV, duration: info.duration)
        let conv = AudioConversionSettings(format: .mp3, bitrateMode: .cbr, bitrateKbps: 128, channels: .mono)
        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: nil,
            outputURL: outMP3,
            ffmpegAvailable: true,
            operation: .singleFile,
            mode: .audioConvert,
            audioConversion: conv
        )
        #expect(plan.canExport)

        let descriptor = PersistedExportJobDescriptor.make(
            plan: plan,
            mediaInfo: info,
            sourceRange: session.sourceRange,
            session: session,
            protectExistingDestination: true
        )
        let jobID = UUID()
        let queueStoreURL = tempDir.appendingPathComponent("queue.json")
        let store = PersistentQueueStore(storageURL: queueStoreURL)
        store.save(PersistedQueueSnapshot(jobs: [
            PersistedQueueJob(
                id: jobID,
                title: "Audio convert job",
                createdAt: Date(),
                attemptCount: 1,
                state: .queued,
                descriptor: .export(descriptor)
            )
        ]))

        let queue = ExportJobQueue(storageURL: queueStoreURL, autoStartRecoveredQueued: true, diskCache: nil)
        for _ in 0..<120 {
            if !queue.hasActiveJobs { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        if case .completed(let urls, let size) = queue.jobs.first(where: { $0.id == jobID })?.status {
            #expect(urls == [outMP3])
            #expect(size > 0)
            try await Self.verifyDecodesCleanly(outMP3)
            let outInfo = try await MediaProbe().probe(url: outMP3)
            #expect(outInfo.primaryAudio?.codecName == "mp3")
            #expect(outInfo.primaryAudio?.channels == 1)
        } else {
            Issue.record("Expected audio conversion job to complete, got: \(String(describing: queue.jobs.first(where: { $0.id == jobID })?.status))")
        }
    }

    @MainActor
    @Test
    func retryWithNewAudioFilenameKeepsFormatSampleRateAndChannels() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-retry-audio")
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("input.wav")
        try await Self.generateAudio(at: input, durationSec: 2, sampleRate: 44_100, channels: 2, codecArgs: ["-c:a", "pcm_s16le"])
        let info = try await MediaProbe().probe(url: input)
        let session = EditSession(sourceURL: input, duration: info.duration)
        let settings = AudioConversionSettings(format: .wav, sampleRate: .hz48000, channels: .mono, pcmBitDepth: .bit24)
        for operation in [ExportOperation.singleFile, .separateSegments] {
            let output = operation == .singleFile
                ? dir.appendingPathComponent("result.wav")
                : dir.appendingPathComponent("parts", isDirectory: true)
            let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil,
                                             outputURL: output, ffmpegAvailable: true, operation: operation,
                                             mode: .audioConvert, segmentFilenameTemplate: "{name}_part{index}", audioConversion: settings)
            #expect(plan.canExport)
            let original = try #require(plan.outputFileURLs.first)
            try FileManager.default.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
            let marker = Data("Protected".utf8)
            try marker.write(to: original)
            let descriptor = PersistedExportJobDescriptor.make(plan: plan, mediaInfo: info, sourceRange: session.sourceRange,
                                                               session: session, protectExistingDestination: true, segmentFilenameTemplate: "{name}_part{index}")
            let id = UUID()
            let queueURL = dir.appendingPathComponent("queue-\(operation.rawValue).json")
            PersistentQueueStore(storageURL: queueURL).save(PersistedQueueSnapshot(jobs: [
                PersistedQueueJob(id: id, title: "Audio retry", createdAt: Date(), state: .queued, descriptor: .export(descriptor))
            ]))
            let queue = ExportJobQueue(storageURL: queueURL, autoStartRecoveredQueued: true, diskCache: nil)
            for _ in 0..<100 where queue.hasActiveJobs { try await Task.sleep(for: .milliseconds(50)) }
            #expect(queue.jobs.first?.failureReason == .destinationExists)
            queue.retry(id: id, resolveNameConflict: true)
            for _ in 0..<100 where queue.hasActiveJobs { try await Task.sleep(for: .milliseconds(50)) }
            guard case .completed(let urls, _) = queue.jobs.first?.status, let newURL = urls.first else {
                Issue.record("Audio retry failed: \(String(describing: queue.jobs.first?.status))")
                continue
            }
            #expect(newURL != original)
            #expect(try Data(contentsOf: original) == marker)
            let result = try await MediaProbe().probe(url: newURL)
            #expect(result.primaryAudio?.codecName == "pcm_s24le")
            #expect(result.primaryAudio?.sampleRate == 48_000)
            #expect(result.primaryAudio?.channels == 1)
        }
    }

    @MainActor
    @Test
    func continuousEngineLoadsAudioOnlyOpus() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let tempDir = try Self.makeTempDir("fastcut-audio-play")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let opusURL = tempDir.appendingPathComponent("sample.opus")
        try await Self.generateAudio(
            at: opusURL,
            durationSec: 2.0,
            sampleRate: 48_000,
            channels: 2,
            codecArgs: ["-c:a", "libopus", "-b:a", "96k"]
        )
        let info = try await MediaProbe().probe(url: opusURL)
        #expect(info.isAudioOnly)
        #expect(!info.isAVPlayerNativelyPlayable)

        let engine = FFmpegContinuousPlaybackEngine()
        let loaded = await engine.load(mediaInfo: info, initialTime: .zero, audioStreamIndex: info.primaryAudio?.index)
        #expect(loaded)
        #expect(engine.status == .ready)
        engine.shutdown()
    }

    // MARK: - Audio review regressions

    private static func runFFmpeg(_ arguments: [String]) async throws -> ProcessOutput {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        return try await ProcessRunner().run(
            executableURL: ffmpeg, arguments: ["-nostdin", "-hide_banner", "-y", "-xerror"] + arguments
        )
    }

    private static func decodedPCM(_ url: URL, codec: String = "pcm_s16le", muxer: String = "s16le") async throws -> Data {
        try await runFFmpeg(["-v", "error", "-i", url.path, "-map", "0:a:0", "-c:a", codec, "-f", muxer, "-"]).stdout
    }

    private static func integratedLoudness(_ url: URL, audioTrack: Int = 0) async throws -> Double {
        let log = try await runFFmpeg(["-i", url.path, "-map", "0:a:\(audioTrack)",
                                       "-af", "loudnorm=I=-16:TP=-1.5:LRA=11:print_format=json", "-f", "null", "-"])
        let measurement = try #require(LoudnormMeasurements.parse(fromFFmpegStderr: log.stderr))
        return try #require(Double(measurement.inputI))
    }

    private static func sampleRange(_ first: Int64, _ last: Int64, rate: Int32 = 48_000) -> CMTimeRange {
        CMTimeRange(start: CMTime(value: first, timescale: rate), end: CMTime(value: last, timescale: rate))
    }

    @Test
    func losslessPCMCutNeverIncludesAudioOutsideTheSelectedRange() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-pcm-boundary")
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("speech.wav")
        _ = try await Self.runFFmpeg([
            "-v", "error", "-f", "lavfi", "-i",
            "aevalsrc='if(lt(t,2.06),0,0.2*sin(2*PI*440*t))':s=48000:d=3",
            "-ac", "2", "-c:a", "pcm_s16le", input.path
        ])
        let info = try await MediaProbe().probe(url: input)
        var session = EditSession(sourceURL: input, duration: info.duration)
        session.segments = [VideoSegment(sourceRange: Self.sampleRange(96_000, 98_400))]
        let output = dir.appendingPathComponent("cut.wav")
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil,
                                         outputURL: output, ffmpegAvailable: true)
        #expect(plan.canExport)
        #expect(plan.warnings.contains { $0.code == "audio_lossless_sample_trim" })
        let result = try await StreamCopyExporter().export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        let samples = try await Self.decodedPCM(output)
        #expect(samples.count == 2_400 * 2 * MemoryLayout<Int16>.size)
        #expect(samples.allSatisfy { $0 == 0 })
        #expect(abs(result.verifiedMediaInfo.duration.seconds - 0.05) < 0.0001)
    }

    @Test
    func flacSingleAndSeparateCutsPreserveSamplesBitDepthAndCoverArt() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-flac-samples")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cover = dir.appendingPathComponent("art.png")
        try await Self.generateCoverArtPNG(at: cover)
        let input = dir.appendingPathComponent("master.flac")
        _ = try await Self.runFFmpeg([
            "-v", "error", "-f", "lavfi", "-i", "aevalsrc=0.317123*sin(2*PI*731*t):s=48000:d=4",
            "-i", cover.path, "-map", "0:a", "-map", "1:v",
            "-c:a", "flac", "-sample_fmt", "s32", "-bits_per_raw_sample", "24",
            "-c:v", "copy", "-disposition:v:0", "attached_pic", "-metadata", "title=Master", input.path
        ])
        let info = try await MediaProbe().probe(url: input)
        #expect(info.primaryAudio?.bitDepth == 24)
        let original = try await Self.decodedPCM(input, codec: "pcm_s32le", muxer: "s32le")
        var session = EditSession(sourceURL: input, duration: info.duration)
        let first = Self.sampleRange(48_034, 81_001)
        let last = Self.sampleRange(123_456, 161_000)
        session.segments = [VideoSegment(sourceRange: first)]
        let exporter = StreamCopyExporter()

        let output = dir.appendingPathComponent("trim.flac")
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil,
                                         outputURL: output, ffmpegAvailable: true)
        let result = try await exporter.export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(result.verifiedMediaInfo.primaryAudio?.bitDepth == 24)
        #expect(result.verifiedMediaInfo.attachedPictureStream != nil)
        #expect(result.verifiedMediaInfo.metadata.title == "Master")
        let expectedFirst = original.subdata(in: (48_034 * 4)..<(81_001 * 4))
        let expectedLast = original.subdata(in: (123_456 * 4)..<(161_000 * 4))
        #expect(try await Self.decodedPCM(output, codec: "pcm_s32le", muxer: "s32le") == expectedFirst)

        session.segments = [VideoSegment(sourceRange: first), VideoSegment(sourceRange: last)]
        let parts = dir.appendingPathComponent("parts", isDirectory: true)
        let partsPlan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil,
                                              outputURL: parts, ffmpegAvailable: true, operation: .separateSegments)
        let separate = try await exporter.export(plan: partsPlan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(separate.outputURLs.count == 2)
        #expect(separate.verifiedMediaInfo.url == separate.outputURLs[0])
        for (url, expected) in zip(separate.outputURLs, [expectedFirst, expectedLast]) {
            let part = try await MediaProbe().probe(url: url)
            #expect(part.attachedPictureStream != nil)
            #expect(part.primaryAudio?.bitDepth == 24)
            #expect(try await Self.decodedPCM(url, codec: "pcm_s32le", muxer: "s32le") == expected)
        }

        let joined = dir.appendingPathComponent("joined.flac")
        let joinPlan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil, outputURL: joined, ffmpegAvailable: true)
        _ = try await exporter.export(plan: joinPlan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(try await Self.decodedPCM(joined, codec: "pcm_s32le", muxer: "s32le") == expectedFirst + expectedLast)

        var clips: [MergeClip] = []
        for url in separate.outputURLs {
            clips.append(MergeClip(url: url, mediaInfo: try await MediaProbe().probe(url: url)))
        }
        let merged = dir.appendingPathComponent("merged.flac")
        let mergePlan = MergePlanner.makePlan(clips: clips, outputURL: merged, ffmpegAvailable: true)
        #expect(mergePlan.canMerge)
        let mergeResult = try await StreamCopyMerger().merge(plan: mergePlan) { _ in }
        #expect(mergeResult.verifiedMediaInfo.primaryAudio?.bitDepth == 24)
        #expect(try await Self.decodedPCM(merged, codec: "pcm_s32le", muxer: "s32le") == expectedFirst + expectedLast)
    }

    @Test
    func compressedAudioCutsHaveInwardPacketBoundariesAndRetainArtwork() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-cover-packet")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cover = dir.appendingPathComponent("art.png")
        try await Self.generateCoverArtPNG(at: cover)
        for (ext, codec) in [("mp3", "libmp3lame"), ("m4a", "aac")] {
            let input = dir.appendingPathComponent("cover.\(ext)")
            try await Self.generateAudio(at: input, durationSec: 4, sampleRate: 48_000,
                                         codecArgs: ["-c:a", codec], coverArtURL: cover, metadata: ["title": "Keep me"])
            let info = try await MediaProbe().probe(url: input)
            var session = EditSession(sourceURL: input, duration: info.duration)
            session.segments = [VideoSegment(sourceRange: Self.sampleRange(48_123, 123_345))]
            let output = dir.appendingPathComponent("trimmed.\(ext)")
            let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil, outputURL: output, ffmpegAvailable: true)
            let segment = try #require(plan.plannedSegments.first)
            #expect(plan.canExport)
            #expect(segment.actualRange.start >= segment.requestedRange.start)
            #expect(segment.actualRange.end <= segment.requestedRange.end)
            #expect(plan.hasBoundaryShifts)
            #expect(plan.warnings.contains { $0.code == "audio_packet_boundaries" })
            let result = try await StreamCopyExporter().export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
            #expect(result.verifiedMediaInfo.attachedPictureStream != nil)
            #expect(result.verifiedMediaInfo.metadata.title == "Keep me")
            try await Self.verifyDecodesCleanly(output)
        }
    }

    @Test
    func rawAudioDurationUsesPacketsAndMP3TailKeepsValidDelayMetadata() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-raw-audio")
        defer { try? FileManager.default.removeItem(at: dir) }
        let aac = dir.appendingPathComponent("variable.aac")
        // VBR ADTS has no reliable duration header.
        try await Self.generateAudio(at: aac, durationSec: 5, sampleRate: 48_000, channels: 1, codecArgs: ["-c:a", "aac", "-q:a", "1.5"])
        let aacInfo = try await MediaProbe().probe(url: aac)
        let decodedAAC = try await Self.decodedPCM(aac)
        let decodedSeconds = Double(decodedAAC.count) / 2 / 48_000
        #expect(abs(aacInfo.duration.seconds - decodedSeconds) < 0.001)
        let aacSession = EditSession(sourceURL: aac, duration: aacInfo.duration)
        let remuxed = dir.appendingPathComponent("whole.m4a")
        let aacPlan = ExportPlanner.makePlan(session: aacSession, mediaInfo: aacInfo, keyframeIndex: nil,
                                            outputURL: remuxed, ffmpegAvailable: true)
        _ = try await StreamCopyExporter().export(plan: aacPlan, sourceRange: aacSession.sourceRange, sourceMediaInfo: aacInfo) { _ in }
        #expect(try await Self.decodedPCM(remuxed) == decodedAAC)
        var trimmedAAC = aacSession
        trimmedAAC.segments = [VideoSegment(sourceRange: Self.sampleRange(24_123, 96_123))]
        let trimmedOutput = dir.appendingPathComponent("aac-trim.m4a")
        let trimPlan = ExportPlanner.makePlan(session: trimmedAAC, mediaInfo: aacInfo, keyframeIndex: nil,
                                             outputURL: trimmedOutput, ffmpegAvailable: true)
        let trimmedResult = try await StreamCopyExporter().export(plan: trimPlan, sourceRange: aacSession.sourceRange, sourceMediaInfo: aacInfo) { _ in }
        #expect(abs(trimmedResult.verifiedMediaInfo.duration.seconds - trimPlan.plannedOutputDuration.seconds) < 0.01)

        // Recreate a source with both initial delay and final padding.
        let mp3 = dir.appendingPathComponent("padded.mp3")
        _ = try await Self.runFFmpeg(["-v", "error", "-i", aac.path, "-c:a", "libmp3lame", mp3.path])
        let info = try await MediaProbe().probe(url: mp3)
        var session = EditSession(sourceURL: mp3, duration: info.duration)
        session.segments = [VideoSegment(sourceRange: CMTimeRange(
            start: CMTime(seconds: 3.1, preferredTimescale: 60_000), end: session.sourceRange.end
        ))]
        let output = dir.appendingPathComponent("tail.mp3")
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil, outputURL: output, ffmpegAvailable: true)
        #expect(plan.canExport)
        let result = try await StreamCopyExporter().export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(abs(result.verifiedMediaInfo.duration.seconds - plan.plannedOutputDuration.seconds) < 0.035)
        try await Self.verifyDecodesCleanly(output)

        let eac3 = dir.appendingPathComponent("source.eac3")
        try await Self.generateAudio(at: eac3, durationSec: 3, sampleRate: 48_000, channels: 2, codecArgs: ["-c:a", "eac3"])
        let eac3Info = try await MediaProbe().probe(url: eac3)
        #expect(AudioExtractContainer.preferred(for: eac3Info.audioStreams) == .eac3)
        var eac3Session = EditSession(sourceURL: eac3, duration: eac3Info.duration)
        eac3Session.segments = [VideoSegment(sourceRange: Self.sampleRange(24_123, 96_123))]
        let eac3Output = dir.appendingPathComponent("trim.eac3")
        let eac3Plan = ExportPlanner.makePlan(session: eac3Session, mediaInfo: eac3Info, keyframeIndex: nil,
                                             outputURL: eac3Output, ffmpegAvailable: true)
        let eac3Result = try await StreamCopyExporter().export(plan: eac3Plan, sourceRange: eac3Session.sourceRange, sourceMediaInfo: eac3Info) { _ in }
        #expect(eac3Result.verifiedMediaInfo.primaryAudio?.codecName == "eac3")
    }

    @Test
    func audioMergeRejectsDifferentBitDepthAndTimeBasesAndDetectsShortenedOutput() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-incompatible-audio-merge")
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("long.flac")
        let tail = dir.appendingPathComponent("tail.flac")
        try await Self.generateAudio(at: source, durationSec: 4, sampleRate: 48_000, channels: 1, codecArgs: ["-c:a", "flac"])
        try await Self.generateAudio(at: tail, durationSec: 0.2, frequency: 890, sampleRate: 48_000,
                                     channels: 1, codecArgs: ["-c:a", "flac", "-sample_fmt", "s32", "-bits_per_raw_sample", "24"])
        let probe = MediaProbe()
        let reference = try await probe.probe(url: source)
        let tailInfo = try await probe.probe(url: tail)
        let target = dir.appendingPathComponent("merged.flac")
        let clips = [MergeClip(url: source, mediaInfo: reference), MergeClip(url: tail, mediaInfo: tailInfo)]
        let mismatch = MergePlanner.makePlan(clips: clips, outputURL: target, ffmpegAvailable: true)
        #expect(!mismatch.canMerge)
        #expect(mismatch.blockingIssues.contains { $0.message.contains("bit depth") })
        let missingTail = ExportVerifier.compareMerge(reference: reference, output: reference, plan: mismatch, fileSize: 1_000)
        #expect(!missingTail.isValid)
        #expect(missingTail.fatalIssues.contains { $0.field == "Merged duration" })
        #expect(!FileManager.default.fileExists(atPath: target.path))

        let aac = dir.appendingPathComponent("track.m4a")
        let mka = dir.appendingPathComponent("track.mka")
        _ = try await Self.runFFmpeg(["-v", "error", "-i", source.path, "-c:a", "aac", aac.path])
        _ = try await Self.runFFmpeg(["-v", "error", "-i", aac.path, "-c:a", "copy", mka.path])
        let aacInfo = try await probe.probe(url: aac)
        let mkaInfo = try await probe.probe(url: mka)
        let timeBaseMismatch = MergePlanner.makePlan(clips: [MergeClip(url: aac, mediaInfo: aacInfo),
                                                            MergeClip(url: mka, mediaInfo: mkaInfo)],
                                                     outputURL: dir.appendingPathComponent("merged.m4a"), ffmpegAvailable: true)
        #expect(!timeBaseMismatch.canMerge)
        #expect(timeBaseMismatch.blockingIssues.contains { $0.message.contains("time base") })
    }

    @Test
    func loudnessNormalizationUsesIndependentTracksAndTheirOwnSampleRates() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-track-normalization")
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("different.mka")
        _ = try await Self.runFFmpeg([
            "-v", "error", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=8",
            "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=44100:duration=8",
            "-filter_complex", "[1:a]volume=-14dB[quiet]",
            "-map", "0:a", "-map", "[quiet]", "-c:a", "flac", source.path
        ])
        let info = try await MediaProbe().probe(url: source)
        var session = EditSession(sourceURL: source, duration: info.duration)
        let settings = AudioConversionSettings(format: .aac, bitrateKbps: 128,
                                               loudnessNormalization: .init(enabled: true))
        let converter = AudioConverterExporter()
        let output = dir.appendingPathComponent("normalized.m4a")
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil, outputURL: output,
                                         ffmpegAvailable: true, mode: .audioConvert, audioConversion: settings)
        let result = try await converter.export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(result.verifiedMediaInfo.audioStreams.map(\.sampleRate) == [48_000, 44_100])
        for track in 0..<2 {
            #expect(abs(try await Self.integratedLoudness(output, audioTrack: track) + 16) < 0.7)
        }

        session.segments = [VideoSegment(sourceRange: Self.sampleRange(48_000, 240_000))]
        let parts = dir.appendingPathComponent("normalized-parts", isDirectory: true)
        let partsPlan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil, outputURL: parts,
                                              ffmpegAvailable: true, operation: .separateSegments, mode: .audioConvert, audioConversion: settings)
        let partResult = try await converter.export(plan: partsPlan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(partResult.verifiedMediaInfo.audioStreams.map(\.sampleRate) == [48_000, 44_100])
        for track in 0..<2 {
            #expect(abs(try await Self.integratedLoudness(partResult.outputURL, audioTrack: track) + 16) < 0.7)
        }
    }

    @Test
    func downmixIsAppliedBeforeLoudnessAnalysisAndEncoding() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-downmix-normalization")
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("stereo.wav")
        try await Self.generateAudio(at: source, durationSec: 6, sampleRate: 48_000, channels: 2, codecArgs: ["-c:a", "pcm_s16le"])
        let info = try await MediaProbe().probe(url: source)
        let session = EditSession(sourceURL: source, duration: info.duration)
        let output = dir.appendingPathComponent("mono.wav")
        let settings = AudioConversionSettings(format: .wav, sampleRate: .hz44100, channels: .mono,
                                               loudnessNormalization: .init(enabled: true))
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil, outputURL: output,
                                         ffmpegAvailable: true, mode: .audioConvert, audioConversion: settings)
        let result = try await AudioConverterExporter().export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(result.verifiedMediaInfo.primaryAudio?.channels == 1)
        #expect(result.verifiedMediaInfo.primaryAudio?.sampleRate == 44_100)
        #expect(abs(try await Self.integratedLoudness(output) + 16) < 0.3)
    }

    @Test
    func videoExtractionHandlesAudioThatCoversOnlyPartOfItsTimeline() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-delayed-audio")
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("clip.mp4")
        _ = try await Self.runFFmpeg([
            "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=64x64:r=10:d=6",
            "-itsoffset", "1.5", "-f", "lavfi", "-i", "sine=r=48000:d=3",
            "-map", "0:v", "-map", "1:a", "-c:v", "libx264", "-c:a", "aac", source.path
        ])
        let info = try await MediaProbe().probe(url: source)
        let session = EditSession(sourceURL: source, duration: info.duration)
        let copied = dir.appendingPathComponent("audio.m4a")
        let copyPlan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil, outputURL: copied,
                                             ffmpegAvailable: true, operation: .extractAudio)
        #expect(copyPlan.canExport)
        #expect(abs(copyPlan.plannedOutputDuration.seconds - 3.02) < 0.05)
        let copyResult = try await StreamCopyExporter().export(plan: copyPlan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(abs(copyResult.verifiedMediaInfo.duration.seconds - 3.02) < 0.05)
        let converted = dir.appendingPathComponent("audio.wav")
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil, outputURL: converted,
                                         ffmpegAvailable: true, operation: .extractAudio, mode: .audioConvert,
                                         audioConversion: .init(format: .wav, fadeOutSeconds: 0.2))
        let result = try await AudioConverterExporter().export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(abs(result.verifiedMediaInfo.duration.seconds - 3.02) < 0.05)
    }

    @Test
    func opusExposes48kDecodeClockAtBothLowerEncodingRates() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-opus-clock")
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("speech.wav")
        try await Self.generateAudio(at: source, durationSec: 2, sampleRate: 16_000, channels: 1, codecArgs: ["-c:a", "pcm_s16le"])
        let info = try await MediaProbe().probe(url: source)
        let session = EditSession(sourceURL: source, duration: info.duration)
        for option in [AudioSampleRateOption.hz16000, .hz24000, .source] {
            let settings = AudioConversionSettings(format: .opus, bitrateKbps: 96, sampleRate: option)
            let output = dir.appendingPathComponent("speech-\(option.rawValue).opus")
            let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil, outputURL: output,
                                             ffmpegAvailable: true, mode: .audioConvert, audioConversion: settings)
            #expect(plan.canExport)
            let result = try await AudioConverterExporter().export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
            #expect(result.verifiedMediaInfo.primaryAudio?.sampleRate == 48_000)
            #expect(abs(result.verifiedMediaInfo.duration.seconds - 2) < 0.03)
        }
        let opus = dir.appendingPathComponent("speech-16000.opus")
        let opusInfo = try await MediaProbe().probe(url: opus)
        let opusSession = EditSession(sourceURL: opus, duration: opusInfo.duration)
        let wav = dir.appendingPathComponent("decoded.wav")
        let wavPlan = ExportPlanner.makePlan(session: opusSession, mediaInfo: opusInfo, keyframeIndex: nil,
                                            outputURL: wav, ffmpegAvailable: true, mode: .audioConvert, audioConversion: .init(format: .wav))
        let decoded = try await AudioConverterExporter().export(plan: wavPlan, sourceRange: opusSession.sourceRange, sourceMediaInfo: opusInfo) { _ in }
        #expect(abs(decoded.verifiedMediaInfo.duration.seconds - 2) < 0.001)
        #expect(decoded.verifiedMediaInfo.primaryAudio?.sampleRate == 48_000)
    }

    @Test
    func encoderAndContainerIncompatibilitiesBlockBeforeEncoding() {
        let source = URL(fileURLWithPath: "/tmp/encoder-validation.mka")
        let audio = AudioStreamInfo(index: 0, codecName: "flac", sampleRate: 48_000, channels: 1)
        let second = AudioStreamInfo(index: 1, codecName: "flac", sampleRate: 48_000, channels: 2)
        let info = MediaInfo(url: source, formatName: "matroska", duration: CMTime(value: 4, timescale: 1),
                             videoStreams: [], audioStreams: [audio, second])
        var session = EditSession(sourceURL: source, duration: info.duration)
        for format in [AudioOutputFormat.mp3, .flac, .wav, .aiff] {
            let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil,
                                             outputURL: URL(fileURLWithPath: "/tmp/result.\(format.fileExtension)"),
                                             ffmpegAvailable: true, mode: .audioConvert, audioConversion: .init(format: format))
            #expect(!plan.canExport)
            #expect(plan.blockingIssues.contains { $0.message.contains("one audio track") })
        }
        session.selectedAudioStreamIndices = [audio.index]
        let unsupportedRate = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil,
                                                     outputURL: URL(fileURLWithPath: "/tmp/result.mp3"), ffmpegAvailable: true,
                                                     mode: .audioConvert, audioConversion: .init(format: .mp3, sampleRate: .hz96000))
        #expect(!unsupportedRate.canExport)
        #expect(unsupportedRate.blockingIssues.contains { $0.message.contains("96 kHz") })
        let highBitrate = AudioConversionSettings(format: .mp3, bitrateKbps: 192, sampleRate: .hz16000)
        #expect(highBitrate.validationErrors(for: [audio], encoders: ["libmp3lame"]).contains { $0.contains("192 kbps") })
        let vorbis = AudioConversionSettings(format: .ogg)
        #expect(!vorbis.validationErrors(for: [audio], encoders: ["vorbis"]).isEmpty)
        #expect(vorbis.validationErrors(for: [audio], encoders: ["libvorbis"]).isEmpty)
        #expect(vorbis.validationErrors(for: [second], encoders: ["vorbis"]).isEmpty)
    }

    @Test
    func audioStreamMetadataIsPreservedOrStrippedAccordingToSettings() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-audio-track-tags")
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("tags.opus")
        try await Self.generateAudio(at: input, durationSec: 2, sampleRate: 48_000,
                                     codecArgs: ["-c:a", "libopus"], metadata: ["title": "A track", "artist": "An artist"])
        let info = try await MediaProbe().probe(url: input)
        #expect(info.metadata.artist == "An artist")
        #expect(info.metadata.title == "A track")
        var session = EditSession(sourceURL: input, duration: info.duration)
        let output = dir.appendingPathComponent("tags.mp3")
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil, outputURL: output,
                                         ffmpegAvailable: true, mode: .audioConvert, audioConversion: .init(format: .mp3))
        let converted = try await AudioConverterExporter().export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(converted.verifiedMediaInfo.metadata.artist == "An artist")
        #expect(converted.verifiedMediaInfo.metadata.title == "A track")
        session.stripMetadata = true
        let clean = dir.appendingPathComponent("clean.opus")
        let cleanPlan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil, outputURL: clean, ffmpegAvailable: true)
        let stripped = try await StreamCopyExporter().export(plan: cleanPlan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        #expect(stripped.verifiedMediaInfo.metadata.isEmpty)
    }

    @MainActor
    @Test
    func playbackControllerRestoresAudioClockAfterNativeLoadAndOnReload() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-audio-clock")
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("short.opus")
        try await Self.generateAudio(at: input, durationSec: 0.7, sampleRate: 48_000, channels: 2, codecArgs: ["-c:a", "libopus"])
        let info = try await MediaProbe().probe(url: input)
        let controller = PlaybackController()
        controller.isMuted = true
        defer { controller.shutdown() }
        for _ in 0..<2 {
            controller.load(url: input)
            let ready = await controller.loadContinuousFFmpeg(mediaInfo: info, audioStreamIndex: info.primaryAudio?.index)
            #expect(ready)
            controller.play()
            for _ in 0..<40 where controller.isPlaying {
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(controller.currentTime.seconds > 0.6)
            #expect(!controller.isPlaying)
        }
    }

    @MainActor
    @Test
    func audioOverviewWaveformRemainsCompleteWhenTimelineZooms() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-audio-overview")
        defer { try? FileManager.default.removeItem(at: dir) }
        let input = dir.appendingPathComponent("song.wav")
        try await Self.generateAudio(at: input, durationSec: 8, codecArgs: ["-c:a", "pcm_s16le"])
        let info = try await MediaProbe().probe(url: input)
        let timeline = TimelineCoordinator(diskCache: nil)
        defer { timeline.reset() }
        timeline.scheduleWaveform(for: input, audioStreamIndex: 0, duration: info.duration)
        for _ in 0..<100 where timeline.isGeneratingWaveform { try await Task.sleep(for: .milliseconds(30)) }
        let overview = timeline.overviewWaveformPeaks
        #expect(!overview.isEmpty)
        timeline.setZoom(32, url: input, duration: info.duration, audioStreamIndex: 0, isNativelyPlayable: true)
        #expect(timeline.activeWaveformRange.duration.seconds < info.duration.seconds / 8)
        #expect(timeline.overviewWaveformPeaks == overview)
    }

    // MARK: - Review Regressions (P1 FLAC 9.1, P2 MP3 bit reservoir, P2 multi-track sync)

    private static func pcmRMS(_ data: Data, sampleRange range: Range<Int>) -> Double {
        let byteCount = MemoryLayout<Int16>.size
        let startByte = max(0, range.lowerBound * byteCount)
        let endByte = min(data.count, range.upperBound * byteCount)
        guard endByte > startByte else { return 0 }
        var sumSq = 0.0
        var count = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = startByte
            while offset + 1 < endByte {
                let sample = base.loadUnaligned(fromByteOffset: offset, as: Int16.self)
                let norm = Double(sample) / 32_768.0
                sumSq += norm * norm
                count += 1
                offset += 2
            }
        }
        return count > 0 ? sqrt(sumSq / Double(count)) : 0
    }

    @Test
    func flacMultiSegmentJoinHandlesDifferentBlockSizes() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-flac-blocksizes")
        defer { try? FileManager.default.removeItem(at: dir) }

        let input = dir.appendingPathComponent("source.flac")
        _ = try await Self.runFFmpeg([
            "-v", "error", "-f", "lavfi", "-i", "aevalsrc=0.35*sin(2*PI*523*t):s=48000:d=3",
            "-c:a", "flac", "-sample_fmt", "s32", "-bits_per_raw_sample", "24", input.path
        ])
        let info = try await MediaProbe().probe(url: input)
        let original = try await Self.decodedPCM(input, codec: "pcm_s32le", muxer: "s32le")

        // Use segments whose trailing remainder forces tiny/different FLAC block sizes (94 vs 448).
        let seg1 = Self.sampleRange(12_000, 12_000 + 4_702)
        let seg2 = Self.sampleRange(60_000, 60_000 + 18_880)
        var session = EditSession(sourceURL: input, duration: info.duration)
        session.segments = [VideoSegment(sourceRange: seg1), VideoSegment(sourceRange: seg2)]

        let joined = dir.appendingPathComponent("joined.flac")
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil,
                                          outputURL: joined, ffmpegAvailable: true)
        #expect(plan.canExport)
        let result = try await StreamCopyExporter().export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        try await Self.verifyDecodesCleanly(joined)
        #expect(result.verifiedMediaInfo.primaryAudio?.bitDepth == 24)

        let expected1 = original.subdata(in: (12_000 * 4)..<(16_702 * 4))
        let expected2 = original.subdata(in: (60_000 * 4)..<(78_880 * 4))
        let actual = try await Self.decodedPCM(joined, codec: "pcm_s32le", muxer: "s32le")
        #expect(actual == expected1 + expected2)

        // Also verify StreamCopyMerger handles separate FLAC files with different block sizes.
        let partA = dir.appendingPathComponent("partA.flac")
        let partB = dir.appendingPathComponent("partB.flac")
        let seg1Plan = ExportPlanner.makePlan(
            session: { var s = session; s.segments = [VideoSegment(sourceRange: seg1)]; return s }(),
            mediaInfo: info, keyframeIndex: nil, outputURL: partA, ffmpegAvailable: true
        )
        let seg2Plan = ExportPlanner.makePlan(
            session: { var s = session; s.segments = [VideoSegment(sourceRange: seg2)]; return s }(),
            mediaInfo: info, keyframeIndex: nil, outputURL: partB, ffmpegAvailable: true
        )
        _ = try await StreamCopyExporter().export(plan: seg1Plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        _ = try await StreamCopyExporter().export(plan: seg2Plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        let merged = dir.appendingPathComponent("merged.flac")
        let mergePlan = MergePlanner.makePlan(
            clips: [
                MergeClip(url: partA, mediaInfo: try await MediaProbe().probe(url: partA)),
                MergeClip(url: partB, mediaInfo: try await MediaProbe().probe(url: partB))
            ],
            outputURL: merged,
            ffmpegAvailable: true
        )
        #expect(mergePlan.canMerge)
        _ = try await StreamCopyMerger().merge(plan: mergePlan) { _ in }
        try await Self.verifyDecodesCleanly(merged)
        #expect(try await Self.decodedPCM(merged, codec: "pcm_s32le", muxer: "s32le") == expected1 + expected2)
    }

    @Test
    func mp3InteriorStreamCopyWarnsAboutBitReservoirAndMatchesSteadyStateSamples() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-mp3-reservoir")
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("tone.mp3")
        try await Self.generateAudio(
            at: src, durationSec: 4.0, frequency: 440, sampleRate: 48_000, channels: 1,
            codecArgs: ["-c:a", "libmp3lame", "-b:a", "128k"]
        )
        let info = try await MediaProbe().probe(url: src)

        // End-only trim must NOT emit mp3_bit_reservoir warning.
        var endOnly = EditSession(sourceURL: src, duration: info.duration)
        endOnly.segments = [VideoSegment(sourceRange: CMTimeRange(
            start: endOnly.sourceRange.start,
            end: CMTime(seconds: 2.5, preferredTimescale: 48_000)
        ))]
        let endPlan = ExportPlanner.makePlan(session: endOnly, mediaInfo: info, keyframeIndex: nil,
                                             outputURL: dir.appendingPathComponent("end.mp3"), ffmpegAvailable: true)
        #expect(!endPlan.warnings.contains { $0.code == "mp3_bit_reservoir" })

        // Interior Stream Copy cut MUST emit mp3_bit_reservoir warning.
        var interior = EditSession(sourceURL: src, duration: info.duration)
        interior.segments = [VideoSegment(sourceRange: Self.sampleRange(48_000, 144_000))]
        let copyOut = dir.appendingPathComponent("interior_copy.mp3")
        let copyPlan = ExportPlanner.makePlan(session: interior, mediaInfo: info, keyframeIndex: nil,
                                              outputURL: copyOut, ffmpegAvailable: true)
        #expect(copyPlan.canExport)
        #expect(copyPlan.warnings.contains { $0.code == "mp3_bit_reservoir" })
        _ = try await StreamCopyExporter().export(plan: copyPlan, sourceRange: interior.sourceRange, sourceMediaInfo: info) { _ in }
        try await Self.verifyDecodesCleanly(copyOut)

        // Steady-state audio after initial bit-reservoir warmup window (~80 ms) must be strong & non-silent.
        let copyPCM = try await Self.decodedPCM(copyOut)
        let steadyRMS = Self.pcmRMS(copyPCM, sampleRange: 4_800..<24_000)
        #expect(steadyRMS > 0.05)

        // Convert Audio on the same interior cut must NOT warn about bit reservoir and must be non-silent from the start.
        let convOut = dir.appendingPathComponent("interior_conv.wav")
        let convPlan = ExportPlanner.makePlan(
            session: interior, mediaInfo: info, keyframeIndex: nil,
            outputURL: convOut, ffmpegAvailable: true, mode: .audioConvert,
            audioConversion: .init(format: .wav)
        )
        #expect(!convPlan.warnings.contains { $0.code == "mp3_bit_reservoir" })
        _ = try await AudioConverterExporter().export(plan: convPlan, sourceRange: interior.sourceRange, sourceMediaInfo: info) { _ in }
        let convPCM = try await Self.decodedPCM(convOut)
        let headRMS = Self.pcmRMS(convPCM, sampleRange: 0..<960)
        #expect(headRMS > 0.05)
    }

    @Test
    func multiTrackConversionPreservesTrackOffsetAcrossRemovedMiddleSegment() async throws {
        guard ToolLocator.locate("ffmpeg") != nil else { return }
        let dir = try Self.makeTempDir("fastcut-multitrack-sync")
        defer { try? FileManager.default.removeItem(at: dir) }

        // Track 0: 440 Hz from 0..6s; Track 1: 880 Hz starting at 1.5s through 6s.
        let src = dir.appendingPathComponent("staggered.mka")
        _ = try await Self.runFFmpeg([
            "-v", "error",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=6",
            "-itsoffset", "1.5", "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000:duration=4.5",
            "-map", "0:a", "-map", "1:a", "-c:a", "flac", src.path
        ])
        let info = try await MediaProbe().probe(url: src)
        #expect(info.audioStreams.count == 2)

        // Keep [0..3s] and [4..6s] (removing 3..4s). Output must be 5.0s for BOTH tracks.
        var session = EditSession(sourceURL: src, duration: info.duration)
        session.segments = [
            VideoSegment(sourceRange: CMTimeRange(start: .zero, duration: CMTime(seconds: 3.0, preferredTimescale: 48_000))),
            VideoSegment(sourceRange: CMTimeRange(start: CMTime(seconds: 4.0, preferredTimescale: 48_000), duration: CMTime(seconds: 2.0, preferredTimescale: 48_000)))
        ]
        let out = dir.appendingPathComponent("synced.m4a")
        let plan = ExportPlanner.makePlan(
            session: session, mediaInfo: info, keyframeIndex: nil,
            outputURL: out, ffmpegAvailable: true, mode: .audioConvert,
            audioConversion: .init(format: .aac, bitrateKbps: 128)
        )
        #expect(plan.canExport)
        #expect(plan.warnings.contains { $0.code == "audio_multitrack_sync_pad" })
        #expect(abs(plan.plannedOutputDuration.seconds - 5.0) < 0.02)

        let result = try await AudioConverterExporter().export(plan: plan, sourceRange: session.sourceRange, sourceMediaInfo: info) { _ in }
        try await Self.verifyDecodesCleanly(out)
        #expect(result.verifiedMediaInfo.audioStreams.count == 2)

        let track0PCM = try await Self.runFFmpeg(["-v", "error", "-i", out.path, "-map", "0:a:0", "-c:a", "pcm_s16le", "-f", "s16le", "-"]).stdout
        let track1PCM = try await Self.runFFmpeg(["-v", "error", "-i", out.path, "-map", "0:a:1", "-c:a", "pcm_s16le", "-f", "s16le", "-"]).stdout
        #expect(abs(Double(track0PCM.count) / 2.0 / 48_000.0 - 5.0) < 0.06)
        #expect(abs(Double(track1PCM.count) / 2.0 / 48_000.0 - 5.0) < 0.06)

        // Track 0 has signal throughout; Track 1 is silent for 0..1.45s and active after 1.55s and after the cut (3.05..4.95s).
        #expect(Self.pcmRMS(track0PCM, sampleRange: 4_800..<48_000) > 0.05)
        #expect(Self.pcmRMS(track1PCM, sampleRange: 0..<69_600) < 0.005)
        #expect(Self.pcmRMS(track1PCM, sampleRange: 74_400..<141_600) > 0.05)
        #expect(Self.pcmRMS(track1PCM, sampleRange: 146_400..<235_200) > 0.05)

        // Also verify a segment strictly before Track 1 starts ([0..1s] + [2..4s]) pads the whole first segment with silence.
        var preStartSession = EditSession(sourceURL: src, duration: info.duration)
        preStartSession.segments = [
            VideoSegment(sourceRange: CMTimeRange(start: .zero, duration: CMTime(seconds: 1.0, preferredTimescale: 48_000))),
            VideoSegment(sourceRange: CMTimeRange(start: CMTime(seconds: 2.0, preferredTimescale: 48_000), duration: CMTime(seconds: 2.0, preferredTimescale: 48_000)))
        ]
        let preOut = dir.appendingPathComponent("synced_prestart.m4a")
        let prePlan = ExportPlanner.makePlan(
            session: preStartSession, mediaInfo: info, keyframeIndex: nil,
            outputURL: preOut, ffmpegAvailable: true, mode: .audioConvert,
            audioConversion: .init(format: .aac, bitrateKbps: 128)
        )
        #expect(prePlan.canExport)
        _ = try await AudioConverterExporter().export(plan: prePlan, sourceRange: preStartSession.sourceRange, sourceMediaInfo: info) { _ in }
        let preTrack1PCM = try await Self.runFFmpeg(["-v", "error", "-i", preOut.path, "-map", "0:a:1", "-c:a", "pcm_s16le", "-f", "s16le", "-"]).stdout
        #expect(abs(Double(preTrack1PCM.count) / 2.0 / 48_000.0 - 3.0) < 0.06)
        #expect(Self.pcmRMS(preTrack1PCM, sampleRange: 0..<45_600) < 0.005)
        #expect(Self.pcmRMS(preTrack1PCM, sampleRange: 50_400..<139_200) > 0.05)
    }
}
