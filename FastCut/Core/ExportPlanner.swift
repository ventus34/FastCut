import CoreMedia
import Foundation

public struct ExportPlanner: Sendable {
    public static let supportedVideoCodecs: Set<String> = [
        "h264", "hevc", "h265", "prores", "mpeg4", "vp8", "vp9", "av1"
    ]
    public static let supportedContainers: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm"]

    public static func makePlan(
        session: EditSession,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        outputURL: URL,
        ffmpegAvailable: Bool,
        operation: ExportOperation = .singleFile,
        mode: ExportMode = .streamCopy,
        outputContainer: OutputContainer? = nil
    ) -> ExportPlan {
        var blockingIssues: [ExportBlockingIssue] = []
        var warnings: [ExportWarning] = []

        if !ffmpegAvailable {
            blockingIssues.append(.missingFFmpeg)
        }

        if operation != .separateSegments,
           OutputFiles.sameFile(outputURL, session.sourceURL) {
            blockingIssues.append(.outputMatchesSource)
        }

        let effectiveSegments: [VideoSegment]
        if operation == .remuxOnly {
            effectiveSegments = session.sourceRange.duration > .zero
                ? [VideoSegment(sourceRange: session.sourceRange)]
                : []
        } else {
            effectiveSegments = session.segments
        }

        if effectiveSegments.isEmpty || (operation != .remuxOnly && session.keptDuration <= .zero) {
            blockingIssues.append(.noKeptSegments)
        }

        // Audio-only extraction branch
        if operation == .extractAudio {
            return makeAudioExtractPlan(
                session: session,
                mediaInfo: mediaInfo,
                segments: effectiveSegments,
                outputURL: outputURL,
                blockingIssues: blockingIssues,
                warnings: warnings
            )
        }

        guard let primaryVideo = mediaInfo.primaryVideo else {
            blockingIssues.append(.noVideoStream)
            return ExportPlan(
                sourceURL: session.sourceURL,
                outputURL: outputURL,
                operation: operation,
                mode: mode,
                containerExtension: resolveContainerExtension(
                    outputURL: outputURL,
                    mediaInfo: mediaInfo,
                    outputContainer: outputContainer
                ),
                plannedSegments: [],
                streamDecisions: [],
                warnings: warnings,
                blockingIssues: blockingIssues,
                requestedOutputDuration: session.keptDuration,
                plannedOutputDuration: .zero
            )
        }

        let resolvedContainer = resolveOutputContainer(
            outputURL: outputURL,
            mediaInfo: mediaInfo,
            outputContainer: outputContainer
        )
        let containerExt = resolvedContainer?.fileExtension
            ?? resolveContainerExtension(outputURL: outputURL, mediaInfo: mediaInfo, outputContainer: outputContainer)

        guard let container = resolvedContainer, supportedContainers.contains(containerExt) else {
            blockingIssues.append(.unsupportedContainer(containerExt))
            return ExportPlan(
                sourceURL: session.sourceURL,
                outputURL: outputURL,
                operation: operation,
                mode: mode,
                containerExtension: containerExt,
                plannedSegments: [],
                streamDecisions: [],
                warnings: warnings,
                blockingIssues: blockingIssues,
                requestedOutputDuration: session.keptDuration,
                plannedOutputDuration: .zero
            )
        }

        let videoCodec = primaryVideo.codecName.lowercased()
        if !supportedVideoCodecs.contains(videoCodec) {
            blockingIssues.append(.unsupportedCodec(primaryVideo.displayCodecName))
        } else if !container.supportedVideoCodecs.contains(videoCodec) {
            blockingIssues.append(
                .incompatibleStreamForContainer(
                    streamType: "video",
                    codec: primaryVideo.displayCodecName,
                    container: container.displayName
                )
            )
        }

        // Validate Smart Cut constraints when experimental mode is chosen
        if mode == .smartCutExperimental {
            if operation == .remuxOnly {
                blockingIssues.append(.smartCutUnsupported("Remux uses Stream Copy directly."))
            } else if videoCodec != "h264" && videoCodec != "hevc" && videoCodec != "h265" {
                blockingIssues.append(.smartCutUnsupported("Only H.264 and HEVC are supported in Smart Cut."))
            } else if primaryVideo.hdrFormat != .sdr || (primaryVideo.bitDepth ?? 8) > 8 {
                blockingIssues.append(.smartCutUnsupported("10-bit and HDR sources are restricted to lossless Stream Copy."))
            } else if container == .webm {
                blockingIssues.append(.smartCutUnsupported("WebM is not supported for Smart Cut."))
            }
        }

        let needsInteriorSnapping = operation != .remuxOnly && effectiveSegments.contains { seg in
            !seg.start.isApproximatelyEqual(to: session.sourceRange.start)
                || !seg.end.isApproximatelyEqual(to: session.sourceRange.end)
        }

        if needsInteriorSnapping && (keyframeIndex == nil || keyframeIndex?.isEmpty == true) {
            blockingIssues.append(.missingKeyframeIndex)
        }

        // Plan segments (snapped in Stream Copy, frame-exact in Smart Cut)
        var rawPlanned: [PlannedSegment] = []
        var openGOPStartCuts: [CMTime] = []
        if !effectiveSegments.isEmpty && (!needsInteriorSnapping || (keyframeIndex != nil && keyframeIndex?.isEmpty == false)) {
            if mode == .smartCutExperimental {
                for (idx, seg) in effectiveSegments.enumerated() {
                    rawPlanned.append(
                        PlannedSegment(index: idx, requestedRange: seg.sourceRange, actualRange: seg.sourceRange)
                    )
                }
            } else {
                for (idx, seg) in effectiveSegments.enumerated() {
                    let actualStart: CMTime
                    if operation == .remuxOnly || seg.start.isApproximatelyEqual(to: session.sourceRange.start) {
                        actualStart = session.sourceRange.start
                    } else if let kf = keyframeIndex?.nearestAtOrBefore(seg.start), kf.isRandomAccess {
                        actualStart = max(session.sourceRange.start, kf.pts)
                        if kf.safety == .openGOPWithLeadingFrames {
                            openGOPStartCuts.append(actualStart)
                        }
                    } else {
                        blockingIssues.append(.noAccessPointForCut(seg.start))
                        continue
                    }

                    let actualEnd: CMTime
                    if operation == .remuxOnly || seg.end.isApproximatelyEqual(to: session.sourceRange.end) {
                        actualEnd = session.sourceRange.end
                    } else if let kf = keyframeIndex?.nearestAtOrAfter(seg.end, closedGOPOnly: true) {
                        // A closed GOP can be excluded without dropping a reference needed by earlier frames.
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
        }

        // Merge overlapping or touching snapped segments (except separateSegments where segments stay discrete unless overlapping)
        var mergedPlanned: [PlannedSegment] = []
        var didMergeGOP = false
        for item in rawPlanned.sorted(by: { CMTimeCompare($0.actualRange.start, $1.actualRange.start) < 0 }) {
            guard let last = mergedPlanned.last else {
                mergedPlanned.append(
                    PlannedSegment(index: 0, requestedRange: item.requestedRange, actualRange: item.actualRange)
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
        if hasShifts && mode == .streamCopy {
            warnings.append(
                ExportWarning(
                    code: "keyframe_snap",
                    message: "Stream Copy snaps cut points to verified access points without re-encoding, so kept ranges may include extra frames near boundaries."
                )
            )
        }

        if let firstOpenGOP = openGOPStartCuts.first, mode == .streamCopy {
            warnings.append(
                ExportWarning(
                    code: "open_gop_cut",
                    message: "Cut at \(TimeFormatting.formatTimecode(firstOpenGOP)) aligns to an open-GOP access point with leading frames (e.g. HEVC CRA); initial frames near the boundary may be skipped or glitch in some players."
                )
            )
        }

        var smartCutSummary: SmartCutSummary?
        if mode == .smartCutExperimental && !mergedPlanned.isEmpty {
            smartCutSummary = computeSmartCutSummary(
                plannedSegments: mergedPlanned,
                sourceRange: session.sourceRange,
                keyframeIndex: keyframeIndex
            )
            warnings.append(
                ExportWarning(
                    code: "smart_cut_experimental",
                    message: "Experimental Smart Cut re-encodes only partial GOPs at cut boundaries; interior frames remain untouched Stream Copy."
                )
            )
        }

        if primaryVideo.hasBFrames && needsInteriorSnapping && mode == .streamCopy {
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

        // Stream mapping decisions respecting explicit audio selection & target container
        var streamDecisions: [StreamMappingDecision] = []
        streamDecisions.append(
            StreamMappingDecision(
                streamIndex: primaryVideo.index,
                codecType: "video",
                codecName: primaryVideo.displayCodecName,
                included: true,
                reason: mode == .smartCutExperimental
                    ? "Primary video stream (Stream Copy interior, re-encoded boundary GOPs)"
                    : "Primary video stream copied losslessly"
            )
        )

        for extraVideo in mediaInfo.videoStreams.dropFirst() {
            streamDecisions.append(
                StreamMappingDecision(
                    streamIndex: extraVideo.index,
                    codecType: "video",
                    codecName: extraVideo.displayCodecName,
                    included: false,
                    reason: "Secondary video stream omitted"
                )
            )
        }

        for audio in mediaInfo.audioStreams {
            let userSelected = session.isAudioStreamSelected(audio.index)
            let audioCodec = audio.codecName.lowercased()
            let containerCompatible = container.supportedAudioCodecs.contains(audioCodec)

            if !userSelected {
                streamDecisions.append(
                    StreamMappingDecision(
                        streamIndex: audio.index,
                        codecType: "audio",
                        codecName: audio.displayCodecName,
                        included: false,
                        reason: "Deselected by user"
                    )
                )
            } else if !containerCompatible {
                blockingIssues.append(
                    .incompatibleStreamForContainer(
                        streamType: "audio",
                        codec: audio.displayCodecName,
                        container: container.displayName
                    )
                )
                streamDecisions.append(
                    StreamMappingDecision(
                        streamIndex: audio.index,
                        codecType: "audio",
                        codecName: audio.displayCodecName,
                        included: false,
                        reason: "Incompatible with \(container.displayName)"
                    )
                )
            } else {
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
        }

        var omittedAuxNames: [String] = []
        for aux in mediaInfo.auxiliaryStreams {
            let codec = (aux.codecName ?? aux.codecType).lowercased()
            let isSubtitle = aux.codecType == "subtitle"
            let compatibleSub = isSubtitle && container.supportedSubtitleCodecs.contains(codec)
            if compatibleSub && session.includeCompatibleSubtitles {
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
                        reason: isSubtitle && !session.includeCompatibleSubtitles
                            ? "Subtitles deselected by user"
                            : "Auxiliary stream omitted for clean \(container.displayName) remux"
                    )
                )
            }
        }

        if !omittedAuxNames.isEmpty {
            let joined = omittedAuxNames.joined(separator: ", ")
            warnings.append(
                ExportWarning(
                    code: "omitted_auxiliary_streams",
                    message: "Auxiliary stream(s) [\(joined)] will not be copied into the output."
                )
            )
        }

        let outputFileURLs: [URL]
        if operation == .separateSegments {
            let folder = outputURL.hasDirectoryPath ? outputURL : outputURL.deletingLastPathComponent()
            let stem = session.sourceURL.deletingPathExtension().lastPathComponent
            outputFileURLs = mergedPlanned.enumerated().map { idx, _ in
                folder.appendingPathComponent(String(format: "%@_part%02d.%@", stem, idx + 1, containerExt))
            }
            if outputFileURLs.contains(where: { OutputFiles.sameFile($0, session.sourceURL) }) {
                blockingIssues.append(.outputMatchesSource)
            }
            if outputURL.hasDirectoryPath, let collision = OutputFiles.firstExisting(outputFileURLs) {
                blockingIssues.append(.destinationExists(collision))
            }
        } else {
            outputFileURLs = [outputURL]
        }

        let requestedDuration = effectiveSegments.reduce(CMTime.zero) { CMTimeAdd($0, $1.duration) }
        let plannedDuration = mergedPlanned.reduce(CMTime.zero) { CMTimeAdd($0, $1.actualRange.duration) }

        let estimatedBytes: Int64?
        if let fileSize = mediaInfo.fileSize, fileSize > 0, mediaInfo.duration.seconds > 0 {
            let ratio = min(1.05, max(0.0, plannedDuration.seconds / mediaInfo.duration.seconds))
            estimatedBytes = Int64((Double(fileSize) * ratio).rounded())
        } else {
            estimatedBytes = nil
        }

        return ExportPlan(
            sourceURL: session.sourceURL,
            outputURL: outputURL,
            outputFileURLs: outputFileURLs,
            operation: operation,
            mode: mode,
            containerExtension: containerExt,
            plannedSegments: mergedPlanned,
            streamDecisions: streamDecisions,
            warnings: warnings,
            blockingIssues: blockingIssues,
            requestedOutputDuration: requestedDuration,
            plannedOutputDuration: plannedDuration,
            estimatedOutputBytes: estimatedBytes,
            smartCutSummary: smartCutSummary
        )
    }

    private static func makeAudioExtractPlan(
        session: EditSession,
        mediaInfo: MediaInfo,
        segments: [VideoSegment],
        outputURL: URL,
        blockingIssues: [ExportBlockingIssue],
        warnings: [ExportWarning]
    ) -> ExportPlan {
        var issues = blockingIssues
        var warns = warnings
        var decisions: [StreamMappingDecision] = []

        for v in mediaInfo.videoStreams {
            decisions.append(
                StreamMappingDecision(
                    streamIndex: v.index,
                    codecType: "video",
                    codecName: v.displayCodecName,
                    included: false,
                    reason: "Omitted for audio-only extraction"
                )
            )
        }

        let selectedAudio = mediaInfo.audioStreams.filter { session.isAudioStreamSelected($0.index) }
        for audio in mediaInfo.audioStreams {
            let selected = session.isAudioStreamSelected(audio.index)
            decisions.append(
                StreamMappingDecision(
                    streamIndex: audio.index,
                    codecType: "audio",
                    codecName: audio.displayCodecName,
                    included: selected,
                    reason: selected ? "Audio track extracted losslessly" : "Deselected by user"
                )
            )
        }

        if selectedAudio.isEmpty {
            issues.append(.noAudioStreamsSelected)
        }

        let resolvedAudioContainer = AudioExtractContainer.preferred(for: selectedAudio)
        let ext = resolvedAudioContainer?.fileExtension ?? "m4a"
        let plannedSegments = segments.enumerated().map { idx, seg in
            PlannedSegment(index: idx, requestedRange: seg.sourceRange, actualRange: seg.sourceRange)
        }
        let duration = plannedSegments.reduce(CMTime.zero) { CMTimeAdd($0, $1.actualRange.duration) }

        if plannedSegments.count > 1 {
            warns.append(
                ExportWarning(
                    code: "audio_concat",
                    message: "Multiple kept segments will be joined losslessly into a single audio file."
                )
            )
        }

        let totalAudioBitrate = selectedAudio.compactMap(\.bitRate).reduce(0, +)
        let estimatedBytes: Int64? = totalAudioBitrate > 0 && duration.seconds > 0
            ? Int64((Double(totalAudioBitrate) / 8.0) * duration.seconds)
            : nil

        return ExportPlan(
            sourceURL: session.sourceURL,
            outputURL: outputURL,
            outputFileURLs: [outputURL],
            operation: .extractAudio,
            mode: .streamCopy,
            containerExtension: ext,
            plannedSegments: plannedSegments,
            streamDecisions: decisions,
            warnings: warns,
            blockingIssues: issues,
            requestedOutputDuration: duration,
            plannedOutputDuration: duration,
            estimatedOutputBytes: estimatedBytes
        )
    }

    private static func computeSmartCutSummary(
        plannedSegments: [PlannedSegment],
        sourceRange: CMTimeRange,
        keyframeIndex: KeyframeIndex?
    ) -> SmartCutSummary {
        var copied = CMTime.zero
        var reencoded = CMTime.zero
        var boundaryCount = 0

        for segment in plannedSegments {
            for piece in smartCutPieces(for: segment, sourceRange: sourceRange, keyframeIndex: keyframeIndex) {
                if piece.reencode {
                    reencoded = CMTimeAdd(reencoded, piece.range.duration)
                    boundaryCount += 1
                } else {
                    copied = CMTimeAdd(copied, piece.range.duration)
                }
            }
        }

        return SmartCutSummary(
            streamCopiedDuration: copied,
            reencodedBoundaryDuration: reencoded,
            reencodedBoundaryCount: boundaryCount
        )
    }

    struct SmartCutPiece {
        let range: CMTimeRange
        let reencode: Bool
    }

    static func smartCutPieces(
        for segment: PlannedSegment,
        sourceRange: CMTimeRange,
        keyframeIndex: KeyframeIndex?
    ) -> [SmartCutPiece] {
        let range = segment.actualRange
        guard let keyframeIndex, !keyframeIndex.isEmpty else {
            return [SmartCutPiece(range: range, reencode: false)]
        }

        let start = range.start
        let end = range.end
        let copyStart: CMTime?
        if start.isApproximatelyEqual(to: sourceRange.start) {
            copyStart = start
        } else {
            copyStart = keyframeIndex.nearestAtOrAfter(start, closedGOPOnly: true).map {
                $0.pts.isApproximatelyEqual(to: start) ? start : $0.pts
            }
        }
        let copyEnd: CMTime?
        if end.isApproximatelyEqual(to: sourceRange.end) {
            copyEnd = end
        } else {
            copyEnd = keyframeIndex.nearestAtOrBefore(end, closedGOPOnly: true).map {
                $0.pts.isApproximatelyEqual(to: end) ? end : $0.pts
            }
        }
        guard let copyStart, let copyEnd, copyEnd > copyStart else {
            return [SmartCutPiece(range: range, reencode: true)]
        }

        var pieces: [SmartCutPiece] = []
        if copyStart > start {
            pieces.append(SmartCutPiece(range: CMTimeRange(start: start, end: copyStart), reencode: true))
        }
        pieces.append(SmartCutPiece(range: CMTimeRange(start: copyStart, end: copyEnd), reencode: false))
        if copyEnd < end {
            pieces.append(SmartCutPiece(range: CMTimeRange(start: copyEnd, end: end), reencode: true))
        }
        return pieces
    }

    private static func resolveOutputContainer(
        outputURL: URL,
        mediaInfo: MediaInfo,
        outputContainer: OutputContainer?
    ) -> OutputContainer? {
        if let outputContainer {
            return outputContainer
        }
        let ext = outputURL.pathExtension.lowercased()
        if let fromURL = OutputContainer(rawValue: ext) {
            return fromURL
        }
        return mediaInfo.defaultOutputContainer
    }

    private static func resolveContainerExtension(
        outputURL: URL,
        mediaInfo: MediaInfo,
        outputContainer: OutputContainer?
    ) -> String {
        if let outputContainer {
            return outputContainer.fileExtension
        }
        let outExt = outputURL.pathExtension.lowercased()
        if !outExt.isEmpty {
            return outExt
        }
        return mediaInfo.containerExtension
    }
}
