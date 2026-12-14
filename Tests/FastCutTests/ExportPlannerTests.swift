import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite
struct ExportPlannerTests {
    private let sourceURL = URL(fileURLWithPath: "/tmp/source clip.mp4")
    private let outputURL = URL(fileURLWithPath: "/tmp/source clip_cut.mp4")

    private func t(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 1000)
    }

    private func makeMediaInfo(
        url: URL? = nil,
        codec: String = "h264",
        bitDepth: Int = 8,
        hdrFormat: HDRFormat = .sdr,
        hasBFrames: Bool = false,
        audioCodec: String = "aac",
        audioCount: Int = 1,
        auxStreams: [AuxiliaryStreamInfo] = [],
        fileSize: Int64? = 10_000_000
    ) -> MediaInfo {
        let video = VideoStreamInfo(
            index: 0,
            codecName: codec,
            width: 1920,
            height: 1080,
            pixelFormat: bitDepth > 8 ? "yuv420p10le" : "yuv420p",
            bitDepth: bitDepth,
            rFrameRate: Rational(numerator: 30, denominator: 1),
            avgFrameRate: Rational(numerator: 30, denominator: 1),
            timeBase: Rational(numerator: 1, denominator: 1000),
            hdrFormat: hdrFormat,
            hasBFrames: hasBFrames
        )
        let audios = (0..<audioCount).map { idx in
            AudioStreamInfo(index: idx + 1, codecName: audioCodec, sampleRate: 48_000, channels: 2, bitRate: 128_000)
        }
        return MediaInfo(
            url: url ?? sourceURL,
            formatName: "mov,mp4,m4a,3gp,3g2,mj2",
            fileSize: fileSize,
            duration: t(10),
            videoStreams: [video],
            audioStreams: audios,
            auxiliaryStreams: auxStreams
        )
    }

    private func makeKeyframes(at seconds: [Double]) -> KeyframeIndex {
        let points = seconds.map { AccessPoint(pts: t($0)) }
        return KeyframeIndex(points: points, timeBase: Rational(numerator: 1, denominator: 1000))
    }

    @Test
    func exactKeyframeAlignedCutsReportZeroShifts() {
        var session = EditSession(sourceURL: sourceURL, duration: t(10))
        session.removeRange(CMTimeRange(start: t(4), end: t(6)))

        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: makeKeyframes(at: [0, 2, 4, 6, 8]),
            outputURL: outputURL,
            ffmpegAvailable: true
        )

        #expect(plan.canExport)
        #expect(plan.plannedSegments.count == 2)
        #expect(!plan.hasBoundaryShifts)
        #expect(plan.requiresConcatenation)
        #expect(plan.estimatedOutputBytes == 8_000_000)
    }

    @Test
    func unalignedCutsSnapAndReportExplicitDeltasAndWarning() {
        var session = EditSession(sourceURL: sourceURL, duration: t(10))
        session.removeRange(CMTimeRange(start: t(0), end: t(2.5)))
        session.removeRange(CMTimeRange(start: t(7.3), end: t(10)))

        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: makeKeyframes(at: [0, 2, 4, 6, 8]),
            outputURL: outputURL,
            ffmpegAvailable: true
        )

        #expect(plan.canExport)
        #expect(plan.plannedSegments.count == 1)
        let seg = plan.plannedSegments[0]
        #expect(CMTimeCompare(seg.actualRange.start, t(2)) == 0)
        #expect(CMTimeCompare(seg.actualRange.end, t(8)) == 0)
        #expect(plan.hasBoundaryShifts)
        #expect(plan.warnings.contains { $0.code == "keyframe_snap" })
    }

    @Test
    func shortGapWithinSingleGOPMergesSegmentsWithWarning() {
        var session = EditSession(sourceURL: sourceURL, duration: t(10))
        session.removeRange(CMTimeRange(start: t(4.5), end: t(5.5)))
        let outroID = session.segments[1].id
        let labeled = session.setSegmentLabel("Outro", for: outroID)
        #expect(labeled)

        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: makeKeyframes(at: [0, 4, 8]),
            outputURL: outputURL,
            ffmpegAvailable: true
        )

        #expect(plan.canExport)
        #expect(plan.plannedSegments.count == 1)
        #expect(plan.segmentLabels == ["Outro"])
        #expect(plan.warnings.contains { $0.code == "gop_merge" })
    }

    @Test
    func refusesBlockingConditionsWithoutReencoding() {
        var session = EditSession(sourceURL: sourceURL, duration: t(10))

        let missingFFmpeg = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: makeKeyframes(at: [0, 2, 4]),
            outputURL: outputURL,
            ffmpegAvailable: false
        )
        #expect(!missingFFmpeg.canExport)
        #expect(missingFFmpeg.blockingIssues.contains(.missingFFmpeg))

        let samePath = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: makeKeyframes(at: [0, 2, 4]),
            outputURL: sourceURL,
            ffmpegAvailable: true
        )
        #expect(!samePath.canExport)
        #expect(samePath.blockingIssues.contains(.outputMatchesSource))

        // Unsupported container (.avi)
        let aviURL = URL(fileURLWithPath: "/tmp/out.avi")
        let aviPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: makeKeyframes(at: [0, 2, 4]),
            outputURL: aviURL,
            ffmpegAvailable: true,
            outputContainer: nil
        )
        #expect(!aviPlan.canExport)
        #expect(aviPlan.blockingIssues.contains(.unsupportedContainer("avi")))

        // Verify incompatible codec -> MP4 (VP9 -> MP4)
        let vp9ToMP4 = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(codec: "vp9"),
            keyframeIndex: makeKeyframes(at: [0, 2, 4]),
            outputURL: outputURL,
            ffmpegAvailable: true,
            outputContainer: .mp4
        )
        #expect(!vp9ToMP4.canExport)
        #expect(vp9ToMP4.blockingIssues.contains(.incompatibleStreamForContainer(streamType: "video", codec: "VP9", container: "MP4")))
        _ = aviPlan

        session.removeRange(CMTimeRange(start: t(2), end: t(4)))
        let noIndex = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: nil,
            outputURL: outputURL,
            ffmpegAvailable: true
        )
        #expect(!noIndex.canExport)
        #expect(noIndex.blockingIssues.contains(.missingKeyframeIndex))

        session.removeRange(CMTimeRange(start: t(0), end: t(10)))
        let empty = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: makeKeyframes(at: [0, 2, 4]),
            outputURL: outputURL,
            ffmpegAvailable: true
        )
        #expect(!empty.canExport)
        #expect(empty.blockingIssues.contains(.noKeptSegments))
    }

    @Test
    func streamDecisionsPreserveMultiAudioSelectionAndWarnOnAuxiliary() {
        var session = EditSession(sourceURL: sourceURL, duration: t(10))
        let aux = AuxiliaryStreamInfo(index: 3, codecType: "data", codecName: "tmcd")
        let info = makeMediaInfo(audioCount: 2, auxStreams: [aux])

        // All audio selected by default
        let planAll = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: makeKeyframes(at: [0]),
            outputURL: outputURL,
            ffmpegAvailable: true
        )
        #expect(planAll.canExport)
        #expect(planAll.includedStreamIndices == [0, 1, 2])
        #expect(planAll.warnings.contains { $0.code == "omitted_auxiliary_streams" })

        // Deselect track 1 -> only video 0 and audio 2
        session.selectedAudioStreamIndices = [2]
        let planSubset = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: makeKeyframes(at: [0]),
            outputURL: outputURL,
            ffmpegAvailable: true
        )
        #expect(planSubset.canExport)
        #expect(planSubset.includedStreamIndices == [0, 2])
    }

    @Test
    func separateSegmentsAndAudioExtractionPlanning() {
        var session = EditSession(sourceURL: sourceURL, duration: t(10))
        session.removeRange(CMTimeRange(start: t(4), end: t(6)))
        let info = makeMediaInfo(audioCodec: "aac", audioCount: 2)

        let folderURL = URL(fileURLWithPath: "/tmp/out_segments", isDirectory: true)
        let sepPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: makeKeyframes(at: [0, 2, 4, 6, 8]),
            outputURL: folderURL,
            ffmpegAvailable: true,
            operation: .separateSegments,
            outputContainer: .mp4
        )
        #expect(sepPlan.canExport)
        #expect(sepPlan.outputFileURLs.count == 2)
        #expect(sepPlan.outputFileURLs[0].lastPathComponent == "source clip_part01.mp4")
        #expect(sepPlan.outputFileURLs[1].lastPathComponent == "source clip_part02.mp4")
        #expect(!sepPlan.requiresConcatenation)

        let audioPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: nil,
            outputURL: URL(fileURLWithPath: "/tmp/out.m4a"),
            ffmpegAvailable: true,
            operation: .extractAudio
        )
        #expect(audioPlan.canExport)
        #expect(audioPlan.containerExtension == "m4a")
        #expect(audioPlan.includedStreamIndices == [1, 2])

        // Deselecting all audio blocks audio extraction
        session.selectedAudioStreamIndices = []
        let emptyAudioPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: nil,
            outputURL: URL(fileURLWithPath: "/tmp/out.m4a"),
            ffmpegAvailable: true,
            operation: .extractAudio
        )
        #expect(!emptyAudioPlan.canExport)
        #expect(emptyAudioPlan.blockingIssues.contains(.noAudioStreamsSelected))
    }

    @Test
    func smartCutExperimentalSummaryAndHDRSafetyGate() {
        var session = EditSession(sourceURL: sourceURL, duration: t(10))
        session.removeRange(CMTimeRange(start: t(0), end: t(1.5)))
        session.removeRange(CMTimeRange(start: t(8.5), end: t(10)))
        // Kept [1.5, 8.5), keyframes every 2s -> [1.5, 2) + [8, 8.5) boundary re-encode (1s), [2, 8) stream copy (6s)

        let smartPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: makeKeyframes(at: [0, 2, 4, 6, 8]),
            outputURL: outputURL,
            ffmpegAvailable: true,
            operation: .singleFile,
            mode: .smartCutExperimental,
            outputContainer: .mp4
        )
        #expect(smartPlan.canExport)
        #expect(smartPlan.smartCutSummary != nil)
        #expect(abs((smartPlan.smartCutSummary?.streamCopiedDuration.seconds ?? 0) - 6.0) < 0.01)
        #expect(abs((smartPlan.smartCutSummary?.reencodedBoundaryDuration.seconds ?? 0) - 1.0) < 0.01)

        // HDR / 10-bit must be refused in Smart Cut
        let hdrBlocked = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(codec: "hevc", bitDepth: 10, hdrFormat: .hlg),
            keyframeIndex: makeKeyframes(at: [0, 2, 4, 6, 8]),
            outputURL: outputURL,
            ffmpegAvailable: true,
            operation: .singleFile,
            mode: .smartCutExperimental,
            outputContainer: .mp4
        )
        #expect(!hdrBlocked.canExport)
    }

    @Test
    func commandBuildersAlwaysUseStreamCopyAndHandleUnicodeAndSpaces() {
        let unicodeSrc = URL(fileURLWithPath: "/tmp/Nagrania z '26/środek test.mp4")
        let unicodeOut = URL(fileURLWithPath: "/tmp/Nagrania z '26/środek test_cut.mp4")
        let seg = PlannedSegment(
            index: 0,
            requestedRange: CMTimeRange(start: t(1), end: t(5)),
            actualRange: CMTimeRange(start: t(1), end: t(5))
        )

        let args = StreamCopyExporter.singleSegmentArguments(
            sourceURL: unicodeSrc,
            outputURL: unicodeOut,
            segment: seg,
            sourceRange: CMTimeRange(start: t(0), end: t(10)),
            streamIndices: [0, 1],
            containerExtension: "mp4"
        )

        #expect(args.contains("-c"))
        if let idx = args.firstIndex(of: "-c") {
            #expect(args[idx + 1] == "copy")
        }
        #expect(!args.contains("libx264"))
        #expect(!args.contains("libx265"))
        #expect(args.contains(unicodeSrc.path))
        #expect(args.contains(unicodeOut.path))
        #expect(args.contains("+faststart"))

        let mkvArgs = StreamCopyExporter.singleSegmentArguments(
            sourceURL: unicodeSrc,
            outputURL: URL(fileURLWithPath: "/tmp/out.mkv"),
            segment: seg,
            sourceRange: CMTimeRange(start: t(0), end: t(10)),
            streamIndices: [0, 1],
            containerExtension: "mkv"
        )
        #expect(!mkvArgs.contains("+faststart"))
    }

    @Test
    func preservesTouchingSplitsInSeparateSegmentsAndCustomOrderAndLabels() {
        var session = EditSession(sourceURL: sourceURL, duration: t(10))
        let didSplit = session.split(at: t(4))
        #expect(didSplit)
        let seg0 = session.segments[0].id
        let seg1 = session.segments[1].id
        let l0 = session.setSegmentLabel("Intro", for: seg0)
        let l1 = session.setSegmentLabel("Outro", for: seg1)
        #expect(l0)
        #expect(l1)

        let folderURL = URL(fileURLWithPath: "/tmp/split_out", isDirectory: true)
        let splitPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: makeKeyframes(at: [0, 2, 4, 6, 8]),
            outputURL: folderURL,
            ffmpegAvailable: true,
            operation: .separateSegments,
            outputContainer: .mp4,
            segmentFilenameTemplate: "{name}_{index}_{label}"
        )
        #expect(splitPlan.canExport)
        #expect(splitPlan.plannedSegments.count == 2)
        #expect(splitPlan.outputFileURLs.map(\.lastPathComponent) == [
            "source clip_01_Intro.mp4",
            "source clip_02_Outro.mp4"
        ])

        // Reorder segments and verify single-file keeps custom order
        let moved = session.moveSegmentOrder(id: seg1, by: -1)
        #expect(moved)
        let reorderedPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: makeKeyframes(at: [0, 2, 4, 6, 8]),
            outputURL: outputURL,
            ffmpegAvailable: true,
            operation: .singleFile,
            outputContainer: .mp4
        )
        #expect(reorderedPlan.canExport)
        #expect(reorderedPlan.usesCustomOrder)
        #expect(reorderedPlan.plannedSegments.count == 2)
        #expect(reorderedPlan.segmentLabels == ["Outro", "Intro"])
        #expect(reorderedPlan.plannedSegments[0].actualRange.start == t(4))
        #expect(reorderedPlan.plannedSegments[1].actualRange.start == t(0))
    }

    @Test
    func plansRotationStripMetadataAndExternalTracksValidation() {
        var session = EditSession(sourceURL: sourceURL, duration: t(10))
        session.rotateClockwise()
        session.stripMetadata = true
        session.externalSubtitleURL = URL(fileURLWithPath: "/tmp/bad.txt")

        let badSubPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: makeKeyframes(at: [0]),
            outputURL: outputURL,
            ffmpegAvailable: true
        )
        #expect(!badSubPlan.canExport)
        #expect(badSubPlan.blockingIssues.contains {
            if case .externalTrackUnsupported = $0 { return true }
            return false
        })

        session.externalSubtitleURL = URL(fileURLWithPath: "/tmp/captions.srt")
        session.externalAudioURL = URL(fileURLWithPath: "/tmp/music.flac")
        session.replaceSourceAudioWithExternal = true
        let extAudioInfo = MediaInfo(
            url: session.externalAudioURL!,
            formatName: "flac",
            duration: t(10),
            videoStreams: [],
            audioStreams: [AudioStreamInfo(index: 0, codecName: "flac", sampleRate: 48_000, channels: 2)]
        )
        // FLAC is incompatible with MP4
        let badAudioPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: makeKeyframes(at: [0]),
            outputURL: outputURL,
            ffmpegAvailable: true,
            outputContainer: .mp4,
            externalAudioInfo: extAudioInfo
        )
        #expect(!badAudioPlan.canExport)
        #expect(badAudioPlan.blockingIssues.contains(
            .incompatibleStreamForContainer(streamType: "external audio", codec: "FLAC", container: "MP4")
        ))

        // MKV accepts FLAC + SRT + rotation warning + strip metadata warning
        let mkvPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: makeKeyframes(at: [0]),
            outputURL: URL(fileURLWithPath: "/tmp/out.mkv"),
            ffmpegAvailable: true,
            outputContainer: .mkv,
            externalAudioInfo: extAudioInfo
        )
        #expect(mkvPlan.canExport)
        #expect(mkvPlan.rotationDegreesOverride == -90)
        #expect(mkvPlan.stripMetadata)
        #expect(mkvPlan.warnings.contains { $0.code == "strip_metadata" })
        #expect(mkvPlan.warnings.contains { $0.code == "external_subtitle_mux" })
    }

    @Test
    func emitsOpenGOPWarningWhenCutSnapsToOpenGOPAccessPoint() {
        var session = EditSession(sourceURL: sourceURL, duration: t(10))
        session.removeRange(CMTimeRange(start: t(0), end: t(4.2)))

        let points = [
            AccessPoint(pts: t(0), safety: .verifiedClosedGOP),
            AccessPoint(pts: t(4), safety: .openGOPWithLeadingFrames),
            AccessPoint(pts: t(8), safety: .verifiedClosedGOP)
        ]
        let index = KeyframeIndex(points: points, timeBase: Rational(numerator: 1, denominator: 1000))

        let plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(codec: "hevc"),
            keyframeIndex: index,
            outputURL: outputURL,
            ffmpegAvailable: true
        )

        #expect(plan.canExport)
        #expect(plan.warnings.contains { $0.code == "open_gop_cut" })
    }

    @Test
    func detectsCollapsedGapAndDistinguishesFromTouchingSplitWithoutRemovedMaterial() {
        let keyframes = makeKeyframes(at: [0, 4, 8])

        // 1. Remove [4.5, 5.5) on 10s video -> both [0, 4.5) and [5.5, 10) snap across [4, 8) and collapse gap
        var removedGapSession = EditSession(sourceURL: sourceURL, duration: t(10))
        let didRemoveGap = removedGapSession.removeRange(CMTimeRange(start: t(4.5), end: t(5.5)))
        #expect(didRemoveGap)
        let collapsedPlan = ExportPlanner.makePlan(
            session: removedGapSession,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: keyframes,
            outputURL: outputURL,
            ffmpegAvailable: true
        )
        #expect(collapsedPlan.canExport)
        #expect(collapsedPlan.warnings.contains { $0.code == "gop_merge" })
        #expect(collapsedPlan.impact.hasCollapsedGaps)
        #expect(collapsedPlan.impact.restoresRemovedMaterial)
        #expect(abs(collapsedPlan.impact.totalRestoredDuration.seconds - 1.0) < 0.01)
        #expect(!collapsedPlan.impact.boundaryShifts.isEmpty)
        #expect(collapsedPlan.impact.requiresQuickExportConfirmation)

        // 2. Plain split at 4.5s (no removed material) in singleFile -> coalesces cleanly with NO warning
        var plainSplitSession = EditSession(sourceURL: sourceURL, duration: t(10))
        let didSplitPlain = plainSplitSession.split(at: t(4.5))
        #expect(didSplitPlain)
        let splitSinglePlan = ExportPlanner.makePlan(
            session: plainSplitSession,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: keyframes,
            outputURL: outputURL,
            ffmpegAvailable: true,
            operation: .singleFile
        )
        #expect(splitSinglePlan.canExport)
        #expect(!splitSinglePlan.warnings.contains { $0.code == "gop_merge" })
        #expect(!splitSinglePlan.impact.hasCollapsedGaps)
        #expect(!splitSinglePlan.impact.restoresRemovedMaterial)
        #expect(!splitSinglePlan.impact.requiresQuickExportConfirmation)

        // 3. Separate segments for plain split at 4.5s -> files overlap across [4, 8) -> warns on boundary shifts
        let splitSeparatePlan = ExportPlanner.makePlan(
            session: plainSplitSession,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: keyframes,
            outputURL: URL(fileURLWithPath: "/tmp/split_parts", isDirectory: true),
            ffmpegAvailable: true,
            operation: .separateSegments
        )
        #expect(splitSeparatePlan.canExport)
        #expect(splitSeparatePlan.plannedSegments.count == 2)
        #expect(splitSeparatePlan.impact.hasSignificantBoundaryShifts)
        #expect(splitSeparatePlan.impact.requiresQuickExportConfirmation)
    }
}
