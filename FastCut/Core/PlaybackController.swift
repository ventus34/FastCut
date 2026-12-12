import AVFoundation
import CoreMedia
import Foundation
import Observation

public enum PlaybackStatus: Equatable, Sendable {
    case idle
    case loading
    case ready
    case failed(String)
}

public struct PreviewAudioTrack: Identifiable, Equatable, Sendable {
    public let id: Int
    public let displayName: String

    public init(id: Int, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

@Observable
@MainActor
public final class PlaybackController {
    public static let supportedRates: [Float] = [0.25, 0.5, 1.0, 1.5, 2.0, 4.0]

    public let player = AVPlayer()

    public private(set) var status: PlaybackStatus = .idle
    public private(set) var isPlaying: Bool = false
    public private(set) var isPreviewOnly: Bool = false
    public private(set) var currentTime: CMTime = .zero
    public private(set) var duration: CMTime = .zero
    public private(set) var nominalFrameDuration: CMTime = CMTime(value: 1, timescale: 30)
    public private(set) var playbackRate: Float = 1.0
    public private(set) var availableAudioOptions: [PreviewAudioTrack] = []
    public private(set) var selectedPreviewAudioIndex: Int = 0

    public var isMuted: Bool = false {
        didSet {
            player.isMuted = isMuted
        }
    }

    public var volume: Float = 1.0 {
        didSet {
            let clamped = min(1.0, max(0.0, volume))
            if clamped != volume {
                volume = clamped
            }
            player.volume = clamped
        }
    }

    public var skipRemovedDuringPlayback: Bool = false
    public var keptSegmentsProvider: (() -> [VideoSegment])?
    public var onPreviewTimeChanged: ((CMTime) -> Void)?

    private var loadGeneration: Int = 0
    private var loadTask: Task<Void, Never>?
    private var stepSyncTask: Task<Void, Never>?
    private var timeObserverToken: Any?
    private var endObserverToken: NSObjectProtocol?
    private var itemStatusObservation: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?
    private var audibleGroup: AVMediaSelectionGroup?

    private var isSeeking = false
    private var pendingSeekTime: CMTime?
    private var pendingSeekExact = true
    private var pendingPlayAfterSeek = false
    private var lastSkipJumpDate: Date = .distantPast

    public init() {
        player.actionAtItemEnd = .pause
        observePlayerRate()
    }

    public func load(url: URL, initialTime: CMTime? = nil) {
        loadGeneration += 1
        let generation = loadGeneration
        loadTask?.cancel()
        stepSyncTask?.cancel()
        cleanupItemObservers()

        player.pause()
        player.replaceCurrentItem(with: nil)
        status = .loading
        isPlaying = false
        isPreviewOnly = false
        currentTime = initialTime?.isValidNumeric == true ? initialTime! : .zero
        duration = .zero
        pendingSeekTime = initialTime?.isValidNumeric == true && initialTime! > .zero ? initialTime : nil
        pendingSeekExact = true
        pendingPlayAfterSeek = false
        isSeeking = false
        availableAudioOptions = []
        selectedPreviewAudioIndex = 0
        audibleGroup = nil

        loadTask = Task { [weak self] in
            guard let self else { return }
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            do {
                let (isPlayable, assetDuration, videoTracks) = try await asset.load(.isPlayable, .duration, .tracks)
                guard !Task.isCancelled, self.loadGeneration == generation else { return }

                if !isPlayable {
                    self.status = .failed("AVFoundation cannot play this container natively.")
                    return
                }

                if let firstVideo = videoTracks.first(where: { $0.mediaType == .video }) {
                    if let minFrameDuration = try? await firstVideo.load(.minFrameDuration),
                       minFrameDuration.isValidNumeric, minFrameDuration > .zero {
                        self.nominalFrameDuration = minFrameDuration
                    } else if let nominalFPS = try? await firstVideo.load(.nominalFrameRate), nominalFPS > 0 {
                        self.nominalFrameDuration = CMTime(seconds: 1.0 / Double(nominalFPS), preferredTimescale: 60_000)
                    }
                }

                let group = try? await asset.loadMediaSelectionGroup(for: .audible)
                guard !Task.isCancelled, self.loadGeneration == generation else { return }

                let item = AVPlayerItem(asset: asset)
                self.audibleGroup = group
                if let group {
                    self.availableAudioOptions = group.options.enumerated().map { idx, opt in
                        PreviewAudioTrack(id: idx, displayName: opt.displayName)
                    }
                    if let currentSelection = item.currentMediaSelection.selectedMediaOption(in: group),
                       let selectedIdx = group.options.firstIndex(of: currentSelection) {
                        self.selectedPreviewAudioIndex = selectedIdx
                    }
                }

                self.duration = assetDuration.isValidNumeric ? assetDuration : .zero
                self.attachItemObservers(to: item, generation: generation)
                self.player.replaceCurrentItem(with: item)
                self.player.isMuted = self.isMuted
                self.player.volume = self.volume
                self.performPendingSeek()
                self.installPeriodicTimeObserver(generation: generation)
            } catch {
                guard !Task.isCancelled, self.loadGeneration == generation else { return }
                self.status = .failed(error.localizedDescription)
            }
        }
    }

    public func configurePreviewOnly(duration: CMTime, nominalFPS: Double?, initialTime: CMTime = .zero) {
        loadGeneration += 1
        loadTask?.cancel()
        stepSyncTask?.cancel()
        cleanupItemObservers()

        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        isPreviewOnly = true
        pendingSeekTime = nil
        pendingPlayAfterSeek = false
        isSeeking = false
        availableAudioOptions = []
        selectedPreviewAudioIndex = 0
        audibleGroup = nil
        self.duration = duration.isValidNumeric ? duration : .zero
        if let nominalFPS, nominalFPS > 0 {
            self.nominalFrameDuration = CMTime(seconds: 1.0 / nominalFPS, preferredTimescale: 60_000)
        }
        let clampedInitial = initialTime.isValidNumeric ? clampToDuration(initialTime) : .zero
        currentTime = clampedInitial
        status = .ready
        onPreviewTimeChanged?(clampedInitial)
    }

    public func togglePlayPause() {
        if isPreviewOnly {
            return
        }
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    public func play() {
        guard status == .ready, !isPreviewOnly else { return }

        var seekTarget: CMTime?
        if skipRemovedDuringPlayback, let segments = keptSegmentsProvider?(), !segments.isEmpty {
            if let nextRange = Self.nextKeptRange(atOrAfter: currentTime, in: segments) {
                if CMTimeCompare(currentTime, nextRange.start) < 0 {
                    seekTarget = nextRange.start
                }
            } else if let firstStart = segments.first?.start {
                seekTarget = firstStart
            }
        } else if duration.isValidNumeric, duration > .zero,
                  CMTimeCompare(currentTime, CMTimeSubtract(duration, CMTime(value: 20, timescale: 1000))) >= 0 {
            seekTarget = .zero
        }

        if let seekTarget {
            lastSkipJumpDate = Date()
            pendingPlayAfterSeek = true
            isPlaying = true
            seek(to: seekTarget, exact: true)
            return
        }

        player.playImmediately(atRate: playbackRate)
        isPlaying = true
    }

    public func pause() {
        pendingPlayAfterSeek = false
        player.pause()
        isPlaying = false
    }

    public func setPlaybackRate(_ newRate: Float) {
        let clamped = Self.supportedRates.min(by: { abs($0 - newRate) < abs($1 - newRate) }) ?? 1.0
        playbackRate = clamped
        if isPlaying && !isPreviewOnly {
            player.rate = clamped
        }
    }

    public func increasePlaybackRate() {
        guard status == .ready, !isPreviewOnly else { return }
        if !isPlaying {
            playbackRate = 1.0
            play()
            return
        }
        if let currentIdx = Self.supportedRates.firstIndex(of: playbackRate),
           currentIdx + 1 < Self.supportedRates.count {
            setPlaybackRate(Self.supportedRates[currentIdx + 1])
        }
    }

    public func decreasePlaybackRate() {
        guard status == .ready, !isPreviewOnly else { return }
        if let currentIdx = Self.supportedRates.firstIndex(of: playbackRate), currentIdx > 0 {
            setPlaybackRate(Self.supportedRates[currentIdx - 1])
        }
        if !isPlaying {
            play()
        }
    }

    public func resetPlaybackRate() {
        setPlaybackRate(1.0)
    }

    public func toggleMute() {
        isMuted.toggle()
    }

    public func selectPreviewAudioTrack(at index: Int) {
        guard let item = player.currentItem,
              let group = audibleGroup,
              index >= 0, index < group.options.count else {
            return
        }
        item.select(group.options[index], in: group)
        selectedPreviewAudioIndex = index
    }

    public func seek(to time: CMTime, exact: Bool = true) {
        guard time.isValidNumeric else { return }
        let clamped = clampToDuration(time)
        currentTime = clamped

        if isPreviewOnly {
            onPreviewTimeChanged?(clamped)
            return
        }

        if isSeeking || (status == .loading && player.currentItem == nil) {
            pendingSeekTime = clamped
            pendingSeekExact = exact
            return
        }

        performSeek(to: clamped, exact: exact)
    }

    public func stepFrames(_ count: Int) {
        guard status == .ready, count != 0 else { return }
        pause()

        if !isPreviewOnly, let item = player.currentItem {
            if (count > 0 && item.canStepForward) || (count < 0 && item.canStepBackward) {
                let generation = loadGeneration
                stepSyncTask?.cancel()
                item.step(byCount: count)
                stepSyncTask = Task { @MainActor [weak self] in
                    for delayMs in [16, 48] {
                        try? await Task.sleep(for: .milliseconds(delayMs))
                        guard let self, !Task.isCancelled, self.loadGeneration == generation else { return }
                        let t = self.player.currentTime()
                        if t.isValidNumeric {
                            self.currentTime = self.clampToDuration(t)
                        }
                    }
                }
                return
            }
        }

        let delta = CMTimeMultiply(nominalFrameDuration, multiplier: Int32(count))
        seek(to: CMTimeAdd(currentTime, delta), exact: true)
    }

    public func jumpSeconds(_ deltaSeconds: Double) {
        guard status == .ready else { return }
        let delta = CMTime(seconds: deltaSeconds, preferredTimescale: 60_000)
        seek(to: CMTimeAdd(currentTime, delta), exact: true)
    }

    public func jumpToStart() {
        guard status == .ready else { return }
        pause()
        seek(to: .zero, exact: true)
    }

    public func jumpToEnd() {
        guard status == .ready, duration.isValidNumeric else { return }
        pause()
        seek(to: duration, exact: true)
    }

    public func shutdown() {
        loadGeneration += 1
        loadTask?.cancel()
        stepSyncTask?.cancel()
        cleanupItemObservers()
        rateObservation?.invalidate()
        rateObservation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    public static func nextKeptRange(atOrAfter time: CMTime, in segments: [VideoSegment]) -> CMTimeRange? {
        for segment in segments {
            if CMTimeCompare(time, segment.end) < 0 {
                let start = CMTimeCompare(time, segment.start) > 0 ? time : segment.start
                return CMTimeRange(start: start, end: segment.end)
            }
        }
        return nil
    }

    private func handleSkipRemovedIfNeeded(at playbackTime: CMTime) {
        guard isPlaying,
              skipRemovedDuringPlayback,
              !isSeeking,
              let segments = keptSegmentsProvider?(),
              !segments.isEmpty else {
            return
        }

        // Brief cooldown after a skip seek prevents jitter while AVPlayer updates its clock
        if Date().timeIntervalSince(lastSkipJumpDate) < 0.12 {
            return
        }

        let tolerance = CMTime(value: 25, timescale: 1000)
        let inKeptSegment = segments.contains { seg in
            CMTimeCompare(playbackTime, CMTimeSubtract(seg.start, tolerance)) >= 0
                && CMTimeCompare(playbackTime, CMTimeSubtract(seg.end, tolerance)) < 0
        }
        if inKeptSegment {
            return
        }

        if let nextRange = Self.nextKeptRange(atOrAfter: CMTimeAdd(playbackTime, tolerance), in: segments) {
            lastSkipJumpDate = Date()
            seek(to: nextRange.start, exact: true)
        } else if let lastEnd = segments.last?.end {
            lastSkipJumpDate = Date()
            pause()
            seek(to: lastEnd, exact: true)
        }
    }

    private func performSeek(to target: CMTime, exact: Bool) {
        isSeeking = true
        stepSyncTask?.cancel()
        let generation = loadGeneration
        let tolerance: CMTime = exact ? .zero : CMTime(value: 1, timescale: 30)
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.isSeeking = false
                if self.pendingSeekTime != nil {
                    self.performPendingSeek()
                } else {
                    let actual = self.player.currentTime()
                    if actual.isValidNumeric {
                        self.currentTime = self.clampToDuration(actual)
                    }
                    if self.pendingPlayAfterSeek {
                        self.pendingPlayAfterSeek = false
                        self.player.playImmediately(atRate: self.playbackRate)
                        self.isPlaying = true
                    }
                }
            }
        }
    }

    private func performPendingSeek() {
        guard let time = pendingSeekTime else { return }
        pendingSeekTime = nil
        performSeek(to: clampToDuration(time), exact: pendingSeekExact)
    }

    private func clampToDuration(_ time: CMTime) -> CMTime {
        if time < .zero { return .zero }
        if duration.isValidNumeric, duration > .zero, time > duration {
            return duration
        }
        return time
    }

    private func observePlayerRate() {
        rateObservation = player.observe(\.rate, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.pendingPlayAfterSeek {
                    self.isPlaying = player.rate > 0
                }
            }
        }
    }

    private func attachItemObservers(to item: AVPlayerItem, generation: Int) {
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                switch observedItem.status {
                case .readyToPlay:
                    let d = observedItem.duration
                    if d.isValidNumeric, d > .zero {
                        self.duration = d
                    }
                    self.status = .ready
                case .failed:
                    let msg = observedItem.error?.localizedDescription ?? "Playback failed."
                    self.status = .failed(msg)
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }

        endObserverToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.isPlaying = false
                if self.duration.isValidNumeric {
                    self.currentTime = self.duration
                }
            }
        }
    }

    private func installPeriodicTimeObserver(generation: Int) {
        let interval = CMTime(value: 1, timescale: 60)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                if !self.isSeeking && time.isValidNumeric {
                    let clamped = self.clampToDuration(time)
                    self.currentTime = clamped
                    self.handleSkipRemovedIfNeeded(at: clamped)
                }
            }
        }
    }

    private func cleanupItemObservers() {
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        if let endToken = endObserverToken {
            NotificationCenter.default.removeObserver(endToken)
            endObserverToken = nil
        }
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
    }
}
