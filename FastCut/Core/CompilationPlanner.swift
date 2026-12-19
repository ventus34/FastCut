import CoreMedia
import Foundation

public struct CompilationPlanner: Sendable {
    public static func makePlan(
        clips: [CompilationClip],
        outputURL: URL,
        exportMode: CompilationExportMode = .streamCopy,
        chapterMode: CompilationChapterMode = .none,
        normalization: CompilationNormalizationSettings = CompilationNormalizationSettings(),
        ffmpegAvailable: Bool,
        additionalProtectedInputURLs: [URL] = []
    ) -> CompilationExportPlan {
        let includedClips = clips.filter(\.isIncluded)
        var generalBlocking: [String] = []
        var issues: [CompilationCompatibilityIssue] = []

        if !ffmpegAvailable {
            generalBlocking.append("FFmpeg executable was not found.")
        }

        if includedClips.isEmpty {
            generalBlocking.append("Include at least one clip to export.")
        }

        let resolvedExt = resolveExtension(outputURL: outputURL, firstClip: includedClips.first ?? clips.first)
        let targetContainer = OutputContainer(rawValue: resolvedExt)
        let inputURLs = (clips.flatMap { [$0.url] + $0.externalTrackURLs } + additionalProtectedInputURLs)
            .map(\.standardizedFileURL)
        var seenInputs = Set<URL>()
        let allInputURLs = inputURLs.filter { seenInputs.insert($0).inserted }
        var inputIdentities: [URL: CacheFileIdentity] = [:]

        for input in allInputURLs where OutputFiles.sameFile(input, outputURL) {
            generalBlocking.append("Output path cannot overwrite “\(input.lastPathComponent)”.")
        }
        for clip in includedClips {
            let name = clip.url.lastPathComponent
            if let info = clip.mediaInfo {
                inputIdentities[clip.url] = info.fileIdentity ?? CacheFileIdentity.compute(for: clip.url)
            }
            if clip.isMissing {
                generalBlocking.append("“\(clip.url.lastPathComponent)” is offline — locate or exclude it.")
            } else if let error = clip.probeError {
                generalBlocking.append("“\(clip.url.lastPathComponent)” failed to probe: \(error)")
            } else if clip.mediaInfo == nil {
                generalBlocking.append("Waiting for “\(clip.url.lastPathComponent)” metadata to load…")
            } else if clip.keptSegmentCount == 0 {
                generalBlocking.append("“\(clip.url.lastPathComponent)” has no kept segments — exclude it or restore a segment.")
            }
            if let session = clip.session, session.sourceURL.standardizedFileURL != clip.url {
                generalBlocking.append("The edits for “\(name)” refer to another source file. Reopen or relink the clip.")
            }
            if let audio = clip.session?.externalAudioURL?.standardizedFileURL {
                let identity = inputIdentities[audio] ?? CacheFileIdentity.compute(for: audio)
                inputIdentities[audio] = identity
                if identity == nil || clip.offlineExternalAudioReference != nil {
                    generalBlocking.append("External audio “\(audio.lastPathComponent)” for “\(name)” is offline — locate or remove it.")
                } else if exportMode == .streamCopy {
                    issues.append(CompilationCompatibilityIssue(
                        clipID: clip.id, clipName: name, shortBadge: "External audio",
                        message: "External audio in a compilation requires Normalize & Encode, or export the clip individually.",
                        isBlockingForStreamCopy: true
                    ))
                }
            }
            if let subtitle = clip.session?.externalSubtitleURL?.standardizedFileURL {
                if !FileManager.default.fileExists(atPath: subtitle.path) || clip.offlineExternalSubtitleReference != nil {
                    generalBlocking.append("External subtitles “\(subtitle.lastPathComponent)” for “\(name)” are offline — locate or remove them.")
                } else {
                    generalBlocking.append("“\(name)” has external subtitles. Compilation does not yet support those tracks. Export the clip individually, remove the attachment or exclude the clip.")
                }
            }
        }

        var totalDuration = CMTime.zero
        var totalSegments = 0
        var totalBytes: Int64 = 0
        var hasAllSizes = !includedClips.isEmpty

        let probedIncluded = includedClips.compactMap { clip -> (CompilationClip, MediaInfo)? in
            guard let info = clip.mediaInfo, !clip.isMissing else { return nil }
            return (clip, info)
        }

        let hasVideoClips = probedIncluded.contains { !$0.1.isAudioOnly }
        let hasAudioOnlyClips = probedIncluded.contains { $0.1.isAudioOnly }
        if hasVideoClips && hasAudioOnlyClips {
            generalBlocking.append("Cannot mix video and audio-only clips in the same compilation.")
        }
        let isAudioOnlyCompilation = !hasVideoClips && hasAudioOnlyClips
        if isAudioOnlyCompilation && exportMode == .normalizeEncode {
            generalBlocking.append("Normalize & Encode is only supported for video compilations. Switch to Lossless Stream Copy for audio-only clips.")
        }

        var plannedDurationOverrides: [UUID: CMTime] = [:]
        if exportMode == .streamCopy && hasVideoClips {
            for (clip, info) in probedIncluded where clip.isEdited && !info.isAudioOnly && clip.keptSegmentCount > 0 {
                if clip.requiresKeyframeIndex && !clip.hasVerifiedKeyframeIndex {
                    if let error = clip.keyframeIndexError {
                        generalBlocking.append("Could not index “\(clip.url.lastPathComponent)”: \(error). Use Normalize & Encode or retry the index.")
                    } else {
                        generalBlocking.append("Waiting for verified keyframes for “\(clip.url.lastPathComponent)” before Stream Copy.")
                    }
                    continue
                }
                // Unsupported external tracks already have their own actionable issue above.
                if clip.externalTrackURLs.isEmpty {
                    let singlePlan = makeStreamCopyClipPlan(
                        clip: clip, mediaInfo: info, outputURL: outputURL,
                        outputContainer: targetContainer, ffmpegAvailable: ffmpegAvailable
                    )
                    for blocking in singlePlan.blockingIssues {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id, clipName: clip.url.lastPathComponent,
                            shortBadge: "Cut plan", message: blocking.message,
                            isBlockingForStreamCopy: true
                        ))
                    }
                    if singlePlan.plannedOutputDuration.isValidNumeric && singlePlan.plannedOutputDuration > .zero {
                        plannedDurationOverrides[clip.id] = singlePlan.plannedOutputDuration
                    }
                    if singlePlan.impact.hasCollapsedGaps || singlePlan.warnings.contains(where: { $0.code == "gop_merge" }) {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: "GOP Collapse",
                            message: "A removed section is shorter than one GOP, so Stream Copy will keep that section (\(TimeFormatting.formatTimecode(singlePlan.plannedOutputDuration)) instead of \(TimeFormatting.formatTimecode(clip.effectiveDuration))). Switch to Normalize & Encode for exact cuts.",
                            isBlockingForStreamCopy: false
                        ))
                    } else if singlePlan.warnings.contains(where: { $0.code == "keyframe_snap" }) {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: "Keyframe snap",
                            message: "Stream Copy aligns cuts to keyframes (\(TimeFormatting.formatTimecode(singlePlan.plannedOutputDuration)) instead of \(TimeFormatting.formatTimecode(clip.effectiveDuration))).",
                            isBlockingForStreamCopy: false
                        ))
                    }
                    if let openGOP = singlePlan.warnings.first(where: { $0.code == "open_gop_cut" }) {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: "Open GOP",
                            message: openGOP.message,
                            isBlockingForStreamCopy: false
                        ))
                    }
                }
            }
        }

        if exportMode == .normalizeEncode && hasVideoClips {
            for (clip, info) in probedIncluded {
                guard let v = info.primaryVideo else { continue }
                let isHDR = v.hdrFormat != .sdr
                let isHighBitDepth = (v.bitDepth ?? 8) > 8
                if let reason = normalizationColorBlockingReason(for: v) {
                    generalBlocking.append("“\(clip.url.lastPathComponent)”: \(reason)")
                } else if isHDR || isHighBitDepth {
                    let label = isHDR ? (v.hdrFormat.badgeText ?? "HDR") : "\(v.bitDepth ?? 10)-bit"
                    issues.append(CompilationCompatibilityIssue(
                        clipID: clip.id,
                        clipName: clip.url.lastPathComponent,
                        shortBadge: "HDR→8-bit",
                        message: "Normalize & Encode converts \(label) to 8-bit SDR (BT.709). HDR uses tone mapping. Use Stream Copy to retain the original HDR.",
                        isBlockingForStreamCopy: false
                    ))
                }
            }
        }

        for clip in includedClips {
            let eff = plannedDurationOverrides[clip.id] ?? clip.effectiveDuration
            if eff.isValidNumeric && eff > .zero {
                totalDuration = CMTimeAdd(totalDuration, eff)
            }
            totalSegments += clip.keptSegmentCount
            if let size = clip.mediaInfo?.fileSize, size > 0 {
                let origSec = clip.originalDuration.seconds
                if origSec > 0.01 {
                    let ratio = min(1.0, max(0.0, eff.seconds / origSec))
                    totalBytes += Int64((Double(size) * ratio).rounded())
                } else {
                    totalBytes += size
                }
            } else {
                hasAllSizes = false
            }
        }

        // Container check for video compilations
        if !isAudioOnlyCompilation, targetContainer == nil && !probedIncluded.isEmpty {
            generalBlocking.append("Output container “.\(resolvedExt)” is not supported for video compilation.")
        }
        if exportMode == .normalizeEncode, let targetContainer,
           !targetContainer.supportedVideoCodecs.contains(normalization.codec.rawValue)
                || !targetContainer.supportedAudioCodecs.contains("aac") {
            generalBlocking.append("\(targetContainer.displayName) cannot contain \(normalization.codec.displayName) and AAC. Choose MP4, MOV or MKV for normalization.")
        }

        // Stream Copy compatibility checks
        if let (refClip, refInfo) = probedIncluded.first {
            if isAudioOnlyCompilation {
                let supportedAudioExts: Set<String> = ["mp3", "m4a", "aac", "flac", "wav", "opus", "ogg", "oga", "aiff", "aif", "mka", "ac3", "eac3", "mov"]
                if !supportedAudioExts.contains(resolvedExt) {
                    generalBlocking.append("Output container “.\(resolvedExt)” is not supported for audio compilation.")
                }
                let refAudios = selectedAudioStreams(for: refClip, in: refInfo)
                for (clip, info) in probedIncluded {
                    if !info.isAudioOnly {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: "Type",
                            message: "Cannot mix video and audio-only clips in a compilation.",
                            isBlockingForStreamCopy: true
                        ))
                        continue
                    }
                    let clipAudios = selectedAudioStreams(for: clip, in: info)
                    if clipAudios.count != refAudios.count {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: "Audio",
                            message: "Audio track count differs (\(clipAudios.count) vs \(refAudios.count)).",
                            isBlockingForStreamCopy: true
                        ))
                    } else {
                        for (aIdx, (a, refA)) in zip(clipAudios, refAudios).enumerated() {
                            if a.codecName.lowercased() != refA.codecName.lowercased()
                                || a.sampleRate != refA.sampleRate
                                || a.channels != refA.channels
                                || a.channelLayout != refA.channelLayout
                                || a.bitDepth != refA.bitDepth {
                                issues.append(CompilationCompatibilityIssue(
                                    clipID: clip.id,
                                    clipName: clip.url.lastPathComponent,
                                    shortBadge: "Audio",
                                    message: "Audio #\(aIdx + 1) differs (\(a.detailDescription) vs \(refA.detailDescription)).",
                                    isBlockingForStreamCopy: true
                                ))
                            }
                        }
                    }
                }
            } else if let refVideo = refInfo.primaryVideo {
                let refRotation = refClip.effectiveRotationDegrees
                let refAudios = selectedAudioStreams(for: refClip, in: refInfo)

                if let targetContainer {
                    if !targetContainer.supportedVideoCodecs.contains(refVideo.codecName.lowercased()) {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: refClip.id,
                            clipName: refClip.url.lastPathComponent,
                            shortBadge: "Codec",
                            message: "\(refVideo.displayCodecName) is incompatible with \(targetContainer.displayName) container.",
                            isBlockingForStreamCopy: true
                        ))
                    }
                    for (aIdx, refAudio) in refAudios.enumerated() {
                        if !targetContainer.supportedAudioCodecs.contains(refAudio.codecName.lowercased()) {
                            issues.append(CompilationCompatibilityIssue(
                                clipID: refClip.id,
                                clipName: refClip.url.lastPathComponent,
                                shortBadge: "Audio",
                                message: "Audio #\(aIdx + 1) (\(refAudio.displayCodecName)) is incompatible with \(targetContainer.displayName).",
                                isBlockingForStreamCopy: true
                            ))
                        }
                    }
                }

                for (clip, info) in probedIncluded {
                    guard let v = info.primaryVideo else {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: "No video",
                            message: "Clip has no video stream.",
                            isBlockingForStreamCopy: true
                        ))
                        continue
                    }

                    if (clip.session?.rotationDeltaDegrees ?? 0) != 0 && !["mp4", "mov", "m4v"].contains(resolvedExt) {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: "Rotation",
                            message: "\(resolvedExt.uppercased()) cannot apply lossless rotation tags — use MP4/MOV or Normalize.",
                            isBlockingForStreamCopy: true
                        ))
                    }

                    if v.codecName.lowercased() != refVideo.codecName.lowercased() {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: "Codec",
                            message: "Codec differs (\(v.displayCodecName) vs \(refVideo.displayCodecName)).",
                            isBlockingForStreamCopy: true
                        ))
                    }

                    if v.width != refVideo.width || v.height != refVideo.height {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: "Resolution",
                            message: "Resolution differs (\(v.width)×\(v.height) vs \(refVideo.width)×\(refVideo.height)).",
                            isBlockingForStreamCopy: true
                        ))
                    }

                    let clipRotation = clip.effectiveRotationDegrees
                    if (clipRotation - refRotation) % 360 != 0 {
                        let badge = (abs(clipRotation - refRotation) % 180 == 90) ? "Orientation" : "Rotation"
                        let clipLabel = (clipRotation % 180 != 0) ? "Rotated \(clipRotation)°" : "\(clipRotation)°"
                        let refLabel = (refRotation % 180 != 0) ? "Rotated \(refRotation)°" : "\(refRotation)°"
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: badge,
                            message: "Orientation differs (\(clipLabel) vs \(refLabel)).",
                            isBlockingForStreamCopy: true
                        ))
                    }

                    if v.pixelFormat != refVideo.pixelFormat || v.bitDepth != refVideo.bitDepth {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: "Pixel fmt",
                            message: "Pixel format or bit depth differs (\(v.pixelFormat ?? "?") vs \(refVideo.pixelFormat ?? "?")).",
                            isBlockingForStreamCopy: true
                        ))
                    }

                    let hasHDR = v.hdrFormat != .sdr || refVideo.hdrFormat != .sdr
                    let colorMetadata: [(String, String?, String?)] = [
                        ("color transfer", v.colorTransfer, refVideo.colorTransfer),
                        ("color primaries", v.colorPrimaries, refVideo.colorPrimaries),
                        ("color matrix", v.colorSpace, refVideo.colorSpace),
                        ("color range", v.colorRange, refVideo.colorRange)
                    ]
                    var diffFields = colorMetadata.compactMap { name, val, refVal -> String? in
                        let vNorm = val == "unknown" ? nil : val
                        let rNorm = refVal == "unknown" ? nil : refVal
                        guard vNorm != rNorm, hasHDR || (vNorm != nil && rNorm != nil) else { return nil }
                        return name
                    }
                    if v.hdrFormat != refVideo.hdrFormat { diffFields.append("HDR format") }
                    if v.dolbyVisionConfiguration != refVideo.dolbyVisionConfiguration { diffFields.append("Dolby Vision") }
                    if !diffFields.isEmpty {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: "Color/HDR",
                            message: "Color metadata differs (\(diffFields.joined(separator: ", "))).",
                            isBlockingForStreamCopy: true
                        ))
                    }

                    if v.timeBase.doubleValue != refVideo.timeBase.doubleValue {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: "Time base",
                            message: "Video time base differs (\(v.timeBase) vs \(refVideo.timeBase)).",
                            isBlockingForStreamCopy: true
                        ))
                    }

                    let clipAudios = selectedAudioStreams(for: clip, in: info)
                    if clipAudios.count != refAudios.count {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: "Audio",
                            message: "Audio track count differs (\(clipAudios.count) vs \(refAudios.count)).",
                            isBlockingForStreamCopy: true
                        ))
                    } else {
                        for (aIdx, (a, refA)) in zip(clipAudios, refAudios).enumerated() {
                            if a.codecName.lowercased() != refA.codecName.lowercased()
                                || a.sampleRate != refA.sampleRate
                                || a.channels != refA.channels {
                                issues.append(CompilationCompatibilityIssue(
                                    clipID: clip.id,
                                    clipName: clip.url.lastPathComponent,
                                    shortBadge: "Audio",
                                    message: "Audio #\(aIdx + 1) differs (\(a.detailDescription) vs \(refA.detailDescription)).",
                                    isBlockingForStreamCopy: true
                                ))
                            }
                            if a.timeBase?.doubleValue != refA.timeBase?.doubleValue {
                                issues.append(CompilationCompatibilityIssue(
                                    clipID: clip.id,
                                    clipName: clip.url.lastPathComponent,
                                    shortBadge: "Time base",
                                    message: "Audio #\(aIdx + 1) time base differs (\(a.timeBase?.description ?? "?") vs \(refA.timeBase?.description ?? "?")).",
                                    isBlockingForStreamCopy: true
                                ))
                            }
                        }
                    }

                    if let fps = v.nominalFPS, let refFPS = refVideo.nominalFPS, abs(fps - refFPS) > 0.25 {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: "FPS",
                            message: "Frame rate differs (\(TimeFormatting.formatFPS(fps)) vs \(TimeFormatting.formatFPS(refFPS))).",
                            isBlockingForStreamCopy: false
                        ))
                    }

                    if !info.auxiliaryStreams.isEmpty {
                        issues.append(CompilationCompatibilityIssue(
                            clipID: clip.id,
                            clipName: clip.url.lastPathComponent,
                            shortBadge: "Aux",
                            message: "Auxiliary/subtitle tracks (\(info.auxiliaryStreams.count)) will be omitted during compilation.",
                            isBlockingForStreamCopy: false
                        ))
                    }
                }
            }
        }

        let targetSpec = resolveNormalizationTarget(
            probedIncluded: probedIncluded,
            normalization: normalization
        )

        return CompilationExportPlan(
            clips: includedClips,
            allInputURLs: allInputURLs,
            outputURL: outputURL,
            containerExtension: resolvedExt,
            exportMode: exportMode,
            chapterMode: chapterMode,
            normalization: normalization,
            resolvedTargetWidth: targetSpec.width,
            resolvedTargetHeight: targetSpec.height,
            resolvedTargetFPS: targetSpec.fps,
            totalDuration: totalDuration,
            totalSegmentCount: totalSegments,
            estimatedOutputBytes: hasAllSizes ? totalBytes : nil,
            issues: issues,
            generalBlockingIssues: generalBlocking,
            inputIdentities: inputIdentities
        )
    }

    public static func selectedAudioStreams(for clip: CompilationClip, in info: MediaInfo) -> [AudioStreamInfo] {
        guard let selected = clip.session?.selectedAudioStreamIndices else {
            return info.audioStreams
        }
        return info.audioStreams.filter { selected.contains($0.index) }
    }

    static func makeStreamCopyClipPlan(
        clip: CompilationClip,
        mediaInfo: MediaInfo,
        outputURL: URL,
        outputContainer: OutputContainer?,
        ffmpegAvailable: Bool = true
    ) -> ExportPlan {
        var session = clip.session ?? EditSession(sourceURL: clip.url, duration: mediaInfo.duration)
        // A compilation contains one primary video and the selected audio streams.
        // All pieces must have the same ordering for concat; embedded subtitles are omitted.
        session.includeCompatibleSubtitles = false
        return ExportPlanner.makePlan(
            session: session, mediaInfo: mediaInfo, keyframeIndex: clip.keyframeIndex,
            outputURL: outputURL, ffmpegAvailable: ffmpegAvailable,
            operation: .singleFile, mode: .streamCopy, outputContainer: outputContainer
        )
    }

    static func normalizationColorBlockingReason(for video: VideoStreamInfo) -> String? {
        guard video.hdrFormat == .dolbyVision else { return nil }
        // The base layer must have a known, compatible HDR signal. Dolby Vision
        // profile 5 and enhancement-layer-only inputs cannot be tone mapped this way.
        guard let config = video.dolbyVisionConfiguration, config.baseLayerPresent == 1,
              [1, 4].contains(config.compatibilityID) else {
            return "This Dolby Vision profile has no supported HDR base layer for SDR conversion. Use Stream Copy."
        }
        return nil
    }

    public static func resolveNormalizationTarget(
        probedIncluded: [(CompilationClip, MediaInfo)],
        normalization: CompilationNormalizationSettings
    ) -> (width: Int?, height: Int?, fps: Double?) {
        let videoEntries: [(w: Int, h: Int, fps: Double)] = probedIncluded.compactMap { clip, info in
            guard let v = info.primaryVideo, v.width > 0, v.height > 0 else { return nil }
            let rot = clip.effectiveRotationDegrees
            let swapped = (abs(rot) % 180 == 90)
            let dw = swapped ? v.height : v.width
            let dh = swapped ? v.width : v.height
            let fps = v.nominalFPS ?? 30.0
            return (dw, dh, fps)
        }
        guard !videoEntries.isEmpty else {
            return (nil, nil, nil)
        }

        let portraitCount = videoEntries.filter { $0.h > $0.w }.count
        let majorityIsPortrait = portraitCount > videoEntries.count / 2

        let width: Int
        let height: Int
        switch normalization.resolutionPreset {
        case .autoMatchMajority:
            var counts: [String: (count: Int, firstIndex: Int, w: Int, h: Int)] = [:]
            for (idx, entry) in videoEntries.enumerated() {
                let key = "\(entry.w)x\(entry.h)"
                if var existing = counts[key] {
                    existing.count += 1
                    counts[key] = existing
                } else {
                    counts[key] = (1, idx, entry.w, entry.h)
                }
            }
            let winner = counts.values.sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.firstIndex < rhs.firstIndex
            }.first!
            width = max(2, winner.w & ~1)
            height = max(2, winner.h & ~1)
        case .uhd4K:
            width = majorityIsPortrait ? 2160 : 3840
            height = majorityIsPortrait ? 3840 : 2160
        case .fhd1080p:
            width = majorityIsPortrait ? 1080 : 1920
            height = majorityIsPortrait ? 1920 : 1080
        case .hd720p:
            width = majorityIsPortrait ? 720 : 1280
            height = majorityIsPortrait ? 1280 : 720
        }

        let fps: Double
        switch normalization.fpsPreset {
        case .autoMatchMajority:
            var counts: [Int: (count: Int, firstIndex: Int, value: Double)] = [:]
            for (idx, entry) in videoEntries.enumerated() {
                let bucket = Int(entry.fps.rounded())
                if var existing = counts[bucket] {
                    existing.count += 1
                    counts[bucket] = existing
                } else {
                    counts[bucket] = (1, idx, entry.fps)
                }
            }
            let winner = counts.values.sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.firstIndex < rhs.firstIndex
            }.first!
            fps = normalizeCanonicalFPS(winner.value)
        case .fps24:
            fps = 24.0
        case .fps30:
            fps = 30.0
        case .fps60:
            fps = 60.0
        }

        return (width, height, fps)
    }

    private static func normalizeCanonicalFPS(_ value: Double) -> Double {
        let clamped = max(1.0, min(120.0, value))
        if abs(clamped - 23.976) < 0.01 { return 24000.0 / 1001.0 }
        if abs(clamped - 29.97) < 0.01 { return 30000.0 / 1001.0 }
        if abs(clamped - 59.94) < 0.01 { return 60000.0 / 1001.0 }
        return clamped.rounded()
    }

    private static func resolveExtension(outputURL: URL, firstClip: CompilationClip?) -> String {
        let ext = outputURL.pathExtension.lowercased()
        if !ext.isEmpty { return ext }
        let clipExt = firstClip?.mediaInfo?.containerExtension ?? firstClip?.url.pathExtension.lowercased() ?? "mp4"
        return clipExt.isEmpty ? "mp4" : clipExt
    }
}
