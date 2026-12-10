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
        durationSec: Double = 10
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
            timeBase: Rational(numerator: 1, denominator: 90_000)
        )
        let audios: [AudioStreamInfo]
        if let audioRate, let channels {
            audios = [AudioStreamInfo(index: 1, codecName: "aac", sampleRate: audioRate, channels: channels)]
        } else {
            audios = []
        }
        let info = MediaInfo(
            url: url,
            formatName: "mp4",
            fileSize: 5_000_000,
            duration: CMTime(seconds: durationSec, preferredTimescale: 1000),
            videoStreams: [video],
            audioStreams: audios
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
    func concatEscaperHandlesSingleQuotesAndUnicode() {
        let escaped = FFmpegConcatEscaper.escapePath("/tmp/Nagrania z '26/środek 'clip'.mp4")
        #expect(escaped == "/tmp/Nagrania z '\\''26/środek '\\''clip'\\''.mp4")
    }
}
