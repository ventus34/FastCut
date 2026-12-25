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
    public let continuousEngine = FFmpegContinuousPlaybackEngine()

    public private(set) var backendKind: PlaybackBackendKind = .avPlayer
    public private(set) var status: PlaybackStatus = .idle
    public private(set) var isPlaying: Bool = false
    public private(set) var isPreviewOnly: Bool = false
    public private(set) var currentTime: CMTime = .zero
    public private(set) var duration: CMTime = .zero
    public private(set) var nominalFrameDuration: CMTime = CMTime(value: 1, timescale: 30)
    public private(set) var playbackRate: Float = 1.0
    public private(set) var availableAudioOptions: [PreviewAudioTrack] = []
    public private(set) var selectedPreviewAudioIndex: Int = 0
    public private(set) var availableSubtitleTracks: [SubtitleTrackOption] = [.off]
    public private(set) var selectedSubtitleTrackID: String = SubtitleTrackOption.offID
    public private(set) var activeSubtitleText: String?

    public var isMuted: Bool = false {
        didSet {
            player.isMuted = isMuted
            continuousEngine.setMuted(isMuted)
        }
    }

    public var volume: Float = 1.0 {
        didSet {
            let clamped = min(1.0, max(0.0, volume))
            if clamped != volume {
                volume = clamped
            }
            player.volume = clamped
            continuousEngine.setVolume(clamped)
        }
    }

    public var skipRemovedDuringPlayback: Bool = false
    public var keptSegmentsProvider: (() -> [VideoSegment])?
    public var previewProgramProvider: (() -> PreviewPlaybackProgram?)?
    public private(set) var activeProgramItemIndex: Int = 0
    public private(set) var joinLoopWindow: JoinLoopWindow?
    public private(set) var auditionRangeWindow: CMTimeRange?
    public var onPreviewTimeChanged: ((CMTime) -> Void)?
    public var onAuditionEnded: (() -> Void)?
    public var onProgramEnded: (() -> Void)?
    public var onDecodeWarning: ((String) -> Void)?

    private enum JoinLoopPhase {
        case left
        case right
    }
    private var joinLoopPhase: JoinLoopPhase = .left

    private var loadGeneration: Int = 0
    private var loadTask: Task<Void, Never>?
    private var stepSyncTask: Task<Void, Never>?
    private var subtitleTask: Task<Void, Never>?
    private var timeObserverToken: Any?
    private var endObserverToken: NSObjectProtocol?
    private var itemStatusObservation: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?
    private var audibleGroup: AVMediaSelectionGroup?
    private var loadedMediaURL: URL?
    private var loadedExternalSubtitleURL: URL?
    private var avPlayerSubtitleCues: [SubtitleCue] = []

    private var isSeeking = false
    private var pendingSeekTime: CMTime?
    private var pendingSeekExact = true
    private var pendingPlayAfterSeek = false
    private var lastSkipJumpDate: Date = .distantPast

    public init() {
        player.actionAtItemEnd = .pause
        observePlayerRate()
        wireContinuousEngineCallbacks()
    }

    private func wireContinuousEngineCallbacks() {
        continuousEngine.onStatusChanged = { [weak self] status in
            guard let self, self.backendKind == .ffmpegContinuous else { return }
            self.status = status
            if case .failed = status { self.isPlaying = false }
        }
        continuousEngine.onDecodeWarning = { [weak self] message in
            guard let self, self.backendKind == .ffmpegContinuous else { return }
            self.onDecodeWarning?(message)
        }
        continuousEngine.onTimeUpdate = { [weak self] time in
            guard let self, self.backendKind == .ffmpegContinuous else { return }
            self.currentTime = time
            self.activeSubtitleText = self.continuousEngine.activeSubtitleText
            self.handleSkipRemovedIfNeeded(at: time)
        }
        continuousEngine.onSubtitleChanged = { [weak self] text in
            guard let self, self.backendKind == .ffmpegContinuous else { return }
            self.activeSubtitleText = text
        }
        continuousEngine.onReachedEnd = { [weak self] in
            guard let self, self.backendKind == .ffmpegContinuous else { return }
            self.handlePlaybackReachedEnd()
        }
    }

    public func load(url: URL, initialTime: CMTime? = nil) {
        loadGeneration += 1
        let generation = loadGeneration
        loadTask?.cancel()
        stepSyncTask?.cancel()
        subtitleTask?.cancel()
        continuousEngine.shutdown()
        cleanupItemObservers()

        player.pause()
        player.replaceCurrentItem(with: nil)
        backendKind = .avPlayer
        loadedMediaURL = url.standardizedFileURL
        avPlayerSubtitleCues = []
        activeSubtitleText = nil
        status = .loading
        isPlaying = false
        isPreviewOnly = false
        currentTime = initialTime?.isValidNumeric == true ? initialTime! : .zero
        duration = .zero
        pendingSeekTime = initialTime?.isValidNumeric == true && initialTime! > .zero ? initialTime : nil
        pendingSeekExact = true
        pendingPlayAfterSeek = false
        isSeeking = false
        activeProgramItemIndex = 0
        joinLoopWindow = nil
        auditionRangeWindow = nil
        joinLoopPhase = .left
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
                } else {
                    // Audio-only media: step by 50 ms on Left/Right arrow keys
                    self.nominalFrameDuration = CMTime(value: 1, timescale: 20)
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

    public func loadContinuousFFmpeg(
        mediaInfo: MediaInfo,
        initialTime: CMTime = .zero,
        audioStreamIndex: Int?
    ) async -> Bool {
        loadGeneration += 1
        let generation = loadGeneration
        loadTask?.cancel()
        stepSyncTask?.cancel()
        subtitleTask?.cancel()
        cleanupItemObservers()

        player.pause()
        player.replaceCurrentItem(with: nil)
        backendKind = .ffmpegContinuous
        loadedMediaURL = mediaInfo.url.standardizedFileURL
        avPlayerSubtitleCues = []
        activeSubtitleText = nil
        status = .loading
        isPlaying = false
        isPreviewOnly = false
        pendingSeekTime = nil
        pendingPlayAfterSeek = false
        isSeeking = false
        activeProgramItemIndex = 0
        joinLoopWindow = nil
        auditionRangeWindow = nil
        joinLoopPhase = .left
        audibleGroup = nil
        availableAudioOptions = mediaInfo.audioStreams.enumerated().map { idx, stream in
            PreviewAudioTrack(id: idx, displayName: "#\(stream.index) \(stream.detailDescription)")
        }
        if let audioStreamIndex,
           let matchedIdx = mediaInfo.audioStreams.firstIndex(where: { $0.index == audioStreamIndex }) {
            selectedPreviewAudioIndex = matchedIdx
        } else {
            selectedPreviewAudioIndex = 0
        }

        continuousEngine.setMuted(isMuted)
        continuousEngine.setVolume(volume)
        continuousEngine.setRate(playbackRate)
        continuousEngine.externalSubtitleURLForLoad = loadedExternalSubtitleURL

        let ok = await continuousEngine.load(
            mediaInfo: mediaInfo,
            initialTime: initialTime,
            audioStreamIndex: audioStreamIndex
        )
        guard loadGeneration == generation else { return false }

        if ok {
            duration = continuousEngine.duration
            nominalFrameDuration = continuousEngine.nominalFrameDuration
            currentTime = continuousEngine.currentTime
            status = .ready
            if selectedSubtitleTrackID != SubtitleTrackOption.offID,
               let opt = availableSubtitleTracks.first(where: { $0.id == selectedSubtitleTrackID }) {
                continuousEngine.selectSubtitleTrack(opt)
            }
            return true
        }
        status = continuousEngine.status
        return false
    }

    public func configurePreviewOnly(duration: CMTime, nominalFPS: Double?, initialTime: CMTime = .zero) {
        loadGeneration += 1
        loadTask?.cancel()
        stepSyncTask?.cancel()
        subtitleTask?.cancel()
        continuousEngine.shutdown()
        cleanupItemObservers()

        player.pause()
        player.replaceCurrentItem(with: nil)
        backendKind = .framePreviewOnly
        isPlaying = false
        isPreviewOnly = true
        pendingSeekTime = nil
        pendingPlayAfterSeek = false
        isSeeking = false
        activeProgramItemIndex = 0
        joinLoopWindow = nil
        auditionRangeWindow = nil
        joinLoopPhase = .left
        availableAudioOptions = []
        selectedPreviewAudioIndex = 0
        audibleGroup = nil
        activeSubtitleText = nil
        self.duration = duration.isValidNumeric ? duration : .zero
        if let nominalFPS, nominalFPS > 0 {
            self.nominalFrameDuration = CMTime(seconds: 1.0 / nominalFPS, preferredTimescale: 60_000)
        }
        let clampedInitial = initialTime.isValidNumeric ? clampToDuration(initialTime) : .zero
        currentTime = clampedInitial
        status = .ready
        onPreviewTimeChanged?(clampedInitial)
    }

    public func updateSubtitleOptions(mediaInfo: MediaInfo?, externalSubtitleURL: URL?) {
        loadedExternalSubtitleURL = externalSubtitleURL?.standardizedFileURL
        continuousEngine.externalSubtitleURLForLoad = loadedExternalSubtitleURL
        let options = SubtitleTrackOption.buildOptions(from: mediaInfo, externalSubtitleURL: externalSubtitleURL)
        availableSubtitleTracks = options
        if !options.contains(where: { $0.id == selectedSubtitleTrackID }) {
            selectedSubtitleTrackID = SubtitleTrackOption.offID
            avPlayerSubtitleCues = []
            activeSubtitleText = nil
        }
    }

    public func selectSubtitleTrack(id: String) {
        let option = availableSubtitleTracks.first(where: { $0.id == id }) ?? .off
        selectedSubtitleTrackID = option.id

        if backendKind == .ffmpegContinuous {
            continuousEngine.selectSubtitleTrack(option)
            activeSubtitleText = continuousEngine.activeSubtitleText
            return
        }

        subtitleTask?.cancel()
        avPlayerSubtitleCues = []
        activeSubtitleText = nil
        guard option.id != SubtitleTrackOption.offID, !option.isBitmap else { return }

        let targetURL = loadedMediaURL
        let extURL = loadedExternalSubtitleURL
        let runner = ProcessRunner()
        subtitleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let cues: [SubtitleCue]
                if option.isExternal, let extURL {
                    cues = try await SubtitleParser.loadCues(fromExternalURL: extURL, runner: runner)
                } else if let idx = option.streamIndex, let targetURL {
                    cues = try await SubtitleParser.extractEmbeddedWebVTTCues(from: targetURL, streamIndex: idx, runner: runner)
                } else {
                    cues = []
                }
                guard !Task.isCancelled else { return }
                self.avPlayerSubtitleCues = cues
                self.activeSubtitleText = SubtitleParser.activeCue(at: self.currentTime, in: cues)?.text
            } catch {
                guard !Task.isCancelled else { return }
                self.avPlayerSubtitleCues = []
                self.activeSubtitleText = nil
                self.onDecodeWarning?("Could not load subtitles: \(error.localizedDescription)")
            }
        }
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

    public func startJoinLoop(_ window: JoinLoopWindow) {
        guard status == .ready, !isPreviewOnly else { return }
        auditionRangeWindow = nil
        joinLoopWindow = window
        joinLoopPhase = .left
        lastSkipJumpDate = Date()
        pendingPlayAfterSeek = true
        isPlaying = true
        if backendKind == .ffmpegContinuous {
            continuousEngine.seek(to: window.leftRange.start, exact: true)
            continuousEngine.play()
        } else {
            seek(to: window.leftRange.start, exact: true, updatingProgramIndex: false)
        }
    }

    public func stopJoinLoop() {
        let wasActive = joinLoopWindow != nil
        joinLoopWindow = nil
        joinLoopPhase = .left
        if wasActive {
            pause()
        }
    }

    public func startAudition(range: CMTimeRange) {
        guard status == .ready, !isPreviewOnly, range.isValid, range.duration > .zero else { return }
        joinLoopWindow = nil
        auditionRangeWindow = range
        lastSkipJumpDate = Date()
        pendingPlayAfterSeek = true
        isPlaying = true
        if backendKind == .ffmpegContinuous {
            continuousEngine.seek(to: range.start, exact: true)
            continuousEngine.play()
        } else {
            seek(to: range.start, exact: true, updatingProgramIndex: false)
        }
    }

    public func stopAudition() {
        let wasActive = auditionRangeWindow != nil
        auditionRangeWindow = nil
        if wasActive {
            pause()
            onAuditionEnded?()
        }
    }

    public func play() {
        guard status == .ready, !isPreviewOnly else { return }

        var seekTarget: CMTime?
        if let audition = auditionRangeWindow {
            seekTarget = audition.start
        } else if let loop = joinLoopWindow {
            joinLoopPhase = .left
            seekTarget = loop.leftRange.start
        } else if let program = previewProgramProvider?(), program.mode != .original, !program.items.isEmpty {
            if let startInfo = program.startTarget(from: currentTime, preferredIndex: activeProgramItemIndex) {
                activeProgramItemIndex = startInfo.itemIndex
                let diff = abs(CMTimeSubtract(currentTime, startInfo.time).seconds)
                if diff > 0.015 {
                    seekTarget = startInfo.time
                }
            }
        } else if skipRemovedDuringPlayback, let segments = keptSegmentsProvider?(), !segments.isEmpty {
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

        if backendKind == .ffmpegContinuous {
            isPlaying = true
            if let seekTarget {
                lastSkipJumpDate = Date()
                continuousEngine.seek(to: seekTarget, exact: true)
            }
            continuousEngine.play()
            return
        }

        if let seekTarget {
            lastSkipJumpDate = Date()
            pendingPlayAfterSeek = true
            isPlaying = true
            seek(to: seekTarget, exact: true, updatingProgramIndex: false)
            return
        }

        if isSeeking || pendingSeekTime != nil {
            pendingPlayAfterSeek = true
            isPlaying = true
            return
        }

        player.playImmediately(atRate: playbackRate)
        isPlaying = true
    }

    public func pause() {
        pendingPlayAfterSeek = false
        isPlaying = false
        if backendKind == .ffmpegContinuous {
            continuousEngine.pause()
        } else {
            player.pause()
        }
    }

    public func setPlaybackRate(_ newRate: Float) {
        let clamped = Self.supportedRates.min(by: { abs($0 - newRate) < abs($1 - newRate) }) ?? 1.0
        playbackRate = clamped
        if backendKind == .ffmpegContinuous {
            continuousEngine.setRate(clamped)
        } else if isPlaying && !isPreviewOnly {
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

    public func selectPreviewAudioTrack(at index: Int, streamIndex: Int? = nil) {
        if backendKind == .ffmpegContinuous {
            selectedPreviewAudioIndex = max(0, index)
            continuousEngine.selectAudioStream(index: streamIndex)
            return
        }
        guard let item = player.currentItem,
              let group = audibleGroup,
              index >= 0, index < group.options.count else {
            return
        }
        item.select(group.options[index], in: group)
        selectedPreviewAudioIndex = index
    }

    public func seek(to time: CMTime, exact: Bool = true, coalescing: Bool = false) {
        seek(to: time, exact: exact, updatingProgramIndex: true, coalescing: coalescing)
    }

    public func finishPendingScrub() {
        if backendKind == .ffmpegContinuous {
            continuousEngine.finishPendingSeek()
        }
    }

    private func seek(to time: CMTime, exact: Bool, updatingProgramIndex: Bool, coalescing: Bool = false) {
        guard time.isValidNumeric else { return }
        let clamped = clampToDuration(time)
        currentTime = clamped

        if updatingProgramIndex, let program = previewProgramProvider?(), program.mode != .original {
            if let matched = program.itemIndex(containingSourceTime: clamped, preferredIndex: activeProgramItemIndex) {
                activeProgramItemIndex = matched
            }
        }

        if backendKind == .ffmpegContinuous {
            if coalescing {
                continuousEngine.scrub(to: clamped)
            } else {
                continuousEngine.seek(to: clamped, exact: exact)
            }
            activeSubtitleText = continuousEngine.activeSubtitleText
            return
        }

        if backendKind == .avPlayer && !avPlayerSubtitleCues.isEmpty {
            activeSubtitleText = SubtitleParser.activeCue(at: clamped, in: avPlayerSubtitleCues)?.text
        }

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

        if backendKind == .ffmpegContinuous {
            continuousEngine.stepFrames(count)
            currentTime = continuousEngine.currentTime
            return
        }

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
        subtitleTask?.cancel()
        continuousEngine.shutdown()
        cleanupItemObservers()
        rateObservation?.invalidate()
        rateObservation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        avPlayerSubtitleCues = []
        activeSubtitleText = nil
        auditionRangeWindow = nil
        joinLoopWindow = nil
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
              !isSeeking,
              !(backendKind == .ffmpegContinuous && continuousEngine.isAwaitingFirstFrame) else {
            return
        }

        if Date().timeIntervalSince(lastSkipJumpDate) < 0.12 {
            return
        }

        let tolerance = CMTime(value: 25, timescale: 1000)

        if let audition = auditionRangeWindow {
            if CMTimeCompare(playbackTime, CMTimeSubtract(audition.end, tolerance)) >= 0 {
                stopAudition()
            }
            return
        }

        if let loop = joinLoopWindow {
            switch joinLoopPhase {
            case .left:
                if CMTimeCompare(playbackTime, CMTimeSubtract(loop.leftRange.end, tolerance)) >= 0 {
                    joinLoopPhase = .right
                    if !loop.isContinuous {
                        lastSkipJumpDate = Date()
                        pendingPlayAfterSeek = true
                        seek(to: loop.rightRange.start, exact: true, updatingProgramIndex: false)
                    }
                }
            case .right:
                if CMTimeCompare(playbackTime, CMTimeSubtract(loop.rightRange.end, tolerance)) >= 0 {
                    joinLoopPhase = .left
                    lastSkipJumpDate = Date()
                    pendingPlayAfterSeek = true
                    seek(to: loop.leftRange.start, exact: true, updatingProgramIndex: false)
                }
            }
            return
        }

        if let program = previewProgramProvider?(), program.mode != .original, !program.items.isEmpty {
            switch program.advanceTarget(at: playbackTime, activeIndex: activeProgramItemIndex, tolerance: tolerance) {
            case .stay:
                return
            case .seekTo(let target, let nextIndex):
                activeProgramItemIndex = nextIndex
                lastSkipJumpDate = Date()
                pendingPlayAfterSeek = true
                seek(to: target, exact: true, updatingProgramIndex: false)
            case .pauseAtEnd(let endTime):
                lastSkipJumpDate = Date()
                pause()
                seek(to: endTime, exact: true, updatingProgramIndex: false)
                onProgramEnded?()
            }
            return
        }

        guard skipRemovedDuringPlayback,
              let segments = keptSegmentsProvider?(),
              !segments.isEmpty else {
            return
        }

        let inKeptSegment = segments.contains { seg in
            CMTimeCompare(playbackTime, CMTimeSubtract(seg.start, tolerance)) >= 0
                && CMTimeCompare(playbackTime, CMTimeSubtract(seg.end, tolerance)) < 0
        }
        if inKeptSegment {
            return
        }

        if let nextRange = Self.nextKeptRange(atOrAfter: CMTimeAdd(playbackTime, tolerance), in: segments) {
            lastSkipJumpDate = Date()
            seek(to: nextRange.start, exact: true, updatingProgramIndex: false)
        } else if let lastEnd = segments.last?.end {
            lastSkipJumpDate = Date()
            pause()
            seek(to: lastEnd, exact: true, updatingProgramIndex: false)
        }
    }

    private func handlePlaybackReachedEnd() {
        if auditionRangeWindow != nil {
            stopAudition()
            return
        }
        if let loop = joinLoopWindow {
            joinLoopPhase = .left
            lastSkipJumpDate = Date()
            pendingPlayAfterSeek = true
            isPlaying = true
            seek(to: loop.leftRange.start, exact: true, updatingProgramIndex: false)
            return
        }
        if let program = previewProgramProvider?(),
           program.mode != .original {
            if activeProgramItemIndex + 1 < program.items.count {
                let nextIdx = activeProgramItemIndex + 1
                activeProgramItemIndex = nextIdx
                lastSkipJumpDate = Date()
                pendingPlayAfterSeek = true
                isPlaying = true
                seek(to: program.items[nextIdx].sourceRange.start, exact: true, updatingProgramIndex: false)
                return
            } else {
                isPlaying = false
                if duration.isValidNumeric {
                    currentTime = duration
                }
                onProgramEnded?()
                return
            }
        }
        isPlaying = false
        if duration.isValidNumeric {
            currentTime = duration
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
                guard let self, self.backendKind == .avPlayer else { return }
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
                self.handlePlaybackReachedEnd()
            }
        }
    }

    private func installPeriodicTimeObserver(generation: Int) {
        let interval = CMTime(value: 1, timescale: 60)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == generation, self.backendKind == .avPlayer else { return }
                if !self.isSeeking && time.isValidNumeric {
                    let clamped = self.clampToDuration(time)
                    self.currentTime = clamped
                    if !self.avPlayerSubtitleCues.isEmpty {
                        self.activeSubtitleText = SubtitleParser.activeCue(at: clamped, in: self.avPlayerSubtitleCues)?.text
                    }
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
