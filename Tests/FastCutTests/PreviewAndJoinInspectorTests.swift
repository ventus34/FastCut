import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite
struct PreviewAndJoinInspectorTests {
    private let sourceURL = URL(fileURLWithPath: "/tmp/preview-demo.mp4")

    private func t(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 1000)
    }

    private func makeMediaInfo() -> MediaInfo {
        let video = VideoStreamInfo(
            index: 0,
            codecName: "h264",
            width: 1920,
            height: 1080,
            pixelFormat: "yuv420p",
            bitDepth: 8,
            rFrameRate: Rational(numerator: 30, denominator: 1),
            avgFrameRate: Rational(numerator: 30, denominator: 1),
            timeBase: Rational(numerator: 1, denominator: 1000)
        )
        let audio = AudioStreamInfo(index: 1, codecName: "aac", sampleRate: 48_000, channels: 2)
        return MediaInfo(
            url: sourceURL,
            formatName: "mp4",
            duration: t(12),
            videoStreams: [video],
            audioStreams: [audio]
        )
    }

    @Test
    func previewProgramHandlesOriginalEditedCABAndExportModes() {
        var session = EditSession(sourceURL: sourceURL, duration: t(12))
        let s1 = session.split(at: t(4))
        let s2 = session.split(at: t(8))
        #expect(s1 && s2)
        let segA = session.segments[0]
        let segB = session.segments[1]
        let segC = session.segments[2]
        _ = session.setSegmentLabel("A", for: segA.id)
        _ = session.setSegmentLabel("B", for: segB.id)
        _ = session.setSegmentLabel("C", for: segC.id)
        session.reorderSegments(ids: [segC.id, segA.id, segB.id])

        // 1. Original mode: plays full 0..12s
        let orig = PreviewPlaybackProgram.build(mode: .original, session: session, plan: nil)
        #expect(orig.items.count == 1)
        #expect(CMTimeRangeEqual(orig.items[0].sourceRange, session.sourceRange))

        // 2. Edited mode: C [8,12), A [0,4), B [4,8)
        let edited = PreviewPlaybackProgram.build(mode: .edited, session: session, plan: nil)
        #expect(edited.items.count == 3)
        #expect(edited.items.map(\.label) == ["C", "A", "B"])
        let startInfo = edited.startTarget(from: t(0), preferredIndex: 0)
        #expect(startInfo?.time == t(0) && startInfo?.itemIndex == 1)
        #expect(edited.advanceTarget(at: t(11.99), activeIndex: 0) == .seekTo(t(0), itemIndex: 1))
        #expect(edited.advanceTarget(at: t(3.99), activeIndex: 1) == .seekTo(t(4), itemIndex: 2))
        #expect(edited.advanceTarget(at: t(7.99), activeIndex: 2) == .pauseAtEnd(t(8)))

        // Pressing Play at the end of an A -> C -> B reordered program restarts at A (index 0) instead of skipping to C
        var acbSession = EditSession(sourceURL: sourceURL, duration: t(12))
        #expect(acbSession.split(at: t(4)) && acbSession.split(at: t(8)))
        let aID = acbSession.segments[0].id
        let bID = acbSession.segments[1].id
        let cID = acbSession.segments[2].id
        acbSession.reorderSegments(ids: [aID, cID, bID])
        let acbProgram = PreviewPlaybackProgram.build(mode: .edited, session: acbSession, plan: nil)
        let restartTarget = acbProgram.startTarget(from: t(8), preferredIndex: 2)
        #expect(restartTarget?.itemIndex == 0 && restartTarget?.time == t(0))

        // 3. Export Preview for Separate Segments inspects one selected file at a time (never joined)
        let keyframes = KeyframeIndex(
            points: [0.0, 4.0, 8.0].map { AccessPoint(pts: t($0)) },
            timeBase: Rational(numerator: 1, denominator: 1000)
        )
        let sepPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: keyframes,
            outputURL: URL(fileURLWithPath: "/tmp/out_parts/part.mp4"),
            ffmpegAvailable: true,
            operation: .separateSegments,
            mode: .streamCopy,
            outputContainer: .mkv
        )
        let sepPreview0 = PreviewPlaybackProgram.build(mode: .exportPreview, session: session, plan: sepPlan, selectedFileIndex: 0)
        #expect(sepPreview0.isSeparateFiles)
        #expect(sepPreview0.totalFileCount == 3)
        #expect(sepPreview0.items.count == 1)
        #expect(sepPreview0.items[0].sourceRange.start == t(8))
        #expect(sepPreview0.containerExtension == "mkv")

        let sepPreview1 = PreviewPlaybackProgram.build(mode: .exportPreview, session: session, plan: sepPlan, selectedFileIndex: 1)
        #expect(sepPreview1.items[0].sourceRange.start == t(0))
        #expect(sepPreview1.advanceTarget(at: t(3.99), activeIndex: 0) == .pauseAtEnd(t(4)))

        // 4. Export Preview for Remux covers full source
        let remuxPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: keyframes,
            outputURL: URL(fileURLWithPath: "/tmp/remux.mov"),
            ffmpegAvailable: true,
            operation: .remuxOnly,
            outputContainer: .mov
        )
        let remuxPreview = PreviewPlaybackProgram.build(mode: .exportPreview, session: session, plan: remuxPlan)
        #expect(!remuxPreview.isSeparateFiles)
        #expect(remuxPreview.operation == .remuxOnly)
        #expect(remuxPreview.items.count == 1)
        #expect(remuxPreview.totalDuration == t(12))
    }

    @Test
    func joinInspectorPlannerCoversCABCollapsedGapsOpenGOPAndSeparateSegments() {
        // 1. C-A-B custom order
        var cabSession = EditSession(sourceURL: sourceURL, duration: t(12))
        let cs1 = cabSession.split(at: t(4))
        let cs2 = cabSession.split(at: t(8))
        #expect(cs1 && cs2)
        let segA = cabSession.segments[0]
        let segB = cabSession.segments[1]
        let segC = cabSession.segments[2]
        cabSession.reorderSegments(ids: [segC.id, segA.id, segB.id])

        let points = [
            AccessPoint(pts: t(0), safety: .verifiedClosedGOP),
            AccessPoint(pts: t(4), safety: .openGOPWithLeadingFrames, openGOPEndBoundary: t(4)),
            AccessPoint(pts: t(8), safety: .verifiedClosedGOP)
        ]
        let kf = KeyframeIndex(points: points, timeBase: Rational(numerator: 1, denominator: 1000))
        let cabPlan = ExportPlanner.makePlan(
            session: cabSession,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: kf,
            outputURL: URL(fileURLWithPath: "/tmp/cab.mp4"),
            ffmpegAvailable: true
        )
        let cabJoins = JoinInspectorPlanner.joins(session: cabSession, plan: cabPlan, keyframeIndex: kf, mode: .exportPreview)
        #expect(cabJoins.count == 2)
        #expect(cabJoins[0].isReordered) // C [8,12) -> A [0,4)
        #expect(cabJoins[0].outputJoinTime == t(4))
        #expect(!cabJoins[1].isReordered) // A [0,4) -> B [4,8)
        #expect(cabJoins[1].isOpenGOPBoundary)
        #expect(cabJoins[1].outputJoinTime == t(8))

        let loopWin = cabJoins[0].loopWindow(padSeconds: 2.0, sourceRange: cabSession.sourceRange)
        #expect(loopWin.leftRange == CMTimeRange(start: t(10), end: t(12)))
        #expect(loopWin.rightRange == CMTimeRange(start: t(0), end: t(2)))
        #expect(!loopWin.isContinuous)

        // 2. Collapsed short gap [4.5, 5.5) across keyframes [0, 4, 8] -> surfaced in JoinInspectorPlanner!
        var gapSession = EditSession(sourceURL: sourceURL, duration: t(10))
        let didRemoveGap = gapSession.removeRange(CMTimeRange(start: t(4.5), end: t(5.5)))
        #expect(didRemoveGap)
        let gapKF = KeyframeIndex(points: [0.0, 4.0, 8.0].map { AccessPoint(pts: t($0)) }, timeBase: Rational(numerator: 1, denominator: 1000))
        let gapPlan = ExportPlanner.makePlan(
            session: gapSession,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: gapKF,
            outputURL: URL(fileURLWithPath: "/tmp/gap.mp4"),
            ffmpegAvailable: true
        )
        let gapJoins = JoinInspectorPlanner.joins(session: gapSession, plan: gapPlan, keyframeIndex: gapKF, mode: .exportPreview)
        #expect(gapJoins.count == 1)
        #expect(gapJoins[0].gapCollapsed)
        #expect(gapJoins[0].hasRestoredMaterial)
        #expect(abs(gapJoins[0].totalRestoredDuration.seconds - 1.0) < 0.01)

        // 3. Separate segments yields no joins
        let sepPlan = ExportPlanner.makePlan(
            session: cabSession,
            mediaInfo: makeMediaInfo(),
            keyframeIndex: kf,
            outputURL: URL(fileURLWithPath: "/tmp/parts/part.mp4"),
            ffmpegAvailable: true,
            operation: .separateSegments
        )
        let sepJoins = JoinInspectorPlanner.joins(session: cabSession, plan: sepPlan, keyframeIndex: kf, mode: .exportPreview)
        #expect(sepJoins.isEmpty)
    }
}
