import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO

public struct TimelineThumbnail: Identifiable, Sendable {
    public let id: Int64
    public let time: CMTime
    public let image: CGImage

    public init(time: CMTime, image: CGImage) {
        self.id = Int64((time.seconds * 1000.0).rounded())
        self.time = time
        self.image = image
    }
}

public actor ThumbnailGenerator {
    private var cache: [Int64: CGImage] = [:]
    private var cacheOrder: [Int64] = []
    private var cachedURL: URL?
    private var generation: Int = 0
    private let maxCachedFrames = 120
    private let runner: ProcessRunner

    public init(runner: ProcessRunner = ProcessRunner()) {
        self.runner = runner
    }

    public func clearCache() {
        generation += 1
        cache.removeAll()
        cacheOrder.removeAll()
        cachedURL = nil
    }

    public func generateStrip(
        for url: URL,
        duration: CMTime,
        count: Int,
        onBatch: @escaping @Sendable ([TimelineThumbnail]) -> Void
    ) async -> [TimelineThumbnail] {
        guard count > 0, duration.isValidNumeric, duration.seconds > 0.05 else {
            return []
        }

        let standardized = url.standardizedFileURL
        if cachedURL != standardized {
            clearCache()
            cachedURL = standardized
        }
        let activeGeneration = generation

        let step = duration.seconds / Double(count)
        let targets: [(index: Int, time: CMTime, bucket: Int64)] = (0..<count).map { index in
            let targetSec = (Double(index) + 0.5) * step
            let targetTime = CMTime(seconds: targetSec, preferredTimescale: 600)
            let bucket = Int64((targetSec * 100.0).rounded())
            return (index, targetTime, bucket)
        }

        var slotImages: [Int: TimelineThumbnail] = [:]
        var missingTargets: [(index: Int, time: CMTime, bucket: Int64)] = []
        for target in targets {
            if let cached = cache[target.bucket] {
                slotImages[target.index] = TimelineThumbnail(time: target.time, image: cached)
            } else {
                missingTargets.append(target)
            }
        }

        if missingTargets.isEmpty {
            let ordered = targets.compactMap { slotImages[$0.index] }
            onBatch(ordered)
            return ordered
        }

        if !slotImages.isEmpty {
            let initial = targets.compactMap { slotImages[$0.index] }
            onBatch(initial)
        }

        let asset = AVURLAsset(url: standardized)
        let isPlayable = (try? await asset.load(.isPlayable)) ?? false
        guard !Task.isCancelled, self.generation == activeGeneration else {
            return []
        }

        if isPlayable {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 240, height: 136)
            let tolerance = CMTime(seconds: max(0.1, duration.seconds / Double(count * 3)), preferredTimescale: 600)
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance

            let requestedTimes = missingTargets.map(\.time)
            var bucketLookup: [Int64: (index: Int, time: CMTime, bucket: Int64)] = [:]
            for item in missingTargets {
                let key = Int64((item.time.seconds * 1000.0).rounded())
                bucketLookup[key] = item
            }

            var decodedCount = 0
            for await result in generator.images(for: requestedTimes) {
                guard !Task.isCancelled, self.generation == activeGeneration else {
                    return []
                }
                if let cgImage = try? result.image {
                    let key = Int64((result.requestedTime.seconds * 1000.0).rounded())
                    if let target = bucketLookup[key] {
                        storeInCache(cgImage, bucket: target.bucket)
                        slotImages[target.index] = TimelineThumbnail(time: target.time, image: cgImage)
                        decodedCount += 1
                        if decodedCount % 4 == 0 {
                            onBatch(targets.compactMap { slotImages[$0.index] })
                        }
                    }
                }
            }
        } else if let ffmpeg = ToolLocator.locate("ffmpeg") {
            let maxConcurrent = 4
            let runner = self.runner
            var nextIdx = 0

            await withTaskGroup(of: (Int, CMTime, Int64, CGImage?).self) { group in
                func enqueueNext() {
                    guard nextIdx < missingTargets.count, !Task.isCancelled else { return }
                    let target = missingTargets[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        let cgImage = await Self.extractFFmpegThumbnail(
                            ffmpeg: ffmpeg,
                            runner: runner,
                            url: standardized,
                            at: target.time
                        )
                        return (target.index, target.time, target.bucket, cgImage)
                    }
                }

                for _ in 0..<min(maxConcurrent, missingTargets.count) {
                    enqueueNext()
                }

                var decodedCount = 0
                for await (index, time, bucket, cgImage) in group {
                    guard !Task.isCancelled, self.generation == activeGeneration else {
                        group.cancelAll()
                        return
                    }
                    if let cgImage {
                        storeInCache(cgImage, bucket: bucket)
                        slotImages[index] = TimelineThumbnail(time: time, image: cgImage)
                        decodedCount += 1
                        if decodedCount % 4 == 0 {
                            onBatch(targets.compactMap { slotImages[$0.index] })
                        }
                    }
                    enqueueNext()
                }
            }
        }

        guard !Task.isCancelled, self.generation == activeGeneration else {
            return []
        }
        let finalResults = targets.compactMap { slotImages[$0.index] }
        onBatch(finalResults)
        return finalResults
    }

    private static func extractFFmpegThumbnail(
        ffmpeg: URL,
        runner: ProcessRunner,
        url: URL,
        at time: CMTime
    ) async -> CGImage? {
        let clamped = time.isValidNumeric && time > .zero ? time : .zero
        let args = [
            "-nostdin",
            "-hide_banner",
            "-v", "error",
            "-ss", TimeFormatting.formatFFmpegSeconds(clamped),
            "-i", url.path,
            "-frames:v", "1",
            "-vf", "scale=240:-2",
            "-f", "image2pipe",
            "-vcodec", "mjpeg",
            "pipe:1"
        ]
        guard let output = try? await runner.run(executableURL: ffmpeg, arguments: args),
              !output.stdout.isEmpty,
              let source = CGImageSourceCreateWithData(output.stdout as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        return cgImage
    }

    private func storeInCache(_ image: CGImage, bucket: Int64) {
        if cache[bucket] == nil {
            cacheOrder.append(bucket)
        }
        cache[bucket] = image
        while cacheOrder.count > maxCachedFrames {
            let evicted = cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }
}
