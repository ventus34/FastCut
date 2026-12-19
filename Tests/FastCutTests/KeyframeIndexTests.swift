import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite
struct KeyframeIndexTests {
    @Test
    func parsesCSVFiltersNonKeyframesHandlesNAAndDeduplicates() {
        let csv = """
        0,0,K__
        3000,3000,___
        90000,87000,K__
        90000,87000,K__
        120000,117000,_D_
        N/A,180000,K__
        270000,267000,K_D
        """
        let index = KeyframeIndex.parseCSV(csv, timeBase: Rational(numerator: 1, denominator: 90_000))

        // 0s, 1s (90000), 2s (180000 via DTS fallback). 270000 skipped because discardable flag 'D'
        #expect(index.points.count == 3)
        #expect(CMTimeCompare(index.points[0].pts, .zero) == 0)
        #expect(CMTimeCompare(index.points[1].pts, CMTime(value: 90_000, timescale: 90_000)) == 0)
        #expect(CMTimeCompare(index.points[2].pts, CMTime(value: 180_000, timescale: 90_000)) == 0)
    }

    @Test
    func scalesNonUnitRationalTimeBaseCorrectly() {
        let csv = """
        0,0,K__
        24,24,K__
        """
        let tb = Rational(numerator: 1001, denominator: 24_000)
        let index = KeyframeIndex.parseCSV(csv, timeBase: tb)

        #expect(index.points.count == 2)
        let expected = CMTime(value: 24 * 1001, timescale: 24_000)
        #expect(CMTimeCompare(index.points[1].pts, expected) == 0)
    }

    @Test
    func binarySearchNeighborQueries() {
        let tb = Rational(numerator: 1, denominator: 1000)
        let points = [0, 2000, 4000, 6000].map { ms in
            AccessPoint(pts: CMTime(value: ms, timescale: 1000))
        }
        let index = KeyframeIndex(points: points, timeBase: tb)

        let query = CMTime(value: 2500, timescale: 1000)
        #expect(CMTimeCompare(index.previous(before: query)!.pts, CMTime(value: 2000, timescale: 1000)) == 0)
        #expect(CMTimeCompare(index.next(after: query)!.pts, CMTime(value: 4000, timescale: 1000)) == 0)
        #expect(CMTimeCompare(index.nearestAtOrBefore(query)!.pts, CMTime(value: 2000, timescale: 1000)) == 0)
        #expect(CMTimeCompare(index.nearestAtOrAfter(query)!.pts, CMTime(value: 4000, timescale: 1000)) == 0)

        // Exact keyframe query
        let exact = CMTime(value: 4000, timescale: 1000)
        #expect(CMTimeCompare(index.previous(before: exact)!.pts, CMTime(value: 2000, timescale: 1000)) == 0)
        #expect(CMTimeCompare(index.next(after: exact)!.pts, CMTime(value: 6000, timescale: 1000)) == 0)
        #expect(CMTimeCompare(index.nearestAtOrBefore(exact)!.pts, exact) == 0)
        #expect(CMTimeCompare(index.nearestAtOrAfter(exact)!.pts, exact) == 0)

        // Out of bounds queries
        #expect(index.previous(before: .zero) == nil)
        #expect(index.next(after: CMTime(value: 6000, timescale: 1000)) == nil)
    }

    @Test
    func handlesEmptyIndex() {
        let index = KeyframeIndex.parseCSV("", timeBase: Rational(numerator: 1, denominator: 90_000))
        #expect(index.isEmpty)
        #expect(index.previous(before: CMTime(value: 1, timescale: 1)) == nil)
        #expect(index.next(after: .zero) == nil)
    }

    @Test
    func displayPointsSelectOnlySpacedPointsInVisibleRange() {
        let points = (0..<20000).map { AccessPoint(pts: CMTime(value: Int64($0), timescale: 1000)) }
        let index = KeyframeIndex(points: points, timeBase: Rational(numerator: 1, denominator: 1000))
        let range = CMTimeRange(start: CMTime(value: 5, timescale: 1), duration: CMTime(value: 2, timescale: 1))
        let spacing = CMTime(value: 40, timescale: 1000)
        let displayed = index.pointsForDisplay(in: range, minimumSpacing: spacing)
        #expect(displayed.count == 51)
        #expect(displayed.first?.pts == range.start)
        #expect(displayed.last?.pts == range.end)
        #expect(zip(displayed, displayed.dropFirst()).allSatisfy { CMTimeSubtract($1.pts, $0.pts) >= spacing })
    }

    @Test
    func detectsOpenGOPLeadingFramesVsClosedGOP() {
        // Closed GOP at 0, Open GOP CRA at 3000 followed by leading RASL frame with pts 2000 < 3000
        let csv = """
        0,0,K__
        1000,1000,___
        3000,2000,K__
        2000,2500,___
        4000,3000,___
        """
        let index = KeyframeIndex.parseCSV(csv, timeBase: Rational(numerator: 1, denominator: 1000))
        #expect(index.points.count == 2)
        #expect(index.points[0].safety == .verifiedClosedGOP)
        #expect(index.points[1].safety == .openGOPWithLeadingFrames)
        #expect(index.hasOpenGOP)
    }

    @Test(arguments: [false, true])
    func openGOPEndBoundaryRequiresNonOverlappingPresentationTimes(overlaps: Bool) {
        let csv = """
        0,-100,K__
        \(overlaps ? 2100 : 1900),1800,___
        3000,1900,K__
        2000,1950,___
        4000,3000,___
        """
        let index = KeyframeIndex.parseCSV(csv, timeBase: Rational(numerator: 1, denominator: 1000))
        let boundary = index.endBoundary(atOrAfter: CMTime(value: 1500, timescale: 1000))
        #expect(boundary == (overlaps ? nil : CMTime(value: 2000, timescale: 1000)))
    }

    @Test
    func streamingParserRetainsOnlyKeyframesAcrossLargePacketStreams() {
        let parser = KeyframeStreamParser(timeBase: Rational(numerator: 1, denominator: 1000))
        // Simulate 50,000 packets (~100 GOPs of 500 frames)
        for frame in 0..<50_000 {
            let pts = frame * 16
            let flags = (frame % 500 == 0) ? "K__" : "___"
            parser.consumeLine("\(pts),\(pts),\(flags)")
        }
        let index = parser.finish()
        #expect(index.points.count == 100)
        #expect(!index.hasOpenGOP)
    }

    @Test
    func processRunnerStreamsLinesWithoutCapturingStdoutWhenDisabled() async throws {
        let runner = ProcessRunner()
        final class LineBox: @unchecked Sendable {
            private let lock = NSLock()
            var lines: [String] = []
            func append(_ line: String) {
                lock.lock()
                lines.append(line)
                lock.unlock()
            }
        }
        let box = LineBox()
        let output = try await runner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/printf"),
            arguments: ["line1\\nline2\\nline3\\n"],
            captureStdout: false
        ) { line in
            box.append(line)
        }
        #expect(output.stdout.isEmpty)
        #expect(box.lines == ["line1", "line2", "line3"])
    }
}
