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

@Observable
@MainActor
public final class PlaybackController {
    public let player = AVPlayer()

    public private(set) var status: PlaybackStatus = .idle
    public private(set) var isPlaying: Bool = false
    public private(set) var currentTime: CMTime = .zero
    public private(set) var duration: CMTime = .zero
    public private(set) var nominalFrameDuration: CMTime = CMTime(value: 1, timescale: 30)

    private var loadGeneration: Int = 0
    private var loadTask: Task<Void, Never>?
    private var timeObserverToken: Any?
    private var endObserverToken: NSObjectProtocol?
    private var itemStatusObservation: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?

    private var isSeeking = false
    private var pendingSeekTime: CMTime?
    private var pendingSeekExact = true

    public init() {
        player.actionAtItemEnd = .pause
        observePlayerRate()
    }

    public func load(url: URL) {
        loadGeneration += 1
        let generation = loadGeneration
        loadTask?.cancel()
        cleanupItemObservers()

        player.pause()
        player.replaceCurrentItem(with: nil)
        status = .loading
        isPlaying = false
        currentTime = .zero
        duration = .zero
        pendingSeekTime = nil
        isSeeking = false

        loadTask = Task { [weak self] in
            guard let self else { return }
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            do {
                let (isPlayable, assetDuration, videoTracks) = try await asset.load(.isPlayable, .duration, .tracks)
                guard !Task.isCancelled, self.loadGeneration == generation else { return }

                if !isPlayable {
                    self.status = .failed("AVFoundation cannot play this media format.")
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

                guard !Task.isCancelled, self.loadGeneration == generation else { return }

                let item = AVPlayerItem(asset: asset)
                self.duration = assetDuration.isValidNumeric ? assetDuration : .zero
                self.attachItemObservers(to: item, generation: generation)
                self.player.replaceCurrentItem(with: item)
                self.installPeriodicTimeObserver(generation: generation)
            } catch {
                guard !Task.isCancelled, self.loadGeneration == generation else { return }
                self.status = .failed(error.localizedDescription)
            }
        }
    }

    public func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    public func play() {
        guard status == .ready else { return }
        if duration.isValidNumeric, duration > .zero,
           CMTimeCompare(currentTime, CMTimeSubtract(duration, CMTime(value: 20, timescale: 1000))) >= 0 {
            seek(to: .zero, exact: true)
        }
        player.play()
        isPlaying = true
    }

    public func pause() {
        player.pause()
        isPlaying = false
    }

    public func seek(to time: CMTime, exact: Bool = true) {
        guard time.isValidNumeric else { return }
        let clamped = clampToDuration(time)
        currentTime = clamped

        if isSeeking {
            pendingSeekTime = clamped
            pendingSeekExact = exact
            return
        }

        performSeek(to: clamped, exact: exact)
    }

    public func stepFrames(_ count: Int) {
        guard status == .ready, count != 0 else { return }
        pause()

        if let item = player.currentItem {
            if (count > 0 && item.canStepForward) || (count < 0 && item.canStepBackward) {
                item.step(byCount: count)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    try? await Task.sleep(for: .milliseconds(16))
                    let t = self.player.currentTime()
                    if t.isValidNumeric {
                        self.currentTime = self.clampToDuration(t)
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
        cleanupItemObservers()
        rateObservation?.invalidate()
        rateObservation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func performSeek(to target: CMTime, exact: Bool) {
        isSeeking = true
        let tolerance: CMTime = exact ? .zero : CMTime(value: 1, timescale: 30)
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSeeking = false
                if let nextTarget = self.pendingSeekTime {
                    let nextExact = self.pendingSeekExact
                    self.pendingSeekTime = nil
                    self.performSeek(to: nextTarget, exact: nextExact)
                } else {
                    let actual = self.player.currentTime()
                    if actual.isValidNumeric {
                        self.currentTime = self.clampToDuration(actual)
                    }
                }
            }
        }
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
                self?.isPlaying = player.rate > 0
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
                    self.currentTime = self.clampToDuration(time)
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
