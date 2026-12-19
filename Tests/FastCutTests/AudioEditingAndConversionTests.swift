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
            arguments: ["-nostdin", "-hide_banner", "-v", "error", "-i", url.path, "-f", "null", "-"]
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

        // Lossless audio-only Stream Copy does NOT require keyframeIndex and preserves exact cut + cover art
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
            if settings.format.supportsCoverArt && settings.preserveCoverArt && settings.format != .aiff {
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
}
