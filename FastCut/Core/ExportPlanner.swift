import CoreMedia
import Foundation

public enum SmartCutProfile: String, Sendable, Equatable, CaseIterable {
    case h264SDR8Bit
    case hevcSDR8Bit
    case vp9SDR8Bit

    public var displayName: String {
        switch self {
        case .h264SDR8Bit: return "H.264 8-bit SDR (MP4 / MOV / MKV)"
        case .hevcSDR8Bit: return "HEVC 8-bit SDR (MP4 / MOV / MKV)"
        case .vp9SDR8Bit: return "VP9 8-bit SDR (MKV / WebM)"
        }
    }

    public static func resolve(
        video: VideoStreamInfo,
        container: OutputContainer
    ) -> (profile: SmartCutProfile?, blockingReason: String?) {
        if video.hdrFormat != .sdr || (video.bitDepth ?? 8) > 8 {
            return (nil, "10-bit and HDR sources are restricted to lossless Stream Copy.")
        }
        let codec = video.codecName.lowercased()
        switch codec {
        case "h264":
            if [.mp4, .mov, .m4v, .mkv].contains(container) {
                return (.h264SDR8Bit, nil)
            }
            return (nil, "H.264 Smart Cut is supported only in MP4, MOV, M4V, or MKV containers.")
        case "hevc", "h265":
            if [.mp4, .mov, .m4v, .mkv].contains(container) {
                return (.hevcSDR8Bit, nil)
            }
            return (nil, "HEVC Smart Cut is supported only in MP4, MOV, M4V, or MKV containers.")
        case "vp9":
            if [.mkv, .webm].contains(container) {
                return (.vp9SDR8Bit, nil)
            }
            return (nil, "VP9 Smart Cut is supported only in MKV or WebM containers.")
        default:
            return (nil, "Smart Cut supports 8-bit SDR H.264, HEVC (MP4/MOV/MKV), and VP9 (MKV/WebM).")
        }
    }
}

public struct ExportPlanner: Sendable {
    public static let supportedVideoCodecs: Set<String> = [
        "h264", "hevc", "h265", "prores", "mpeg4", "vp8", "vp9", "av1"
    ]
    public static let supportedContainers: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm"]
    public static let supportedExternalSubtitleExtensions: Set<String> = ["srt", "vtt", "ass", "ssa"]

    private struct SegmentCut {
        let requestedRange: CMTimeRange
        let actualRange: CMTimeRange
        let label: String?
    }

    public static func makePlan(
        session: EditSession,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        outputURL: URL,
        ffmpegAvailable: Bool,
        operation: ExportOperation = .singleFile,
        mode: ExportMode = .streamCopy,
        outputContainer: OutputContainer? = nil,
        segmentFilenameTemplate: String? = nil,
        externalAudioInfo: MediaInfo? = nil,
        audioConversion: AudioConversionSettings? = nil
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

        let usesCustomOrder = operation != .remuxOnly && session.hasCustomOrder
        let effectiveSegments: [VideoSegment]
        if operation == .remuxOnly {
            effectiveSegments = session.sourceRange.duration > .zero
                ? [VideoSegment(sourceRange: session.sourceRange)]
                : []
        } else {
            effectiveSegments = session.orderedSegments
        }

        if effectiveSegments.isEmpty || (operation != .remuxOnly && session.keptDuration <= .zero) {
            blockingIssues.append(.noKeptSegments)
        }

        // Audio-only extraction, audio-only sources, or explicit audio conversion branch
        if operation == .extractAudio || mediaInfo.isAudioOnly || mode == .audioConvert {
            return makeAudioPlan(
                session: session,
                mediaInfo: mediaInfo,
                segments: effectiveSegments,
                outputURL: outputURL,
                operation: operation,
                mode: (operation == .remuxOnly && mediaInfo.isAudioOnly) ? .streamCopy : mode,
                segmentFilenameTemplate: segmentFilenameTemplate,
                audioConversion: audioConversion,
                usesCustomOrder: usesCustomOrder,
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
            } else {
                let resolved = SmartCutProfile.resolve(video: primaryVideo, container: container)
                if let blockingReason = resolved.blockingReason {
                    blockingIssues.append(.smartCutUnsupported(blockingReason))
                }
            }
        }

        let needsInteriorSnapping = operation != .remuxOnly && effectiveSegments.contains { seg in
            !seg.start.isApproximatelyEqual(to: session.sourceRange.start)
                || !seg.end.isApproximatelyEqual(to: session.sourceRange.end)
        }

        var cuts: [SegmentCut] = []
        var firstOpenGOPCut: CMTime?
        if needsInteriorSnapping && (keyframeIndex?.isEmpty != false || keyframeIndex?.isVerifiedForExport != true) {
            blockingIssues.append(.missingKeyframeIndex)
        } else {
            for segment in effectiveSegments {
                let requestedRange = segment.sourceRange
                if mode == .smartCutExperimental {
                    cuts.append(SegmentCut(
                        requestedRange: requestedRange,
                        actualRange: requestedRange,
                        label: segment.label
                    ))
                    continue
                }

                let actualStart: CMTime
                if operation == .remuxOnly || segment.start.isApproximatelyEqual(to: session.sourceRange.start) {
                    actualStart = session.sourceRange.start
                } else if let keyframe = keyframeIndex?.nearestAtOrBefore(segment.start), keyframe.isRandomAccess {
                    actualStart = max(session.sourceRange.start, keyframe.pts)
                    if firstOpenGOPCut == nil, keyframe.safety == .openGOPWithLeadingFrames {
                        firstOpenGOPCut = actualStart
                    }
                } else {
                    blockingIssues.append(.noAccessPointForCut(segment.start))
                    continue
                }

                let actualEnd: CMTime
                if operation == .remuxOnly || segment.end.isApproximatelyEqual(to: session.sourceRange.end) {
                    actualEnd = session.sourceRange.end
                } else if let boundary = keyframeIndex?.endBoundary(atOrAfter: segment.end) {
                    actualEnd = min(session.sourceRange.end, boundary)
                } else {
                    actualEnd = session.sourceRange.end
                }
                guard actualEnd > actualStart else { continue }
                cuts.append(SegmentCut(
                    requestedRange: requestedRange,
                    actualRange: CMTimeRange(start: actualStart, end: actualEnd),
                    label: segment.label
                ))
            }
        }

        let plannedCuts: [SegmentCut]
        let collapsedGapCount: Int
        if usesCustomOrder || operation == .separateSegments {
            plannedCuts = cuts
            collapsedGapCount = 0
        } else {
            let mergeResult = mergeCuts(cuts, includingTouching: true)
            plannedCuts = mergeResult.merged
            collapsedGapCount = mergeResult.collapsedRemovedGaps
        }
        let plannedSegments = plannedCuts.enumerated().map { index, cut in
            PlannedSegment(index: index, requestedRange: cut.requestedRange, actualRange: cut.actualRange)
        }
        let plannedLabels = plannedCuts.map(\.label)

        let impact: ExportPlanImpact
        if operation == .remuxOnly || blockingIssues.contains(.missingKeyframeIndex) {
            impact = .empty
        } else {
            impact = computeImpact(
                session: session,
                preMergeCuts: cuts,
                plannedSegments: plannedSegments,
                plannedLabels: plannedLabels,
                collapsedGapCount: collapsedGapCount
            )
        }

        if collapsedGapCount > 0 {
            warnings.append(
                ExportWarning(
                    code: "gop_merge",
                    message: "A removed section was shorter than one GOP, so adjacent kept segments were merged at the shared keyframe boundary."
                )
            )
        }

        let hasShifts = plannedSegments.contains { !$0.isExact } || impact.hasCollapsedGaps
        if hasShifts && mode == .streamCopy {
            warnings.append(
                ExportWarning(
                    code: "keyframe_snap",
                    message: "Stream Copy snaps cut points to verified access points without re-encoding, so kept ranges may include extra frames near boundaries."
                )
            )
        }

        if let firstOpenGOPCut, mode == .streamCopy {
            warnings.append(
                ExportWarning(
                    code: "open_gop_cut",
                    message: "Cut at \(TimeFormatting.formatTimecode(firstOpenGOPCut)) aligns to an open-GOP access point with leading frames (e.g. HEVC CRA); initial frames near the boundary may be skipped or glitch in some players."
                )
            )
        }

        var smartCutSummary: SmartCutSummary?
        if mode == .smartCutExperimental && !plannedSegments.isEmpty {
            smartCutSummary = computeSmartCutSummary(
                plannedSegments: plannedSegments,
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

        if container == .mkv && primaryVideo.ambientViewingEnvironment != nil {
            warnings.append(
                ExportWarning(
                    code: "ambient_hdr_metadata",
                    message: "MOV and MP4 preserve the source’s HDR ambient viewing metadata. This metadata is omitted when exporting to MKV."
                )
            )
        }

        // Lossless Rotation override
        let rotationDegreesOverride: Int?
        if session.rotationDeltaDegrees != 0 {
            rotationDegreesOverride = EditSession.normalizeRotation(primaryVideo.rotationDegrees + session.rotationDeltaDegrees)
            if container == .mkv || container == .webm {
                warnings.append(
                    ExportWarning(
                        code: "rotation_container_note",
                        message: "Lossless container display rotation is reliably supported in MP4/MOV/M4V; \(container.displayName) players may ignore display matrix tags."
                    )
                )
            }
        } else {
            rotationDegreesOverride = nil
        }

        if session.stripMetadata {
            warnings.append(
                ExportWarning(
                    code: "strip_metadata",
                    message: "Source container metadata (GPS, camera tags, creation dates) will be stripped from the exported file."
                )
            )
        }

        // Stream mapping decisions respecting explicit audio selection, external tracks & target container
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

        let replaceSourceAudio = session.externalAudioURL != nil && session.replaceSourceAudioWithExternal
        for audio in mediaInfo.audioStreams {
            if replaceSourceAudio {
                streamDecisions.append(
                    StreamMappingDecision(
                        streamIndex: audio.index,
                        codecType: "audio",
                        codecName: audio.displayCodecName,
                        included: false,
                        reason: "Replaced by external audio track"
                    )
                )
                continue
            }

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

        if let extAudioURL = session.externalAudioURL {
            if let extAudio = externalAudioInfo?.primaryAudio {
                let codec = extAudio.codecName.lowercased()
                if !container.supportedAudioCodecs.contains(codec) {
                    blockingIssues.append(
                        .incompatibleStreamForContainer(
                            streamType: "external audio",
                            codec: extAudio.displayCodecName,
                            container: container.displayName
                        )
                    )
                } else {
                    streamDecisions.append(
                        StreamMappingDecision(
                            streamIndex: 10_000 + extAudio.index,
                            codecType: "audio",
                            codecName: extAudio.displayCodecName,
                            included: true,
                            reason: "External audio (\(extAudioURL.lastPathComponent)) copied losslessly"
                        )
                    )
                }
            } else if externalAudioInfo != nil {
                blockingIssues.append(.externalTrackUnsupported("External file “\(extAudioURL.lastPathComponent)” has no readable audio stream."))
            } else {
                blockingIssues.append(.externalTrackUnsupported("Metadata for external audio “\(extAudioURL.lastPathComponent)” is still loading or unavailable."))
            }
        }

        if let extSubURL = session.externalSubtitleURL {
            let subExt = extSubURL.pathExtension.lowercased()
            if !supportedExternalSubtitleExtensions.contains(subExt) {
                blockingIssues.append(.externalTrackUnsupported("Unsupported subtitle format “.\(subExt)”. Use SRT, VTT, ASS, or SSA."))
            } else if container == .webm && subExt != "vtt" {
                blockingIssues.append(.externalTrackUnsupported("WebM only supports WebVTT (.vtt) external subtitles."))
            } else {
                warnings.append(
                    ExportWarning(
                        code: "external_subtitle_mux",
                        message: "External subtitle “\(extSubURL.lastPathComponent)” will be muxed into \(container.displayName) while video and audio remain Stream Copy."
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
            let separate = resolveSeparateSegmentURLs(
                sourceURL: session.sourceURL,
                outputURL: outputURL,
                plannedRanges: plannedCuts.map(\.actualRange),
                labels: plannedLabels,
                containerExt: containerExt,
                segmentFilenameTemplate: segmentFilenameTemplate
            )
            outputFileURLs = separate.urls
            blockingIssues.append(contentsOf: separate.blockingIssues)
        } else {
            outputFileURLs = [outputURL]
        }

        let requestedDuration = effectiveSegments.reduce(CMTime.zero) { CMTimeAdd($0, $1.duration) }
        let plannedDuration = plannedSegments.reduce(CMTime.zero) { CMTimeAdd($0, $1.actualRange.duration) }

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
            plannedSegments: plannedSegments,
            streamDecisions: streamDecisions,
            warnings: warnings,
            blockingIssues: blockingIssues,
            requestedOutputDuration: requestedDuration,
            plannedOutputDuration: plannedDuration,
            estimatedOutputBytes: estimatedBytes,
            smartCutSummary: smartCutSummary,
            rotationDegreesOverride: rotationDegreesOverride,
            stripMetadata: session.stripMetadata,
            externalAudioURL: session.externalAudioURL,
            replaceSourceAudioWithExternal: session.replaceSourceAudioWithExternal,
            externalSubtitleURL: session.externalSubtitleURL,
            segmentLabels: plannedLabels,
            usesCustomOrder: usesCustomOrder,
            impact: impact
        )
    }

    private static func mergeCuts(
        _ cuts: [SegmentCut],
        includingTouching: Bool
    ) -> (merged: [SegmentCut], collapsedRemovedGaps: Int) {
        let sorted = cuts.sorted { $0.actualRange.start < $1.actualRange.start }
        var merged: [SegmentCut] = []
        var collapsedRemovedGaps = 0
        for cut in sorted {
            let start = cut.actualRange.start
            guard let last = merged.last,
                  start < last.actualRange.end || (includingTouching && start == last.actualRange.end) else {
                merged.append(cut)
                continue
            }

            if CMTimeCompare(cut.requestedRange.start, last.requestedRange.end) > 0 {
                collapsedRemovedGaps += 1
            }

            let requestedEnd = cut.requestedRange.end > last.requestedRange.end
                ? cut.requestedRange.end : last.requestedRange.end
            let actualEnd = cut.actualRange.end > last.actualRange.end ? cut.actualRange.end : last.actualRange.end
            merged[merged.count - 1] = SegmentCut(
                requestedRange: CMTimeRange(start: last.requestedRange.start, end: requestedEnd),
                actualRange: CMTimeRange(start: last.actualRange.start, end: actualEnd),
                label: last.label ?? cut.label
            )
        }
        return (merged, collapsedRemovedGaps)
    }

    private static func computeImpact(
        session: EditSession,
        preMergeCuts: [SegmentCut],
        plannedSegments: [PlannedSegment],
        plannedLabels: [String?],
        collapsedGapCount: Int
    ) -> ExportPlanImpact {
        let tolerance = CMTime.fastCutTolerance

        // 1. Detect any removed material restored into actual exported segments
        struct RawRestored {
            let range: CMTimeRange
            let causedGapCollapse: Bool
            let coveringActual: CMTimeRange
        }
        var rawRestored: [RawRestored] = []
        for removed in session.removedRanges {
            for seg in plannedSegments {
                let intersection = CMTimeRangeGetIntersection(removed, otherRange: seg.actualRange)
                guard intersection.isValid, CMTimeCompare(intersection.duration, tolerance) > 0 else {
                    continue
                }
                let coversEntireGap = CMTimeCompare(seg.actualRange.start, CMTimeAdd(removed.start, tolerance)) <= 0
                    && CMTimeCompare(seg.actualRange.end, CMTimeSubtract(removed.end, tolerance)) >= 0
                rawRestored.append(RawRestored(
                    range: intersection,
                    causedGapCollapse: coversEntireGap,
                    coveringActual: seg.actualRange
                ))
            }
        }

        let sortedRaw = rawRestored.sorted { CMTimeCompare($0.range.start, $1.range.start) < 0 }
        var restoredRanges: [RestoredRemovedRange] = []
        for item in sortedRaw {
            if let last = restoredRanges.last,
               CMTimeCompare(item.range.start, CMTimeAdd(last.removedRange.end, tolerance)) <= 0 {
                let mergedEnd = max(last.removedRange.end, item.range.end)
                let mergedRange = CMTimeRange(start: last.removedRange.start, end: mergedEnd)
                let mergedActual = CMTimeRange(
                    start: min(last.coveringActualRange.start, item.coveringActual.start),
                    end: max(last.coveringActualRange.end, item.coveringActual.end)
                )
                restoredRanges[restoredRanges.count - 1] = RestoredRemovedRange(
                    id: last.id,
                    removedRange: mergedRange,
                    causedGapCollapse: last.causedGapCollapse || item.causedGapCollapse,
                    coveringActualRange: mergedActual
                )
            } else {
                restoredRanges.append(RestoredRemovedRange(
                    removedRange: item.range,
                    causedGapCollapse: item.causedGapCollapse,
                    coveringActualRange: item.coveringActual
                ))
            }
        }
        let totalRestoredDuration = restoredRanges.reduce(CMTime.zero) {
            CMTimeAdd($0, $1.removedRange.duration)
        }

        // 2. Collect boundary shifts (using pre-merge cuts when a gap collapsed so shifts aren't masked)
        var boundaryShifts: [BoundaryShiftDetail] = []
        var maxShift = CMTime.zero
        if collapsedGapCount > 0 {
            for (idx, cut) in preMergeCuts.enumerated() {
                let startDelta = CMTimeSubtract(cut.actualRange.start, cut.requestedRange.start)
                let endDelta = CMTimeSubtract(cut.actualRange.end, cut.requestedRange.end)
                let absStart = CMTimeAbsoluteValue(startDelta)
                let absEnd = CMTimeAbsoluteValue(endDelta)
                maxShift = max(maxShift, max(absStart, absEnd))
                if CMTimeCompare(absStart, tolerance) > 0 || CMTimeCompare(absEnd, tolerance) > 0 {
                    boundaryShifts.append(BoundaryShiftDetail(
                        segmentIndex: idx,
                        requestedRange: cut.requestedRange,
                        actualRange: cut.actualRange,
                        startDelta: startDelta,
                        endDelta: endDelta,
                        label: cut.label
                    ))
                }
            }
        } else {
            for seg in plannedSegments where !seg.isExact {
                let absStart = CMTimeAbsoluteValue(seg.startDelta)
                let absEnd = CMTimeAbsoluteValue(seg.endDelta)
                maxShift = max(maxShift, max(absStart, absEnd))
                let label = seg.index < plannedLabels.count ? plannedLabels[seg.index] : nil
                boundaryShifts.append(BoundaryShiftDetail(
                    segmentIndex: seg.index,
                    requestedRange: seg.requestedRange,
                    actualRange: seg.actualRange,
                    startDelta: seg.startDelta,
                    endDelta: seg.endDelta,
                    label: label
                ))
            }
        }

        return ExportPlanImpact(
            restoredRemovedRanges: restoredRanges,
            boundaryShifts: boundaryShifts,
            collapsedGapCount: collapsedGapCount,
            totalRestoredDuration: totalRestoredDuration,
            maxBoundaryShift: maxShift
        )
    }

    private static func resolveSeparateSegmentURLs(
        sourceURL: URL,
        outputURL: URL,
        plannedRanges: [CMTimeRange],
        labels: [String?],
        containerExt: String,
        segmentFilenameTemplate: String?
    ) -> (urls: [URL], blockingIssues: [ExportBlockingIssue]) {
        let folder = outputURL.hasDirectoryPath ? outputURL : outputURL.deletingLastPathComponent()
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        let hasLabels = labels.contains { $0?.isEmpty == false }
        let effectiveTemplate = segmentFilenameTemplate ?? (hasLabels ? "{name}_part{index}_{label}" : nil)

        var usedNames = Set<String>()
        let urls = plannedRanges.enumerated().map { idx, range in
            let label = idx < labels.count ? labels[idx] : nil
            var filename: String
            if let effectiveTemplate {
                filename = AppSettings.renderFilename(
                    template: effectiveTemplate,
                    sourceStem: stem,
                    index: idx + 1,
                    label: label,
                    start: range.start,
                    end: range.end,
                    ext: containerExt
                )
            } else {
                filename = String(format: "%@_part%02d.%@", stem, idx + 1, containerExt)
            }
            if !usedNames.insert(filename.lowercased()).inserted {
                let base = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
                filename = "\(base)_\(idx + 1).\(containerExt)"
                usedNames.insert(filename.lowercased())
            }
            return folder.appendingPathComponent(filename)
        }

        var issues: [ExportBlockingIssue] = []
        if urls.contains(where: { OutputFiles.sameFile($0, sourceURL) }) {
            issues.append(.outputMatchesSource)
        }
        if outputURL.hasDirectoryPath, let collision = OutputFiles.firstExisting(urls) {
            issues.append(.destinationExists(collision))
        }
        return (urls, issues)
    }

    private static func makeAudioPlan(
        session: EditSession,
        mediaInfo: MediaInfo,
        segments: [VideoSegment],
        outputURL: URL,
        operation: ExportOperation,
        mode: ExportMode,
        segmentFilenameTemplate: String?,
        audioConversion: AudioConversionSettings?,
        usesCustomOrder: Bool,
        blockingIssues: [ExportBlockingIssue],
        warnings: [ExportWarning]
    ) -> ExportPlan {
        var issues = blockingIssues
        var warns = warnings
        var decisions: [StreamMappingDecision] = []

        let isConverting = (mode == .audioConvert)
        let resolvedMode: ExportMode = isConverting ? .audioConvert : .streamCopy
        let conv = isConverting ? (audioConversion ?? AudioConversionSettings()) : nil

        for v in mediaInfo.videoStreams {
            decisions.append(
                StreamMappingDecision(
                    streamIndex: v.index,
                    codecType: "video",
                    codecName: v.displayCodecName,
                    included: false,
                    reason: isConverting ? "Omitted for audio conversion" : "Omitted for audio-only extraction"
                )
            )
        }

        let selectedAudio = mediaInfo.audioStreams.filter { session.isAudioStreamSelected($0.index) }
        for audio in mediaInfo.audioStreams {
            let selected = session.isAudioStreamSelected(audio.index)
            let includedReason: String
            if let conv {
                includedReason = "Audio track converted to \(conv.shortDescription)"
            } else if mediaInfo.isAudioOnly && operation != .extractAudio {
                includedReason = "Audio track copied losslessly"
            } else {
                includedReason = "Audio track extracted losslessly"
            }
            decisions.append(
                StreamMappingDecision(
                    streamIndex: audio.index,
                    codecType: "audio",
                    codecName: audio.displayCodecName,
                    included: selected,
                    reason: selected ? includedReason : "Deselected by user"
                )
            )
        }

        if selectedAudio.isEmpty {
            issues.append(.noAudioStreamsSelected)
        }

        let ext: String
        let preserveCoverArt: Bool
        let hasCoverArt = mediaInfo.attachedPictureStream != nil

        if let conv {
            ext = conv.format.fileExtension
            let encoders = AudioEncoderResolver.shared.encoders(ffmpegURL: ToolLocator.locate("ffmpeg"))
            issues += conv.validationErrors(for: selectedAudio, encoders: encoders).map(ExportBlockingIssue.audioSettingsUnsupported)
            preserveCoverArt = conv.preserveCoverArt && !session.stripMetadata && hasCoverArt && conv.format.supportsCoverArt
            if conv.preserveCoverArt && !session.stripMetadata && hasCoverArt && !conv.format.supportsCoverArt {
                warns.append(
                    ExportWarning(
                        code: "cover_art_unsupported",
                        message: "Embedded cover art cannot be preserved in \(conv.format.displayName) and will be omitted."
                    )
                )
            }
            if conv.requiresOpusResampleTo48k {
                warns.append(
                    ExportWarning(
                        code: "opus_resample_48k",
                        message: "Opus does not support \(conv.sampleRate.displayName) natively; output will be resampled to 48 kHz."
                    )
                )
            }
            if conv.format == .opus, conv.sampleRate == .source,
               selectedAudio.contains(where: { $0.sampleRate.map { !AudioConversionSettings.opusSupportedSampleRates.contains($0) } ?? true }) {
                warns.append(ExportWarning(code: "opus_source_resample", message: "Unsupported source rates will be resampled to 48 kHz for Opus. Opus files always use a 48 kHz decoding clock."))
            } else if conv.format == .opus {
                warns.append(ExportWarning(code: "opus_decode_rate", message: "Opus files use a 48 kHz decoding clock even when encoded from a lower sample rate."))
            }
            if conv.sampleRate == .source && conv.format != .opus {
                for stream in selectedAudio {
                    if let rate = stream.sampleRate, let target = conv.resolvedSampleRate(sourceRate: rate), target != rate {
                        warns.append(ExportWarning(code: "audio_source_resample", message: "Audio track #\(stream.index) will be resampled from \(rate) Hz to \(target) Hz because the encoder does not support its source rate."))
                    }
                }
            }
            if conv.loudnessNormalization.enabled {
                warns.append(
                    ExportWarning(
                        code: "loudnorm_two_pass",
                        message: String(
                            format: "Loudness normalization (EBU R128, %.1f LUFS / %.1f dBTP) analyzes each output track separately. Silence or very short tracks may use dynamic normalization.",
                            conv.loudnessNormalization.targetLUFS,
                            conv.loudnessNormalization.truePeakDBTP
                        )
                    )
                )
            }
        } else {
            if mediaInfo.isAudioOnly && operation != .extractAudio {
                let requestedExt = outputURL.hasDirectoryPath ? "" : outputURL.pathExtension.lowercased()
                let compatibleWithRequested = !requestedExt.isEmpty
                    && !selectedAudio.isEmpty
                    && selectedAudio.allSatisfy { AudioExtractContainer.isCompatible(codecName: $0.codecName, containerExtension: requestedExt) }
                    && (selectedAudio.count == 1 || AudioExtractContainer.supportsMultipleAudioStreams(requestedExt))
                if compatibleWithRequested {
                    ext = requestedExt
                } else {
                    ext = AudioExtractContainer.preferred(for: selectedAudio)?.fileExtension ?? mediaInfo.containerExtension
                }
            } else {
                ext = AudioExtractContainer.preferred(for: selectedAudio)?.fileExtension ?? "m4a"
            }
            preserveCoverArt = !session.stripMetadata && hasCoverArt && AudioExtractContainer.containerSupportsCoverArt(ext)
            if hasCoverArt && !session.stripMetadata && !preserveCoverArt {
                warns.append(ExportWarning(code: "cover_art_unsupported", message: "Embedded cover art cannot be preserved in \(ext.uppercased()) and will be omitted."))
            }
        }

        if operation != .separateSegments, !outputURL.pathExtension.isEmpty {
            let actualExtension = outputURL.pathExtension.lowercased()
            let isAIFFAlias = ext == "aiff" && actualExtension == "aif"
            if actualExtension != ext && !isAIFFAlias {
                issues.append(.audioSettingsUnsupported("The destination must use the .\(ext) extension for the selected audio format."))
            }
        }

        if session.stripMetadata {
            warns.append(
                ExportWarning(
                    code: "strip_metadata",
                    message: "Source container metadata and embedded cover art will be stripped from the exported file."
                )
            )
        }

        let isTrimmed = segments.contains { AudioCutTiming.isTrimmed($0.sourceRange, in: session.sourceRange) }
        if (isTrimmed || !mediaInfo.isAudioOnly) && !session.stripMetadata && !mediaInfo.chapters.isEmpty {
            warns.append(ExportWarning(code: "audio_edited_chapters", message: "Embedded chapters will be omitted when extracting or editing audio because their original timeline may no longer match."))
        }
        let needsPacketBoundaries = !isConverting && isTrimmed && selectedAudio.contains { !$0.supportsLosslessSampleTrimming }
        if needsPacketBoundaries {
            warns.append(ExportWarning(
                code: "audio_packet_boundaries",
                message: "Stream Copy retains only whole compressed audio packets within the selected ranges. Boundaries may move inward. Use Convert Audio for sample-level cuts."
            ))
            if mediaInfo.audioPacketIndex == nil {
                warns.append(ExportWarning(code: "audio_packet_estimate", message: "The packet boundaries and final duration will be verified before exporting. The preview duration is an estimate."))
            }
        }
        let hasInteriorMP3Cut = !isConverting
            && selectedAudio.contains { $0.codecName.lowercased() == "mp3" }
            && segments.contains { $0.sourceRange.start > session.sourceRange.start }
        if hasInteriorMP3Cut {
            warns.append(ExportWarning(
                code: "mp3_bit_reservoir",
                message: "MP3 frames use a bit reservoir that can reference prior frames. An interior Stream Copy cut may have ~20–30 ms of muted or attenuated audio at the start of the cut segment. Use Convert Audio for seamless cuts."
            ))
        }
        if !isConverting && isTrimmed && selectedAudio.contains(where: \.supportsLosslessSampleTrimming) {
            warns.append(ExportWarning(
                code: "audio_lossless_sample_trim",
                message: "PCM and FLAC cuts are made at sample boundaries using their original lossless codecs, preserving the PCM values. FLAC headers are rebuilt."
            ))
            if let encoders = AudioEncoderResolver.shared.encoders(ffmpegURL: ToolLocator.locate("ffmpeg")) {
                for stream in selectedAudio where stream.supportsLosslessSampleTrimming && !encoders.contains(stream.codecName) {
                    issues.append(.audioSettingsUnsupported("The installed FFmpeg lacks the \(stream.codecName) encoder required for lossless sample-level cuts."))
                }
            }
        }
        let plannedSegments = segments.enumerated().map { idx, seg -> PlannedSegment in
            var actual = seg.sourceRange
            if !isConverting && !selectedAudio.isEmpty &&
                (!needsPacketBoundaries || mediaInfo.audioPacketIndex != nil) {
                if let resolved = AudioCutTiming.actualRange(
                    for: seg.sourceRange, sourceRange: session.sourceRange,
                    source: mediaInfo, streams: selectedAudio, index: mediaInfo.audioPacketIndex
                ) {
                    actual = resolved
                } else {
                    issues.append(.audioCutUnavailable("Segment \(idx + 1) has no verified whole audio packet for one or more selected tracks."))
                }
            }
            return PlannedSegment(index: idx, requestedRange: seg.sourceRange, actualRange: actual)
        }
        let plannedLabels = segments.map(\.label)
        var duration = plannedSegments.reduce(CMTime.zero) { CMTimeAdd($0, $1.actualRange.duration) }
        let requestedDuration = segments.reduce(CMTime.zero) { CMTimeAdd($0, $1.sourceRange.duration) }
        if isConverting && !selectedAudio.isEmpty {
            let groups = operation == .separateSegments ? plannedSegments.map { [$0] } : [plannedSegments]
            var availableSeconds = 0.0
            var hasStaggeredTracks = false
            for group in groups {
                let rawDurations = AudioCutTiming.decodedDurations(
                    segments: group, sourceRange: session.sourceRange, source: mediaInfo, streams: selectedAudio
                )
                if rawDurations.values.contains(where: { $0 <= 0 }) {
                    issues.append(.audioCutUnavailable("One or more selected audio tracks contain no samples in the chosen range."))
                }
                let syncInfo = AudioCutTiming.synchronizedDurations(
                    segments: group, sourceRange: session.sourceRange, source: mediaInfo, streams: selectedAudio
                )
                hasStaggeredTracks = hasStaggeredTracks || syncInfo.hasStaggeredTracks
                availableSeconds += syncInfo.trackDurations.values.max() ?? 0
            }
            if hasStaggeredTracks {
                warns.append(ExportWarning(
                    code: "audio_multitrack_sync_pad",
                    message: "Selected audio tracks have different start or end offsets; silence padding will be added during conversion to preserve track synchronization."
                ))
            }
            if availableSeconds < duration.seconds - 0.002 {
                warns.append(ExportWarning(code: "audio_track_coverage", message: "Selected audio tracks do not cover the entire timeline. Audio output is limited to the available samples."))
                duration = CMTime(seconds: availableSeconds, preferredTimescale: 1_000_000)
            }
        }
        if !isConverting && !mediaInfo.isAudioOnly && duration < CMTimeSubtract(requestedDuration, .fastCutTolerance) {
            warns.append(ExportWarning(code: "audio_track_coverage", message: "The available audio and complete packet boundaries are shorter than the selected video timeline."))
        }

        if let conv, (conv.fadeInSeconds > 0 || conv.fadeOutSeconds > 0), !plannedSegments.isEmpty {
            let referenceDur: Double
            if operation == .separateSegments {
                referenceDur = plannedSegments.map { $0.actualRange.duration.seconds }.min() ?? duration.seconds
            } else {
                referenceDur = duration.seconds
            }
            if referenceDur > 0 && (conv.fadeInSeconds + conv.fadeOutSeconds) >= referenceDur {
                warns.append(
                    ExportWarning(
                        code: "fade_clamped",
                        message: "Fade-in and fade-out durations exceed the output length and will be scaled to fit."
                    )
                )
            }
        }

        if operation != .separateSegments && plannedSegments.count > 1 {
            warns.append(
                ExportWarning(
                    code: "audio_concat",
                    message: isConverting
                        ? "Multiple kept segments will be joined seamlessly before audio conversion."
                        : "Multiple kept segments will be joined losslessly into a single audio file."
                )
            )
        }

        let outputFileURLs: [URL]
        if operation == .separateSegments {
            let separate = resolveSeparateSegmentURLs(
                sourceURL: session.sourceURL,
                outputURL: outputURL,
                plannedRanges: plannedSegments.map(\.actualRange),
                labels: plannedLabels,
                containerExt: ext,
                segmentFilenameTemplate: segmentFilenameTemplate
            )
            outputFileURLs = separate.urls
            issues.append(contentsOf: separate.blockingIssues)
        } else {
            outputFileURLs = [outputURL]
        }

        let estimatedBytes: Int64?
        if let conv, duration.seconds > 0 {
            let bps = conv.estimatedBitrateBps(source: selectedAudio)
            estimatedBytes = bps > 0 ? Int64((bps / 8.0) * duration.seconds) : nil
        } else {
            let totalAudioBitrate = selectedAudio.compactMap(\.bitRate).reduce(0, +)
            if totalAudioBitrate > 0 && duration.seconds > 0 {
                estimatedBytes = Int64((Double(totalAudioBitrate) / 8.0) * duration.seconds)
            } else if mediaInfo.isAudioOnly, let fileSize = mediaInfo.fileSize, fileSize > 0, mediaInfo.duration.seconds > 0 {
                let ratio = min(1.05, max(0.0, duration.seconds / mediaInfo.duration.seconds))
                estimatedBytes = Int64((Double(fileSize) * ratio).rounded())
            } else {
                estimatedBytes = nil
            }
        }

        return ExportPlan(
            sourceURL: session.sourceURL,
            outputURL: outputURL,
            outputFileURLs: outputFileURLs,
            operation: operation,
            mode: resolvedMode,
            containerExtension: ext,
            plannedSegments: plannedSegments,
            streamDecisions: decisions,
            warnings: warns,
            blockingIssues: issues,
            requestedOutputDuration: requestedDuration,
            plannedOutputDuration: duration,
            estimatedOutputBytes: estimatedBytes,
            stripMetadata: session.stripMetadata,
            segmentLabels: plannedLabels,
            usesCustomOrder: usesCustomOrder,
            impact: computeImpact(
                session: session, preMergeCuts: [], plannedSegments: plannedSegments,
                plannedLabels: plannedLabels, collapsedGapCount: 0
            ),
            audioConversion: conv,
            preserveCoverArt: preserveCoverArt,
            isAudioOnlyOutput: true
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
            copyEnd = keyframeIndex.endBoundary(atOrBefore: end).map {
                $0.isApproximatelyEqual(to: end) ? end : $0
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
        if !ext.isEmpty {
            return OutputContainer(rawValue: ext)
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
