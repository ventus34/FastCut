import CoreMedia
import Foundation

public struct MergePlanner: Sendable {
    public static func makePlan(
        clips: [MergeClip],
        outputURL: URL,
        ffmpegAvailable: Bool
    ) -> MergePlan {
        var issues: [MergeCompatibilityIssue] = []

        if !ffmpegAvailable {
            issues.append(
                MergeCompatibilityIssue(
                    clipIndex: 0,
                    clipName: "FFmpeg",
                    message: "FFmpeg executable was not found.",
                    isBlocking: true
                )
            )
        }

        if clips.count < 2 {
            issues.append(
                MergeCompatibilityIssue(
                    clipIndex: 0,
                    clipName: "Selection",
                    message: "Add at least two clips to merge.",
                    isBlocking: true
                )
            )
        }

        for (index, clip) in clips.enumerated() {
            if OutputFiles.sameFile(clip.url, outputURL) {
                issues.append(
                    MergeCompatibilityIssue(
                        clipIndex: index,
                        clipName: clip.url.lastPathComponent,
                        message: "Output path cannot overwrite one of the input clips.",
                        isBlocking: true
                    )
                )
            }
            if let error = clip.probeError {
                issues.append(
                    MergeCompatibilityIssue(
                        clipIndex: index,
                        clipName: clip.url.lastPathComponent,
                        message: "Probe failed: \(error)",
                        isBlocking: true
                    )
                )
            } else if clip.mediaInfo == nil {
                issues.append(
                    MergeCompatibilityIssue(
                        clipIndex: index,
                        clipName: clip.url.lastPathComponent,
                        message: "Metadata is still loading.",
                        isBlocking: true
                    )
                )
            }
        }

        let probedClips = clips.enumerated().compactMap { idx, clip -> (Int, MergeClip, MediaInfo)? in
            guard let info = clip.mediaInfo else { return nil }
            return (idx, clip, info)
        }

        var totalDuration = CMTime.zero
        var totalBytes: Int64 = 0
        var hasSizes = true
        let resolvedExt = resolveExtension(outputURL: outputURL, firstClip: clips.first)
        let targetContainer = OutputContainer(rawValue: resolvedExt)
        let isAudioOnlyMerge = probedClips.first?.2.isAudioOnly == true

        if isAudioOnlyMerge {
            let supportedAudioMergeExts: Set<String> = ["mp3", "m4a", "aac", "flac", "wav", "opus", "ogg", "oga", "aiff", "aif", "mka", "ac3", "eac3", "mov"]
            if !supportedAudioMergeExts.contains(resolvedExt) {
                issues.append(
                    MergeCompatibilityIssue(
                        clipIndex: 0,
                        clipName: outputURL.lastPathComponent,
                        message: "Output container “.\(resolvedExt)” is not supported for lossless audio merge.",
                        isBlocking: true
                    )
                )
            }
            if let (_, _, refInfo) = probedClips.first {
                if refInfo.audioStreams.count > 1 && !AudioExtractContainer.supportsMultipleAudioStreams(resolvedExt) {
                    issues.append(MergeCompatibilityIssue(
                        clipIndex: 0, clipName: refInfo.url.lastPathComponent,
                        message: "\(resolvedExt.uppercased()) cannot contain multiple audio tracks.", isBlocking: true
                    ))
                }
                if refInfo.audioStreams.contains(where: { $0.codecName.lowercased() == "flac" }) {
                    issues.append(MergeCompatibilityIssue(
                        clipIndex: 0, clipName: refInfo.url.lastPathComponent,
                        message: "FLAC audio will be encoded losslessly to rebuild frame sample numbers and duration headers.", isBlocking: false
                    ))
                }
                for (aIdx, refAudio) in refInfo.audioStreams.enumerated() {
                    if !AudioExtractContainer.isCompatible(codecName: refAudio.codecName, containerExtension: resolvedExt) {
                        issues.append(
                            MergeCompatibilityIssue(
                                clipIndex: 0,
                                clipName: refInfo.url.lastPathComponent,
                                message: "Audio track #\(aIdx + 1) (\(refAudio.displayCodecName)) is incompatible with \(resolvedExt.uppercased()).",
                                isBlocking: true
                            )
                        )
                    }
                }
                for (index, clip, info) in probedClips {
                    totalDuration = CMTimeAdd(totalDuration, info.duration)
                    if let size = info.fileSize {
                        totalBytes += size
                    } else {
                        hasSizes = false
                    }
                    if !info.isAudioOnly {
                        issues.append(
                            MergeCompatibilityIssue(
                                clipIndex: index,
                                clipName: clip.url.lastPathComponent,
                                message: "Cannot merge video and audio-only clips together.",
                                isBlocking: true
                            )
                        )
                        continue
                    }
                    if info.audioStreams.count != refInfo.audioStreams.count {
                        issues.append(
                            MergeCompatibilityIssue(
                                clipIndex: index,
                                clipName: clip.url.lastPathComponent,
                                message: "Audio stream count mismatch (\(info.audioStreams.count) vs \(refInfo.audioStreams.count)).",
                                isBlocking: true
                            )
                        )
                    } else {
                        for (aIdx, (a, refA)) in zip(info.audioStreams, refInfo.audioStreams).enumerated() {
                            let codec = a.codecName.lowercased()
                            let requiresMatchingConfig = ["aac", "alac", "opus", "vorbis"].contains(codec)
                            if codec != refA.codecName.lowercased()
                                || a.sampleRate != refA.sampleRate || a.channels != refA.channels
                                || a.channelLayout != refA.channelLayout || a.bitDepth != refA.bitDepth
                                || a.sampleFormat != refA.sampleFormat || a.profile != refA.profile
                                || (requiresMatchingConfig && a.extradataHash != refA.extradataHash) {
                                issues.append(
                                    MergeCompatibilityIssue(
                                        clipIndex: index,
                                        clipName: clip.url.lastPathComponent,
                                        message: "Audio track #\(aIdx + 1) codec parameters, channel layout, bit depth or initialization data differ (\(a.detailDescription) vs \(refA.detailDescription)).",
                                        isBlocking: true
                                    )
                                )
                            }
                            if a.timeBase?.doubleValue != refA.timeBase?.doubleValue {
                                issues.append(MergeCompatibilityIssue(
                                    clipIndex: index, clipName: clip.url.lastPathComponent,
                                    message: "Audio track #\(aIdx + 1) time base differs (\(a.timeBase?.description ?? "unknown") vs \(refA.timeBase?.description ?? "unknown")).",
                                    isBlocking: true
                                ))
                            }
                        }
                    }
                    if !info.auxiliaryStreams.isEmpty {
                        issues.append(
                            MergeCompatibilityIssue(
                                clipIndex: index,
                                clipName: clip.url.lastPathComponent,
                                message: "Embedded cover art or auxiliary streams will be omitted during lossless audio merge.",
                                isBlocking: false
                            )
                        )
                    }
                }
            }
            return MergePlan(
                clips: clips,
                outputURL: outputURL,
                containerExtension: resolvedExt,
                totalDuration: totalDuration,
                estimatedOutputBytes: hasSizes ? totalBytes : nil,
                issues: issues
            )
        }

        if targetContainer == nil {
            issues.append(
                MergeCompatibilityIssue(
                    clipIndex: 0,
                    clipName: outputURL.lastPathComponent,
                    message: "Output container “.\(resolvedExt)” is not supported for lossless merge.",
                    isBlocking: true
                )
            )
        }

        if let (_, _, refInfo) = probedClips.first {
            guard let refVideo = refInfo.primaryVideo else {
                issues.append(
                    MergeCompatibilityIssue(
                        clipIndex: 0,
                        clipName: refInfo.url.lastPathComponent,
                        message: "Reference clip has no video stream.",
                        isBlocking: true
                    )
                )
                return MergePlan(
                    clips: clips,
                    outputURL: outputURL,
                    containerExtension: resolvedExt,
                    totalDuration: .zero,
                    estimatedOutputBytes: nil,
                    issues: issues
                )
            }

            if let targetContainer {
                if !targetContainer.supportedVideoCodecs.contains(refVideo.codecName.lowercased()) {
                    issues.append(
                        MergeCompatibilityIssue(
                            clipIndex: 0,
                            clipName: refInfo.url.lastPathComponent,
                            message: "Video codec \(refVideo.displayCodecName) is incompatible with \(targetContainer.displayName).",
                            isBlocking: true
                        )
                    )
                }
                for (aIdx, refAudio) in refInfo.audioStreams.enumerated() {
                    if !targetContainer.supportedAudioCodecs.contains(refAudio.codecName.lowercased()) {
                        issues.append(
                            MergeCompatibilityIssue(
                                clipIndex: 0,
                                clipName: refInfo.url.lastPathComponent,
                                message: "Audio track #\(aIdx + 1) (\(refAudio.displayCodecName)) is incompatible with \(targetContainer.displayName).",
                                isBlocking: true
                            )
                        )
                    }
                }
            }

            for (index, clip, info) in probedClips {
                totalDuration = CMTimeAdd(totalDuration, info.duration)
                if let size = info.fileSize {
                    totalBytes += size
                } else {
                    hasSizes = false
                }

                guard let v = info.primaryVideo else {
                    issues.append(
                        MergeCompatibilityIssue(
                            clipIndex: index,
                            clipName: clip.url.lastPathComponent,
                            message: "Clip has no video stream.",
                            isBlocking: true
                        )
                    )
                    continue
                }

                if v.codecName.lowercased() != refVideo.codecName.lowercased() {
                    issues.append(
                        MergeCompatibilityIssue(
                            clipIndex: index,
                            clipName: clip.url.lastPathComponent,
                            message: "Video codec mismatch (\(v.displayCodecName) vs \(refVideo.displayCodecName)).",
                            isBlocking: true
                        )
                    )
                }

                if v.width != refVideo.width || v.height != refVideo.height {
                    issues.append(
                        MergeCompatibilityIssue(
                            clipIndex: index,
                            clipName: clip.url.lastPathComponent,
                            message: "Resolution mismatch (\(v.width)×\(v.height) vs \(refVideo.width)×\(refVideo.height)).",
                            isBlocking: true
                        )
                    )
                }

                if (v.rotationDegrees - refVideo.rotationDegrees) % 360 != 0 {
                    issues.append(
                        MergeCompatibilityIssue(
                            clipIndex: index,
                            clipName: clip.url.lastPathComponent,
                            message: "Rotation differs (\(v.rotationDegrees)° vs \(refVideo.rotationDegrees)°).",
                            isBlocking: true
                        )
                    )
                }

                if v.pixelFormat != refVideo.pixelFormat || v.bitDepth != refVideo.bitDepth {
                    issues.append(
                        MergeCompatibilityIssue(
                            clipIndex: index,
                            clipName: clip.url.lastPathComponent,
                            message: "Pixel format or bit depth differs (\(v.pixelFormat ?? "?") vs \(refVideo.pixelFormat ?? "?")).",
                            isBlocking: true
                        )
                    )
                }

                let colorMetadata: [(String, String?, String?)] = [
                    ("Color transfer", v.colorTransfer, refVideo.colorTransfer),
                    ("Color primaries", v.colorPrimaries, refVideo.colorPrimaries),
                    ("Color matrix", v.colorSpace, refVideo.colorSpace),
                    ("Color range", v.colorRange, refVideo.colorRange)
                ]
                let hasHDR = v.hdrFormat != .sdr || refVideo.hdrFormat != .sdr
                var incompatibleFields = colorMetadata.compactMap { field, value, reference -> String? in
                    let value = value == "unknown" ? nil : value
                    let reference = reference == "unknown" ? nil : reference
                    guard value != reference, hasHDR || (value != nil && reference != nil) else { return nil }
                    return field
                }
                if v.hdrFormat != refVideo.hdrFormat {
                    incompatibleFields.append("HDR format")
                }
                if v.dolbyVisionConfiguration != refVideo.dolbyVisionConfiguration {
                    incompatibleFields.append("Dolby Vision configuration")
                }
                if v.ambientViewingEnvironment != refVideo.ambientViewingEnvironment {
                    incompatibleFields.append("HDR ambient viewing environment")
                }
                if !incompatibleFields.isEmpty {
                    issues.append(
                        MergeCompatibilityIssue(
                            clipIndex: index,
                            clipName: clip.url.lastPathComponent,
                            message: "Video metadata differs from the first clip (\(incompatibleFields.joined(separator: ", "))).",
                            isBlocking: true
                        )
                    )
                }

                if v.timeBase.doubleValue != refVideo.timeBase.doubleValue {
                    issues.append(
                        MergeCompatibilityIssue(
                            clipIndex: index,
                            clipName: clip.url.lastPathComponent,
                            message: "Video time base differs (\(v.timeBase) vs \(refVideo.timeBase)).",
                            isBlocking: true
                        )
                    )
                }

                if info.audioStreams.count != refInfo.audioStreams.count {
                    issues.append(
                        MergeCompatibilityIssue(
                            clipIndex: index,
                            clipName: clip.url.lastPathComponent,
                            message: "Audio stream count mismatch (\(info.audioStreams.count) vs \(refInfo.audioStreams.count)).",
                            isBlocking: true
                        )
                    )
                } else {
                    for (aIdx, (a, refA)) in zip(info.audioStreams, refInfo.audioStreams).enumerated() {
                        if a.codecName.lowercased() != refA.codecName.lowercased()
                            || a.sampleRate != refA.sampleRate
                            || a.channels != refA.channels {
                            issues.append(
                                MergeCompatibilityIssue(
                                    clipIndex: index,
                                    clipName: clip.url.lastPathComponent,
                                    message: "Audio track #\(aIdx + 1) parameters mismatch (\(a.detailDescription) vs \(refA.detailDescription)).",
                                    isBlocking: true
                                )
                            )
                        }
                        if a.timeBase?.doubleValue != refA.timeBase?.doubleValue {
                            issues.append(
                                MergeCompatibilityIssue(
                                    clipIndex: index,
                                    clipName: clip.url.lastPathComponent,
                                    message: "Audio track #\(aIdx + 1) time base differs (\(a.timeBase?.description ?? "unknown") vs \(refA.timeBase?.description ?? "unknown")).",
                                    isBlocking: true
                                )
                            )
                        }
                    }
                }

                if let fps = v.nominalFPS, let refFPS = refVideo.nominalFPS, abs(fps - refFPS) > 0.25 {
                    issues.append(
                        MergeCompatibilityIssue(
                            clipIndex: index,
                            clipName: clip.url.lastPathComponent,
                            message: "Frame rate differs (\(TimeFormatting.formatFPS(fps)) vs \(TimeFormatting.formatFPS(refFPS))).",
                            isBlocking: false
                        )
                    )
                }

                if !info.auxiliaryStreams.isEmpty {
                    issues.append(
                        MergeCompatibilityIssue(
                            clipIndex: index,
                            clipName: clip.url.lastPathComponent,
                            message: "Subtitle/auxiliary streams (\(info.auxiliaryStreams.count)) will be omitted during merge.",
                            isBlocking: false
                        )
                    )
                }
            }
        }

        return MergePlan(
            clips: clips,
            outputURL: outputURL,
            containerExtension: resolvedExt,
            totalDuration: totalDuration,
            estimatedOutputBytes: hasSizes ? totalBytes : nil,
            issues: issues
        )
    }

    private static func resolveExtension(outputURL: URL, firstClip: MergeClip?) -> String {
        let ext = outputURL.pathExtension.lowercased()
        if !ext.isEmpty { return ext }
        let clipExt = firstClip?.url.pathExtension.lowercased() ?? "mp4"
        return clipExt.isEmpty ? "mp4" : clipExt
    }
}
