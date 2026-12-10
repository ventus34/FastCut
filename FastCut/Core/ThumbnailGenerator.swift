import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation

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
    private let maxCachedFrames = 120

    public init() {}

    public func clearCache() {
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

        if cachedURL != url.standardizedFileURL {
            clearCache()
            cachedURL = url.standardizedFileURL
        }

        let asset = AVURLAsset(url: url)
        let isPlayable = (try? await asset.load(.isPlayable)) ?? false
        guard isPlayable, !Task.isCancelled else {
            return []
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 136)
        let tolerance = CMTime(seconds: max(0.1, duration.seconds / Double(count * 3)), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        var results: [TimelineThumbnail] = []
        results.reserveCapacity(count)

        let step = duration.seconds / Double(count)
        for index in 0..<count {
            if Task.isCancelled { break }
            let targetSec = (Double(index) + 0.5) * step
            let targetTime = CMTime(seconds: targetSec, preferredTimescale: 600)
            let bucket = Int64((targetSec * 100.0).rounded())

            if let cached = cache[bucket] {
                results.append(TimelineThumbnail(time: targetTime, image: cached))
                continue
            }

            if let (cgImage, _) = try? await generator.image(at: targetTime) {
                storeInCache(cgImage, bucket: bucket)
                results.append(TimelineThumbnail(time: targetTime, image: cgImage))
                if results.count % 4 == 0 || results.count == count {
                    onBatch(results)
                }
            }
        }

        if !Task.isCancelled {
            onBatch(results)
        }
        return results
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
