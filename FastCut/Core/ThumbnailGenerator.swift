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
        self.id = CMTimeConvertScale(time, timescale: 60_000, method: .default).value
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
        let startTicks = CMTimeConvertScale(range.start, timescale: 60_000, method: .default).value
        let durationTicks = CMTimeConvertScale(range.duration, timescale: 60_000, method: .default).value
        self.id = "\(isOverview ? "ov" : "dt")-\(startTicks)-\(durationTicks)"
        self.time = time
        self.range = range
        self.image = image
        self.isOverview = isOverview
    }
}

public actor ThumbnailGenerator {
    private struct Target: Sendable {
        let index: Int
        let time: CMTime
        let range: CMTimeRange
    }

    private var cache: [String: CGImage] = [:]
    private var cacheOrder: [String] = []
    private var cachedIdentity: CacheFileIdentity?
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
        cachedIdentity = nil
    }

    public func generateOverviewStrip(
        for url: URL,
        duration: CMTime,
        count: Int = 14,
        onBatch: @escaping @Sendable ([TimelineThumbnailTile]) -> Void
    ) async -> [TimelineThumbnailTile] {
        guard count > 0, duration.isValidNumeric, duration.seconds > 0.05 else { return [] }
        let step = duration.seconds / Double(count)
        let targets: [Target] = (0..<count).map { idx in
            let startSec = Double(idx) * step
            let endSec = min(duration.seconds, Double(idx + 1) * step)
            let centerSec = (startSec + endSec) * 0.5
            let targetTime = CMTime(seconds: centerSec, preferredTimescale: 60_000)
            let range = CMTimeRange(
                start: CMTime(seconds: startSec, preferredTimescale: 60_000),
                end: CMTime(seconds: endSec, preferredTimescale: 60_000)
            )
            return Target(index: idx, time: targetTime, range: range)
        }
        let tiles = await extractTiles(
            for: url,
            targets: targets,
            isOverview: true,
            toleranceSeconds: max(0.15, step * 0.45),
            onBatch: onBatch
        )
        return targets.compactMap { tiles[$0.index] }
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

        let fetchRange = Self.viewportFetchRange(effectiveVisible, duration: duration)
        let totalGridTiles = Self.viewportGridTileCount(viewportWidth: viewportWidth, zoom: zoom)
        let stepSec = duration.seconds / Double(totalGridTiles)

        let firstIdx = max(0, Int((fetchRange.start.seconds / stepSec).rounded(.down)))
        let lastIdx = min(totalGridTiles - 1, Int((fetchRange.end.seconds / stepSec).rounded(.down)))
        guard firstIdx <= lastIdx else { return [] }

        let targets: [Target] = (firstIdx...lastIdx).enumerated().map { offset, gridIdx in
            let startSec = Double(gridIdx) * stepSec
            let endSec = min(duration.seconds, Double(gridIdx + 1) * stepSec)
            let centerSec = (startSec + endSec) * 0.5
            let targetTime = CMTime(seconds: centerSec, preferredTimescale: 60_000)
            let range = CMTimeRange(
                start: CMTime(seconds: startSec, preferredTimescale: 60_000),
                end: CMTime(seconds: endSec, preferredTimescale: 60_000)
            )
            return Target(index: offset, time: targetTime, range: range)
        }

        let tiles = await extractTiles(
            for: url,
            targets: targets,
            isOverview: false,
            toleranceSeconds: max(0.04, min(0.35, stepSec * 0.35)),
            onBatch: onBatch
        )
        return targets.compactMap { tiles[$0.index] }
    }

    nonisolated static func viewportFetchRange(_ visible: CMTimeRange, duration: CMTime) -> CMTimeRange {
        let overscan = visible.duration.seconds * 0.35
        let start = max(0, visible.start.seconds - overscan)
        let end = min(duration.seconds, visible.end.seconds + overscan)
        return CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 60_000),
            end: CMTime(seconds: end, preferredTimescale: 60_000)
        )
    }

    nonisolated static func viewportGridTileCount(viewportWidth: CGFloat, zoom: Double) -> Int {
        let safeViewport = max(240.0, viewportWidth.isFinite ? Double(viewportWidth) : 800)
        let baseTilesPerScreen = max(12.0, min(28.0, (safeViewport / 68.0).rounded()))
        let safeZoom = zoom.isFinite ? min(32.0, max(1.0, zoom)) : 1
        let tier = Int(floor(log2(safeZoom)))
        return max(12, Int(baseTilesPerScreen) * (1 << tier))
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
        let mapped: [Target] = targets.enumerated().compactMap { index, entry in
            guard entry.midpoint.isValidNumeric else { return nil }
            let sec = min(max(0, entry.midpoint.seconds), duration.seconds)
            let time = CMTime(seconds: sec, preferredTimescale: 60_000)
            let range = CMTimeRange(start: time, duration: CMTime(value: 1, timescale: 10))
            return Target(index: index, time: time, range: range)
        }
        let tiles = await extractTiles(
            for: url,
            targets: mapped,
            isOverview: false,
            toleranceSeconds: 0,
            onBatch: { _ in }
        )
        return mapped.compactMap { target in
            tiles[target.index].map { (targets[target.index].id, $0.image) }
        }
    }

    private func extractTiles(
        for url: URL,
        targets: [Target],
        isOverview: Bool,
        toleranceSeconds: Double,
        onBatch: @escaping @Sendable ([TimelineThumbnailTile]) -> Void
    ) async -> [Int: TimelineThumbnailTile] {
        let standardized = url.standardizedFileURL
        guard !targets.isEmpty, !Task.isCancelled,
              let identity = CacheFileIdentity.compute(for: standardized) else { return [:] }

        if cachedIdentity != identity {
            clearCache()
            cachedIdentity = identity
        }
        let activeGeneration = generation
        let tolerance = CMTime(seconds: toleranceSeconds, preferredTimescale: 60_000)

        // Include the actual requested time and decode tolerance in both caches.
        // An approximate overview frame must not satisfy a precise storyboard request.
        func signature(_ time: CMTime) -> String {
            "thumb_v2_\(time.value)_tol\(tolerance.value)_240x136"
        }

        var slotImages: [Int: TimelineThumbnailTile] = [:]
        func record(_ image: CGImage, for targets: [Target]) {
            for target in targets {
                slotImages[target.index] = TimelineThumbnailTile(
                    time: target.time,
                    range: target.range,
                    image: image,
                    isOverview: isOverview
                )
            }
        }

        func publishBatch() {
            onBatch(targets.compactMap { slotImages[$0.index] })
        }

        let groups = Dictionary(grouping: targets, by: { $0.time.value })
        var seen = Set<Int64>()
        let times = targets.map(\.time).filter { seen.insert($0.value).inserted }
        var missingTimes: [CMTime] = []
        for time in times {
            guard !Task.isCancelled, generation == activeGeneration else { return [:] }
            let key = signature(time)
            if let cached = cache[key] {
                touchInMemoryCache(key: key)
                record(cached, for: groups[time.value] ?? [])
            } else {
                let diskImage = await diskCache?.loadThumbnail(identity: identity, signature: key)
                guard !Task.isCancelled, generation == activeGeneration else { return [:] }
                if let diskImage {
                    storeInCache(diskImage, key: key)
                    record(diskImage, for: groups[time.value] ?? [])
                } else {
                    missingTimes.append(time)
                }
            }
        }

        if missingTimes.isEmpty {
            guard CacheFileIdentity.compute(for: standardized) == identity else { return [:] }
            publishBatch()
            return slotImages
        }
        if !slotImages.isEmpty {
            publishBatch()
        }

        let asset = AVURLAsset(url: standardized)
        let isPlayable = (try? await asset.load(.isPlayable)) ?? false
        guard !Task.isCancelled, generation == activeGeneration else { return [:] }

        var decodedTimes = Set<Int64>()
        if isPlayable {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 240, height: 136)
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance

            for await result in generator.images(for: missingTimes) {
                guard !Task.isCancelled, generation == activeGeneration else { return [:] }
                let time = CMTimeConvertScale(result.requestedTime, timescale: 60_000, method: .default)
                if let image = try? result.image, let group = groups[time.value] {
                    guard await cacheDecodedImage(image, key: signature(time), identity: identity, generation: activeGeneration) else {
                        return [:]
                    }
                    record(image, for: group)
                    if decodedTimes.insert(time.value).inserted, decodedTimes.count % 4 == 0 {
                        publishBatch()
                    }
                }
            }
        }

        let remainingTimes = missingTimes.filter { !decodedTimes.contains($0.value) }
        if !remainingTimes.isEmpty, let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") {
            let maxConcurrent = 4
            let runner = self.runner
            var nextIdx = 0

            await withTaskGroup(of: (CMTime, CGImage?).self) { group in
                func enqueueNext() {
                    guard nextIdx < remainingTimes.count, !Task.isCancelled else { return }
                    let time = remainingTimes[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        let image = await Self.extractFFmpegThumbnail(
                            ffmpeg: ffmpeg, runner: runner, url: standardized, at: time
                        )
                        return (time, image)
                    }
                }

                for _ in 0..<min(maxConcurrent, remainingTimes.count) {
                    enqueueNext()
                }

                for await (time, image) in group {
                    guard !Task.isCancelled, generation == activeGeneration else {
                        group.cancelAll()
                        return
                    }
                    if let image, let targets = groups[time.value] {
                        guard await cacheDecodedImage(image, key: signature(time), identity: identity, generation: activeGeneration) else {
                            group.cancelAll()
                            return
                        }
                        record(image, for: targets)
                        if decodedTimes.insert(time.value).inserted, decodedTimes.count % 4 == 0 {
                            publishBatch()
                        }
                    }
                    enqueueNext()
                }
            }
        }

        guard !Task.isCancelled, generation == activeGeneration,
              CacheFileIdentity.compute(for: standardized) == identity else { return [:] }

        publishBatch()
        return slotImages
    }

    private func cacheDecodedImage(
        _ image: CGImage,
        key: String,
        identity: CacheFileIdentity,
        generation activeGeneration: Int
    ) async -> Bool {
        guard !Task.isCancelled, generation == activeGeneration,
              CacheFileIdentity.compute(for: URL(fileURLWithPath: identity.standardizedPath)) == identity else {
            return false
        }
        storeInCache(image, key: key)
        if let diskCache {
            await diskCache.storeThumbnail(image, identity: identity, signature: key)
        }
        return !Task.isCancelled && generation == activeGeneration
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
        guard let output = try? await runner.run(executableURL: ffmpeg, arguments: args, timeout: 60),
              !output.stdout.isEmpty,
              let source = CGImageSourceCreateWithData(output.stdout as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        return cgImage
    }

    private func touchInMemoryCache(key: String) {
        if let idx = cacheOrder.firstIndex(of: key) {
            cacheOrder.remove(at: idx)
            cacheOrder.append(key)
        }
    }

    private func storeInCache(_ image: CGImage, key: String) {
        if cache[key] == nil {
            cacheOrder.append(key)
        } else {
            touchInMemoryCache(key: key)
        }
        cache[key] = image
        while cacheOrder.count > maxCachedFrames {
            let evicted = cacheOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }
}
