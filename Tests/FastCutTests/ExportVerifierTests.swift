import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite
struct ExportVerifierTests {
    private let sourceURL = URL(fileURLWithPath: "/tmp/source.mp4")
    private let outputURL = URL(fileURLWithPath: "/tmp/output.mp4")

    private func t(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 1000)
    }

    private func makeInfo(
        url: URL,
        codec: String = "hevc",
        width: Int = 3840,
        height: Int = 2160,
        pixFmt: String = "yuv420p10le",
        bitDepth: Int = 10,
        hdrFormat: HDRFormat = .hlg,
        rotation: Int = 0,
        audioCodec: String = "aac",
        sampleRate: Int = 48_000,
        channels: Int = 2,
        audioCount: Int = 1,
        durationSec: Double = 10.0
    ) -> MediaInfo {
        let video = VideoStreamInfo(
            index: 0,
            codecName: codec,
            width: width,
            height: height,
            pixelFormat: pixFmt,
            bitDepth: bitDepth,
            rFrameRate: Rational(numerator: 60, denominator: 1),
            avgFrameRate: Rational(numerator: 60, denominator: 1),
            timeBase: Rational(numerator: 1, denominator: 90_000),
            hdrFormat: hdrFormat,
            rotationDegrees: rotation
        )
        let audios = (0..<audioCount).map { i in
            AudioStreamInfo(index: i + 1, codecName: audioCodec, sampleRate: sampleRate, channels: channels)
        }
        return MediaInfo(
            url: url,
            formatName: "mp4",
            fileSize: 5_000_000,
            duration: t(durationSec),
            videoStreams: [video],
            audioStreams: audios
        )
    }

    private func makePlan(sourceInfo: MediaInfo) -> ExportPlan {
        let session = EditSession(sourceURL: sourceURL, duration: sourceInfo.duration)
        return ExportPlanner.makePlan(
            session: session,
            mediaInfo: sourceInfo,
            keyframeIndex: KeyframeIndex(points: [AccessPoint(pts: .zero)], timeBase: Rational(numerator: 1, denominator: 90_000)),
            outputURL: outputURL,
            ffmpegAvailable: true
        )
    }

    @Test
    func passesWhenSourceAndOutputMatch() {
        let src = makeInfo(url: sourceURL, rotation: 90)
        let out = makeInfo(url: outputURL, rotation: 90)
        let plan = makePlan(sourceInfo: src)

        let report = ExportVerifier.compare(source: src, output: out, plan: plan, fileSize: 4_500_000)
        #expect(report.isValid)
        #expect(report.fatalIssues.isEmpty)
    }

    @Test
    func rejectsMergeWithIncorrectTimingDespiteMatchingStreams() {
        let source = makeInfo(url: sourceURL, durationSec: 4)
        let clips = [MergeClip(url: sourceURL, mediaInfo: source), MergeClip(url: sourceURL, mediaInfo: source)]
        let plan = MergePlanner.makePlan(clips: clips, outputURL: outputURL, ffmpegAvailable: true)
        let slowerOutput = makeInfo(url: outputURL, durationSec: 9)

        let report = ExportVerifier.compareMerge(reference: source, output: slowerOutput, plan: plan, fileSize: 1_000)
        #expect(plan.canMerge)
        #expect(report.fatalIssues.contains { $0.field == "Merged duration" })
    }

    @Test
    func catchesCodecResolutionHDRDowngradeAudioMismatchAndTruncation() {
        let src = makeInfo(url: sourceURL)
        let plan = makePlan(sourceInfo: src)

        let badCodec = makeInfo(url: outputURL, codec: "h264")
        let codecReport = ExportVerifier.compare(source: src, output: badCodec, plan: plan, fileSize: 1_000)
        #expect(!codecReport.isValid)
        #expect(codecReport.fatalIssues.contains { $0.field == "Video codec" })

        let badRes = makeInfo(url: outputURL, width: 1920, height: 1080)
        let resReport = ExportVerifier.compare(source: src, output: badRes, plan: plan, fileSize: 1_000)
        #expect(!resReport.isValid)
        #expect(resReport.fatalIssues.contains { $0.field == "Resolution" })

        let downgradedHDR = makeInfo(url: outputURL, pixFmt: "yuv420p", bitDepth: 8, hdrFormat: .sdr)
        let hdrReport = ExportVerifier.compare(source: src, output: downgradedHDR, plan: plan, fileSize: 1_000)
        #expect(!hdrReport.isValid)
        #expect(hdrReport.fatalIssues.contains { $0.field == "HDR format" })
        #expect(hdrReport.fatalIssues.contains { $0.field == "Bit depth" })

        let badAudio = makeInfo(url: outputURL, sampleRate: 44_100, channels: 1)
        let audioReport = ExportVerifier.compare(source: src, output: badAudio, plan: plan, fileSize: 1_000)
        #expect(!audioReport.isValid)
        #expect(audioReport.fatalIssues.contains { $0.field.contains("sample rate") })
        #expect(audioReport.fatalIssues.contains { $0.field.contains("channels") })

        let truncated = makeInfo(url: outputURL, durationSec: 2.0)
        let durReport = ExportVerifier.compare(source: src, output: truncated, plan: plan, fileSize: 1_000)
        #expect(!durReport.isValid)
        #expect(durReport.fatalIssues.contains { $0.field == "Duration" })

        let emptySizeReport = ExportVerifier.compare(source: src, output: makeInfo(url: outputURL), plan: plan, fileSize: 0)
        #expect(!emptySizeReport.isValid)
        #expect(emptySizeReport.fatalIssues.contains { $0.field == "File size" })
    }
}
