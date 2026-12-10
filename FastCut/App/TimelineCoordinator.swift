import AppKit
import CoreMedia
import Foundation
import Observation

@Observable
@MainActor
public final class TimelineCoordinator {
    public var zoom: Double = 1.0
    public var hoverX: CGFloat?
    public var hoverTime: CMTime?
    public var magnifyBaseZoom: Double = 1.0
    public private(set) var thumbnails: [TimelineThumbnail] = []
    public private(set) var previewFrameImage: NSImage?
    public private(set) var isLoadingPreviewFrame: Bool = false

    private let thumbnailGenerator = ThumbnailGenerator()
    private let framePreviewExtractor: FramePreviewExtractor

    private var generation: Int = 0
    private var thumbnailTask: Task<Void, Never>?
    private var previewFrameTask: Task<Void, Never>?

    public init(framePreviewExtractor: FramePreviewExtractor = FramePreviewExtractor()) {
        self.framePreviewExtractor = framePreviewExtractor
    }

    public func reset() {
        generation += 1
        thumbnailTask?.cancel()
        previewFrameTask?.cancel()
        zoom = 1.0
        magnifyBaseZoom = 1.0
        hoverX = nil
        hoverTime = nil
        thumbnails = []
        previewFrameImage = nil
        isLoadingPreviewFrame = false
        Task { [thumbnailGenerator] in
            await thumbnailGenerator.clearCache()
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
        if let url, isNativelyPlayable, duration > .zero {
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
}
