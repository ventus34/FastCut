import CoreMedia
import Foundation

public struct ExportPlanner: Sendable {
    public static let supportedVideoCodecs: Set<String> = ["h264", "hevc", "h265", "prores", "mpeg4"]
    public static let supportedContainers: Set<String> = ["mp4", "mov", "m4v"]

    public static func makePlan(
        session: EditSession,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        outputURL: URL,
        ffmpegAvailable: Bool
    ) -> ExportPlan {
        var blockingIssues: [ExportBlockingIssue] = []
        var warnings: [ExportWarning] = []

        if !ffmpegAvailable {
            blockingIssues.append(.missingFFmpeg)
        }

        if outputURL.standardizedFileURL == session.sourceURL.standardizedFileURL {
            blockingIssues.append(.outputMatchesSource)
        }

        if session.segments.isEmpty || session.keptDuration <= .zero {
            blockingIssues.append(.noKeptSegments)
        }

        guard let primaryVideo = mediaInfo.primaryVideo else {
            blockingIssues.append(.noVideoStream)
            return ExportPlan(
                sourceURL: session.sourceURL,
                outputURL: outputURL,
                mode: .streamCopy,
                containerExtension: resolveContainerExtension(outputURL: outputURL, mediaInfo: mediaInfo),
                plannedSegments: [],
                streamDecisions: [],
                warnings: warnings,
                blockingIssues: blockingIssues,
                requestedOutputDuration: session.keptDuration,
                plannedOutputDuration: .zero
            )
        }

        let containerExt = resolveContainerExtension(outputURL: outputURL, mediaInfo: mediaInfo)
        if !supportedContainers.contains(containerExt) {
            blockingIssues.append(.unsupportedContainer(containerExt))
        }

        let videoCodec = primaryVideo.codecName.lowercased()
        if !supportedVideoCodecs.contains(videoCodec) {
            blockingIssues.append(.unsupportedCodec(primaryVideo.displayCodecName))
        }

        let needsInteriorSnapping = session.segments.contains { seg in
            !seg.start.isApproximatelyEqual(to: session.sourceRange.start)
                || !seg.end.isApproximatelyEqual(to: session.sourceRange.end)
        }

        if needsInteriorSnapping && (keyframeIndex == nil || keyframeIndex?.isEmpty == true) {
            blockingIssues.append(.missingKeyframeIndex)
        }

        // Compute snapped planned segments
        var rawPlanned: [PlannedSegment] = []
        if !session.segments.isEmpty && (!needsInteriorSnapping || (keyframeIndex != nil && keyframeIndex?.isEmpty == false)) {
            for (idx, seg) in session.segments.enumerated() {
                let actualStart: CMTime
                if seg.start.isApproximatelyEqual(to: session.sourceRange.start) {
                    actualStart = session.sourceRange.start
                } else if let kf = keyframeIndex?.nearestAtOrBefore(seg.start) {
                    actualStart = max(session.sourceRange.start, kf.pts)
                } else {
                    blockingIssues.append(.noAccessPointForCut(seg.start))
                    continue
                }

                let actualEnd: CMTime
                if seg.end.isApproximatelyEqual(to: session.sourceRange.end) {
                    actualEnd = session.sourceRange.end
                } else if let kf = keyframeIndex?.nearestAtOrAfter(seg.end) {
                    actualEnd = min(session.sourceRange.end, kf.pts)
                } else {
                    actualEnd = session.sourceRange.end
                }

                if CMTimeCompare(actualEnd, actualStart) <= 0 {
                    continue
                }

                rawPlanned.append(
                    PlannedSegment(
                        index: idx,
                        requestedRange: seg.sourceRange,
                        actualRange: CMTimeRange(start: actualStart, end: actualEnd)
                    )
                )
            }
        }

        // Merge overlapping or touching snapped segments (e.g. cut shorter than 1 GOP)
        var mergedPlanned: [PlannedSegment] = []
        var didMergeGOP = false
        for item in rawPlanned.sorted(by: { CMTimeCompare($0.actualRange.start, $1.actualRange.start) < 0 }) {
            guard let last = mergedPlanned.last else {
                mergedPlanned.append(
                    PlannedSegment(
                        index: 0,
                        requestedRange: item.requestedRange,
                        actualRange: item.actualRange
                    )
                )
                continue
            }
            if CMTimeCompare(item.actualRange.start, last.actualRange.end) <= 0 {
                didMergeGOP = true
                let newEnd = CMTimeCompare(item.actualRange.end, last.actualRange.end) > 0
                    ? item.actualRange.end
                    : last.actualRange.end
                let reqEnd = CMTimeCompare(item.requestedRange.end, last.requestedRange.end) > 0
                    ? item.requestedRange.end
                    : last.requestedRange.end
                mergedPlanned[mergedPlanned.count - 1] = PlannedSegment(
                    id: last.id,
                    index: last.index,
                    requestedRange: CMTimeRange(start: last.requestedRange.start, end: reqEnd),
                    actualRange: CMTimeRange(start: last.actualRange.start, end: newEnd)
                )
            } else {
                mergedPlanned.append(
                    PlannedSegment(
                        index: mergedPlanned.count,
                        requestedRange: item.requestedRange,
                        actualRange: item.actualRange
                    )
                )
            }
        }

        if didMergeGOP {
            warnings.append(
                ExportWarning(
                    code: "gop_merge",
                    message: "A removed section was shorter than one GOP, so adjacent kept segments were merged at the shared keyframe boundary."
                )
            )
        }

        let hasShifts = mergedPlanned.contains { !$0.isExact }
        if hasShifts {
            warnings.append(
                ExportWarning(
                    code: "keyframe_snap",
                    message: "Stream Copy snaps cut points to verified access points without re-encoding, so kept ranges may include extra frames near boundaries."
                )
            )
        }

        if primaryVideo.hasBFrames && needsInteriorSnapping {
            warnings.append(
                ExportWarning(
                    code: "b_frames_open_gop_note",
                    message: "Source uses B-frames; interior cuts are aligned to packet keyframes to preserve decode order."
                )
            )
        }

        if primaryVideo.hdrFormat == .dolbyVision {
            warnings.append(
                ExportWarning(
                    code: "dolby_vision_remux",
                    message: "Dolby Vision metadata is passed through in Stream Copy mode; verify HDR playback in QuickTime after export."
                )
            )
        }

        // Build explicit stream mapping decisions
        var streamDecisions: [StreamMappingDecision] = []
        streamDecisions.append(
            StreamMappingDecision(
                streamIndex: primaryVideo.index,
                codecType: "video",
                codecName: primaryVideo.displayCodecName,
                included: true,
                reason: "Primary video stream copied losslessly"
            )
        )

        for extraVideo in mediaInfo.videoStreams.dropFirst() {
            streamDecisions.append(
                StreamMappingDecision(
                    streamIndex: extraVideo.index,
                    codecType: "video",
                    codecName: extraVideo.displayCodecName,
                    included: false,
                    reason: "Secondary video stream omitted in MVP"
                )
            )
        }

        for audio in mediaInfo.audioStreams {
            streamDecisions.append(
                StreamMappingDecision(
                    streamIndex: audio.index,
                    codecType: "audio",
                    codecName: audio.displayCodecName,
                    included: true,
                    reason: "Audio track copied losslessly"
                )
            )
        }

        var omittedAuxNames: [String] = []
        for aux in mediaInfo.auxiliaryStreams {
            let codec = (aux.codecName ?? aux.codecType).lowercased()
            let isMovText = aux.codecType == "subtitle" && (codec == "mov_text" || codec == "tx3g")
            if isMovText {
                streamDecisions.append(
                    StreamMappingDecision(
                        streamIndex: aux.index,
                        codecType: aux.codecType,
                        codecName: codec,
                        included: true,
                        reason: "Compatible subtitle track copied"
                    )
                )
            } else {
                omittedAuxNames.append(aux.codecName ?? aux.codecType)
                streamDecisions.append(
                    StreamMappingDecision(
                        streamIndex: aux.index,
                        codecType: aux.codecType,
                        codecName: aux.codecName ?? aux.codecType,
                        included: false,
                        reason: "Non-A/V auxiliary stream omitted for clean MP4/MOV stream-copy remux"
                    )
                )
            }
        }

        if !omittedAuxNames.isEmpty {
            let joined = omittedAuxNames.joined(separator: ", ")
            warnings.append(
                ExportWarning(
                    code: "omitted_auxiliary_streams",
                    message: "Auxiliary stream(s) [\(joined)] will not be copied into the trimmed output."
                )
            )
        }

        let plannedDuration = mergedPlanned.reduce(CMTime.zero) { acc, seg in
            CMTimeAdd(acc, seg.actualRange.duration)
        }

        return ExportPlan(
            sourceURL: session.sourceURL,
            outputURL: outputURL,
            mode: .streamCopy,
            containerExtension: containerExt,
            plannedSegments: mergedPlanned,
            streamDecisions: streamDecisions,
            warnings: warnings,
            blockingIssues: blockingIssues,
            requestedOutputDuration: session.keptDuration,
            plannedOutputDuration: plannedDuration
        )
    }

    private static func resolveContainerExtension(outputURL: URL, mediaInfo: MediaInfo) -> String {
        let outExt = outputURL.pathExtension.lowercased()
        if !outExt.isEmpty {
            return outExt
        }
        return mediaInfo.containerExtension
    }
}
