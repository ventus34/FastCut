import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite
struct EditSessionTests {
    private let sampleURL = URL(fileURLWithPath: "/tmp/sample.mp4")

    private func t(_ seconds: Double, timescale: Int32 = 600) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: timescale)
    }

    @Test
    func initialSessionCoversFullRange() {
        let session = EditSession(sourceURL: sampleURL, duration: t(120))
        #expect(session.segments.count == 1)
        #expect(CMTimeCompare(session.segments[0].start, .zero) == 0)
        #expect(CMTimeCompare(session.segments[0].end, t(120)) == 0)
        #expect(CMTimeCompare(session.keptDuration, t(120)) == 0)
        #expect(CMTimeCompare(session.removedDuration, .zero) == 0)
        #expect(session.removedRanges.isEmpty)
        #expect(!session.hasEdits)
    }

    @Test
    func probeDurationChangeKeepsEarlyEditsAndUndoInsideTheNewSource() {
        var session = EditSession(sourceURL: sampleURL, duration: t(8))
        var history = EditHistory()
        history.record(previousSession: session, actionDescription: "Remove beginning")
        let removed = session.removeRange(CMTimeRange(start: .zero, end: t(2)))
        #expect(removed)

        session = session.withSourceDuration(t(7))
        #expect(session.duration == t(7))
        #expect(session.segments.first?.start == t(2))
        #expect(session.keptDuration == t(5))

        let undo = history.undo(currentSession: &session)
        #expect(undo == "Remove beginning")
        #expect(session.keptDuration == t(7))
        let redo = history.redo(currentSession: &session)
        #expect(redo == "Remove beginning")
        #expect(session.keptDuration == t(5))
    }

    @Test
    func relinkAndDurationRefreshPreserveSessionEditsAndSegmentIdentity() {
        var session = EditSession(sourceURL: sampleURL, duration: t(8))
        let id = session.segments[0].id
        let labeled = session.setSegmentLabel("Intro", for: id)
        #expect(labeled)
        session.markA = t(1)
        session.markB = t(3)
        session.selectedAudioStreamIndices = [2, 4]
        session.includeCompatibleSubtitles = false
        session.rotationDeltaDegrees = 90
        session.stripMetadata = true
        session.externalAudioURL = URL(fileURLWithPath: "/tmp/audio.wav")
        session.replaceSourceAudioWithExternal = true
        session.externalSubtitleURL = URL(fileURLWithPath: "/tmp/subs.srt")

        let relinked = session.rebindingSourceURL(to: URL(fileURLWithPath: "/tmp/relocated.mp4"))
        #expect(relinked.sourceURL != sampleURL)
        #expect(relinked.rebindingSourceURL(to: sampleURL) == session)

        let updated = relinked.withSourceDuration(t(7))
        #expect(updated.segments.first?.id == id)
        #expect(updated.segments.first?.label == "Intro")
        #expect(updated.sourceRange.duration == t(7))
        #expect(updated.externalAudioURL == relinked.externalAudioURL)
        #expect(updated.rotationDeltaDegrees == 90)
    }

    @Test
    func supportsNonZeroStartTime() {
        let session = EditSession(sourceURL: sampleURL, duration: t(50), startTime: t(10))
        #expect(CMTimeCompare(session.sourceRange.start, t(10)) == 0)
        #expect(CMTimeCompare(session.sourceRange.end, t(60)) == 0)
        #expect(CMTimeCompare(session.segments[0].start, t(10)) == 0)
        #expect(CMTimeCompare(session.segments[0].end, t(60)) == 0)
    }

    @Test
    func removeMiddleSectionsMatchesPlanDiagram() {
        var session = EditSession(sourceURL: sampleURL, duration: t(120))

        let c1 = session.removeRange(CMTimeRange(start: t(20), end: t(40)))
        let c2 = session.removeRange(CMTimeRange(start: t(90), end: t(100)))
        #expect(c1)
        #expect(c2)

        #expect(session.segments.count == 3)
        #expect(CMTimeRangeEqual(session.segments[0].sourceRange, CMTimeRange(start: t(0), end: t(20))))
        #expect(CMTimeRangeEqual(session.segments[1].sourceRange, CMTimeRange(start: t(40), end: t(90))))
        #expect(CMTimeRangeEqual(session.segments[2].sourceRange, CMTimeRange(start: t(100), end: t(120))))

        #expect(CMTimeCompare(session.keptDuration, t(90)) == 0)
        #expect(CMTimeCompare(session.removedDuration, t(30)) == 0)
        #expect(session.removedRanges.count == 2)
        #expect(session.hasEdits)
    }

    @Test
    func removeStartEndAndFullRemoval() {
        var session = EditSession(sourceURL: sampleURL, duration: t(60))
        let c1 = session.removeRange(CMTimeRange(start: t(0), end: t(10)))
        let c2 = session.removeRange(CMTimeRange(start: t(50), end: t(60)))
        #expect(c1)
        #expect(c2)
        #expect(session.segments.count == 1)
        #expect(CMTimeRangeEqual(session.segments[0].sourceRange, CMTimeRange(start: t(10), end: t(50))))

        let c3 = session.removeRange(CMTimeRange(start: t(0), end: t(60)))
        #expect(c3)
        #expect(session.segments.isEmpty)
        #expect(CMTimeCompare(session.keptDuration, .zero) == 0)
    }

    @Test
    func keepOnlyDoesNotRestorePreviouslyRemovedMiddle() {
        var session = EditSession(sourceURL: sampleURL, duration: t(100))
        // Remove [30, 50)
        let removed = session.removeRange(CMTimeRange(start: t(30), end: t(50)))
        // Keep only [20, 70) -> should yield [20, 30) and [50, 70), NOT [20, 70)
        let kept = session.keepOnlyRange(CMTimeRange(start: t(20), end: t(70)))
        #expect(removed)
        #expect(kept)

        #expect(session.segments.count == 2)
        #expect(CMTimeRangeEqual(session.segments[0].sourceRange, CMTimeRange(start: t(20), end: t(30))))
        #expect(CMTimeRangeEqual(session.segments[1].sourceRange, CMTimeRange(start: t(50), end: t(70))))
        #expect(CMTimeCompare(session.keptDuration, t(30)) == 0)
    }

    @Test
    func keepsMultipleSelectionsAndCanRecoverAnEmptyEdit() {
        var session = EditSession(sourceURL: sampleURL, duration: t(100))
        var history = EditHistory()
        session.setMarkA(t(60))
        session.setMarkB(t(70))
        let keptFirst = session.keepSelection()
        #expect(keptFirst)
        #expect(session.keptDuration == t(10))

        session.setMarkA(t(30))
        session.setMarkB(t(20))
        history.record(previousSession: session, actionDescription: "Add segment")
        let addedSecond = session.keepSelection()
        #expect(addedSecond)
        #expect(session.segments.map(\.start) == [t(20), t(60)])
        #expect(session.segments.map(\.end) == [t(30), t(70)])
        #expect(session.markA == nil && session.markB == nil)

        #expect(history.undo(currentSession: &session) == "Add segment")
        #expect(session.segments.map(\.start) == [t(60)])
        #expect(history.redo(currentSession: &session) == "Add segment")
        #expect(session.segments.map(\.start) == [t(20), t(60)])

        let removedAll = session.removeRange(session.sourceRange)
        #expect(removedAll)
        #expect(session.segments.isEmpty)
        session.setMarkA(t(80))
        session.setMarkB(t(90))
        let restored = session.keepSelection()
        #expect(restored)
        #expect(session.segments.map(\.start) == [t(80)])
        #expect(session.segments.map(\.end) == [t(90)])
    }

    @Test
    func markAAndMarkBOrderIndependentSelection() {
        var session = EditSession(sourceURL: sampleURL, duration: t(60))
        session.setMarkA(t(40))
        session.setMarkB(t(15))
        let sel = session.selection
        #expect(sel != nil)
        #expect(CMTimeCompare(sel!.start, t(15)) == 0)
        #expect(CMTimeCompare(sel!.end, t(40)) == 0)

        let removed = session.removeSelection()
        #expect(removed)
        #expect(session.markA == nil)
        #expect(session.markB == nil)
        #expect(session.segments.count == 2)
    }

    @Test
    func normalizeMergesAdjacentAndOverlappingSegmentsAndDropsEmpty() {
        let bounds = CMTimeRange(start: t(0), end: t(100))
        let inputs = [
            VideoSegment(sourceRange: CMTimeRange(start: t(40), end: t(60))),
            VideoSegment(sourceRange: CMTimeRange(start: t(10), end: t(20))),
            VideoSegment(sourceRange: CMTimeRange(start: t(20), end: t(30))),
            VideoSegment(sourceRange: CMTimeRange(start: t(55), end: t(80))),
            VideoSegment(sourceRange: CMTimeRange(start: t(90), end: t(90))),
            VideoSegment(sourceRange: CMTimeRange(start: t(-5), end: t(5)))
        ]
        let normalized = EditSession.normalize(inputs, within: bounds)
        #expect(normalized.count == 3)
        #expect(CMTimeRangeEqual(normalized[0].sourceRange, CMTimeRange(start: t(0), end: t(5))))
        #expect(CMTimeRangeEqual(normalized[1].sourceRange, CMTimeRange(start: t(10), end: t(30))))
        #expect(CMTimeRangeEqual(normalized[2].sourceRange, CMTimeRange(start: t(40), end: t(80))))
    }

    @Test
    func sourceOutputTimeMappingAcrossMultipleSegments() {
        var session = EditSession(sourceURL: sampleURL, duration: t(100))
        session.removeRange(CMTimeRange(start: t(20), end: t(40)))
        session.removeRange(CMTimeRange(start: t(70), end: t(80)))
        // Kept: [0, 20), [40, 70), [80, 100) => output 0..20, 20..50, 50..70

        #expect(session.isKept(t(10)))
        #expect(!session.isKept(t(25)))
        #expect(session.isKept(t(40)))

        #expect(CMTimeCompare(session.outputTime(forSourceTime: t(10))!, t(10)) == 0)
        #expect(session.outputTime(forSourceTime: t(30)) == nil)
        #expect(CMTimeCompare(session.outputTime(forSourceTime: t(55))!, t(35)) == 0)
        #expect(CMTimeCompare(session.outputTime(forSourceTime: t(90))!, t(60)) == 0)

        #expect(CMTimeCompare(session.sourceTime(forOutputTime: t(35))!, t(55)) == 0)
        #expect(CMTimeCompare(session.sourceTime(forOutputTime: t(60))!, t(90)) == 0)
        #expect(CMTimeCompare(session.sourceTime(forOutputTime: t(70))!, t(100)) == 0)
    }

    @Test
    func rationalTimescalePrecisionWithoutDoubleDrift() {
        // 24000/1001 fps exact frame step (1001 ticks at 24000 timescale)
        let frame100 = CMTime(value: 100_100, timescale: 24_000)
        let frame200 = CMTime(value: 200_200, timescale: 24_000)
        let total = CMTime(value: 300_300, timescale: 24_000)

        var session = EditSession(sourceURL: sampleURL, duration: total)
        let changed = session.removeRange(CMTimeRange(start: frame100, end: frame200))
        #expect(changed)

        #expect(session.segments.count == 2)
        #expect(CMTimeCompare(session.segments[0].end, frame100) == 0)
        #expect(CMTimeCompare(session.segments[1].start, frame200) == 0)
        #expect(CMTimeCompare(session.keptDuration, CMTime(value: 200_200, timescale: 24_000)) == 0)
    }

    @Test
    func editHistoryUndoRedoAndDepthLimit() {
        var session = EditSession(sourceURL: sampleURL, duration: t(100))
        var history = EditHistory(maxDepth: 2)

        let prev1 = session
        session.removeRange(CMTimeRange(start: t(0), end: t(10)))
        history.record(previousSession: prev1, actionDescription: "Cut 1")

        let prev2 = session
        session.removeRange(CMTimeRange(start: t(20), end: t(30)))
        history.record(previousSession: prev2, actionDescription: "Cut 2")

        let prev3 = session
        session.removeRange(CMTimeRange(start: t(40), end: t(50)))
        history.record(previousSession: prev3, actionDescription: "Cut 3")

        // Depth capped at 2
        #expect(history.undoStack.count == 2)
        let undo1 = history.undo(currentSession: &session)
        #expect(undo1 == "Cut 3")
        #expect(history.canRedo)
        let redo1 = history.redo(currentSession: &session)
        #expect(redo1 == "Cut 3")
        #expect(!history.canRedo)

        // New edit invalidates redo stack
        let undo2 = history.undo(currentSession: &session)
        #expect(undo2 == "Cut 3")
        let prev4 = session
        session.removeRange(CMTimeRange(start: t(60), end: t(70)))
        history.record(previousSession: prev4, actionDescription: "Cut 4")
        #expect(!history.canRedo)
    }

    @Test
    func trimStartEndSplitToggleInvertAndReorderPreserveUndo() {
        var session = EditSession(sourceURL: sampleURL, duration: t(100))
        var history = EditHistory()

        let prev1 = session
        let trimmedStart = session.trimStart(to: t(10))
        let trimmedEnd = session.trimEnd(to: t(90))
        #expect(trimmedStart)
        #expect(trimmedEnd)
        history.record(previousSession: prev1, actionDescription: "Trim edges")
        #expect(session.segments.count == 1)
        #expect(session.segments[0].start == t(10))
        #expect(session.segments[0].end == t(90))

        // Split at 50s creates two touching discrete segments
        let prev2 = session
        let didSplit = session.split(at: t(50))
        #expect(didSplit)
        history.record(previousSession: prev2, actionDescription: "Split")
        #expect(session.segments.count == 2)
        #expect(session.segments[0].end == t(50))
        #expect(session.segments[1].start == t(50))

        // Labeling and reordering
        let firstID = session.segments[0].id
        let secondID = session.segments[1].id
        let l1 = session.setSegmentLabel("Intro", for: firstID)
        let l2 = session.setSegmentLabel("Part 2", for: secondID)
        let moved = session.moveSegmentOrder(id: secondID, by: -1)
        #expect(l1)
        #expect(l2)
        #expect(moved)
        #expect(session.hasCustomOrder)
        #expect(session.orderedSegments.map(\.id) == [secondID, firstID])

        // Toggle segment at 25s removes [10, 50), toggling again at 25s restores the removed gap [0, 50)
        let t1 = session.toggleSegment(at: t(25))
        #expect(t1)
        #expect(session.segments.count == 1)
        let t2 = session.toggleSegment(at: t(25))
        #expect(t2)
        #expect(session.segments.count == 2)
        #expect(session.segments[0].start == t(0))

        // Re-trim start to 10s, then invert selection -> [0, 10) + [90, 100)
        let retrimmed = session.trimStart(to: t(10))
        #expect(retrimmed)
        let inverted = session.invertSelection()
        #expect(inverted)
        #expect(session.segments.count == 2)
        #expect(session.segments[0].start == t(0))
        #expect(session.segments[0].end == t(10))
        #expect(session.segments[1].start == t(90))
        #expect(session.segments[1].end == t(100))

        // Undo back to pre-split
        let undone = history.undo(currentSession: &session)
        #expect(undone == "Split")
        #expect(session.segments.count == 1)
        #expect(session.segments[0].duration == t(80))
    }

    @Test
    func updateSegmentRangeClampsToNeighbors() {
        var session = EditSession(sourceURL: sampleURL, duration: t(100))
        let removed = session.removeRange(CMTimeRange(start: t(30), end: t(60)))
        #expect(removed)
        let leftID = session.segments[0].id
        // Try extending left segment past right segment start (60s) -> clamped to 60s
        let updated = session.updateSegmentRange(id: leftID, start: t(5), end: t(75))
        #expect(updated)
        #expect(session.segments[0].start == t(5))
        #expect(session.segments[0].end == t(60))
    }

    @Test
    func removeRangeAndKeepOnlyRangePreserveCustomStoryboardOrder() {
        var session = EditSession(sourceURL: sampleURL, duration: t(90))
        let didSplit1 = session.split(at: t(30))
        #expect(didSplit1)
        let didSplit2 = session.split(at: t(60))
        #expect(didSplit2)
        let segA = session.segments[0]
        let segB = session.segments[1]
        let segC = session.segments[2]
        _ = session.setSegmentLabel("A", for: segA.id)
        _ = session.setSegmentLabel("B", for: segB.id)
        _ = session.setSegmentLabel("C", for: segC.id)
        session.reorderSegments(ids: [segC.id, segA.id, segB.id])
        #expect(session.orderedSegments.map(\.label) == ["C", "A", "B"])

        // 1. Trimming edge off C (70..90) must keep C at front: C[60,70) -> A[0,30) -> B[30,60)
        let didTrimC = session.removeRange(CMTimeRange(start: t(70), end: t(90)))
        #expect(didTrimC)
        #expect(session.hasCustomOrder)
        #expect(session.orderedSegments.map(\.label) == ["C", "A", "B"])
        #expect(session.orderedSegments[0].sourceRange == CMTimeRange(start: t(60), end: t(70)))

        // 2. Cutting interior silence inside A [10,20) splits A into two parts IN PLACE: C -> A1 -> A2 -> B
        let didCutA = session.removeRange(CMTimeRange(start: t(10), end: t(20)))
        #expect(didCutA)
        #expect(session.orderedSegments.map { Int($0.start.seconds) } == [60, 0, 20, 30])

        // 3. keepOnlyRange [5, 65) trims ends of C and A without destroying C -> A -> B order
        let didKeep = session.keepOnlyRange(CMTimeRange(start: t(5), end: t(65)))
        #expect(didKeep)
        #expect(session.orderedSegments.map { Int($0.start.seconds) } == [60, 5, 20, 30])
    }
}
