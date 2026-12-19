import AppKit
import AVFoundation
import CoreMedia
import Foundation

public struct JoinBoundaryFrames: Sendable {
    public let beforeCutPTS: CMTime
    public let afterCutPTS: CMTime
    public let beforeNearbyPTS: [CMTime]
    public let afterNearbyPTS: [CMTime]
    public let usedPacketTimestamps: Bool
    public let beforeImage: NSImage?
    public let afterImage: NSImage?

    public init(
        beforeCutPTS: CMTime,
        afterCutPTS: CMTime,
        beforeNearbyPTS: [CMTime] = [],
        afterNearbyPTS: [CMTime] = [],
        usedPacketTimestamps: Bool = false,
        beforeImage: NSImage? = nil,
        afterImage: NSImage? = nil
    ) {
        self.beforeCutPTS = beforeCutPTS
        self.afterCutPTS = afterCutPTS
        self.beforeNearbyPTS = beforeNearbyPTS
        self.afterNearbyPTS = afterNearbyPTS
        self.usedPacketTimestamps = usedPacketTimestamps
        self.beforeImage = beforeImage
        self.afterImage = afterImage
    }
}

public final class JoinFrameExtractor: Sendable {
    private let runner: ProcessRunner
    private let ffmpegURL: URL?
    private let ffprobeURL: URL?

    public init(
        runner: ProcessRunner = ProcessRunner(),
        ffmpegURL: URL? = nil,
        ffprobeURL: URL? = nil
    ) {
        self.runner = runner
        self.ffmpegURL = ffmpegURL
        self.ffprobeURL = ffprobeURL
    }

    public func probePacketTimestamps(
        url: URL,
        around targetTime: CMTime,
        windowSeconds: Double = 2.0,
        mediaStartTime: CMTime = .zero
    ) async -> [CMTime] {
        guard let ffprobe = ffprobeURL ?? ToolLocator.locate("ffprobe") else {
            return []
        }
        let startOffset = mediaStartTime.isValidNumeric ? mediaStartTime.seconds : 0.0
        let centerSec = max(0.0, targetTime.seconds)
        let intervalStart = max(0.0, centerSec - windowSeconds + startOffset)
        let intervalEnd = max(intervalStart + 0.5, centerSec + windowSeconds + startOffset)
        let intervalArg = String(format: "%.3f%%%.3f", intervalStart, intervalEnd)

        let args = [
            "-v", "error",
            "-read_intervals", intervalArg,
            "-select_streams", "v:0",
            "-show_entries", "packet=pts_time,dts_time",
            "-print_format", "csv=p=0",
            url.path
        ]

        guard let output = try? await runner.run(executableURL: ffprobe, arguments: args, timeout: 60) else {
            return []
        }

        let text = String(decoding: output.stdout, as: UTF8.self)
        var times: [CMTime] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            let cols = line.split(separator: ",", omittingEmptySubsequences: false)
            let ptsStr = cols.first?.trimmingCharacters(in: .whitespaces) ?? ""
            let dtsStr = cols.count > 1 ? cols[1].trimmingCharacters(in: .whitespaces) : ""
            if let sec = Double(ptsStr) ?? Double(dtsStr), sec.isFinite {
                let normalized = max(0.0, sec - startOffset)
                times.append(CMTime(seconds: normalized, preferredTimescale: 60_000))
            }
        }

        let sorted = times.sorted { CMTimeCompare($0, $1) < 0 }
        var deduplicated: [CMTime] = []
        let dedupTol = CMTime(value: 1, timescale: 5000) // 0.2ms
        for t in sorted {
            if let last = deduplicated.last, t.isApproximatelyEqual(to: last, tolerance: dedupTol) {
                continue
            }
            deduplicated.append(t)
        }
        return deduplicated
    }

    public func resolveBoundaryFrameTimestamps(
        url: URL,
        mediaStartTime: CMTime = .zero,
        leftEnd: CMTime,
        rightStart: CMTime,
        leftRange: CMTimeRange,
        rightRange: CMTimeRange,
        nominalFrameDuration: CMTime
    ) async -> (beforeCutPTS: CMTime, afterCutPTS: CMTime, beforeNearby: [CMTime], afterNearby: [CMTime], usedPackets: Bool) {
        async let leftPacketsTask = probePacketTimestamps(
            url: url,
            around: leftEnd,
            windowSeconds: 1.5,
            mediaStartTime: mediaStartTime
        )
        let rightPackets: [CMTime]
        let leftPackets = await leftPacketsTask
        if abs(CMTimeSubtract(leftEnd, rightStart).seconds) < 0.8 {
            rightPackets = leftPackets
        } else {
            rightPackets = await probePacketTimestamps(
                url: url,
                around: rightStart,
                windowSeconds: 1.5,
                mediaStartTime: mediaStartTime
            )
        }

        let fallbackFrame = nominalFrameDuration.isValidNumeric && nominalFrameDuration > .zero
            ? nominalFrameDuration
            : CMTime(value: 1, timescale: 30)
        let epsilon = CMTime(value: 1, timescale: 2000) // 0.5 ms

        let leftCandidates = leftPackets.filter {
            CMTimeCompare($0, leftRange.start) >= 0
                && CMTimeCompare($0, CMTimeSubtract(leftEnd, epsilon)) < 0
        }
        let beforeCutPTS = leftCandidates.last ?? max(leftRange.start, CMTimeSubtract(leftEnd, fallbackFrame))

        let rightCandidates = rightPackets.filter {
            CMTimeCompare($0, CMTimeSubtract(rightStart, epsilon)) >= 0
                && CMTimeCompare($0, rightRange.end) < 0
        }
        let afterCutPTS = rightCandidates.first ?? rightStart

        let beforeNearby: [CMTime]
        if !leftCandidates.isEmpty {
            beforeNearby = Array(leftCandidates.suffix(3))
        } else {
            beforeNearby = [
                max(leftRange.start, CMTimeSubtract(beforeCutPTS, CMTimeMultiply(fallbackFrame, multiplier: 2))),
                max(leftRange.start, CMTimeSubtract(beforeCutPTS, fallbackFrame)),
                beforeCutPTS
            ]
        }

        let afterNearby: [CMTime]
        if !rightCandidates.isEmpty {
            afterNearby = Array(rightCandidates.prefix(3))
        } else {
            afterNearby = [
                afterCutPTS,
                min(rightRange.end, CMTimeAdd(afterCutPTS, fallbackFrame)),
                min(rightRange.end, CMTimeAdd(afterCutPTS, CMTimeMultiply(fallbackFrame, multiplier: 2)))
            ]
        }

        return (
            beforeCutPTS: beforeCutPTS,
            afterCutPTS: afterCutPTS,
            beforeNearby: beforeNearby,
            afterNearby: afterNearby,
            usedPackets: !leftPackets.isEmpty || !rightPackets.isEmpty
        )
    }

    public func extractExactFrame(
        url: URL,
        at pts: CMTime,
        isAVPlayerPlayable: Bool
    ) async -> NSImage? {
        let target = pts.isValidNumeric && pts > .zero ? pts : .zero

        if isAVPlayerPlayable {
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 960, height: 540)
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
            if let (cgImage, _) = try? await gen.image(at: target) {
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            }
        }

        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            return nil
        }

        // Two-stage seek (-ss before -i to nearest keyframe, -ss after -i for frame-accurate decode)
        let targetSec = max(0.0, target.seconds)
        let coarseSec = max(0.0, targetSec - 2.0)
        let fineSec = max(0.0, targetSec - coarseSec)

        var args = ["-nostdin", "-hide_banner", "-v", "error"]
        if coarseSec > 0.001 {
            args += ["-ss", String(format: "%.6f", coarseSec)]
        }
        args += ["-i", url.path]
        if fineSec > 0.0001 {
            args += ["-ss", String(format: "%.6f", fineSec)]
        }
        args += [
            "-frames:v", "1",
            "-vf", "scale='min(960,iw)':-2",
            "-f", "image2pipe",
            "-vcodec", "png",
            "pipe:1"
        ]

        guard let output = try? await runner.run(executableURL: ffmpeg, arguments: args, timeout: 60),
              !output.stdout.isEmpty else {
            return nil
        }
        return NSImage(data: output.stdout)
    }

    public func extractJoinPair(
        url: URL,
        mediaStartTime: CMTime = .zero,
        leftEnd: CMTime,
        rightStart: CMTime,
        leftRange: CMTimeRange,
        rightRange: CMTimeRange,
        nominalFrameDuration: CMTime,
        isAVPlayerPlayable: Bool
    ) async -> JoinBoundaryFrames {
        let resolved = await resolveBoundaryFrameTimestamps(
            url: url,
            mediaStartTime: mediaStartTime,
            leftEnd: leftEnd,
            rightStart: rightStart,
            leftRange: leftRange,
            rightRange: rightRange,
            nominalFrameDuration: nominalFrameDuration
        )
        async let beforeImg = extractExactFrame(url: url, at: resolved.beforeCutPTS, isAVPlayerPlayable: isAVPlayerPlayable)
        async let afterImg = extractExactFrame(url: url, at: resolved.afterCutPTS, isAVPlayerPlayable: isAVPlayerPlayable)
        return JoinBoundaryFrames(
            beforeCutPTS: resolved.beforeCutPTS,
            afterCutPTS: resolved.afterCutPTS,
            beforeNearbyPTS: resolved.beforeNearby,
            afterNearbyPTS: resolved.afterNearby,
            usedPacketTimestamps: resolved.usedPackets,
            beforeImage: await beforeImg,
            afterImage: await afterImg
        )
    }
}
