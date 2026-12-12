import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite
struct MergePlannerTests {
    private func makeClip(
        name: String,
        codec: String = "h264",
        width: Int = 1920,
        height: Int = 1080,
        pixFmt: String = "yuv420p",
        audioRate: Int? = 48_000,
        channels: Int? = 2,
        durationSec: Double = 10,
        videoTimescale: Int64 = 90_000,
        audioTimescale: Int64 = 48_000,
        rotationDegrees: Int = 0,
        auxStreams: [AuxiliaryStreamInfo] = [],
        colorPrimaries: String? = nil,
        hdrFormat: HDRFormat = .sdr,
        dolbyVision: DolbyVisionConfiguration? = nil
    ) -> MergeClip {
        let url = URL(fileURLWithPath: "/tmp/\(name)")
        let video = VideoStreamInfo(
            index: 0,
            codecName: codec,
            width: width,
            height: height,
            pixelFormat: pixFmt,
            bitDepth: 8,
            rFrameRate: Rational(numerator: 30, denominator: 1),
            avgFrameRate: Rational(numerator: 30, denominator: 1),
            timeBase: Rational(numerator: 1, denominator: videoTimescale),
            colorPrimaries: colorPrimaries,
            hdrFormat: hdrFormat,
            dolbyVisionConfiguration: dolbyVision,
            rotationDegrees: rotationDegrees
        )
        let audios: [AudioStreamInfo]
        if let audioRate, let channels {
            audios = [AudioStreamInfo(index: 1, codecName: "aac", sampleRate: audioRate, channels: channels,
                                      timeBase: Rational(numerator: 1, denominator: audioTimescale))]
        } else {
            audios = []
        }
        let info = MediaInfo(
            url: url,
            formatName: "mp4",
            fileSize: 5_000_000,
            duration: CMTime(seconds: durationSec, preferredTimescale: 1000),
            videoStreams: [video],
            audioStreams: audios,
            auxiliaryStreams: auxStreams
        )
        return MergeClip(url: url, mediaInfo: info)
    }

    @Test
    func compatibleClipsProduceValidPlan() {
        let clips = [
            makeClip(name: "part1.mp4", durationSec: 12),
            makeClip(name: "part2.mp4", durationSec: 8)
        ]
        let plan = MergePlanner.makePlan(
            clips: clips,
            outputURL: URL(fileURLWithPath: "/tmp/merged.mp4"),
            ffmpegAvailable: true
        )

        #expect(plan.canMerge)
        #expect(plan.blockingIssues.isEmpty)
        #expect(abs(plan.totalDuration.seconds - 20.0) < 0.001)
        #expect(plan.estimatedOutputBytes == 10_000_000)
    }

    @Test
    func rejectsMismatchedCodecResolutionAudioAndSameOutput() {
        let base = makeClip(name: "a.mp4")
        let diffCodec = makeClip(name: "b.mp4", codec: "hevc")
        let diffRes = makeClip(name: "c.mp4", width: 1280, height: 720)
        let diffAudio = makeClip(name: "d.mp4", audioRate: 44_100)

        let codecPlan = MergePlanner.makePlan(
            clips: [base, diffCodec],
            outputURL: URL(fileURLWithPath: "/tmp/out.mp4"),
            ffmpegAvailable: true
        )
        #expect(!codecPlan.canMerge)

        let resPlan = MergePlanner.makePlan(
            clips: [base, diffRes],
            outputURL: URL(fileURLWithPath: "/tmp/out.mp4"),
            ffmpegAvailable: true
        )
        #expect(!resPlan.canMerge)

        let audioPlan = MergePlanner.makePlan(
            clips: [base, diffAudio],
            outputURL: URL(fileURLWithPath: "/tmp/out.mp4"),
            ffmpegAvailable: true
        )
        #expect(!audioPlan.canMerge)

        let overwritePlan = MergePlanner.makePlan(
            clips: [base, makeClip(name: "b2.mp4")],
            outputURL: base.url,
            ffmpegAvailable: true
        )
        #expect(!overwritePlan.canMerge)
    }

    @Test
    func rejectsDifferentPacketTimeBasesWithMatchingCodecsAndRates() {
        let base = makeClip(name: "time-base-a.mp4", videoTimescale: 12_800)
        let videoMismatch = makeClip(name: "time-base-b.mp4", videoTimescale: 14_400)
        let audioMismatch = makeClip(name: "time-base-c.mp4", videoTimescale: 12_800, audioTimescale: 90_000)
        let out = URL(fileURLWithPath: "/tmp/time-base-out.mp4")
        let plan = MergePlanner.makePlan(clips: [base, videoMismatch, audioMismatch],
                                         outputURL: out, ffmpegAvailable: true)
        #expect(!plan.canMerge)
        #expect(plan.blockingIssues.contains { $0.clipIndex == 1 && $0.message.contains("Video time base") })
        #expect(plan.blockingIssues.contains { $0.clipIndex == 2 && $0.message.contains("Audio track #1 time base") })
    }

    @Test
    func rejectsDifferentDolbyVisionConfigurationsAndColorPrimaries() {
        func configuration(_ compatibility: UInt8) -> DolbyVisionConfiguration {
            DolbyVisionConfiguration(versionMajor: 1, versionMinor: 0, profile: 8, level: 4, rpuPresent: 1,
                                     enhancementLayerPresent: 0, baseLayerPresent: 1, compatibilityID: compatibility,
                                     metadataCompression: "none")
        }
        let base = makeClip(name: "dolby-a.mov", codec: "hevc", colorPrimaries: "bt2020",
                            hdrFormat: .dolbyVision, dolbyVision: configuration(4))
        let matching = makeClip(name: "dolby-b.mov", codec: "hevc", colorPrimaries: "bt2020",
                                hdrFormat: .dolbyVision, dolbyVision: configuration(4))
        let mismatch = makeClip(name: "dolby-c.mov", codec: "hevc", colorPrimaries: "bt709",
                                hdrFormat: .dolbyVision, dolbyVision: configuration(1))
        let output = URL(fileURLWithPath: "/tmp/dolby-merged.mov")
        #expect(MergePlanner.makePlan(clips: [base, matching], outputURL: output, ffmpegAvailable: true).canMerge)
        let plan = MergePlanner.makePlan(clips: [base, matching, mismatch], outputURL: output, ffmpegAvailable: true)
        #expect(!plan.canMerge)
        let issues = plan.blockingIssues.filter { $0.clipIndex == 2 }
        #expect(issues.contains { $0.message.contains("Color primaries") })
        #expect(issues.contains { $0.message.contains("Dolby Vision configuration") })
    }

    @Test
    func concatEscaperHandlesSingleQuotesAndUnicode() {
        let escaped = FFmpegConcatEscaper.escapePath("/tmp/Nagrania z '26/środek 'clip'.mp4")
        #expect(escaped == "/tmp/Nagrania z '\\''26/środek '\\''clip'\\''.mp4")
    }

    @Test
    func rejectsRotationMismatchAndIncompatibleContainerAndWarnsOnAux() {
        let portrait = makeClip(name: "p.mp4", rotationDegrees: 90)
        let landscape = makeClip(name: "l.mp4", rotationDegrees: 0)
        let rotPlan = MergePlanner.makePlan(
            clips: [portrait, landscape],
            outputURL: URL(fileURLWithPath: "/tmp/rot.mp4"),
            ffmpegAvailable: true
        )
        #expect(!rotPlan.canMerge)
        #expect(rotPlan.blockingIssues.contains { $0.message.contains("Rotation") })

        let vp9A = makeClip(name: "v1.mkv", codec: "vp9")
        let vp9B = makeClip(name: "v2.mkv", codec: "vp9")
        let badContainerPlan = MergePlanner.makePlan(
            clips: [vp9A, vp9B],
            outputURL: URL(fileURLWithPath: "/tmp/out.mp4"),
            ffmpegAvailable: true
        )
        #expect(!badContainerPlan.canMerge)
        #expect(badContainerPlan.blockingIssues.contains { $0.message.contains("incompatible") })

        let withSubA = makeClip(name: "s1.mp4", auxStreams: [AuxiliaryStreamInfo(index: 2, codecType: "subtitle", codecName: "mov_text")])
        let withSubB = makeClip(name: "s2.mp4")
        let warnPlan = MergePlanner.makePlan(
            clips: [withSubA, withSubB],
            outputURL: URL(fileURLWithPath: "/tmp/warn.mp4"),
            ffmpegAvailable: true
        )
        #expect(warnPlan.canMerge)
        #expect(warnPlan.warnings.contains { $0.message.contains("omitted") })
    }
}
