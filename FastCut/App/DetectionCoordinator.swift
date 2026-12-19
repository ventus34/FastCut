import CoreMedia
import Foundation
import Observation

@Observable
@MainActor
public final class DetectionCoordinator {
    public var isShowingSheet: Bool = false
    public private(set) var isDetecting: Bool = false
    public private(set) var pendingDetectionResult: DetectionResult?
    public private(set) var detectionError: String?
    public var silenceParameters = SilenceRemovalParameters()
    public private(set) var silenceHits: [SilenceHit] = []
    public private(set) var silenceSavings: SilenceSavingsEvaluation?
    public var auditioningHitID: UUID?

    private let mediaDetector: MediaDetector
    private var detectionGeneration: Int = 0
    private var activeDetectionKind: DetectionKind?
    private var detectionTask: Task<Void, Never>?

    public init(mediaDetector: MediaDetector = MediaDetector()) {
        self.mediaDetector = mediaDetector
    }

    public func reset() {
        detectionGeneration += 1
        detectionTask?.cancel()
        detectionTask = nil
        pendingDetectionResult = nil
        detectionError = nil
        silenceHits = []
        silenceSavings = nil
        auditioningHitID = nil
        isDetecting = false
        activeDetectionKind = nil
    }

    public func cancelTaskOnly() {
        detectionGeneration += 1
        detectionTask?.cancel()
        isDetecting = false
        activeDetectionKind = nil
    }

    public func clearDetection() {
        cancelTaskOnly()
        pendingDetectionResult = nil
        silenceHits = []
        silenceSavings = nil
        auditioningHitID = nil
        detectionError = nil
    }

    public func invalidateStaleSilenceDetection(forNewStreamIndex streamIndex: Int?) {
        if isDetecting && activeDetectionKind == .silence {
            cancelTaskOnly()
        }
        if let pending = pendingDetectionResult,
           pending.kind == .silence,
           pending.audioStreamIndex != streamIndex {
            pendingDetectionResult = nil
            silenceHits = []
            silenceSavings = nil
        }
        detectionError = nil
    }

    public func runDetection(
        url: URL,
        duration: CMTime,
        kind: DetectionKind,
        audioStreamIndex: Int?,
        noiseDB: Double = -35.0,
        minDuration: Double = 0.8,
        pixelThreshold: Double = 0.10,
        sceneThreshold: Double = 12.0,
        isSameContext: @escaping @MainActor () -> Bool,
        currentActiveAudioStreamIndex: @escaping @MainActor () -> Int?,
        onSilenceBuilt: @escaping @MainActor () -> Void
    ) {
        detectionGeneration += 1
        let detGen = detectionGeneration
        activeDetectionKind = kind
        detectionTask?.cancel()
        detectionError = nil

        if kind == .silence && audioStreamIndex == nil {
            isDetecting = false
            activeDetectionKind = nil
            pendingDetectionResult = nil
            detectionError = MediaDetectionError.noAudioStream.localizedDescription
            return
        }

        isDetecting = true
        detectionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result: DetectionResult
                switch kind {
                case .silence:
                    result = try await self.mediaDetector.detectSilence(
                        url: url,
                        duration: duration,
                        audioStreamIndex: audioStreamIndex,
                        noiseDB: noiseDB,
                        minDuration: minDuration
                    )
                case .blackFrames:
                    result = try await self.mediaDetector.detectBlackFrames(
                        url: url,
                        duration: duration,
                        minDuration: minDuration,
                        pixelThreshold: pixelThreshold
                    )
                case .sceneChanges:
                    result = try await self.mediaDetector.detectSceneChanges(
                        url: url,
                        duration: duration,
                        threshold: sceneThreshold
                    )
                }

                guard !Task.isCancelled, isSameContext(), self.detectionGeneration == detGen else {
                    return
                }
                if kind == .silence && currentActiveAudioStreamIndex() != audioStreamIndex {
                    self.isDetecting = false
                    self.activeDetectionKind = nil
                    return
                }
                self.pendingDetectionResult = result
                self.isDetecting = false
                self.activeDetectionKind = nil
                if kind == .silence {
                    onSilenceBuilt()
                } else {
                    self.silenceHits = []
                    self.silenceSavings = nil
                }
            } catch is CancellationError {
                if self.detectionGeneration == detGen {
                    self.isDetecting = false
                    self.activeDetectionKind = nil
                }
            } catch let procErr as ProcessError where {
                if case .cancelled = procErr { return true }
                return false
            }() {
                if self.detectionGeneration == detGen {
                    self.isDetecting = false
                    self.activeDetectionKind = nil
                }
            } catch {
                guard !Task.isCancelled, isSameContext(), self.detectionGeneration == detGen else {
                    return
                }
                self.isDetecting = false
                self.activeDetectionKind = nil
                self.detectionError = error.localizedDescription
            }
        }
    }

    public func rebuildSilenceHitsAndSavings(
        session: EditSession?,
        mediaInfo: MediaInfo?,
        keyframeIndex: KeyframeIndex?,
        operation: ExportOperation,
        mode: ExportMode,
        outputContainer: OutputContainer?,
        ffmpegAvailable: Bool,
        audioConversion: AudioConversionSettings? = nil
    ) {
        guard let result = pendingDetectionResult,
              result.kind == .silence,
              let session else {
            silenceHits = []
            silenceSavings = nil
            return
        }
        silenceHits = SilenceRemovalPlanner.buildHits(
            rawSilences: result.ranges,
            sourceRange: session.sourceRange,
            parameters: silenceParameters,
            preservingSelectionByRawRange: silenceHits
        )
        recomputeSilenceSavings(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            operation: operation,
            mode: mode,
            outputContainer: outputContainer,
            ffmpegAvailable: ffmpegAvailable,
            audioConversion: audioConversion
        )
    }

    public func recomputeSilenceSavings(
        session: EditSession?,
        mediaInfo: MediaInfo?,
        keyframeIndex: KeyframeIndex?,
        operation: ExportOperation,
        mode: ExportMode,
        outputContainer: OutputContainer?,
        ffmpegAvailable: Bool,
        audioConversion: AudioConversionSettings? = nil
    ) {
        guard let session, pendingDetectionResult?.kind == .silence else {
            silenceSavings = nil
            return
        }
        silenceSavings = SilenceRemovalPlanner.evaluateSavings(
            hits: silenceHits,
            currentSession: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            operation: operation,
            mode: mode,
            outputContainer: outputContainer,
            ffmpegAvailable: ffmpegAvailable,
            audioConversion: audioConversion
        )
    }

    public func setHitSelected(id: UUID, selected: Bool) {
        guard let idx = silenceHits.firstIndex(where: { $0.id == id }) else { return }
        silenceHits[idx].isSelected = selected
    }

    public func setAllHitsSelected(_ selected: Bool) {
        for idx in silenceHits.indices {
            silenceHits[idx].isSelected = selected
        }
    }

    public func auditionRange(forHitID id: UUID, in sourceRange: CMTimeRange) -> CMTimeRange? {
        guard let hit = silenceHits.first(where: { $0.id == id }) else { return nil }
        let contextPad = CMTime(seconds: 0.5, preferredTimescale: 60_000)
        let start = max(sourceRange.start, CMTimeSubtract(hit.cutRange.start, contextPad))
        let end = min(sourceRange.end, CMTimeAdd(hit.cutRange.end, contextPad))
        guard end > start else { return nil }
        return CMTimeRange(start: start, end: end)
    }

    public func markAppliedAndDismiss() {
        pendingDetectionResult = nil
        silenceHits = []
        silenceSavings = nil
        auditioningHitID = nil
        isShowingSheet = false
    }

    public func clearPendingResult() {
        pendingDetectionResult = nil
        silenceHits = []
        silenceSavings = nil
    }
}
