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
    public private(set) var waveformPeaks: [Float] = []
    public private(set) var isGeneratingWaveform: Bool = false
    public private(set) var previewFrameImage: NSImage?
    public private(set) var isLoadingPreviewFrame: Bool = false
    public private(set) var hoverPreviewImage: NSImage?

    private let thumbnailGenerator = ThumbnailGenerator()
    private let waveformGenerator = WaveformGenerator()
    private let framePreviewExtractor: FramePreviewExtractor

    private var generation: Int = 0
    private var thumbnailTask: Task<Void, Never>?
    private var waveformTask: Task<Void, Never>?
    private var previewFrameTask: Task<Void, Never>?
    private var hoverPreviewTask: Task<Void, Never>?
    private var cachedHoverAssetURL: URL?
    private var cachedHoverGenerator: AVAssetImageGenerator?

    public init(framePreviewExtractor: FramePreviewExtractor = FramePreviewExtractor()) {
        self.framePreviewExtractor = framePreviewExtractor
    }

    public func reset() {
        generation += 1
        thumbnailTask?.cancel()
        waveformTask?.cancel()
        previewFrameTask?.cancel()
        hoverPreviewTask?.cancel()
        zoom = 1.0
        magnifyBaseZoom = 1.0
        hoverX = nil
        hoverTime = nil
        thumbnails = []
        waveformPeaks = []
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

    public func zoomIn(url: URL?, duration: CMTime, isNativelyPlayable: Bool) {
        setZoom(zoom * 1.5, url: url, duration: duration, isNativelyPlayable: isNativelyPlayable)
    }

    public func zoomOut(url: URL?, duration: CMTime, isNativelyPlayable: Bool) {
        setZoom(zoom / 1.5, url: url, duration: duration, isNativelyPlayable: isNativelyPlayable)
    }

    public func resetZoom(url: URL?, duration: CMTime, isNativelyPlayable: Bool) {
        setZoom(1.0, url: url, duration: duration, isNativelyPlayable: isNativelyPlayable)
    }

    public func setZoom(_ newZoom: Double, url: URL?, duration: CMTime, isNativelyPlayable: Bool) {
        let clamped = min(32.0, max(1.0, newZoom))
        guard abs(clamped - zoom) > 0.01 else { return }
        zoom = clamped
        if let url, duration > .zero {
            _ = isNativelyPlayable
            scheduleThumbnails(for: url, duration: duration)
        }
    }

    public func scheduleThumbnails(for url: URL, duration: CMTime) {
        thumbnailTask?.cancel()
        let activeGeneration = generation
        let desiredCount = max(12, min(48, Int((14.0 * min(zoom, 4.0)).rounded())))
        thumbnailTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.thumbnailGenerator.generateStrip(for: url, duration: duration, count: desiredCount) { [weak self] batch in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == activeGeneration else { return }
                    self.thumbnails = batch
                }
            }
        }
    }

    public func scheduleWaveform(for url: URL, audioStreamIndex: Int, duration: CMTime) {
        waveformTask?.cancel()
        let activeGeneration = generation
        isGeneratingWaveform = true
        waveformTask = Task { [weak self] in
            guard let self else { return }
            let data = await self.waveformGenerator.generate(
                for: url,
                audioStreamIndex: audioStreamIndex,
                duration: duration,
                bucketCount: 600
            )
            guard !Task.isCancelled, self.generation == activeGeneration else { return }
            self.waveformPeaks = data?.peaks ?? []
            self.isGeneratingWaveform = false
        }
    }

    public func clearWaveform() {
        waveformTask?.cancel()
        waveformPeaks = []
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
            // Use nearest already-extracted thumbnail for non-AVPlayer containers to keep hover instantaneous.
            if let nearest = thumbnails.min(by: { abs($0.time.seconds - time.seconds) < abs($1.time.seconds - time.seconds) }) {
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
