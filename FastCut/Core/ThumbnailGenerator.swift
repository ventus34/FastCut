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

public struct TimelineThumbnailTile: Identifiable, Sendable {
    public let id: String
    public let time: CMTime
    public let range: CMTimeRange
    public let image: CGImage
    public let isOverview: Bool

    public init(time: CMTime, range: CMTimeRange, image: CGImage, isOverview: Bool) {
        let startMs = Int64((range.start.seconds * 1000.0).rounded())
        let durMs = Int64((range.duration.seconds * 1000.0).rounded())
        self.id = "\(isOverview ? "ov" : "dt")-\(startMs)-\(durMs)"
        self.time = time
        self.range = range
        self.image = image
        self.isOverview = isOverview
    }
}

public actor ThumbnailGenerator {
    private var cache: [Int64: CGImage] = [:]
    private var cacheOrder: [Int64] = []
    private var cachedURL: URL?
    private var generation: Int = 0
    private let maxCachedFrames = 180
    private let runner: ProcessRunner
    private let ffmpegURL: URL?
    private let diskCache: MediaDiskCache?

    public init(
        runner: ProcessRunner = ProcessRunner(),
        ffmpegURL: URL? = nil,
        diskCache: MediaDiskCache? = .shared
    ) {
        self.runner = runner
        self.ffmpegURL = ffmpegURL
        self.diskCache = diskCache
    }

    public func clearCache() {
        generation += 1
        cache.removeAll()
        cacheOrder.removeAll()
        cachedURL = nil
    }

    public func generateOverviewStrip(
        for url: URL,
        duration: CMTime,
        count: Int = 14,
        onBatch: @escaping @Sendable ([TimelineThumbnailTile]) -> Void
    ) async -> [TimelineThumbnailTile] {
        guard count > 0, duration.isValidNumeric, duration.seconds > 0.05 else { return [] }
        let fullRange = CMTimeRange(start: .zero, duration: duration)
        let step = duration.seconds / Double(count)
        let targets: [(index: Int, time: CMTime, range: CMTimeRange, bucket: Int64)] = (0..<count).map { idx in
            let startSec = Double(idx) * step
            let endSec = min(duration.seconds, Double(idx + 1) * step)
            let centerSec = (startSec + endSec) * 0.5
            let targetTime = CMTime(seconds: centerSec, preferredTimescale: 600)
            let range = CMTimeRange(
                start: CMTime(seconds: startSec, preferredTimescale: 600),
                end: CMTime(seconds: endSec, preferredTimescale: 600)
            )
            let bucket = Int64((centerSec * 100.0).rounded())
            return (idx, targetTime, range, bucket)
        }
        _ = fullRange
        return await extractTiles(
            for: url,
            duration: duration,
            targets: targets,
            isOverview: true,
            toleranceSeconds: max(0.15, step * 0.45),
            onBatch: onBatch
        )
    }

    public func generateViewportStrip(
        for url: URL,
        duration: CMTime,
        visibleRange: CMTimeRange,
        viewportWidth: CGFloat,
        zoom: Double,
        onBatch: @escaping @Sendable ([TimelineThumbnailTile]) -> Void
    ) async -> [TimelineThumbnailTile] {
        guard duration.isValidNumeric, duration.seconds > 0.05 else { return [] }
        let fullRange = CMTimeRange(start: .zero, duration: duration)
        let clampedVisible = CMTimeRangeGetIntersection(visibleRange, otherRange: fullRange)
        let effectiveVisible = (clampedVisible.isValid && clampedVisible.duration > .zero)
            ? clampedVisible
            : fullRange

        // Add 35% overscan on both sides so smooth scrolling hits already-decoded tiles
        let overscanSec = effectiveVisible.duration.seconds * 0.35
        let winStartSec = max(0.0, effectiveVisible.start.seconds - overscanSec)
        let winEndSec = min(duration.seconds, effectiveVisible.end.seconds + overscanSec)

        // Quantize grid density to zoom tier so nearby zoom levels share cached buckets
        let safeViewport = max(240.0, Double(viewportWidth))
        let baseTilesPerScreen = max(12.0, min(28.0, (safeViewport / 68.0).rounded()))
        let tier = max(0, min(5, Int(floor(log2(max(1.0, zoom))))))
        let totalGridTiles = max(12, Int(baseTilesPerScreen) * (1 << tier))
        let stepSec = duration.seconds / Double(totalGridTiles)

        let firstIdx = max(0, Int((winStartSec / stepSec).rounded(.down)))
        let lastIdx = min(totalGridTiles - 1, Int((winEndSec / stepSec).rounded(.down)))
        guard firstIdx <= lastIdx else { return [] }

        let targets: [(index: Int, time: CMTime, range: CMTimeRange, bucket: Int64)] = (firstIdx...lastIdx).enumerated().map { offset, gridIdx in
            let startSec = Double(gridIdx) * stepSec
            let endSec = min(duration.seconds, Double(gridIdx + 1) * stepSec)
            let centerSec = (startSec + endSec) * 0.5
            let targetTime = CMTime(seconds: centerSec, preferredTimescale: 600)
            let range = CMTimeRange(
                start: CMTime(seconds: startSec, preferredTimescale: 600),
                end: CMTime(seconds: endSec, preferredTimescale: 600)
            )
            let bucket = Int64((centerSec * 100.0).rounded())
            return (offset, targetTime, range, bucket)
        }

        return await extractTiles(
            for: url,
            duration: duration,
            targets: targets,
            isOverview: false,
            toleranceSeconds: max(0.04, min(0.35, stepSec * 0.35)),
            onBatch: onBatch
        )
    }

    public func generateStrip(
        for url: URL,
        duration: CMTime,
        count: Int,
        onBatch: @escaping @Sendable ([TimelineThumbnail]) -> Void
    ) async -> [TimelineThumbnail] {
        let tiles = await generateOverviewStrip(for: url, duration: duration, count: count) { batch in
            onBatch(batch.map { TimelineThumbnail(time: $0.time, image: $0.image) })
        }
        return tiles.map { TimelineThumbnail(time: $0.time, image: $0.image) }
    }

    public func extractThumbnailsAtTimes(
        for url: URL,
        duration: CMTime,
        targets: [(id: UUID, midpoint: CMTime)]
    ) async -> [(UUID, CGImage)] {
        guard !targets.isEmpty, duration.isValidNumeric, duration.seconds > 0.05 else { return [] }
        let mapped: [(index: Int, time: CMTime, range: CMTimeRange, bucket: Int64)] = targets.enumerated().map { idx, entry in
            let sec = min(max(0, entry.midpoint.seconds), duration.seconds)
            let t = CMTime(seconds: sec, preferredTimescale: 600)
            let range = CMTimeRange(start: t, duration: CMTime(seconds: 0.1, preferredTimescale: 600))
            let bucket = Int64((sec * 100.0).rounded())
            return (idx, t, range, bucket)
        }
        let tiles = await extractTiles(
            for: url,
            duration: duration,
            targets: mapped,
            isOverview: false,
            toleranceSeconds: 0.25,
            onBatch: { _ in }
        )
        var result: [(UUID, CGImage)] = []
        for tile in tiles {
            let tileMs = Int64((tile.time.seconds * 100.0).rounded())
            if let match = targets.first(where: { Int64((min(max(0, $0.midpoint.seconds), duration.seconds) * 100.0).rounded()) == tileMs }) {
                result.append((match.id, tile.image))
            }
        }
        return result
    }

    private func extractTiles(
        for url: URL,
        duration: CMTime,
        targets: [(index: Int, time: CMTime, range: CMTimeRange, bucket: Int64)],
        isOverview: Bool,
        toleranceSeconds: Double,
        onBatch: @escaping @Sendable ([TimelineThumbnailTile]) -> Void
    ) async -> [TimelineThumbnailTile] {
        guard !targets.isEmpty else { return [] }

        let standardized = url.standardizedFileURL
        if cachedURL != standardized {
            clearCache()
            cachedURL = standardized
        }
        let activeGeneration = generation

        var slotImages: [Int: TimelineThumbnailTile] = [:]
        var missingTargets: [(index: Int, time: CMTime, range: CMTimeRange, bucket: Int64)] = []

        for target in targets {
            if let cached = cache[target.bucket] {
                touchInMemoryCache(bucket: target.bucket)
                slotImages[target.index] = TimelineThumbnailTile(
                    time: target.time,
                    range: target.range,
                    image: cached,
                    isOverview: isOverview
                )
            } else if let diskCache,
                      let diskImg = await diskCache.loadThumbnail(
                          for: standardized,
                          streamIndex: 0,
                          timeBucketMs: target.bucket * 10,
                          maxDimension: 240
                      ) {
                storeInCache(diskImg, bucket: target.bucket)
                slotImages[target.index] = TimelineThumbnailTile(
                    time: target.time,
                    range: target.range,
                    image: diskImg,
                    isOverview: isOverview
                )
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
            let tolerance = CMTime(seconds: toleranceSeconds, preferredTimescale: 600)
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance

            let requestedTimes = missingTargets.map(\.time)
            var bucketLookup: [Int64: (index: Int, time: CMTime, range: CMTimeRange, bucket: Int64)] = [:]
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
                        if let diskCache {
                            await diskCache.storeThumbnail(
                                cgImage,
                                for: standardized,
                                streamIndex: 0,
                                timeBucketMs: target.bucket * 10,
                                maxDimension: 240
                            )
                        }
                        slotImages[target.index] = TimelineThumbnailTile(
                            time: target.time,
                            range: target.range,
                            image: cgImage,
                            isOverview: isOverview
                        )
                        decodedCount += 1
                        if decodedCount % 4 == 0 {
                            onBatch(targets.compactMap { slotImages[$0.index] })
                        }
                    }
                }
            }
        }

        let remainingTargets = missingTargets.filter { slotImages[$0.index] == nil }
        if !remainingTargets.isEmpty, let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") {
            let maxConcurrent = 4
            let runner = self.runner
            var nextIdx = 0

            await withTaskGroup(of: (Int, CMTime, CMTimeRange, Int64, CGImage?).self) { group in
                func enqueueNext() {
                    guard nextIdx < remainingTargets.count, !Task.isCancelled else { return }
                    let target = remainingTargets[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        let cgImage = await Self.extractFFmpegThumbnail(
                            ffmpeg: ffmpeg,
                            runner: runner,
                            url: standardized,
                            at: target.time
                        )
                        return (target.index, target.time, target.range, target.bucket, cgImage)
                    }
                }

                for _ in 0..<min(maxConcurrent, remainingTargets.count) {
                    enqueueNext()
                }

                var decodedCount = 0
                for await (index, time, range, bucket, cgImage) in group {
                    guard !Task.isCancelled, self.generation == activeGeneration else {
                        group.cancelAll()
                        return
                    }
                    if let cgImage {
                        storeInCache(cgImage, bucket: bucket)
                        if let diskCache {
                            await diskCache.storeThumbnail(
                                cgImage,
                                for: standardized,
                                streamIndex: 0,
                                timeBucketMs: bucket * 10,
                                maxDimension: 240
                            )
                        }
                        slotImages[index] = TimelineThumbnailTile(
                            time: time,
                            range: range,
                            image: cgImage,
                            isOverview: isOverview
                        )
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

    private func touchInMemoryCache(bucket: Int64) {
        if let idx = cacheOrder.firstIndex(of: bucket) {
            cacheOrder.remove(at: idx)
            cacheOrder.append(bucket)
        }
    }

    private func storeInCache(_ image: CGImage, bucket: Int64) {
        if cache[bucket] == nil {
            cacheOrder.append(bucket)
        } else {
            touchInMemoryCache(bucket: bucket)
        }
        cache[bucket] = image
        while cacheOrder.count > maxCachedFrames {
            let evicted = cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }
}
