import CoreMedia
import Foundation

public enum PlaybackPreviewMode: String, CaseIterable, Identifiable, Sendable {
    case original
    case edited
    case exportPreview

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .original: return "Original"
        case .edited: return "Edited"
        case .exportPreview: return "Export Preview"
        }
    }

    public var shortLabel: String {
        switch self {
        case .original: return "Original"
        case .edited: return "Edited"
        case .exportPreview: return "Export"
        }
    }
}

public struct PreviewSegmentItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let index: Int
    public let sourceRange: CMTimeRange
    public let requestedRange: CMTimeRange
    public let label: String?
    public let outputFileName: String?
    public let outputStart: CMTime

    public var outputEnd: CMTime {
        CMTimeAdd(outputStart, sourceRange.duration)
    }

    public init(
        id: UUID = UUID(),
        index: Int,
        sourceRange: CMTimeRange,
        requestedRange: CMTimeRange,
        label: String? = nil,
        outputFileName: String? = nil,
        outputStart: CMTime = .zero
    ) {
        self.id = id
        self.index = index
        self.sourceRange = sourceRange
        self.requestedRange = requestedRange
        self.label = label
        self.outputFileName = outputFileName
        self.outputStart = outputStart
    }

    public static func == (lhs: PreviewSegmentItem, rhs: PreviewSegmentItem) -> Bool {
        lhs.id == rhs.id
            && lhs.index == rhs.index
            && CMTimeRangeEqual(lhs.sourceRange, rhs.sourceRange)
            && CMTimeRangeEqual(lhs.requestedRange, rhs.requestedRange)
            && lhs.label == rhs.label
            && lhs.outputFileName == rhs.outputFileName
            && CMTimeCompare(lhs.outputStart, rhs.outputStart) == 0
    }
}

public struct PreviewPlaybackProgram: Equatable, Sendable {
    public enum AdvanceAction: Equatable, Sendable {
        case stay
        case seekTo(CMTime, itemIndex: Int)
        case pauseAtEnd(CMTime)
    }

    public let mode: PlaybackPreviewMode
    public let operation: ExportOperation
    public let exportMode: ExportMode
    public let containerExtension: String
    public let isSeparateFiles: Bool
    public let selectedFileIndex: Int
    public let totalFileCount: Int
    public let items: [PreviewSegmentItem]
    public let totalDuration: CMTime
    public let isPlanSimulation: Bool

    public init(
        mode: PlaybackPreviewMode,
        operation: ExportOperation,
        exportMode: ExportMode,
        containerExtension: String,
        isSeparateFiles: Bool,
        selectedFileIndex: Int,
        totalFileCount: Int,
        items: [PreviewSegmentItem],
        totalDuration: CMTime,
        isPlanSimulation: Bool
    ) {
        self.mode = mode
        self.operation = operation
        self.exportMode = exportMode
        self.containerExtension = containerExtension
        self.isSeparateFiles = isSeparateFiles
        self.selectedFileIndex = selectedFileIndex
        self.totalFileCount = totalFileCount
        self.items = items
        self.totalDuration = totalDuration
        self.isPlanSimulation = isPlanSimulation
    }

    public static func build(
        mode: PlaybackPreviewMode,
        session: EditSession,
        plan: ExportPlan?,
        selectedFileIndex: Int = 0
    ) -> PreviewPlaybackProgram {
        switch mode {
        case .original:
            let item = PreviewSegmentItem(
                index: 0,
                sourceRange: session.sourceRange,
                requestedRange: session.sourceRange,
                outputStart: .zero
            )
            return PreviewPlaybackProgram(
                mode: .original,
                operation: plan?.operation ?? .singleFile,
                exportMode: plan?.mode ?? .streamCopy,
                containerExtension: plan?.containerExtension ?? session.sourceURL.pathExtension.lowercased(),
                isSeparateFiles: false,
                selectedFileIndex: 0,
                totalFileCount: 1,
                items: session.sourceRange.duration > .zero ? [item] : [],
                totalDuration: session.sourceRange.duration,
                isPlanSimulation: false
            )

        case .edited:
            var cursor = CMTime.zero
            var items: [PreviewSegmentItem] = []
            for (idx, seg) in session.orderedSegments.enumerated() {
                items.append(PreviewSegmentItem(
                    id: seg.id,
                    index: idx,
                    sourceRange: seg.sourceRange,
                    requestedRange: seg.sourceRange,
                    label: seg.label,
                    outputStart: cursor
                ))
                cursor = CMTimeAdd(cursor, seg.duration)
            }
            return PreviewPlaybackProgram(
                mode: .edited,
                operation: .singleFile,
                exportMode: .streamCopy,
                containerExtension: session.sourceURL.pathExtension.lowercased(),
                isSeparateFiles: false,
                selectedFileIndex: 0,
                totalFileCount: 1,
                items: items,
                totalDuration: cursor,
                isPlanSimulation: false
            )

        case .exportPreview:
            guard let plan else {
                return build(mode: .edited, session: session, plan: nil, selectedFileIndex: selectedFileIndex)
            }

            if plan.operation == .separateSegments {
                let total = plan.plannedSegments.count
                guard total > 0 else {
                    return PreviewPlaybackProgram(
                        mode: .exportPreview,
                        operation: .separateSegments,
                        exportMode: plan.mode,
                        containerExtension: plan.containerExtension,
                        isSeparateFiles: true,
                        selectedFileIndex: 0,
                        totalFileCount: 0,
                        items: [],
                        totalDuration: .zero,
                        isPlanSimulation: true
                    )
                }
                let clampedIdx = min(max(0, selectedFileIndex), total - 1)
                let seg = plan.plannedSegments[clampedIdx]
                let label = clampedIdx < plan.segmentLabels.count ? plan.segmentLabels[clampedIdx] : nil
                let fileName = clampedIdx < plan.outputFileURLs.count
                    ? plan.outputFileURLs[clampedIdx].lastPathComponent
                    : nil
                let item = PreviewSegmentItem(
                    id: seg.id,
                    index: clampedIdx,
                    sourceRange: seg.actualRange,
                    requestedRange: seg.requestedRange,
                    label: label,
                    outputFileName: fileName,
                    outputStart: .zero
                )
                return PreviewPlaybackProgram(
                    mode: .exportPreview,
                    operation: .separateSegments,
                    exportMode: plan.mode,
                    containerExtension: plan.containerExtension,
                    isSeparateFiles: true,
                    selectedFileIndex: clampedIdx,
                    totalFileCount: total,
                    items: [item],
                    totalDuration: seg.actualRange.duration,
                    isPlanSimulation: true
                )
            }

            if plan.operation == .remuxOnly {
                let fullRange = plan.plannedSegments.first?.actualRange ?? session.sourceRange
                let item = PreviewSegmentItem(
                    index: 0,
                    sourceRange: fullRange,
                    requestedRange: session.sourceRange,
                    outputFileName: plan.outputURL.lastPathComponent,
                    outputStart: .zero
                )
                return PreviewPlaybackProgram(
                    mode: .exportPreview,
                    operation: .remuxOnly,
                    exportMode: plan.mode,
                    containerExtension: plan.containerExtension,
                    isSeparateFiles: false,
                    selectedFileIndex: 0,
                    totalFileCount: 1,
                    items: fullRange.duration > .zero ? [item] : [],
                    totalDuration: fullRange.duration,
                    isPlanSimulation: true
                )
            }

            var cursor = CMTime.zero
            var items: [PreviewSegmentItem] = []
            for seg in plan.plannedSegments {
                let label = seg.index < plan.segmentLabels.count ? plan.segmentLabels[seg.index] : nil
                items.append(PreviewSegmentItem(
                    id: seg.id,
                    index: seg.index,
                    sourceRange: seg.actualRange,
                    requestedRange: seg.requestedRange,
                    label: label,
                    outputFileName: plan.outputURL.lastPathComponent,
                    outputStart: cursor
                ))
                cursor = CMTimeAdd(cursor, seg.actualRange.duration)
            }
            return PreviewPlaybackProgram(
                mode: .exportPreview,
                operation: plan.operation,
                exportMode: plan.mode,
                containerExtension: plan.containerExtension,
                isSeparateFiles: false,
                selectedFileIndex: 0,
                totalFileCount: 1,
                items: items,
                totalDuration: cursor,
                isPlanSimulation: true
            )
        }
    }

    public func itemIndex(
        containingSourceTime time: CMTime,
        preferredIndex: Int? = nil,
        tolerance: CMTime = CMTime(value: 30, timescale: 1000)
    ) -> Int? {
        guard !items.isEmpty, time.isValidNumeric else { return nil }
        if let preferredIndex, preferredIndex >= 0, preferredIndex < items.count {
            let item = items[preferredIndex]
            if CMTimeCompare(time, CMTimeSubtract(item.sourceRange.start, tolerance)) >= 0
                && CMTimeCompare(time, CMTimeSubtract(item.sourceRange.end, tolerance)) < 0 {
                return preferredIndex
            }
        }
        return items.firstIndex { item in
            CMTimeCompare(time, CMTimeSubtract(item.sourceRange.start, tolerance)) >= 0
                && CMTimeCompare(time, CMTimeSubtract(item.sourceRange.end, tolerance)) < 0
        }
    }

    public func startTarget(from currentTime: CMTime, preferredIndex: Int?) -> (time: CMTime, itemIndex: Int)? {
        guard !items.isEmpty else { return nil }
        let endTol = CMTime(value: 30, timescale: 1000)
        let overshootTol = CMTime(value: 250, timescale: 1000)
        // If playback paused at the end of the final program item, pressing Play restarts
        // from item 0 (even in reordered programs like A -> C -> B where last.end == another.start).
        if let preferredIndex, preferredIndex == items.count - 1 {
            let lastItem = items[preferredIndex]
            let atEnd = CMTimeCompare(currentTime, CMTimeSubtract(lastItem.sourceRange.end, endTol)) >= 0
                && CMTimeCompare(currentTime, CMTimeAdd(lastItem.sourceRange.end, overshootTol)) <= 0
            if atEnd {
                return (items[0].sourceRange.start, 0)
            }
        }
        if let idx = itemIndex(containingSourceTime: currentTime, preferredIndex: preferredIndex) {
            return (currentTime, idx)
        }
        // If currentTime precedes an item in chronological playback, jump to the next upcoming item
        if let upcomingIdx = items.firstIndex(where: { CMTimeCompare(currentTime, $0.sourceRange.start) < 0 }) {
            return (items[upcomingIdx].sourceRange.start, upcomingIdx)
        }
        return (items[0].sourceRange.start, 0)
    }

    public func advanceTarget(
        at playbackTime: CMTime,
        activeIndex: Int,
        tolerance: CMTime = CMTime(value: 25, timescale: 1000)
    ) -> AdvanceAction {
        guard !items.isEmpty else { return .stay }
        let safeIdx = (activeIndex >= 0 && activeIndex < items.count) ? activeIndex : 0
        let current = items[safeIdx]

        let inCurrent = CMTimeCompare(playbackTime, CMTimeSubtract(current.sourceRange.start, tolerance)) >= 0
            && CMTimeCompare(playbackTime, CMTimeSubtract(current.sourceRange.end, tolerance)) < 0
        if inCurrent {
            return .stay
        }

        // If playbackTime reached or passed the end of the active item, advance to next item in program order
        if CMTimeCompare(playbackTime, CMTimeSubtract(current.sourceRange.end, tolerance)) >= 0 {
            let nextIdx = safeIdx + 1
            if nextIdx < items.count {
                return .seekTo(items[nextIdx].sourceRange.start, itemIndex: nextIdx)
            }
            return .pauseAtEnd(current.sourceRange.end)
        }

        // Playback is before current.start (e.g., user scrubbed before active item)
        if let matchedIdx = itemIndex(containingSourceTime: playbackTime, preferredIndex: nil, tolerance: tolerance) {
            return .seekTo(playbackTime, itemIndex: matchedIdx)
        }
        return .seekTo(current.sourceRange.start, itemIndex: safeIdx)
    }
}
