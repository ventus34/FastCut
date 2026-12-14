import CoreMedia
import Foundation

public enum JoinPreviewSource: String, CaseIterable, Identifiable, Sendable {
    case planSimulation
    case encodedExport

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .planSimulation: return "Plan Simulation"
        case .encodedExport: return "Actual Encoded Output"
        }
    }
}

public struct JoinLoopWindow: Equatable, Sendable {
    public let leftRange: CMTimeRange
    public let rightRange: CMTimeRange
    public let isContinuous: Bool

    public init(leftRange: CMTimeRange, rightRange: CMTimeRange, isContinuous: Bool) {
        self.leftRange = leftRange
        self.rightRange = rightRange
        self.isContinuous = isContinuous
    }
}

public struct JoinPoint: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let index: Int
    public let leftSegmentIndex: Int
    public let rightSegmentIndex: Int
    public let leftLabel: String?
    public let rightLabel: String?
    public let requestedLeftEnd: CMTime
    public let requestedRightStart: CMTime
    public let actualLeftEnd: CMTime
    public let actualRightStart: CMTime
    public let leftRange: CMTimeRange
    public let rightRange: CMTimeRange
    public let leftEndDelta: CMTime
    public let rightStartDelta: CMTime
    public let restoredRanges: [RestoredRemovedRange]
    public let gapCollapsed: Bool
    public let isReordered: Bool
    public let outputJoinTime: CMTime
    public let isOpenGOPBoundary: Bool

    public init(
        id: UUID = UUID(),
        index: Int,
        leftSegmentIndex: Int,
        rightSegmentIndex: Int,
        leftLabel: String?,
        rightLabel: String?,
        requestedLeftEnd: CMTime,
        requestedRightStart: CMTime,
        actualLeftEnd: CMTime,
        actualRightStart: CMTime,
        leftRange: CMTimeRange,
        rightRange: CMTimeRange,
        leftEndDelta: CMTime,
        rightStartDelta: CMTime,
        restoredRanges: [RestoredRemovedRange],
        gapCollapsed: Bool,
        isReordered: Bool,
        outputJoinTime: CMTime,
        isOpenGOPBoundary: Bool
    ) {
        self.id = id
        self.index = index
        self.leftSegmentIndex = leftSegmentIndex
        self.rightSegmentIndex = rightSegmentIndex
        self.leftLabel = leftLabel
        self.rightLabel = rightLabel
        self.requestedLeftEnd = requestedLeftEnd
        self.requestedRightStart = requestedRightStart
        self.actualLeftEnd = actualLeftEnd
        self.actualRightStart = actualRightStart
        self.leftRange = leftRange
        self.rightRange = rightRange
        self.leftEndDelta = leftEndDelta
        self.rightStartDelta = rightStartDelta
        self.restoredRanges = restoredRanges
        self.gapCollapsed = gapCollapsed
        self.isReordered = isReordered
        self.outputJoinTime = outputJoinTime
        self.isOpenGOPBoundary = isOpenGOPBoundary
    }

    public var hasRestoredMaterial: Bool {
        gapCollapsed || !restoredRanges.isEmpty
    }

    public var totalRestoredDuration: CMTime {
        restoredRanges.reduce(.zero) { CMTimeAdd($0, $1.removedRange.duration) }
    }

    public func loopWindow(padSeconds: Double = 2.0, sourceRange: CMTimeRange) -> JoinLoopWindow {
        let pad = CMTime(seconds: max(0.25, padSeconds), preferredTimescale: 60_000)
        let leftStart = max(sourceRange.start, max(leftRange.start, CMTimeSubtract(actualLeftEnd, pad)))
        let leftEnd = min(sourceRange.end, max(leftStart, actualLeftEnd))
        let rightStart = max(sourceRange.start, actualRightStart)
        let rightEnd = min(sourceRange.end, min(rightRange.end, CMTimeAdd(rightStart, pad)))
        let continuous = !gapCollapsed && CMTimeCompare(leftEnd, rightStart) == 0
        return JoinLoopWindow(
            leftRange: CMTimeRange(start: leftStart, end: leftEnd),
            rightRange: CMTimeRange(start: rightStart, end: max(rightStart, rightEnd)),
            isContinuous: continuous
        )
    }

    public static func == (lhs: JoinPoint, rhs: JoinPoint) -> Bool {
        lhs.id == rhs.id
            && lhs.index == rhs.index
            && lhs.leftSegmentIndex == rhs.leftSegmentIndex
            && lhs.rightSegmentIndex == rhs.rightSegmentIndex
            && CMTimeCompare(lhs.requestedLeftEnd, rhs.requestedLeftEnd) == 0
            && CMTimeCompare(lhs.requestedRightStart, rhs.requestedRightStart) == 0
            && CMTimeCompare(lhs.actualLeftEnd, rhs.actualLeftEnd) == 0
            && CMTimeCompare(lhs.actualRightStart, rhs.actualRightStart) == 0
            && lhs.gapCollapsed == rhs.gapCollapsed
            && lhs.isReordered == rhs.isReordered
            && CMTimeCompare(lhs.outputJoinTime, rhs.outputJoinTime) == 0
            && lhs.isOpenGOPBoundary == rhs.isOpenGOPBoundary
    }
}

public struct JoinInspectorPlanner: Sendable {
    public static func joins(
        session: EditSession,
        plan: ExportPlan?,
        keyframeIndex: KeyframeIndex?,
        mode: PlaybackPreviewMode = .exportPreview
    ) -> [JoinPoint] {
        if mode == .edited || plan == nil {
            let ordered = session.orderedSegments
            guard ordered.count > 1 else { return [] }
            var joins: [JoinPoint] = []
            var cursor = CMTime.zero
            for i in 0..<(ordered.count - 1) {
                let left = ordered[i]
                let right = ordered[i + 1]
                cursor = CMTimeAdd(cursor, left.duration)
                joins.append(JoinPoint(
                    index: i,
                    leftSegmentIndex: i,
                    rightSegmentIndex: i + 1,
                    leftLabel: left.label,
                    rightLabel: right.label,
                    requestedLeftEnd: left.end,
                    requestedRightStart: right.start,
                    actualLeftEnd: left.end,
                    actualRightStart: right.start,
                    leftRange: left.sourceRange,
                    rightRange: right.sourceRange,
                    leftEndDelta: .zero,
                    rightStartDelta: .zero,
                    restoredRanges: [],
                    gapCollapsed: false,
                    isReordered: CMTimeCompare(left.end, right.start) > 0,
                    outputJoinTime: cursor,
                    isOpenGOPBoundary: false
                ))
            }
            return joins
        }

        guard let plan else { return [] }
        if plan.operation == .separateSegments || plan.operation == .remuxOnly {
            return []
        }

        var result: [JoinPoint] = []
        let planned = plan.plannedSegments
        let tolerance = CMTime.fastCutTolerance

        var cursor = CMTime.zero
        for i in 0..<max(0, planned.count - 1) {
            let left = planned[i]
            let right = planned[i + 1]
            cursor = CMTimeAdd(cursor, left.actualRange.duration)

            let leftLabel = i < plan.segmentLabels.count ? plan.segmentLabels[i] : nil
            let rightLabel = (i + 1) < plan.segmentLabels.count ? plan.segmentLabels[i + 1] : nil
            let isReordered = CMTimeCompare(left.actualRange.end, right.actualRange.start) > 0

            let matchingRestored = plan.impact.restoredRemovedRanges.filter { item in
                let interLeft = CMTimeRangeGetIntersection(item.removedRange, otherRange: left.actualRange)
                let interRight = CMTimeRangeGetIntersection(item.removedRange, otherRange: right.actualRange)
                let nearLeftEnd = CMTimeCompare(absTime(CMTimeSubtract(item.removedRange.start, left.requestedRange.end)), tolerance) <= 0
                let nearRightStart = CMTimeCompare(absTime(CMTimeSubtract(item.removedRange.end, right.requestedRange.start)), tolerance) <= 0
                return (interLeft.isValid && interLeft.duration > tolerance)
                    || (interRight.isValid && interRight.duration > tolerance)
                    || nearLeftEnd || nearRightStart
            }

            let isOpenGOP = plan.mode == .streamCopy
                && (keyframeIndex?.accessPoint(near: right.actualRange.start)?.safety == .openGOPWithLeadingFrames)

            result.append(JoinPoint(
                index: result.count,
                leftSegmentIndex: i,
                rightSegmentIndex: i + 1,
                leftLabel: leftLabel,
                rightLabel: rightLabel,
                requestedLeftEnd: left.requestedRange.end,
                requestedRightStart: right.requestedRange.start,
                actualLeftEnd: left.actualRange.end,
                actualRightStart: right.actualRange.start,
                leftRange: left.actualRange,
                rightRange: right.actualRange,
                leftEndDelta: left.endDelta,
                rightStartDelta: right.startDelta,
                restoredRanges: matchingRestored,
                gapCollapsed: false,
                isReordered: isReordered,
                outputJoinTime: cursor,
                isOpenGOPBoundary: isOpenGOP
            ))
        }

        // Surface any collapsed-gap joins where two requested segments merged into one planned segment
        let collapsedItems = plan.impact.restoredRemovedRanges.filter(\.causedGapCollapse)
        for collapsed in collapsedItems {
            var offsetInOutput = CMTime.zero
            var foundCovering: PlannedSegment?
            for seg in planned {
                if CMTimeCompare(seg.actualRange.start, collapsed.removedRange.start) <= 0
                    && CMTimeCompare(seg.actualRange.end, collapsed.removedRange.end) >= 0 {
                    foundCovering = seg
                    break
                }
                offsetInOutput = CMTimeAdd(offsetInOutput, seg.actualRange.duration)
            }
            guard let covering = foundCovering else { continue }
            let leftPart = CMTimeRange(start: covering.actualRange.start, end: collapsed.removedRange.start)
            let rightPart = CMTimeRange(start: collapsed.removedRange.end, end: covering.actualRange.end)
            let joinOutputTime = CMTimeAdd(offsetInOutput, leftPart.duration)
            let label = covering.index < plan.segmentLabels.count ? plan.segmentLabels[covering.index] : nil

            result.append(JoinPoint(
                index: result.count,
                leftSegmentIndex: covering.index,
                rightSegmentIndex: covering.index,
                leftLabel: label,
                rightLabel: label,
                requestedLeftEnd: collapsed.removedRange.start,
                requestedRightStart: collapsed.removedRange.end,
                actualLeftEnd: collapsed.removedRange.end,
                actualRightStart: collapsed.removedRange.start,
                leftRange: CMTimeRange(start: covering.actualRange.start, end: collapsed.removedRange.end),
                rightRange: CMTimeRange(start: collapsed.removedRange.start, end: covering.actualRange.end),
                leftEndDelta: collapsed.removedRange.duration,
                rightStartDelta: CMTimeMultiplyByFloat64(collapsed.removedRange.duration, multiplier: -1.0),
                restoredRanges: [collapsed],
                gapCollapsed: true,
                isReordered: false,
                outputJoinTime: joinOutputTime,
                isOpenGOPBoundary: false
            ))
            _ = rightPart
        }

        return result.sorted { CMTimeCompare($0.outputJoinTime, $1.outputJoinTime) < 0 }
            .enumerated()
            .map { idx, item in
                JoinPoint(
                    id: item.id,
                    index: idx,
                    leftSegmentIndex: item.leftSegmentIndex,
                    rightSegmentIndex: item.rightSegmentIndex,
                    leftLabel: item.leftLabel,
                    rightLabel: item.rightLabel,
                    requestedLeftEnd: item.requestedLeftEnd,
                    requestedRightStart: item.requestedRightStart,
                    actualLeftEnd: item.actualLeftEnd,
                    actualRightStart: item.actualRightStart,
                    leftRange: item.leftRange,
                    rightRange: item.rightRange,
                    leftEndDelta: item.leftEndDelta,
                    rightStartDelta: item.rightStartDelta,
                    restoredRanges: item.restoredRanges,
                    gapCollapsed: item.gapCollapsed,
                    isReordered: item.isReordered,
                    outputJoinTime: item.outputJoinTime,
                    isOpenGOPBoundary: item.isOpenGOPBoundary
                )
            }
    }

    private static func absTime(_ time: CMTime) -> CMTime {
        CMTimeAbsoluteValue(time)
    }
}
