import AppKit
import AVFoundation
import CoreMedia
import Foundation
import Observation

public enum TimelineDragMode: Equatable {
    case scrub
    case markA
    case markB
    case segmentStart(UUID)
    case segmentEnd(UUID)
}

@Observable
@MainActor
public final class TimelineCoordinator {
    public var zoom: Double = 1.0
    public var hoverX: CGFloat?
    public var hoverTime: CMTime?
    public var hoverEditorAnchorX: CGFloat?
    public var hoverEditorAnchorY: CGFloat?
    public var hoverEditorBounds: CGRect?
    public var magnifyBaseZoom: Double = 1.0
    public var pinchStartZoom: Double?
    public var activeDragMode: TimelineDragMode?
    public var dragStartSession: EditSession?

    public private(set) var thumbnails: [TimelineThumbnail] = []
    public private(set) var overviewThumbnails: [TimelineThumbnailTile] = []
    public private(set) var detailThumbnails: [TimelineThumbnailTile] = []
    public private(set) var segmentThumbnails: [UUID: CGImage] = [:]
    public private(set) var waveformPeaks: [Float] = []
    public private(set) var activeWaveformPeaks: [Float] = []
    public private(set) var activeWaveformRange: CMTimeRange = .zero
    public var overviewWaveformPeaks: [Float] {
        waveformPyramid?.coarsestPeaks ?? []
    }
    public private(set) var isGeneratingWaveform: Bool = false
    public private(set) var previewFrameImage: NSImage?
    public private(set) var isLoadingPreviewFrame: Bool = false
    public private(set) var hoverPreviewImage: NSImage?
    public private(set) var visibleRange: CMTimeRange = .zero
    public private(set) var viewportWidth: CGFloat = 800
    public private(set) var scrollOffsetX: CGFloat = 0

    private let thumbnailGenerator: ThumbnailGenerator
    private let waveformGenerator: WaveformGenerator
    private let framePreviewExtractor: FramePreviewExtractor

    private var generation: Int = 0
    private var overviewThumbnailGeneration: Int = 0
    private var detailThumbnailGeneration: Int = 0
    private var detailWaveformGeneration: Int = 0
    private var thumbnailTask: Task<Void, Never>?
    private var detailThumbnailTask: Task<Void, Never>?
    private var segmentThumbnailTask: Task<Void, Never>?
    private var segmentThumbnailTimes: [UUID: CMTime] = [:]
    private var pendingSegmentThumbnailTimes: [UUID: CMTime]?
    private var segmentThumbnailGeneration = 0
    private var overviewBatchCount = 0
    private var detailBatchCount = 0
    private var detailThumbnailGrid: Int?
    private var detailThumbnailRequest: (range: CMTimeRange, grid: Int)?
    private var generatesVideoThumbnails = false
    private var waveformTask: Task<Void, Never>?
    private var detailWaveformTask: Task<Void, Never>?
    private var previewFrameTask: Task<Void, Never>?
    private var hoverDecodeTask: Task<Void, Never>?
    private var pendingHoverRequest: (url: URL, time: CMTime, isNativelyPlayable: Bool)?
    private var lastDecodedHoverTime: CMTime?
    private var waveformPyramid: WaveformPyramid?
    private var cachedDetailSlice: WaveformWindowSlice?
    private var detailWaveformRequest: (range: CMTimeRange, buckets: Int)?
    private var cachedHoverAssetURL: URL?
    private var cachedHoverGenerator: AVAssetImageGenerator?

    public init(
        framePreviewExtractor: FramePreviewExtractor = FramePreviewExtractor(),
        diskCache: MediaDiskCache? = .shared,
        runner: ProcessRunner = ProcessRunner()
    ) {
        self.framePreviewExtractor = framePreviewExtractor
        self.thumbnailGenerator = ThumbnailGenerator(runner: runner, diskCache: diskCache)
        self.waveformGenerator = WaveformGenerator(runner: runner, diskCache: diskCache)
    }

    public func reset() {
        generation += 1
        overviewThumbnailGeneration += 1
        detailThumbnailGeneration += 1
        detailWaveformGeneration += 1
        segmentThumbnailGeneration += 1
        thumbnailTask?.cancel()
        detailThumbnailTask?.cancel()
        segmentThumbnailTask?.cancel()
        waveformTask?.cancel()
        detailWaveformTask?.cancel()
        previewFrameTask?.cancel()
        hoverDecodeTask?.cancel()
        hoverDecodeTask = nil
        pendingHoverRequest = nil
        lastDecodedHoverTime = nil
        zoom = 1.0
        magnifyBaseZoom = 1.0
        pinchStartZoom = nil
        activeDragMode = nil
        dragStartSession = nil
        hoverX = nil
        hoverTime = nil
        hoverEditorAnchorX = nil
        hoverEditorAnchorY = nil
        hoverEditorBounds = nil
        scrollOffsetX = 0
        thumbnails = []
        overviewThumbnails = []
        detailThumbnails = []
        detailThumbnailGrid = nil
        detailThumbnailRequest = nil
        generatesVideoThumbnails = false
        segmentThumbnails = [:]
        segmentThumbnailTimes = [:]
        pendingSegmentThumbnailTimes = nil
        waveformPeaks = []
        activeWaveformPeaks = []
        activeWaveformRange = .zero
        waveformPyramid = nil
        cachedDetailSlice = nil
        detailWaveformRequest = nil
        visibleRange = .zero
        isGeneratingWaveform = false
        previewFrameImage = nil
        isLoadingPreviewFrame = false
        hoverPreviewImage = nil
        cachedHoverAssetURL = nil
        cachedHoverGenerator = nil
        // The generators validate source identity and reject outdated work.
        // An asynchronous clear here could race the next source's first requests.
    }

    public func zoomIn(url: URL?, duration: CMTime, audioStreamIndex: Int? = nil, isNativelyPlayable: Bool) {
        setZoom(zoom * 1.5, url: url, duration: duration, audioStreamIndex: audioStreamIndex, isNativelyPlayable: isNativelyPlayable)
    }

    public func zoomOut(url: URL?, duration: CMTime, audioStreamIndex: Int? = nil, isNativelyPlayable: Bool) {
        setZoom(zoom / 1.5, url: url, duration: duration, audioStreamIndex: audioStreamIndex, isNativelyPlayable: isNativelyPlayable)
    }

    public func resetZoom(url: URL?, duration: CMTime, audioStreamIndex: Int? = nil, isNativelyPlayable: Bool) {
        setZoom(1.0, url: url, duration: duration, audioStreamIndex: audioStreamIndex, isNativelyPlayable: isNativelyPlayable)
    }

    public func setZoom(
        _ newZoom: Double,
        url: URL?,
        duration: CMTime,
        audioStreamIndex: Int? = nil,
        isNativelyPlayable: Bool
    ) {
        guard newZoom.isFinite else { return }
        let clamped = min(32.0, max(1.0, newZoom))
        guard abs(clamped - zoom) > 0.01 else { return }
        zoom = clamped
        _ = isNativelyPlayable
        guard let url, duration > .zero else { return }

        if clamped <= 1.02 {
            visibleRange = CMTimeRange(start: .zero, duration: duration)
            scrollOffsetX = 0
            detailThumbnailGeneration += 1
            detailThumbnailTask?.cancel()
            detailThumbnailRequest = nil
            detailThumbnailGrid = nil
            detailWaveformGeneration += 1
            detailWaveformTask?.cancel()
            detailWaveformRequest = nil
            cachedDetailSlice = nil
            detailThumbnails = []
            refreshActiveWaveformSlice(url: url, audioStreamIndex: audioStreamIndex, duration: duration)
        } else {
            let center = (visibleRange.isValid && visibleRange.duration > .zero)
                ? CMTimeAdd(visibleRange.start, CMTimeMultiplyByFloat64(visibleRange.duration, multiplier: 0.5))
                : CMTimeMultiplyByFloat64(duration, multiplier: 0.5)
            let newVisSec = duration.seconds / clamped
            let startSec = max(0.0, min(duration.seconds - newVisSec, center.seconds - newVisSec * 0.5))
            let newRange = CMTimeRange(
                start: CMTime(seconds: startSec, preferredTimescale: 60_000),
                duration: CMTime(seconds: newVisSec, preferredTimescale: 60_000)
            )
            updateViewport(
                visibleRange: newRange,
                viewportWidth: viewportWidth,
                url: url,
                duration: duration,
                audioStreamIndex: audioStreamIndex,
                forceRefresh: true
            )
        }
    }

    public func scheduleThumbnails(for url: URL, duration: CMTime) {
        generatesVideoThumbnails = true
        thumbnailTask?.cancel()
        overviewThumbnailGeneration += 1
        let overviewGen = overviewThumbnailGeneration
        overviewBatchCount = 0
        let activeGeneration = generation
        if visibleRange == .zero || !visibleRange.isValid {
            visibleRange = CMTimeRange(start: .zero, duration: duration)
        }
        let overviewCount = max(12, min(18, Int((viewportWidth / 70.0).rounded())))
        thumbnailTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.thumbnailGenerator.generateOverviewStrip(for: url, duration: duration, count: overviewCount) { [weak self] batch in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == activeGeneration,
                          self.overviewThumbnailGeneration == overviewGen,
                          batch.count >= self.overviewBatchCount else { return }
                    self.overviewBatchCount = batch.count
                    self.overviewThumbnails = batch
                    self.thumbnails = batch.map { TimelineThumbnail(time: $0.time, image: $0.image) }
                }
            }
        }
        if zoom > 1.05 {
            scheduleDetailThumbnails(for: url, duration: duration, visibleRange: visibleRange, viewportWidth: viewportWidth)
        }
    }

    public func scheduleSegmentThumbnails(for url: URL, segments: [VideoSegment], duration: CMTime) {
        guard duration.isValidNumeric, duration > .zero else { return }
        let currentTimes = Dictionary(uniqueKeysWithValues: segments.map {
            ($0.id, CMTimeAdd($0.start, CMTimeMultiplyByFloat64($0.duration, multiplier: 0.5)))
        })
        for id in Array(segmentThumbnailTimes.keys) where currentTimes[id] != segmentThumbnailTimes[id] {
            segmentThumbnails.removeValue(forKey: id)
            segmentThumbnailTimes.removeValue(forKey: id)
        }
        let targets = segments.compactMap { segment -> (id: UUID, midpoint: CMTime)? in
            guard segmentThumbnails[segment.id] == nil, let time = currentTimes[segment.id] else { return nil }
            return (segment.id, time)
        }
        let pendingTimes = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0.midpoint) })
        if pendingSegmentThumbnailTimes == pendingTimes { return }
        segmentThumbnailTask?.cancel()
        segmentThumbnailGeneration += 1
        let segmentGen = segmentThumbnailGeneration
        pendingSegmentThumbnailTimes = targets.isEmpty ? nil : pendingTimes
        guard !targets.isEmpty else { return }
        let activeGen = generation
        segmentThumbnailTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(65))
            guard let self, !Task.isCancelled, self.segmentThumbnailGeneration == segmentGen else { return }
            let images = await self.thumbnailGenerator.extractThumbnailsAtTimes(
                for: url,
                duration: duration,
                targets: targets
            )
            guard !Task.isCancelled, self.generation == activeGen,
                  self.segmentThumbnailGeneration == segmentGen else { return }
            self.pendingSegmentThumbnailTimes = nil
            for (segID, img) in images {
                self.segmentThumbnails[segID] = img
                self.segmentThumbnailTimes[segID] = currentTimes[segID]
            }
        }
    }

    public func updateViewport(
        visibleRange newVisible: CMTimeRange,
        viewportWidth newWidth: CGFloat,
        url: URL?,
        duration: CMTime,
        audioStreamIndex: Int?,
        scrollOffsetX newScrollOffsetX: CGFloat? = nil,
        forceRefresh: Bool = false
    ) {
        if let newScrollOffsetX, newScrollOffsetX.isFinite {
            scrollOffsetX = max(0, newScrollOffsetX)
        }
        let clampedWidth = max(200, newWidth.isFinite ? newWidth : viewportWidth)
        let fullRange = CMTimeRange(start: .zero, duration: duration)
        let intersected = CMTimeRangeGetIntersection(newVisible, otherRange: fullRange)
        let effectiveRange = (intersected.isValid && intersected.duration > .zero) ? intersected : fullRange

        let timePerPixel = effectiveRange.duration.seconds / Double(clampedWidth)
        let rangeThreshold = max(1.0 / 60_000, timePerPixel)
        let rangeChanged = !visibleRange.isValid
            || abs(visibleRange.start.seconds - effectiveRange.start.seconds) >= rangeThreshold
            || abs(visibleRange.duration.seconds - effectiveRange.duration.seconds) >= rangeThreshold
        let widthChanged = abs(viewportWidth - clampedWidth) > 4.0

        guard forceRefresh || rangeChanged || widthChanged else { return }
        visibleRange = effectiveRange
        viewportWidth = clampedWidth

        guard let url, duration > .zero else { return }

        refreshActiveWaveformSlice(url: url, audioStreamIndex: audioStreamIndex, duration: duration)

        guard zoom > 1.05, generatesVideoThumbnails else { return }
        scheduleDetailThumbnails(for: url, duration: duration, visibleRange: effectiveRange, viewportWidth: clampedWidth)
    }

    private func scheduleDetailThumbnails(
        for url: URL,
        duration: CMTime,
        visibleRange: CMTimeRange,
        viewportWidth: CGFloat
    ) {
        let grid = ThumbnailGenerator.viewportGridTileCount(viewportWidth: viewportWidth, zoom: zoom)
        if let request = detailThumbnailRequest, request.grid == grid,
           CMTimeRangeContainsTimeRange(request.range, otherRange: visibleRange) { return }
        if detailThumbnailGrid == grid, thumbnailsCover(visibleRange) {
            if detailThumbnailRequest != nil {
                detailThumbnailGeneration += 1
                detailThumbnailTask?.cancel()
                detailThumbnailRequest = nil
            }
            return
        }

        detailThumbnailTask?.cancel()
        detailThumbnailGeneration += 1
        detailBatchCount = 0
        detailThumbnailRequest = (ThumbnailGenerator.viewportFetchRange(visibleRange, duration: duration), grid)
        let activeGen = generation
        let activeDetailGen = detailThumbnailGeneration
        let currentZoom = zoom

        // Keep previous detailThumbnails visible until new tiles arrive!
        detailThumbnailTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(65))
            guard let self, !Task.isCancelled,
                  self.generation == activeGen,
                  self.detailThumbnailGeneration == activeDetailGen else { return }

            let tiles = await self.thumbnailGenerator.generateViewportStrip(
                for: url,
                duration: duration,
                visibleRange: visibleRange,
                viewportWidth: viewportWidth,
                zoom: currentZoom
            ) { [weak self] batch in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.generation == activeGen,
                          self.detailThumbnailGeneration == activeDetailGen,
                          self.detailThumbnailRequest != nil,
                          batch.count >= self.detailBatchCount else { return }
                    self.detailBatchCount = batch.count
                    self.detailThumbnailGrid = grid
                    self.detailThumbnails = batch
                }
            }
            guard !Task.isCancelled, self.generation == activeGen,
                  self.detailThumbnailGeneration == activeDetailGen else { return }
            self.detailThumbnailRequest = nil
            self.detailBatchCount = tiles.count
            self.detailThumbnailGrid = grid
            self.detailThumbnails = tiles
        }
    }

    private func thumbnailsCover(_ range: CMTimeRange) -> Bool {
        var coveredUntil = range.start
        let tolerance = CMTime(value: 1, timescale: 60_000)
        for tile in detailThumbnails where tile.range.end > coveredUntil {
            if tile.range.start > CMTimeAdd(coveredUntil, tolerance) { return false }
            coveredUntil = tile.range.end
            if coveredUntil >= range.end { return true }
        }
        return false
    }

    public func scheduleWaveform(for url: URL, audioStreamIndex: Int, duration: CMTime) {
        waveformTask?.cancel()
        detailWaveformTask?.cancel()
        detailWaveformGeneration += 1
        detailWaveformRequest = nil
        cachedDetailSlice = nil
        waveformPyramid = nil
        waveformPeaks = []
        activeWaveformPeaks = []
        activeWaveformRange = .zero
        let activeGeneration = generation
        isGeneratingWaveform = true
        if visibleRange == .zero || !visibleRange.isValid {
            visibleRange = CMTimeRange(start: .zero, duration: duration)
        }

        waveformTask = Task { [weak self] in
            guard let self else { return }
            let pyramid = await self.waveformGenerator.generatePyramid(
                for: url,
                audioStreamIndex: audioStreamIndex,
                duration: duration
            )
            guard !Task.isCancelled, self.generation == activeGeneration else { return }
            self.waveformPyramid = pyramid
            self.isGeneratingWaveform = false
            self.refreshActiveWaveformSlice(url: url, audioStreamIndex: audioStreamIndex, duration: duration)
        }
    }

    private func refreshActiveWaveformSlice(url: URL, audioStreamIndex: Int?, duration: CMTime) {
        guard let pyramid = waveformPyramid, duration > .zero else { return }
        let fullRange = CMTimeRange(start: .zero, duration: duration)
        let targetRange = (visibleRange.isValid && visibleRange.duration > .zero) ? visibleRange : fullRange
        let targetBuckets = max(240, min(1400, Int((Double(viewportWidth) * 0.85).rounded())))

        // Use cached high-res detail slice if it still covers the visible window cleanly
        if let detail = cachedDetailSlice, zoom > 1.05,
           waveformDetailCovers(detail.range, buckets: detail.peaks.count, target: targetRange, targetBuckets: targetBuckets) {
            cancelDetailWaveformRequest()
            applyWaveform(peaks: detail.peaks, range: detail.range)
            return
        }

        let sliced = pyramid.slice(for: targetRange, targetBuckets: targetBuckets)
        applyWaveform(peaks: sliced.peaks, range: sliced.range)

        if sliced.needsHigherDetail, let audioStreamIndex {
            scheduleDetailWaveformSlice(
                for: url,
                audioStreamIndex: audioStreamIndex,
                visibleRange: targetRange,
                duration: duration,
                targetBuckets: targetBuckets
            )
        } else {
            cancelDetailWaveformRequest()
        }
    }

    private func applyWaveform(peaks: [Float], range: CMTimeRange) {
        guard activeWaveformRange != range || activeWaveformPeaks != peaks else { return }
        activeWaveformPeaks = peaks
        activeWaveformRange = range
        waveformPeaks = peaks
    }

    private func waveformDetailCovers(
        _ range: CMTimeRange, buckets: Int, target: CMTimeRange, targetBuckets: Int
    ) -> Bool {
        guard range.duration > .zero,
              CMTimeRangeContainsTimeRange(range, otherRange: target),
              range.duration.seconds <= target.duration.seconds * 2.2 else { return false }
        return Double(buckets) * target.duration.seconds / range.duration.seconds >= Double(targetBuckets) * 0.6
    }

    private func cancelDetailWaveformRequest() {
        guard detailWaveformRequest != nil else { return }
        detailWaveformGeneration += 1
        detailWaveformTask?.cancel()
        detailWaveformRequest = nil
    }

    private func scheduleDetailWaveformSlice(
        for url: URL,
        audioStreamIndex: Int,
        visibleRange: CMTimeRange,
        duration: CMTime,
        targetBuckets: Int
    ) {
        let overscan = visibleRange.duration.seconds * 0.25
        let startSec = max(0.0, visibleRange.start.seconds - overscan)
        let endSec = min(duration.seconds, visibleRange.end.seconds + overscan)
        let fetchRange = CMTimeRange(
            start: CMTime(seconds: startSec, preferredTimescale: 60_000),
            end: CMTime(seconds: endSec, preferredTimescale: 60_000)
        )
        let buckets = Int(Double(targetBuckets) * 1.5)
        if let request = detailWaveformRequest,
           waveformDetailCovers(request.range, buckets: request.buckets, target: visibleRange, targetBuckets: targetBuckets) {
            return
        }
        cancelDetailWaveformRequest()
        detailWaveformGeneration += 1
        let activeGen = generation
        let activeDetailGen = detailWaveformGeneration
        detailWaveformRequest = (fetchRange, buckets)

        detailWaveformTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(70))
            guard let self, !Task.isCancelled,
                  self.generation == activeGen,
                  self.detailWaveformGeneration == activeDetailGen else { return }

            let slice = await self.waveformGenerator.generateWindowSlice(
                for: url,
                audioStreamIndex: audioStreamIndex,
                range: fetchRange,
                targetBuckets: buckets
            )
            guard !Task.isCancelled,
                  self.generation == activeGen,
                  self.detailWaveformGeneration == activeDetailGen else { return }
            self.detailWaveformRequest = nil
            if let slice {
                self.cachedDetailSlice = slice
                let currentBuckets = max(240, min(1400, Int((Double(self.viewportWidth) * 0.85).rounded())))
                if self.waveformDetailCovers(slice.range, buckets: slice.peaks.count,
                                               target: self.visibleRange, targetBuckets: currentBuckets) {
                    self.applyWaveform(peaks: slice.peaks, range: slice.range)
                }
            }
        }
    }

    public func clearWaveform() {
        waveformTask?.cancel()
        detailWaveformTask?.cancel()
        detailWaveformGeneration += 1
        detailWaveformRequest = nil
        waveformPyramid = nil
        cachedDetailSlice = nil
        waveformPeaks = []
        activeWaveformPeaks = []
        activeWaveformRange = .zero
        isGeneratingWaveform = false
    }

    public func schedulePreviewFrame(for url: URL?, at time: CMTime, isPreviewOnly: Bool) {
        guard let url, isPreviewOnly else { return }
        let activeGeneration = generation
        previewFrameTask?.cancel()
        isLoadingPreviewFrame = true

        previewFrameTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(70))
            guard let self, !Task.isCancelled, self.generation == activeGeneration else { return }
            do {
                let image = try await self.framePreviewExtractor.extractNSImage(url: url, at: time)
                guard !Task.isCancelled, self.generation == activeGeneration else { return }
                self.previewFrameImage = image
                self.isLoadingPreviewFrame = false
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.generation == activeGeneration else { return }
                self.isLoadingPreviewFrame = false
            }
        }
    }

    public func scheduleHoverPreview(
        for url: URL?,
        at time: CMTime?,
        isNativelyPlayable: Bool,
        isAudioOnly: Bool = false
    ) {
        guard let url, let time, !isAudioOnly else {
            pendingHoverRequest = nil
            hoverDecodeTask?.cancel()
            hoverDecodeTask = nil
            lastDecodedHoverTime = nil
            hoverPreviewImage = nil
            return
        }

        // Immediately show the nearest already-extracted thumbnail when there is no fresh frame nearby.
        let pool = detailThumbnails.isEmpty ? overviewThumbnails : detailThumbnails
        if let nearest = pool.min(by: { abs($0.time.seconds - time.seconds) < abs($1.time.seconds - time.seconds) }) {
            let needsImmediateFallback: Bool
            if hoverPreviewImage == nil || !isNativelyPlayable {
                needsImmediateFallback = true
            } else if let last = lastDecodedHoverTime {
                let distToLast = abs(last.seconds - time.seconds)
                let distToNearest = abs(nearest.time.seconds - time.seconds)
                needsImmediateFallback = distToLast > 1.5 && distToNearest < distToLast
            } else {
                needsImmediateFallback = true
            }
            if needsImmediateFallback {
                hoverPreviewImage = NSImage(
                    cgImage: nearest.image,
                    size: NSSize(width: nearest.image.width, height: nearest.image.height)
                )
            }
        }

        pendingHoverRequest = (url: url, time: time, isNativelyPlayable: isNativelyPlayable)

        guard hoverDecodeTask == nil else { return }

        let activeGeneration = generation
        hoverDecodeTask = Task { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    guard let self, self.generation == activeGeneration else { return }
                    self.hoverDecodeTask = nil
                }
            }
            while !Task.isCancelled {
                guard let self, self.generation == activeGeneration else { return }
                guard let request = self.pendingHoverRequest else { return }
                self.pendingHoverRequest = nil

                let image = await self.decodeHoverFrame(
                    url: request.url,
                    at: request.time,
                    isNativelyPlayable: request.isNativelyPlayable
                )
                guard !Task.isCancelled, self.generation == activeGeneration else { return }
                if let image {
                    self.hoverPreviewImage = image
                    self.lastDecodedHoverTime = request.time
                }
                if self.pendingHoverRequest != nil {
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
        }
    }

    private func decodeHoverFrame(url: URL, at time: CMTime, isNativelyPlayable: Bool) async -> NSImage? {
        if isNativelyPlayable {
            let standardized = url.standardizedFileURL
            if cachedHoverAssetURL != standardized || cachedHoverGenerator == nil {
                let asset = AVURLAsset(url: standardized)
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 352, height: 198)
                gen.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
                gen.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
                cachedHoverAssetURL = standardized
                cachedHoverGenerator = gen
            }
            if let generator = cachedHoverGenerator,
               let (cgImage, _) = try? await generator.image(at: time) {
                return NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
            }
        }

        return try? await framePreviewExtractor.extractNSImage(url: url, at: time, maxWidth: 352)
    }
}
