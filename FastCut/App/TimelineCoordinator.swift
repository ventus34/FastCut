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

    private let thumbnailGenerator: ThumbnailGenerator
    private let waveformGenerator: WaveformGenerator
    private let framePreviewExtractor: FramePreviewExtractor

    private var generation: Int = 0
    private var detailThumbnailGeneration: Int = 0
    private var detailWaveformGeneration: Int = 0
    private var thumbnailTask: Task<Void, Never>?
    private var detailThumbnailTask: Task<Void, Never>?
    private var segmentThumbnailTask: Task<Void, Never>?
    private var generatesVideoThumbnails = false
    private var waveformTask: Task<Void, Never>?
    private var detailWaveformTask: Task<Void, Never>?
    private var previewFrameTask: Task<Void, Never>?
    private var hoverPreviewTask: Task<Void, Never>?
    private var waveformPyramid: WaveformPyramid?
    private var cachedDetailSlice: WaveformWindowSlice?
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
        detailThumbnailGeneration += 1
        detailWaveformGeneration += 1
        thumbnailTask?.cancel()
        detailThumbnailTask?.cancel()
        segmentThumbnailTask?.cancel()
        waveformTask?.cancel()
        detailWaveformTask?.cancel()
        previewFrameTask?.cancel()
        hoverPreviewTask?.cancel()
        zoom = 1.0
        magnifyBaseZoom = 1.0
        hoverX = nil
        hoverTime = nil
        thumbnails = []
        overviewThumbnails = []
        detailThumbnails = []
        generatesVideoThumbnails = false
        segmentThumbnails = [:]
        waveformPeaks = []
        activeWaveformPeaks = []
        activeWaveformRange = .zero
        waveformPyramid = nil
        cachedDetailSlice = nil
        visibleRange = .zero
        isGeneratingWaveform = false
        previewFrameImage = nil
        isLoadingPreviewFrame = false
        hoverPreviewImage = nil
        cachedHoverAssetURL = nil
        cachedHoverGenerator = nil
        Task { [thumbnailGenerator, waveformGenerator] in
            await thumbnailGenerator.clearCache()
            await waveformGenerator.clearCache()
        }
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
        let clamped = min(32.0, max(1.0, newZoom))
        guard abs(clamped - zoom) > 0.01 else { return }
        zoom = clamped
        _ = isNativelyPlayable
        guard let url, duration > .zero else { return }

        if clamped <= 1.02 {
            visibleRange = CMTimeRange(start: .zero, duration: duration)
            detailThumbnailGeneration += 1
            detailThumbnailTask?.cancel()
            detailWaveformGeneration += 1
            detailWaveformTask?.cancel()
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
                audioStreamIndex: audioStreamIndex
            )
        }
    }

    public func scheduleThumbnails(for url: URL, duration: CMTime) {
        generatesVideoThumbnails = true
        thumbnailTask?.cancel()
        let activeGeneration = generation
        if visibleRange == .zero || !visibleRange.isValid {
            visibleRange = CMTimeRange(start: .zero, duration: duration)
        }
        let overviewCount = max(12, min(18, Int((viewportWidth / 70.0).rounded())))
        thumbnailTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.thumbnailGenerator.generateOverviewStrip(for: url, duration: duration, count: overviewCount) { [weak self] batch in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == activeGeneration else { return }
                    self.overviewThumbnails = batch
                    self.thumbnails = batch.map { TimelineThumbnail(time: $0.time, image: $0.image) }
                }
            }
        }
    }

    public func scheduleSegmentThumbnails(for url: URL, segments: [VideoSegment], duration: CMTime) {
        let missing = segments.filter { segmentThumbnails[$0.id] == nil }
        guard !missing.isEmpty, duration.isValidNumeric, duration > .zero else { return }
        segmentThumbnailTask?.cancel()
        let activeGen = generation
        let targets = missing.map { seg in
            (id: seg.id, midpoint: CMTimeAdd(seg.start, CMTimeMultiplyByFloat64(seg.duration, multiplier: 0.5)))
        }
        segmentThumbnailTask = Task { [weak self] in
            guard let self else { return }
            let images = await self.thumbnailGenerator.extractThumbnailsAtTimes(
                for: url,
                duration: duration,
                targets: targets
            )
            guard !Task.isCancelled, self.generation == activeGen else { return }
            for (segID, img) in images {
                self.segmentThumbnails[segID] = img
            }
        }
    }

    public func updateViewport(
        visibleRange newVisible: CMTimeRange,
        viewportWidth newWidth: CGFloat,
        url: URL?,
        duration: CMTime,
        audioStreamIndex: Int?
    ) {
        let clampedWidth = max(200, newWidth)
        let fullRange = CMTimeRange(start: .zero, duration: duration)
        let intersected = CMTimeRangeGetIntersection(newVisible, otherRange: fullRange)
        let effectiveRange = (intersected.isValid && intersected.duration > .zero) ? intersected : fullRange

        let rangeChanged = !visibleRange.isValid
            || abs(visibleRange.start.seconds - effectiveRange.start.seconds) > 0.005
            || abs(visibleRange.duration.seconds - effectiveRange.duration.seconds) > 0.005
        let widthChanged = abs(viewportWidth - clampedWidth) > 4.0

        visibleRange = effectiveRange
        viewportWidth = clampedWidth

        guard rangeChanged || widthChanged else { return }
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
        detailThumbnailTask?.cancel()
        detailThumbnailGeneration += 1
        let activeGen = generation
        let activeDetailGen = detailThumbnailGeneration
        let currentZoom = zoom

        // Keep previous detailThumbnails visible until new tiles arrive!
        detailThumbnailTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(65))
            guard let self, !Task.isCancelled,
                  self.generation == activeGen,
                  self.detailThumbnailGeneration == activeDetailGen else { return }

            _ = await self.thumbnailGenerator.generateViewportStrip(
                for: url,
                duration: duration,
                visibleRange: visibleRange,
                viewportWidth: viewportWidth,
                zoom: currentZoom
            ) { [weak self] batch in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.generation == activeGen,
                          self.detailThumbnailGeneration == activeDetailGen else { return }
                    self.detailThumbnails = batch
                }
            }
        }
    }

    public func scheduleWaveform(for url: URL, audioStreamIndex: Int, duration: CMTime) {
        waveformTask?.cancel()
        detailWaveformTask?.cancel()
        detailWaveformGeneration += 1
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
        if let detail = cachedDetailSlice,
           zoom > 1.05,
           CMTimeCompare(detail.range.start, targetRange.start) <= 0,
           CMTimeCompare(detail.range.end, targetRange.end) >= 0,
           detail.range.duration.seconds <= targetRange.duration.seconds * 2.2 {
            activeWaveformPeaks = detail.peaks
            activeWaveformRange = detail.range
            waveformPeaks = detail.peaks
            return
        }

        let sliced = pyramid.slice(for: targetRange, targetBuckets: targetBuckets)
        activeWaveformPeaks = sliced.peaks
        activeWaveformRange = sliced.range
        waveformPeaks = sliced.peaks

        if sliced.needsHigherDetail, let audioStreamIndex {
            scheduleDetailWaveformSlice(
                for: url,
                audioStreamIndex: audioStreamIndex,
                visibleRange: targetRange,
                duration: duration,
                targetBuckets: targetBuckets
            )
        }
    }

    private func scheduleDetailWaveformSlice(
        for url: URL,
        audioStreamIndex: Int,
        visibleRange: CMTimeRange,
        duration: CMTime,
        targetBuckets: Int
    ) {
        detailWaveformTask?.cancel()
        detailWaveformGeneration += 1
        let activeGen = generation
        let activeDetailGen = detailWaveformGeneration

        let overscan = visibleRange.duration.seconds * 0.25
        let startSec = max(0.0, visibleRange.start.seconds - overscan)
        let endSec = min(duration.seconds, visibleRange.end.seconds + overscan)
        let fetchRange = CMTimeRange(
            start: CMTime(seconds: startSec, preferredTimescale: 60_000),
            end: CMTime(seconds: endSec, preferredTimescale: 60_000)
        )

        detailWaveformTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(70))
            guard let self, !Task.isCancelled,
                  self.generation == activeGen,
                  self.detailWaveformGeneration == activeDetailGen else { return }

            if let slice = await self.waveformGenerator.generateWindowSlice(
                for: url,
                audioStreamIndex: audioStreamIndex,
                range: fetchRange,
                targetBuckets: Int(Double(targetBuckets) * 1.5)
            ) {
                guard !Task.isCancelled,
                      self.generation == activeGen,
                      self.detailWaveformGeneration == activeDetailGen else { return }
                self.cachedDetailSlice = slice
                self.activeWaveformPeaks = slice.peaks
                self.activeWaveformRange = slice.range
                self.waveformPeaks = slice.peaks
            }
        }
    }

    public func clearWaveform() {
        waveformTask?.cancel()
        detailWaveformTask?.cancel()
        detailWaveformGeneration += 1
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

    public func scheduleHoverPreview(for url: URL?, at time: CMTime?, isNativelyPlayable: Bool) {
        hoverPreviewTask?.cancel()
        guard let url, let time else {
            hoverPreviewImage = nil
            return
        }

        if !isNativelyPlayable {
            // Use nearest already-extracted thumbnail (preferring high-detail viewport tile if available).
            let pool = detailThumbnails.isEmpty ? overviewThumbnails : detailThumbnails
            if let nearest = pool.min(by: { abs($0.time.seconds - time.seconds) < abs($1.time.seconds - time.seconds) }) {
                hoverPreviewImage = NSImage(cgImage: nearest.image, size: NSSize(width: nearest.image.width, height: nearest.image.height))
            }
            return
        }

        let activeGeneration = generation
        let standardized = url.standardizedFileURL
        if cachedHoverAssetURL != standardized || cachedHoverGenerator == nil {
            let asset = AVURLAsset(url: standardized)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 220, height: 124)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 0.15, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 0.15, preferredTimescale: 600)
            cachedHoverAssetURL = standardized
            cachedHoverGenerator = gen
        }
        guard let generator = cachedHoverGenerator else { return }

        hoverPreviewTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(75))
            guard let self, !Task.isCancelled, self.generation == activeGeneration else { return }
            if let (cgImage, _) = try? await generator.image(at: time) {
                guard !Task.isCancelled, self.generation == activeGeneration else { return }
                self.hoverPreviewImage = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
            }
        }
    }
}
