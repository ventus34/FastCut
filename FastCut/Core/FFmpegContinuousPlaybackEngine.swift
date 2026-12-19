@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Observation

@Observable
@MainActor
public final class FFmpegContinuousPlaybackEngine: PlaybackBackend {
    public let kind: PlaybackBackendKind = .ffmpegContinuous
    public let displayLayer = AVSampleBufferDisplayLayer()

    public private(set) var status: PlaybackStatus = .idle {
        didSet {
            if oldValue != status { onStatusChanged?(status) }
        }
    }
    public private(set) var isPlaying: Bool = false
    public private(set) var isAwaitingFirstFrame: Bool = false
    public private(set) var currentTime: CMTime = .zero
    public private(set) var duration: CMTime = .zero
    public private(set) var nominalFrameDuration: CMTime = CMTime(value: 1, timescale: 30)
    public private(set) var activeSubtitleText: String?
    public private(set) var diagnostics = PlaybackDiagnostics(backend: .ffmpegContinuous)

    public var playbackRate: Float = 1.0
    public var isMuted: Bool = false {
        didSet {
            audioRenderer?.isMuted = isMuted
        }
    }
    public var volume: Float = 1.0 {
        didSet {
            audioRenderer?.volume = min(1.0, max(0.0, volume))
        }
    }

    public var onTimeUpdate: ((CMTime) -> Void)?
    public var onSubtitleChanged: ((String?) -> Void)?
    public var onReachedEnd: (() -> Void)?
    public var onStatusChanged: ((PlaybackStatus) -> Void)?
    public var onDecodeWarning: ((String) -> Void)?

    private final class SendablePixelBufferPool: @unchecked Sendable {
        let pool: CVPixelBufferPool?
        init(_ pool: CVPixelBufferPool?) { self.pool = pool }
    }

    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let audioRenderer: AVSampleBufferAudioRenderer?
    private let ffmpegURLProvider: @Sendable () -> URL?
    private let decodeTimeout: TimeInterval
    private let runner = ProcessRunner()

    private var mediaInfo: MediaInfo?
    private var selectedAudioStreamIndex: Int?
    private var selectedSubtitleOption: SubtitleTrackOption = .off
    private var loadedSubtitleCues: [SubtitleCue] = []
    private var subtitleLoadTask: Task<Void, Never>?

    private var previewWidth: Int = 640
    private var previewHeight: Int = 360
    private var previewFPS: Double = 30.0
    private var previewFrameRate: Rational = Rational(numerator: 30, denominator: 1)

    private var pipelineGeneration: Int = 0
    private var pendingSeekTask: Task<Void, Never>?
    private var pendingSeekTarget: CMTime?
    private var pendingSeekStartedAt: CFAbsoluteTime?
    private var timeObserverToken: Any?
    private let processTracker = ContinuousProcessTracker()
    private var lastReportedVideoPTS: Double?
    private var lastReportedAudioPTS: Double?

    private var audioRendererDetached = false
    private var audioReadyGeneration: Int?

    private static func makeAudioRendererIfAvailable() -> AVSampleBufferAudioRenderer? {
        let candidate = AVSampleBufferAudioRenderer()
        guard unsafeBitCast(candidate, to: UnsafeRawPointer?.self) != nil else { return nil }
        return candidate
    }

    public init(
        ffmpegURLProvider: @escaping @Sendable () -> URL? = { ToolLocator.locate("ffmpeg") },
        decodeTimeout: TimeInterval = 30
    ) {
        self.ffmpegURLProvider = ffmpegURLProvider
        self.decodeTimeout = max(0.1, decodeTimeout)
        self.audioRenderer = Self.makeAudioRendererIfAvailable()
        displayLayer.videoGravity = .resizeAspect
        synchronizer.addRenderer(displayLayer.sampleBufferRenderer)
        if let audioRenderer {
            audioRenderer.audioTimePitchAlgorithm = .timeDomain
            synchronizer.addRenderer(audioRenderer)
        } else {
            audioRendererDetached = true
        }
        synchronizer.rate = 0.0
        installTimeObserver()
    }

    public func load(
        mediaInfo: MediaInfo,
        initialTime: CMTime = .zero,
        audioStreamIndex: Int?
    ) async -> Bool {
        shutdownPipelinesOnly()
        pipelineGeneration += 1
        subtitleLoadTask?.cancel()
        subtitleLoadTask = nil
        selectedSubtitleOption = .off
        loadedSubtitleCues = []
        activeSubtitleText = nil
        onSubtitleChanged?(nil)
        let gen = pipelineGeneration
        let loadStart = CFAbsoluteTimeGetCurrent()

        self.mediaInfo = mediaInfo
        self.selectedAudioStreamIndex = audioStreamIndex ?? mediaInfo.primaryAudio?.index
        self.duration = mediaInfo.duration.isValidNumeric ? mediaInfo.duration : .zero
        self.isPlaying = false
        self.diagnostics = PlaybackDiagnostics(backend: .ffmpegContinuous)

        if timeObserverToken == nil {
            installTimeObserver()
        }

        self.status = .loading

        let sourceW = mediaInfo.primaryVideo?.width ?? 1280
        let sourceH = mediaInfo.primaryVideo?.height ?? 720
        let (pw, ph) = Self.previewDimensions(sourceWidth: sourceW, sourceHeight: sourceH)
        self.previewWidth = pw
        self.previewHeight = ph

        let frameRate = Self.resolvedPreviewFrameRate(for: mediaInfo.primaryVideo)
        self.previewFrameRate = frameRate
        self.previewFPS = frameRate.doubleValue
        if mediaInfo.isAudioOnly {
            self.nominalFrameDuration = CMTime(value: 1, timescale: 20)
        } else {
            let stepNum = frameRate.denominator
            let stepDen = max(1, Int32(min(Int64(Int32.max), frameRate.numerator)))
            self.nominalFrameDuration = CMTime(value: stepNum, timescale: stepDen)
        }

        let clampedStart = clampToDuration(initialTime.isValidNumeric ? initialTime : .zero)
        self.currentTime = clampedStart
        guard ffmpegURLProvider() != nil else {
            let message = "FFmpeg executable was not found."
            diagnostics.lastDecodeError = message
            status = .failed(message)
            return false
        }
        self.isAwaitingFirstFrame = true
        synchronizer.setRate(0.0, time: clampedStart)

        // A restored playhead at the end of an audio file needs no decoded buffer until Play rewinds it.
        let gotFirstFrame: Bool
        if mediaInfo.isAudioOnly && duration > .zero && clampedStart >= duration {
            isAwaitingFirstFrame = false
            gotFirstFrame = true
        } else {
            gotFirstFrame = await startDecodePipelines(at: clampedStart, generation: gen)
        }
        guard gen == pipelineGeneration else { return false }

        if gotFirstFrame {
            diagnostics.lastLoadLatencyMs = (CFAbsoluteTimeGetCurrent() - loadStart) * 1000.0
            status = .ready
            return true
        } else {
            let reason = diagnostics.lastDecodeError ?? (mediaInfo.isAudioOnly
                ? "FFmpeg continuous playback failed to decode audio stream."
                : "FFmpeg continuous playback failed to decode video frames.")
            failPlayback(reason)
            return false
        }
    }

    public func play() {
        guard status == .ready else { return }
        if duration.isValidNumeric, duration > .zero,
           CMTimeCompare(currentTime, CMTimeSubtract(duration, CMTime(value: 30, timescale: 1000))) >= 0 {
            seek(to: .zero, exact: true)
        }
        isPlaying = true
        if pendingSeekTarget != nil {
            finishPendingSeek()
            return
        }
        // seek() already owns startup, even before its first child is launched.
        if isAwaitingFirstFrame { return }
        let activeGen = pipelineGeneration
        let startAt = currentTime
        if mediaInfo?.isAudioOnly == true {
            if audioReadyGeneration == activeGen {
                synchronizer.setRate(playbackRate, time: startAt)
            } else {
                isAwaitingFirstFrame = true
                synchronizer.setRate(0, time: startAt)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.decodeSeek(at: startAt, generation: activeGen, startedAt: CFAbsoluteTimeGetCurrent())
                }
            }
            return
        }
        if !processTracker.hasRunningPipelines {
            isAwaitingFirstFrame = true
            synchronizer.setRate(0.0, time: startAt)
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.decodeSeek(at: startAt, generation: activeGen, startedAt: CFAbsoluteTimeGetCurrent())
            }
        } else {
            synchronizer.setRate(playbackRate, time: startAt)
            if !processTracker.hasRunningAudio && selectedAudioStreamIndex != nil {
                Task { @MainActor [weak self] in
                    _ = await self?.startAudioPipeline(at: startAt, generation: activeGen, waitForFirstBuffer: false)
                }
            }
        }
    }

    public func pause() {
        isPlaying = false
        let now = synchronizer.currentTime()
        if now.isValidNumeric {
            currentTime = clampToDuration(now)
        }
        synchronizer.rate = 0.0
    }

    public func setRate(_ rate: Float) {
        let clamped = PlaybackController.supportedRates.min(by: { abs($0 - rate) < abs($1 - rate) }) ?? 1.0
        playbackRate = clamped
        if isPlaying && !isAwaitingFirstFrame {
            synchronizer.rate = clamped
        }
    }

    public func setMuted(_ muted: Bool) {
        isMuted = muted
    }

    public func setVolume(_ volume: Float) {
        self.volume = volume
    }

    public func seek(to time: CMTime, exact: Bool = true) {
        _ = exact
        requestSeek(to: time, coalescing: false)
    }

    public func scrub(to time: CMTime) {
        requestSeek(to: time, coalescing: true)
    }

    private func requestSeek(to time: CMTime, coalescing: Bool) {
        guard mediaInfo != nil, status != .idle, time.isValidNumeric else { return }
        let target = clampToDuration(time)
        if coalescing, pendingSeekTarget == target { return }

        if coalescing, pendingSeekTarget != nil {
            pendingSeekTask?.cancel()
            pipelineGeneration += 1
            setSeekTarget(target)
        } else {
            prepareSeek(to: target)
        }
        pendingSeekTarget = target
        pendingSeekStartedAt = CFAbsoluteTimeGetCurrent()
        if coalescing {
            let gen = pipelineGeneration
            pendingSeekTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(65))
                guard !Task.isCancelled, let self, self.pipelineGeneration == gen else { return }
                self.finishPendingSeek()
            }
        } else {
            finishPendingSeek()
        }
    }

    public func finishPendingSeek() {
        guard let target = pendingSeekTarget else { return }
        let startedAt = pendingSeekStartedAt ?? CFAbsoluteTimeGetCurrent()
        let gen = pipelineGeneration
        pendingSeekTask?.cancel()
        pendingSeekTask = nil
        pendingSeekTarget = nil
        pendingSeekStartedAt = nil
        Task { @MainActor [weak self] in
            _ = await self?.decodeSeek(at: target, generation: gen, startedAt: startedAt)
        }
    }

    private func prepareSeek(to target: CMTime) {
        pipelineGeneration += 1
        shutdownPipelinesOnly(keepDisplayedImage: true)
        diagnostics.lastDecodeError = nil
        diagnostics.usedHardwareDecode = false
        if case .failed = status { status = .loading }
        setSeekTarget(target)
    }

    private func setSeekTarget(_ target: CMTime) {
        currentTime = target
        isAwaitingFirstFrame = true
        synchronizer.setRate(0.0, time: target)
        updateActiveSubtitle(at: target)
        onTimeUpdate?(target)
    }

    @discardableResult
    private func decodeSeek(at target: CMTime, generation: Int, startedAt: CFAbsoluteTime) async -> Bool {
        guard pipelineGeneration == generation else { return false }
        let ok = await startDecodePipelines(at: target, generation: generation)
        guard pipelineGeneration == generation else { return false }
        if ok {
            diagnostics.lastSeekLatencyMs = (CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0
            status = .ready
        } else {
            isAwaitingFirstFrame = false
            // Seeking to the exact end can legitimately produce no frame or sample.
            if diagnostics.lastDecodeError == nil, duration > .zero,
               target >= CMTimeSubtract(duration, nominalFrameDuration) {
                status = .ready
                if isPlaying {
                    pause()
                    onReachedEnd?()
                }
            } else {
                failPlayback(diagnostics.lastDecodeError ?? "FFmpeg did not return a frame or audio buffer.")
            }
        }
        return ok
    }

    public func seekAndWait(to time: CMTime) async -> Bool {
        guard mediaInfo != nil, status != .idle, time.isValidNumeric else { return false }
        let target = clampToDuration(time)
        prepareSeek(to: target)
        return await decodeSeek(at: target, generation: pipelineGeneration, startedAt: CFAbsoluteTimeGetCurrent())
    }

    public func stepFrames(_ count: Int) {
        guard status == .ready, count != 0 else { return }
        pause()
        let delta = CMTimeMultiply(nominalFrameDuration, multiplier: Int32(count))
        seek(to: CMTimeAdd(currentTime, delta), exact: true)
    }

    public func selectAudioStream(index: Int?) {
        guard selectedAudioStreamIndex != index else { return }
        selectedAudioStreamIndex = index
        guard mediaInfo != nil else { return }
        seek(to: currentTime)
    }

    public func selectSubtitleTrack(_ option: SubtitleTrackOption) {
        let previousWasBitmap = selectedSubtitleOption.isBitmap
        selectedSubtitleOption = option
        subtitleLoadTask?.cancel()
        subtitleLoadTask = nil
        loadedSubtitleCues = []
        activeSubtitleText = nil
        onSubtitleChanged?(nil)

        guard option.id != SubtitleTrackOption.offID, let info = mediaInfo else {
            // Only restart video pipeline when turning off an active bitmap overlay.
            if previousWasBitmap && mediaInfo != nil {
                seek(to: currentTime, exact: true)
            }
            return
        }

        if option.isBitmap {
            seek(to: currentTime, exact: true)
            return
        }

        if previousWasBitmap {
            seek(to: currentTime, exact: true)
        }

        subtitleLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let cues: [SubtitleCue]
                if option.isExternal, let extURL = self.externalSubtitleURLForLoad {
                    cues = try await SubtitleParser.loadCues(fromExternalURL: extURL, runner: self.runner, ffmpegURL: self.ffmpegURLProvider())
                } else if let idx = option.streamIndex {
                    cues = try await SubtitleParser.extractEmbeddedWebVTTCues(
                        from: info.url,
                        streamIndex: idx,
                        runner: self.runner,
                        ffmpegURL: self.ffmpegURLProvider()
                    )
                } else {
                    cues = []
                }
                guard !Task.isCancelled else { return }
                self.loadedSubtitleCues = cues
                self.updateActiveSubtitle(at: self.currentTime)
                self.onSubtitleChanged?(self.activeSubtitleText)
            } catch {
                guard !Task.isCancelled else { return }
                self.loadedSubtitleCues = []
                self.activeSubtitleText = nil
                self.onSubtitleChanged?(nil)
                self.onDecodeWarning?("Could not load subtitles: \(error.localizedDescription)")
            }
        }
    }

    public var externalSubtitleURLForLoad: URL?

    public func shutdown() {
        pipelineGeneration += 1
        subtitleLoadTask?.cancel()
        subtitleLoadTask = nil
        shutdownPipelinesOnly()
        if let token = timeObserverToken {
            synchronizer.removeTimeObserver(token)
            timeObserverToken = nil
        }
        isPlaying = false
        status = .idle
        mediaInfo = nil
        selectedSubtitleOption = .off
        loadedSubtitleCues = []
        activeSubtitleText = nil
        onSubtitleChanged?(nil)
    }

    // MARK: - Pipeline Orchestration

    private func shutdownPipelinesOnly(keepDisplayedImage: Bool = false) {
        pendingSeekTask?.cancel()
        pendingSeekTask = nil
        pendingSeekTarget = nil
        pendingSeekStartedAt = nil
        processTracker.terminateAll()
        synchronizer.rate = 0
        isAwaitingFirstFrame = false
        audioReadyGeneration = nil
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: !keepDisplayedImage)
        audioRenderer?.flush()
        lastReportedVideoPTS = nil
        lastReportedAudioPTS = nil
        diagnostics.activeChildPIDs = []
    }

    private func failPlayback(_ message: String) {
        pipelineGeneration += 1
        shutdownPipelinesOnly(keepDisplayedImage: true)
        isPlaying = false
        diagnostics.lastDecodeError = message
        status = .failed(message)
    }

    private func startDecodePipelines(
        at startTime: CMTime,
        generation: Int
    ) async -> Bool {
        guard generation == pipelineGeneration, let info = mediaInfo else { return false }
        guard let ffmpeg = ffmpegURLProvider() else {
            diagnostics.lastDecodeError = "FFmpeg executable was not found."
            return false
        }

        if info.isAudioOnly {
            if audioRenderer?.status == .failed {
                audioRendererDetached = true
            }
            guard selectedAudioStreamIndex != nil else { return false }
            let ok = await startAudioPipeline(
                at: startTime,
                generation: generation,
                waitForFirstBuffer: true
            )
            diagnostics.activeChildPIDs = processTracker.activePIDs
            return ok
        }

        let shouldAttemptHW = Self.supportsVideoToolboxHardwareDecode(info.primaryVideo)

        var firstFrameSuccess = await startVideoPipeline(
            ffmpeg: ffmpeg,
            info: info,
            startTime: startTime,
            generation: generation,
            useHardwareAccel: shouldAttemptHW
        )
        if !firstFrameSuccess && shouldAttemptHW && generation == pipelineGeneration {
            firstFrameSuccess = await startVideoPipeline(
                ffmpeg: ffmpeg,
                info: info,
                startTime: startTime,
                generation: generation,
                useHardwareAccel: false
            )
            if firstFrameSuccess { diagnostics.lastDecodeError = nil }
        } else if firstFrameSuccess && shouldAttemptHW {
            diagnostics.usedHardwareDecode = true
        }

        guard firstFrameSuccess, generation == pipelineGeneration else { return false }
        if audioRenderer?.status == .failed {
            audioRendererDetached = true
        }
        if selectedAudioStreamIndex != nil && generation == pipelineGeneration {
            _ = await startAudioPipeline(at: startTime, generation: generation, waitForFirstBuffer: false)
        }

        diagnostics.activeChildPIDs = processTracker.activePIDs
        return firstFrameSuccess
    }

    private func startVideoPipeline(
        ffmpeg: URL,
        info: MediaInfo,
        startTime: CMTime,
        generation: Int,
        useHardwareAccel: Bool
    ) async -> Bool {
        let w = previewWidth
        let h = previewHeight
        let fps = previewFPS
        let frameRate = previewFrameRate
        let frameDur = nominalFrameDuration
        let frameStep = Rational(numerator: frameRate.denominator, denominator: max(1, frameRate.numerator))
        let frameByteCount = w * h * 3 / 2

        let args = Self.videoDecodeArguments(
            url: info.url,
            startTime: startTime,
            width: w,
            height: h,
            fps: fps,
            bitmapSubtitleStreamIndex: selectedSubtitleOption.isBitmap ? selectedSubtitleOption.streamIndex : nil,
            useHardwareAccel: useHardwareAccel,
            frameRate: frameRate
        )

        var pixelBufferPool: CVPixelBufferPool?
        let ioPoolAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: w,
            kCVPixelBufferHeightKey: h,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, ioPoolAttrs as CFDictionary, &pixelBufferPool)
        if let testPool = pixelBufferPool {
            var testBuffer: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, testPool, &testBuffer) != kCVReturnSuccess || testBuffer == nil {
                // Headless/sandbox environments may disallow IOSurface allocation; use CPU-backed pool.
                var fallbackPool: CVPixelBufferPool?
                let fallbackAttrs: [CFString: Any] = [
                    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    kCVPixelBufferWidthKey: w,
                    kCVPixelBufferHeightKey: h
                ]
                CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, fallbackAttrs as CFDictionary, &fallbackPool)
                pixelBufferPool = fallbackPool
            }
        }

        let process: ChildProcess
        do {
            process = try ChildProcess(executableURL: ffmpeg, arguments: args)
        } catch {
            diagnostics.lastDecodeError = error.localizedDescription
            return false
        }

        let timeout = decodeTimeout
        let token = processTracker.register(process: process, isAudio: false, startupTimeout: timeout)
        let sync = synchronizer
        let sendablePool = SendablePixelBufferPool(pixelBufferPool)

        return await withCheckedContinuation { continuation in
            let resumed = LockedFlag()
            func finishWait(_ ok: Bool) {
                if resumed.claim() {
                    continuation.resume(returning: ok)
                }
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var buffer = Data()
                buffer.reserveCapacity(frameByteCount * 2)
                var frameIndex: Int64 = 0

                while !token.shouldStop {
                    // Backpressure: don't decode more than 1.5s ahead of playback clock
                    if frameIndex > 0 {
                        while !token.shouldStop {
                            let syncSec = sync.currentTime().seconds
                            let nextFrameSec = startTime.seconds + Double(frameIndex) * frameDur.seconds
                            let leadLimit = (sync.rate > 0) ? 1.5 : 0.45
                            if !syncSec.isFinite || nextFrameSec - syncSec <= leadLimit {
                                break
                            }
                            Thread.sleep(forTimeInterval: 0.015)
                        }
                    }
                    if token.shouldStop { break }

                    let chunk: Data
                    do {
                        guard let data = try process.read(
                            from: process.stdout, maxBytes: 65_536, inactivityTimeout: timeout,
                            shouldStop: { token.shouldStop }
                        ) else { break }
                        chunk = data
                    } catch {
                        token.fail(error.localizedDescription)
                        break
                    }
                    buffer.append(chunk)

                    while buffer.count >= frameByteCount && !token.shouldStop {
                        let frameData = buffer.prefix(frameByteCount)
                        buffer.removeFirst(frameByteCount)

                        let pts = CMTimeAdd(startTime, frameStep.cmTime(forTicks: frameIndex))
                        if let sampleBuffer = Self.makeNV12SampleBuffer(
                            data: frameData,
                            width: w,
                            height: h,
                            pts: pts,
                            duration: frameDur,
                            pool: sendablePool.pool
                        ) {
                            let isFirst = (frameIndex == 0)
                            if isFirst { token.markReady() }
                            let ptsSec = pts.seconds
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.pipelineGeneration == generation else {
                                    finishWait(false)
                                    return
                                }
                                self.displayLayer.sampleBufferRenderer.enqueue(sampleBuffer)
                                self.diagnostics.framesDecoded += 1
                                self.lastReportedVideoPTS = ptsSec
                                self.updateAVSyncDelta()
                                if isFirst {
                                    self.isAwaitingFirstFrame = false
                                    if self.isPlaying {
                                        self.synchronizer.setRate(self.playbackRate, time: startTime)
                                    }
                                    finishWait(true)
                                }
                            }
                            frameIndex += 1
                        }
                    }
                }

                let error = token.finish()
                self?.processTracker.unregister(id: token.id)
                let decodedFrame = frameIndex > 0
                DispatchQueue.main.async { [weak self] in
                    if let self, self.pipelineGeneration == generation {
                        self.diagnostics.activeChildPIDs = self.processTracker.activePIDs
                        if let error {
                            let message = "Video decode: \(error)"
                            self.diagnostics.lastDecodeError = message
                            if decodedFrame {
                                self.failPlayback(message)
                            }
                        }
                    }
                    finishWait(decodedFrame && !token.isCancelled)
                }
            }
        }
    }

    @discardableResult
    private func startAudioPipeline(
        at startTime: CMTime,
        generation: Int,
        waitForFirstBuffer: Bool = false
    ) async -> Bool {
        guard generation == pipelineGeneration, let info = mediaInfo,
              let audioIdx = selectedAudioStreamIndex,
              let ffmpeg = ffmpegURLProvider() else {
            return false
        }
        if !waitForFirstBuffer, processTracker.hasRunningAudio { return true }

        let sampleRate = 48_000
        let channels = 2
        let framesPerChunk = 2048
        let chunkByteCount = framesPerChunk * channels * MemoryLayout<Float>.size

        let args = Self.audioDecodeArguments(
            url: info.url,
            startTime: startTime,
            audioStreamIndex: audioIdx,
            sampleRate: sampleRate,
            channels: channels
        )

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels * MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(channels * MemoryLayout<Float>.size),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: UInt32(MemoryLayout<Float>.size * 8),
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        guard let audioFormatDesc = formatDesc else {
            diagnostics.lastDecodeError = "Could not create the audio preview format."
            return false
        }

        let isAudioOnly = info.isAudioOnly
        let process: ChildProcess
        do {
            process = try ChildProcess(executableURL: ffmpeg, arguments: args)
        } catch {
            let message = "Audio decode: \(error.localizedDescription)"
            diagnostics.lastDecodeError = message
            if !isAudioOnly { onDecodeWarning?(message) }
            return false
        }

        let timeout = decodeTimeout
        let token = processTracker.register(process: process, isAudio: true, startupTimeout: timeout)
        let sync = synchronizer
        return await withCheckedContinuation { continuation in
            let resumed = LockedFlag()
            func finishWait(_ ok: Bool) {
                if resumed.claim() {
                    continuation.resume(returning: ok)
                }
            }
            if !waitForFirstBuffer {
                finishWait(true)
            }

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var buffer = Data()
                buffer.reserveCapacity(chunkByteCount * 2)
                var totalSamples: Int64 = 0

                func enqueuePCM(_ pcmData: Data, frameCount: Int) {
                    let isFirst = totalSamples == 0
                    let pts = CMTimeAdd(startTime, CMTime(value: totalSamples, timescale: Int32(sampleRate)))
                    guard let sampleBuffer = Self.makePCMSampleBuffer(
                        data: pcmData,
                        sampleCount: frameCount,
                        pts: pts,
                        formatDescription: audioFormatDesc
                    ) else { return }
                    if isFirst { token.markReady() }
                    totalSamples += Int64(frameCount)
                    let ptsSec = pts.seconds
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.pipelineGeneration == generation else {
                            finishWait(false)
                            return
                        }
                        if let renderer = self.audioRenderer, !self.audioRendererDetached {
                            if renderer.status == .failed {
                                self.audioRendererDetached = true
                            } else {
                                renderer.enqueue(sampleBuffer)
                            }
                        }
                        self.lastReportedAudioPTS = ptsSec
                        self.updateAVSyncDelta()
                        if isAudioOnly && isFirst {
                            self.audioReadyGeneration = generation
                            self.isAwaitingFirstFrame = false
                            if self.isPlaying {
                                self.synchronizer.setRate(self.playbackRate, time: startTime)
                            }
                            finishWait(true)
                        }
                    }
                }

                while !token.shouldStop {
                    while !token.shouldStop {
                        let syncSec = sync.currentTime().seconds
                        let nextAudioSec = startTime.seconds + Double(totalSamples) / Double(sampleRate)
                        let leadLimit = (sync.rate > 0) ? 1.5 : 0.45
                        if !syncSec.isFinite || nextAudioSec - syncSec <= leadLimit || totalSamples == 0 {
                            break
                        }
                        Thread.sleep(forTimeInterval: 0.015)
                    }
                    if token.shouldStop { break }

                    let chunk: Data
                    do {
                        guard let data = try process.read(
                            from: process.stdout, maxBytes: 32_768, inactivityTimeout: timeout,
                            shouldStop: { token.shouldStop }
                        ) else { break }
                        chunk = data
                    } catch {
                        token.fail(error.localizedDescription)
                        break
                    }
                    buffer.append(chunk)

                    while buffer.count >= chunkByteCount && !token.shouldStop {
                        let pcmData = buffer.prefix(chunkByteCount)
                        buffer.removeFirst(chunkByteCount)

                        enqueuePCM(Data(pcmData), frameCount: framesPerChunk)
                    }
                }
                if !token.shouldStop {
                    let bytesPerFrame = channels * MemoryLayout<Float>.size
                    let frames = buffer.count / bytesPerFrame
                    if frames > 0 {
                        enqueuePCM(Data(buffer.prefix(frames * bytesPerFrame)), frameCount: frames)
                    }
                }

                let error = token.finish()
                self?.processTracker.unregister(id: token.id)
                let decodedAudio = totalSamples > 0
                DispatchQueue.main.async { [weak self] in
                    if let self, self.pipelineGeneration == generation {
                        self.diagnostics.activeChildPIDs = self.processTracker.activePIDs
                        if let error {
                            let message = "Audio decode: \(error)"
                            self.diagnostics.lastDecodeError = message
                            if isAudioOnly {
                                if decodedAudio || !waitForFirstBuffer {
                                    self.failPlayback(message)
                                }
                            } else {
                                self.onDecodeWarning?(message)
                            }
                        }
                    }
                    finishWait(decodedAudio && !token.isCancelled)
                }
            }
        }
    }

    private func updateAVSyncDelta() {
        if let v = lastReportedVideoPTS, let a = lastReportedAudioPTS {
            diagnostics.lastAVSyncDeltaMs = abs(v - a) * 1000.0
        }
    }

    private func installTimeObserver() {
        let interval = CMTime(value: 1, timescale: 60)
        timeObserverToken = synchronizer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.status == .ready, time.isValidNumeric else { return }
                let clamped = self.clampToDuration(time)
                self.currentTime = clamped
                self.updateActiveSubtitle(at: clamped)
                self.onTimeUpdate?(clamped)

                if self.isPlaying,
                   self.duration.isValidNumeric,
                   self.duration > .zero,
                   CMTimeCompare(clamped, CMTimeSubtract(self.duration, CMTime(value: 20, timescale: 1000))) >= 0 {
                    self.pause()
                    self.onReachedEnd?()
                }
            }
        }
    }

    private func updateActiveSubtitle(at time: CMTime) {
        guard selectedSubtitleOption.id != SubtitleTrackOption.offID, !selectedSubtitleOption.isBitmap else {
            if activeSubtitleText != nil {
                activeSubtitleText = nil
                onSubtitleChanged?(nil)
            }
            return
        }
        let cueText = SubtitleParser.activeCue(at: time, in: loadedSubtitleCues)?.text
        if activeSubtitleText != cueText {
            activeSubtitleText = cueText
            onSubtitleChanged?(cueText)
        }
    }

    private func clampToDuration(_ time: CMTime) -> CMTime {
        if time < .zero { return .zero }
        if duration.isValidNumeric, duration > .zero, time > duration {
            return duration
        }
        return time
    }

    // MARK: - Static Helpers

    public static func previewDimensions(sourceWidth: Int, sourceHeight: Int) -> (width: Int, height: Int) {
        let safeW = max(16, sourceWidth)
        let safeH = max(16, sourceHeight)
        let scale = min(1.0, min(1280.0 / Double(safeW), 720.0 / Double(safeH)))
        let w = max(2, (Int((Double(safeW) * scale).rounded()) / 2) * 2)
        let h = max(2, (Int((Double(safeH) * scale).rounded()) / 2) * 2)
        return (w, h)
    }

    public static func supportsVideoToolboxHardwareDecode(_ video: VideoStreamInfo?) -> Bool {
        guard let codec = video?.codecName.lowercased() else { return false }
        return ["h264", "hevc", "h265", "prores"].contains(codec)
    }

    public static func resolvedPreviewFrameRate(for video: VideoStreamInfo?) -> Rational {
        if let avg = video?.avgFrameRate, avg.isValid, avg.doubleValue >= 1.0, avg.doubleValue <= 60.0 {
            return avg
        }
        if let r = video?.rFrameRate, r.isValid, r.doubleValue >= 1.0, r.doubleValue <= 60.0 {
            return r
        }
        let rawFPS = video?.nominalFPS ?? 30.0
        if !rawFPS.isFinite || rawFPS <= 0 {
            return Rational(numerator: 30, denominator: 1)
        }
        let clamped = min(60.0, max(1.0, rawFPS))
        let rounded = clamped.rounded()
        if abs(clamped - rounded) < 0.001 {
            return Rational(numerator: Int64(rounded), denominator: 1)
        }
        return Rational(numerator: Int64((clamped * 1000.0).rounded()), denominator: 1000)
    }

    public static func videoDecodeArguments(
        url: URL,
        startTime: CMTime,
        width: Int,
        height: Int,
        fps: Double,
        bitmapSubtitleStreamIndex: Int?,
        useHardwareAccel: Bool,
        frameRate: Rational? = nil
    ) -> [String] {
        var args = ["-nostdin", "-hide_banner", "-v", "error"]
        if useHardwareAccel {
            args += ["-hwaccel", "videotoolbox"]
        }
        if startTime.isValidNumeric && startTime > .zero {
            args += ["-ss", TimeFormatting.formatFFmpegSeconds(startTime)]
        }
        args += ["-i", url.path]

        let fpsStr: String
        if let frameRate, frameRate.isValid, frameRate.numerator > 0 {
            fpsStr = frameRate.denominator == 1
                ? "\(frameRate.numerator)"
                : "\(frameRate.numerator)/\(frameRate.denominator)"
        } else {
            fpsStr = String(format: "%.3f", fps)
        }
        if let subIdx = bitmapSubtitleStreamIndex {
            args += [
                "-filter_complex", "[0:v:0][0:\(subIdx)]overlay,fps=\(fpsStr),scale=\(width):\(height):flags=fast_bilinear"
            ]
        } else {
            args += [
                "-map", "0:v:0",
                "-vf", "fps=\(fpsStr),scale=\(width):\(height):flags=fast_bilinear"
            ]
        }

        args += [
            "-an", "-sn", "-dn",
            "-pix_fmt", "nv12",
            "-f", "rawvideo",
            "pipe:1"
        ]
        return args
    }

    public static func audioDecodeArguments(
        url: URL,
        startTime: CMTime,
        audioStreamIndex: Int,
        sampleRate: Int = 48_000,
        channels: Int = 2
    ) -> [String] {
        var args = ["-nostdin", "-hide_banner", "-v", "error"]
        if startTime.isValidNumeric && startTime > .zero {
            args += ["-ss", TimeFormatting.formatFFmpegSeconds(startTime)]
        }
        args += [
            "-i", url.path,
            "-map", "0:\(audioStreamIndex)",
            "-vn", "-sn", "-dn",
            "-ac", "\(channels)",
            "-ar", "\(sampleRate)",
            "-f", "f32le",
            "pipe:1"
        ]
        return args
    }

    private nonisolated static func makeNV12SampleBuffer(
        data: Data,
        width: Int,
        height: Int,
        pts: CMTime,
        duration: CMTime,
        pool: CVPixelBufferPool?
    ) -> CMSampleBuffer? {
        var pixelBuffer: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
        }
        if pixelBuffer == nil {
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                nil,
                &pixelBuffer
            )
        }
        guard let pb = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        let yBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let uvBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        guard let yDest = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
              let uvDest = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else {
            return nil
        }

        let ySize = width * height
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            if yBytesPerRow == width {
                memcpy(yDest, base, ySize)
            } else {
                for row in 0..<height {
                    memcpy(yDest.advanced(by: row * yBytesPerRow), base.advanced(by: row * width), width)
                }
            }
            let uvSrc = base.advanced(by: ySize)
            let uvHeight = height / 2
            if uvBytesPerRow == width {
                memcpy(uvDest, uvSrc, uvHeight * width)
            } else {
                for row in 0..<uvHeight {
                    memcpy(uvDest.advanced(by: row * uvBytesPerRow), uvSrc.advanced(by: row * width), width)
                }
            }
        }

        var formatDesc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescriptionOut: &formatDesc
        ) == noErr, let formatDesc else {
            return nil
        }

        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: formatDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr else {
            return nil
        }
        return sampleBuffer
    }

    private nonisolated static func makePCMSampleBuffer(
        data: Data,
        sampleCount: Int,
        pts: CMTime,
        formatDescription: CMAudioFormatDescription
    ) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        let byteCount = data.count
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        ) == noErr, let blockBuffer else {
            return nil
        }

        let status = data.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard status == noErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var size = byteCount / sampleCount
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: sampleCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sampleBuffer
        ) == noErr else {
            return nil
        }
        return sampleBuffer
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

private final class ContinuousProcessToken: @unchecked Sendable {
    let id = UUID()
    let process: ChildProcess
    let isAudio: Bool

    private let lock = NSLock()
    private let stderrDone = DispatchGroup()
    private var stderrTail = Data()
    private var cancelled = false
    private var failure: String?
    private var receivedBuffer = false

    init(process: ChildProcess, isAudio: Bool, startupTimeout: TimeInterval) {
        self.process = process
        self.isAudio = isAudio
        stderrDone.enter()
        DispatchQueue.global(qos: .utility).async { [self] in
            defer {
                try? process.stderr.close()
                stderrDone.leave()
            }
            do {
                while let data = try process.read(
                    from: process.stderr, maxBytes: 16_384, shouldStop: { self.shouldStop }
                ) {
                    lock.withLock {
                        stderrTail.append(data)
                        let limit = 64 * 1024
                        if stderrTail.count > limit { stderrTail.removeFirst(stderrTail.count - limit) }
                    }
                }
            } catch {
                fail(error.localizedDescription)
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + startupTimeout) { [weak self] in
            guard let self else { return }
            let expired = self.lock.withLock {
                guard !self.receivedBuffer, !self.cancelled, self.failure == nil else { return false }
                self.failure = "No decoded media received within \(Int(startupTimeout.rounded(.up))) seconds."
                return true
            }
            if expired { self.process.terminate(gracePeriod: 0.8) }
        }
    }

    var isCancelled: Bool { lock.withLock { cancelled } }
    var shouldStop: Bool { lock.withLock { cancelled || failure != nil } }

    func markReady() {
        lock.withLock { receivedBuffer = true }
    }

    func fail(_ message: String) {
        let shouldTerminate = lock.withLock {
            guard !cancelled, failure == nil else { return false }
            failure = message
            return true
        }
        if shouldTerminate { process.terminate(gracePeriod: 0.8) }
    }

    func cancel() {
        let shouldTerminate = lock.withLock {
            guard !cancelled else { return false }
            cancelled = true
            return true
        }
        if shouldTerminate { process.terminate(gracePeriod: 0.8) }
    }

    /// Wait for both exit and stderr before interpreting EOF as successful decoding.
    func finish() -> String? {
        try? process.stdout.close()
        let exitCode: Int32
        if let code = process.waitForExit(timeout: 3) {
            exitCode = code
        } else {
            fail("The decoder closed its output but did not exit.")
            process.terminate(gracePeriod: 0.8)
            exitCode = process.waitUntilExit()
        }
        stderrDone.wait()
        return lock.withLock {
            guard !cancelled else { return nil }
            let text = String(decoding: stderrTail, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let failure {
                let lastLine = text.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
                return lastLine.isEmpty ? failure : failure + " " + lastLine
            }
            if exitCode != 0 {
                return ProcessError.nonZeroExit(code: exitCode, stderr: text).localizedDescription
            }
            if !receivedBuffer, !text.isEmpty { return text }
            return nil
        }
    }
}

private final class ContinuousProcessTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [UUID: ContinuousProcessToken] = [:]

    deinit {
        terminateAll()
    }

    func register(process: ChildProcess, isAudio: Bool, startupTimeout: TimeInterval) -> ContinuousProcessToken {
        let token = ContinuousProcessToken(process: process, isAudio: isAudio, startupTimeout: startupTimeout)
        lock.lock()
        tokens[token.id] = token
        lock.unlock()
        return token
    }

    func unregister(id: UUID) {
        lock.lock()
        tokens.removeValue(forKey: id)
        lock.unlock()
    }

    func terminateAll() {
        lock.lock()
        let current = Array(tokens.values)
        tokens.removeAll()
        lock.unlock()
        for t in current {
            t.cancel()
        }
    }

    var hasRunningPipelines: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !tokens.isEmpty
    }

    var hasRunningAudio: Bool {
        lock.lock()
        defer { lock.unlock() }
        return tokens.values.contains(where: \.isAudio)
    }

    var activePIDs: [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return tokens.values.compactMap { $0.process.isRunning ? $0.process.pid : nil }
    }
}
