import CoreMedia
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
}
