import CoreMedia
import Foundation

public struct ExportVerificationIssue: Equatable, Sendable {
    public let field: String
    public let expected: String
    public let actual: String
    public let isFatal: Bool

    public init(field: String, expected: String, actual: String, isFatal: Bool = true) {
        self.field = field
        self.expected = expected
        self.actual = actual
        self.isFatal = isFatal
    }
}

public struct ExportVerificationReport: Equatable, Sendable {
    public let outputURL: URL
    public let fileSize: Int64
    public let verifiedMediaInfo: MediaInfo
    public let issues: [ExportVerificationIssue]

    public var fatalIssues: [ExportVerificationIssue] {
        issues.filter(\.isFatal)
    }

    public var isValid: Bool {
        fatalIssues.isEmpty
    }

    public var summary: String {
        fatalIssues
            .map { "\($0.field): expected \($0.expected), got \($0.actual)" }
            .joined(separator: "; ")
    }
}

public struct ExportVerifier: Sendable {
    private let probe: MediaProbe

    public init(probe: MediaProbe = MediaProbe()) {
        self.probe = probe
    }

    public func verifyExport(
        tempURL: URL,
        source: MediaInfo,
        plan: ExportPlan,
        expectedDurationOverride: CMTime? = nil,
        expectedSubtitles: [AuxiliaryStreamInfo]? = nil,
        expectedCoverArtOverride: Bool? = nil,
        audioSegmentCount: Int? = nil
    ) async throws -> ExportVerificationReport {
        let attributes = try FileManager.default.attributesOfItem(atPath: tempURL.path)
        let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize > 0 else {
            throw StreamCopyExportError.verificationFailed("Generated file is empty.")
        }

        let outputInfo = try await probe.probe(url: tempURL, includeAudioPackets: false)
        let report = Self.compare(
            source: source,
            output: outputInfo,
            plan: plan,
            fileSize: fileSize,
            expectedDurationOverride: expectedDurationOverride,
            expectedSubtitles: expectedSubtitles,
            expectedCoverArtOverride: expectedCoverArtOverride,
            audioSegmentCount: audioSegmentCount
        )
        if !report.isValid {
            throw StreamCopyExportError.verificationFailed(report.summary)
        }
        return report
    }

    public func verifyMerge(
        tempURL: URL,
        reference: MediaInfo,
        plan: MergePlan
    ) async throws -> ExportVerificationReport {
        let attributes = try FileManager.default.attributesOfItem(atPath: tempURL.path)
        let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize > 0 else {
            throw StreamCopyExportError.verificationFailed("Merged output file is empty.")
        }

        let outputInfo = try await probe.probe(url: tempURL, includeAudioPackets: false)
        let report = Self.compareMerge(
            reference: reference,
            output: outputInfo,
            plan: plan,
            fileSize: fileSize
        )
        if !report.isValid {
            throw StreamCopyExportError.verificationFailed(report.summary)
        }
        return report
    }

    public static func compare(
        source: MediaInfo,
        output: MediaInfo,
        plan: ExportPlan,
        fileSize: Int64,
        expectedDurationOverride: CMTime? = nil,
        expectedSubtitles: [AuxiliaryStreamInfo]? = nil,
        expectedCoverArtOverride: Bool? = nil,
        audioSegmentCount: Int? = nil
    ) -> ExportVerificationReport {
        var issues: [ExportVerificationIssue] = []

        if fileSize <= 0 {
            issues.append(ExportVerificationIssue(field: "File size", expected: "> 0 B", actual: "\(fileSize) B"))
        }

        let isAudioOnlyOutput = plan.operation == .extractAudio || plan.isAudioOnlyOutput || plan.mode == .audioConvert
        if !isAudioOnlyOutput {
            if let srcVideo = source.primaryVideo {
                if let outVideo = output.primaryVideo {
                    if !codecsEquivalent(srcVideo.codecName, outVideo.codecName) {
                        issues.append(ExportVerificationIssue(
                            field: "Video codec",
                            expected: srcVideo.codecName,
                            actual: outVideo.codecName
                        ))
                    }
                    if outVideo.width != srcVideo.width || outVideo.height != srcVideo.height {
                        issues.append(ExportVerificationIssue(
                            field: "Resolution",
                            expected: "\(srcVideo.width)×\(srcVideo.height)",
                            actual: "\(outVideo.width)×\(outVideo.height)"
                        ))
                    }
                    if let srcPix = srcVideo.pixelFormat, let outPix = outVideo.pixelFormat,
                       srcPix.lowercased() != outPix.lowercased() {
                        issues.append(ExportVerificationIssue(
                            field: "Pixel format",
                            expected: srcPix,
                            actual: outPix
                        ))
                    }
                    if let srcDepth = srcVideo.bitDepth, let outDepth = outVideo.bitDepth,
                       srcDepth != outDepth {
                        issues.append(ExportVerificationIssue(
                            field: "Bit depth",
                            expected: "\(srcDepth)-bit",
                            actual: "\(outDepth)-bit"
                        ))
                    }
                    if plan.mode == .streamCopy {
                        issues += hdrIssues(source: srcVideo, output: outVideo, container: plan.containerExtension)
                    }
                    let expectedRotation = plan.rotationDegreesOverride ?? srcVideo.rotationDegrees
                    if ["mp4", "mov", "m4v"].contains(plan.containerExtension.lowercased()),
                       (expectedRotation - outVideo.rotationDegrees) % 360 != 0 {
                        issues.append(ExportVerificationIssue(
                            field: "Rotation",
                            expected: "\(expectedRotation)°",
                            actual: "\(outVideo.rotationDegrees)°"
                        ))
                    }
                } else {
                    issues.append(ExportVerificationIssue(
                        field: "Video stream",
                        expected: srcVideo.codecName,
                        actual: "missing"
                    ))
                }
            }
        } else {
            if !output.videoStreams.isEmpty {
                issues.append(ExportVerificationIssue(
                    field: "Video stream",
                    expected: "0 streams",
                    actual: "\(output.videoStreams.count) stream(s)"
                ))
            }
            let expectsCover = expectedCoverArtOverride ?? plan.preserveCoverArt
            if expectsCover != (output.attachedPictureStream != nil) {
                issues.append(ExportVerificationIssue(
                    field: "Cover art",
                    expected: expectsCover ? "present" : "absent",
                    actual: output.attachedPictureStream != nil ? "present" : "absent"
                ))
            }
        }

        if let expectedSubtitles, plan.externalSubtitleURL == nil {
            let actualSubtitles = output.auxiliaryStreams.filter { $0.codecType == "subtitle" }
            let expectedCodecs = expectedSubtitles.map { canonicalCodec($0.codecName ?? "") }
            let actualCodecs = actualSubtitles.map { canonicalCodec($0.codecName ?? "") }
            if expectedCodecs != actualCodecs {
                issues.append(ExportVerificationIssue(
                    field: "Subtitle tracks",
                    expected: "\(expectedCodecs.count) (\(expectedCodecs.joined(separator: ", ")))",
                    actual: "\(actualCodecs.count) (\(actualCodecs.joined(separator: ", ")))"
                ))
            }
        } else if plan.externalSubtitleURL != nil {
            let actualSubtitles = output.auxiliaryStreams.filter { $0.codecType == "subtitle" }
            if actualSubtitles.isEmpty {
                issues.append(ExportVerificationIssue(
                    field: "External subtitle",
                    expected: "1+ subtitle stream",
                    actual: "0"
                ))
            }
        }

        // Compare included audio streams
        let includedAudioIndices = Set(
            plan.streamDecisions
                .filter { $0.included && $0.codecType == "audio" && $0.streamIndex < 10_000 }
                .map(\.streamIndex)
        )
        let expectedAudioStreams = source.audioStreams.filter { includedAudioIndices.contains($0.index) }
        let expectedTotalAudioCount = expectedAudioStreams.count + (plan.externalAudioURL != nil && !isAudioOnlyOutput ? 1 : 0)

        if output.audioStreams.count != expectedTotalAudioCount {
            issues.append(ExportVerificationIssue(
                field: "Audio stream count",
                expected: "\(expectedTotalAudioCount)",
                actual: "\(output.audioStreams.count)"
            ))
        } else if plan.mode == .audioConvert, let conv = plan.audioConversion {
            let expectedCodec = conv.expectedProbeCodecName
            for (idx, (expectedAudio, actualAudio)) in zip(expectedAudioStreams, output.audioStreams).enumerated() {
                if !codecsEquivalent(expectedCodec, actualAudio.codecName) {
                    issues.append(ExportVerificationIssue(
                        field: "Audio #\(idx + 1) codec",
                        expected: expectedCodec,
                        actual: actualAudio.codecName
                    ))
                }
                if let expRate = conv.expectedDecodedSampleRate(sourceRate: expectedAudio.sampleRate),
                   let actRate = actualAudio.sampleRate,
                   expRate != actRate {
                    issues.append(ExportVerificationIssue(
                        field: "Audio #\(idx + 1) sample rate",
                        expected: "\(expRate) Hz",
                        actual: "\(actRate) Hz"
                    ))
                }
                let expCh = conv.channels.channelCount ?? expectedAudio.channels
                if let expCh, let actCh = actualAudio.channels, expCh != actCh {
                    issues.append(ExportVerificationIssue(
                        field: "Audio #\(idx + 1) channels",
                        expected: "\(expCh)",
                        actual: "\(actCh)"
                    ))
                }
                let targetDur = expectedDurationOverride ?? plan.plannedOutputDuration
                if output.audioStreams.count > 1,
                   targetDur.isValidNumeric, targetDur.seconds > 0,
                   let actDur = actualAudio.duration, actDur.isValidNumeric, actDur.seconds > 0 {
                    let tol = max(0.05, min(0.5, targetDur.seconds * 0.02))
                    if abs(actDur.seconds - targetDur.seconds) > tol {
                        issues.append(ExportVerificationIssue(
                            field: "Audio #\(idx + 1) duration",
                            expected: TimeFormatting.formatTimecode(targetDur),
                            actual: TimeFormatting.formatTimecode(actDur)
                        ))
                    }
                }
            }
        } else {
            for (idx, (expectedAudio, actualAudio)) in zip(expectedAudioStreams, output.audioStreams).enumerated() {
                if plan.mode == .streamCopy && !codecsEquivalent(expectedAudio.codecName, actualAudio.codecName) {
                    issues.append(ExportVerificationIssue(
                        field: "Audio #\(idx + 1) codec",
                        expected: expectedAudio.codecName,
                        actual: actualAudio.codecName
                    ))
                }
                if let expRate = expectedAudio.sampleRate, let actRate = actualAudio.sampleRate, expRate != actRate {
                    issues.append(ExportVerificationIssue(
                        field: "Audio #\(idx + 1) sample rate",
                        expected: "\(expRate) Hz",
                        actual: "\(actRate) Hz"
                    ))
                }
                if let expCh = expectedAudio.channels, let actCh = actualAudio.channels, expCh != actCh {
                    issues.append(ExportVerificationIssue(
                        field: "Audio #\(idx + 1) channels",
                        expected: "\(expCh)",
                        actual: "\(actCh)"
                    ))
                }
                if isAudioOnlyOutput, let depth = expectedAudio.bitDepth, expectedAudio.supportsLosslessSampleTrimming,
                   let actualDepth = actualAudio.bitDepth, actualDepth < depth {
                    issues.append(ExportVerificationIssue(field: "Audio #\(idx + 1) bit depth",
                                                          expected: "at least \(depth)", actual: "\(actualDepth)"))
                }
            }
        }

        // Duration sanity check
        let targetDuration = expectedDurationOverride ?? plan.plannedOutputDuration
        if targetDuration.isValidNumeric && targetDuration.seconds > 0 {
            if !output.duration.isValidNumeric || output.duration.seconds <= 0 {
                issues.append(ExportVerificationIssue(
                    field: "Duration",
                    expected: TimeFormatting.formatTimecode(targetDuration),
                    actual: "00:00:00.000"
                ))
            } else {
                let count = audioSegmentCount ?? (plan.requiresConcatenation ? plan.plannedSegments.count : 1)
                let durationStreams = output.audioStreams + (plan.mode == .audioConvert ? expectedAudioStreams : [])
                let toleranceSec = isAudioOnlyOutput
                    ? audioDurationTolerance(streams: durationStreams, segmentCount: count)
                    : max(0.75, targetDuration.seconds * 0.2)
                let diff = abs(output.duration.seconds - targetDuration.seconds)
                if diff > toleranceSec {
                    issues.append(ExportVerificationIssue(
                        field: "Duration",
                        expected: TimeFormatting.formatTimecode(targetDuration),
                        actual: TimeFormatting.formatTimecode(output.duration)
                    ))
                }
            }
        }

        return ExportVerificationReport(
            outputURL: output.url,
            fileSize: fileSize,
            verifiedMediaInfo: output,
            issues: issues
        )
    }

    public static func compareMerge(
        reference: MediaInfo,
        output: MediaInfo,
        plan: MergePlan,
        fileSize: Int64
    ) -> ExportVerificationReport {
        var issues: [ExportVerificationIssue] = []

        if fileSize <= 0 {
            issues.append(ExportVerificationIssue(field: "File size", expected: "> 0 B", actual: "\(fileSize) B"))
        }

        if let refVideo = reference.primaryVideo {
            if let outVideo = output.primaryVideo {
                if !codecsEquivalent(refVideo.codecName, outVideo.codecName) {
                    issues.append(ExportVerificationIssue(field: "Video codec", expected: refVideo.codecName, actual: outVideo.codecName))
                }
                if outVideo.width != refVideo.width || outVideo.height != refVideo.height {
                    issues.append(ExportVerificationIssue(
                        field: "Resolution",
                        expected: "\(refVideo.width)×\(refVideo.height)",
                        actual: "\(outVideo.width)×\(outVideo.height)"
                    ))
                }
                if let refDepth = refVideo.bitDepth, let outDepth = outVideo.bitDepth, refDepth != outDepth {
                    issues.append(ExportVerificationIssue(field: "Bit depth", expected: "\(refDepth)-bit", actual: "\(outDepth)-bit"))
                }
                issues += hdrIssues(source: refVideo, output: outVideo, container: plan.containerExtension)
            } else {
                issues.append(ExportVerificationIssue(field: "Video stream", expected: refVideo.codecName, actual: "missing"))
            }
        }

        if output.audioStreams.count != reference.audioStreams.count {
            issues.append(ExportVerificationIssue(
                field: "Audio stream count",
                expected: "\(reference.audioStreams.count)",
                actual: "\(output.audioStreams.count)"
            ))
        } else {
            for (idx, (refA, outA)) in zip(reference.audioStreams, output.audioStreams).enumerated() {
                if !codecsEquivalent(refA.codecName, outA.codecName) {
                    issues.append(ExportVerificationIssue(field: "Audio #\(idx + 1) codec", expected: refA.codecName, actual: outA.codecName))
                }
                if let expRate = refA.sampleRate, let actRate = outA.sampleRate, expRate != actRate {
                    issues.append(ExportVerificationIssue(field: "Audio #\(idx + 1) sample rate", expected: "\(expRate) Hz", actual: "\(actRate) Hz"))
                }
                if let expCh = refA.channels, let actCh = outA.channels, expCh != actCh {
                    issues.append(ExportVerificationIssue(field: "Audio #\(idx + 1) channels", expected: "\(expCh)", actual: "\(actCh)"))
                }
                if reference.isAudioOnly, refA.supportsLosslessSampleTrimming, let depth = refA.bitDepth,
                   let actualDepth = outA.bitDepth, actualDepth < depth {
                    issues.append(ExportVerificationIssue(field: "Audio #\(idx + 1) bit depth",
                                                          expected: "at least \(depth)", actual: "\(actualDepth)"))
                }
                if reference.isAudioOnly, let resultDuration = outA.duration,
                   plan.clips.allSatisfy({ $0.mediaInfo?.audioStreams.indices.contains(idx) == true && $0.mediaInfo?.audioStreams[idx].duration != nil }) {
                    let expectedDuration = plan.clips.compactMap { $0.mediaInfo?.audioStreams[idx].duration }
                        .reduce(CMTime.zero, CMTimeAdd)
                    if abs(resultDuration.seconds - expectedDuration.seconds) > audioDurationTolerance(streams: [outA], segmentCount: plan.clips.count) {
                        issues.append(ExportVerificationIssue(
                            field: "Audio #\(idx + 1) merged duration",
                            expected: TimeFormatting.formatTimecode(expectedDuration),
                            actual: TimeFormatting.formatTimecode(resultDuration)
                        ))
                    }
                }
            }
        }

        if plan.totalDuration.isValidNumeric && plan.totalDuration.seconds > 0 {
            let frameTolerance = 2.0 / (reference.primaryVideo?.nominalFPS ?? 25.0)
            let toleranceSec = reference.isAudioOnly
                ? audioDurationTolerance(streams: output.audioStreams, segmentCount: plan.clips.count)
                : max(0.25, frameTolerance) + 0.002 * Double(plan.clips.count)
            let diff = abs(output.duration.seconds - plan.totalDuration.seconds)
            if !output.duration.isValidNumeric || output.duration <= .zero || diff > toleranceSec {
                issues.append(ExportVerificationIssue(
                    field: "Merged duration",
                    expected: TimeFormatting.formatTimecode(plan.totalDuration),
                    actual: TimeFormatting.formatTimecode(output.duration)
                ))
            }
        }

        return ExportVerificationReport(
            outputURL: output.url,
            fileSize: fileSize,
            verifiedMediaInfo: output,
            issues: issues
        )
    }

    private static func audioDurationTolerance(streams: [AudioStreamInfo], segmentCount: Int) -> Double {
        let packet = streams.map(\.packetDurationEstimate).max() ?? 0
        // Lossless sample cuts should only incur timestamp rounding. Compressed
        // formats can also add decoder priming and padding at each file boundary.
        return (max(0.002, 2 * packet) + 0.001) * Double(max(1, segmentCount))
    }

    private static func hdrIssues(source: VideoStreamInfo, output: VideoStreamInfo, container: String) -> [ExportVerificationIssue] {
        guard source.hdrFormat != .sdr else { return [] }
        guard source.hdrFormat == output.hdrFormat else {
            return [ExportVerificationIssue(
                field: "HDR format",
                expected: source.hdrFormat.badgeText ?? source.hdrFormat.rawValue,
                actual: output.hdrFormat.badgeText ?? output.hdrFormat.rawValue
            )]
        }

        var metadata = [
            ("Color transfer", source.colorTransfer, output.colorTransfer),
            ("Color primaries", source.colorPrimaries, output.colorPrimaries),
            ("Color matrix", source.colorSpace, output.colorSpace),
            ("Color range", source.colorRange, output.colorRange)
        ]
        let isAppleContainer = ["mov", "mp4", "m4v"].contains(container.lowercased())
        if isAppleContainer && source.hdrFormat == .dolbyVision && source.codecTag == "hvc1" {
            metadata.append(("HEVC sample entry", source.codecTag, output.codecTag))
        }
        var issues = metadata.compactMap { field, expected, actual -> ExportVerificationIssue? in
            guard let expected, expected != "unknown", expected != actual else { return nil }
            return ExportVerificationIssue(field: field, expected: expected, actual: actual ?? "missing")
        }
        if let config = source.dolbyVisionConfiguration, config != output.dolbyVisionConfiguration {
            issues.append(ExportVerificationIssue(
                field: "Dolby Vision configuration",
                expected: "Same as the source",
                actual: output.dolbyVisionConfiguration == nil ? "Missing" : "Changed"
            ))
        }
        if isAppleContainer, let ambient = source.ambientViewingEnvironment, ambient != output.ambientViewingEnvironment {
            issues.append(ExportVerificationIssue(
                field: "HDR ambient viewing environment",
                expected: "Same as the source",
                actual: output.ambientViewingEnvironment == nil ? "Missing" : "Changed"
            ))
        }
        return issues
    }

    private static func codecsEquivalent(_ a: String, _ b: String) -> Bool {
        let la = canonicalCodec(a)
        let lb = canonicalCodec(b)
        return la == lb
    }

    private static func canonicalCodec(_ codec: String) -> String {
        switch codec.lowercased() {
        case "h265": return "hevc"
        case "avc": return "h264"
        case "tx3g": return "mov_text"
        case "srt": return "subrip"
        default: return codec.lowercased()
        }
    }
}
