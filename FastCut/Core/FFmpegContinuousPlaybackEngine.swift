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

    public private(set) var status: PlaybackStatus = .idle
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

    private final class SendablePixelBufferPool: @unchecked Sendable {
        let pool: CVPixelBufferPool?
        init(_ pool: CVPixelBufferPool?) { self.pool = pool }
    }

    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let audioRenderer: AVSampleBufferAudioRenderer?
    private let ffmpegURLProvider: @Sendable () -> URL?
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

    public init(ffmpegURLProvider: @escaping @Sendable () -> URL? = { ToolLocator.locate("ffmpeg") }) {
        self.ffmpegURLProvider = ffmpegURLProvider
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
        let gen = pipelineGeneration
        let loadStart = CFAbsoluteTimeGetCurrent()

        guard ffmpegURLProvider() != nil else {
            status = .failed("FFmpeg executable was not found.")
            return false
        }
        if timeObserverToken == nil {
            installTimeObserver()
        }

        self.mediaInfo = mediaInfo
        self.selectedAudioStreamIndex = audioStreamIndex ?? mediaInfo.primaryAudio?.index
        self.duration = mediaInfo.duration.isValidNumeric ? mediaInfo.duration : .zero
        self.isPlaying = false
        self.status = .loading
        self.diagnostics = PlaybackDiagnostics(backend: .ffmpegContinuous)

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
        self.isAwaitingFirstFrame = true
        synchronizer.setRate(0.0, time: clampedStart)

        // A restored playhead at the end of an audio file needs no decoded buffer until Play rewinds it.
        let gotFirstFrame: Bool
        if mediaInfo.isAudioOnly && duration > .zero && clampedStart >= duration {
            isAwaitingFirstFrame = false
            gotFirstFrame = true
        } else {
            gotFirstFrame = await startDecodePipelines(at: clampedStart, generation: gen, waitForFirstFrame: true)
        }
        guard gen == pipelineGeneration else { return false }

        if gotFirstFrame {
            diagnostics.lastLoadLatencyMs = (CFAbsoluteTimeGetCurrent() - loadStart) * 1000.0
            status = .ready
            return true
        } else {
            status = .failed(mediaInfo.isAudioOnly
                ? "FFmpeg continuous playback failed to decode audio stream."
                : "FFmpeg continuous playback failed to decode video frames.")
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
        let activeGen = pipelineGeneration
        let startAt = currentTime
        if mediaInfo?.isAudioOnly == true {
            if audioReadyGeneration == activeGen {
                synchronizer.setRate(playbackRate, time: startAt)
            } else if !isAwaitingFirstFrame {
                isAwaitingFirstFrame = true
                synchronizer.setRate(0, time: startAt)
                Task { @MainActor [weak self] in
                    _ = await self?.startDecodePipelines(at: startAt, generation: activeGen, waitForFirstFrame: false)
                }
            }
            return
        }
        if !processTracker.hasRunningPipelines {
            isAwaitingFirstFrame = true
            synchronizer.setRate(0.0, time: startAt)
            Task { @MainActor [weak self] in
                _ = await self?.startDecodePipelines(at: startAt, generation: activeGen, waitForFirstFrame: false)
            }
        } else {
            if !isAwaitingFirstFrame {
                synchronizer.setRate(playbackRate, time: startAt)
            }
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
        if isPlaying {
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
        guard status == .ready || status == .loading else { return }
        let target = clampToDuration(time)
        let seekStart = CFAbsoluteTimeGetCurrent()
        let wasPlaying = isPlaying

        pipelineGeneration += 1
        let gen = pipelineGeneration
        shutdownPipelinesOnly()

        currentTime = target
        updateActiveSubtitle(at: target)
        onTimeUpdate?(target)
        isAwaitingFirstFrame = true
        synchronizer.setRate(0.0, time: target)
        isPlaying = wasPlaying

        Task { @MainActor [weak self] in
            guard let self else { return }
            let ok = await self.startDecodePipelines(at: target, generation: gen, waitForFirstFrame: true)
            guard self.pipelineGeneration == gen else { return }
            if ok {
                self.diagnostics.lastSeekLatencyMs = (CFAbsoluteTimeGetCurrent() - seekStart) * 1000.0
            }
        }
    }

    public func seekAndWait(to time: CMTime) async -> Bool {
        guard status == .ready || status == .loading else { return false }
        let target = clampToDuration(time)
        let seekStart = CFAbsoluteTimeGetCurrent()
        let wasPlaying = isPlaying

        pipelineGeneration += 1
        let gen = pipelineGeneration
        shutdownPipelinesOnly()

        currentTime = target
        updateActiveSubtitle(at: target)
        onTimeUpdate?(target)
        isAwaitingFirstFrame = true
        synchronizer.setRate(0.0, time: target)
        isPlaying = wasPlaying

        let ok = await startDecodePipelines(at: target, generation: gen, waitForFirstFrame: true)
        guard pipelineGeneration == gen else { return false }
        if ok {
            diagnostics.lastSeekLatencyMs = (CFAbsoluteTimeGetCurrent() - seekStart) * 1000.0
        }
        return ok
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
        let target = currentTime
        pipelineGeneration += 1
        let gen = pipelineGeneration
        shutdownPipelinesOnly()
        isAwaitingFirstFrame = true
        synchronizer.setRate(0.0, time: target)
        Task { @MainActor [weak self] in
            _ = await self?.startDecodePipelines(at: target, generation: gen, waitForFirstFrame: false)
        }
    }

    public func selectSubtitleTrack(_ option: SubtitleTrackOption) {
        let previousWasBitmap = selectedSubtitleOption.isBitmap
        selectedSubtitleOption = option
        subtitleLoadTask?.cancel()
        loadedSubtitleCues = []
        activeSubtitleText = nil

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

        let targetTime = currentTime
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
                self.updateActiveSubtitle(at: targetTime)
                self.onSubtitleChanged?(self.activeSubtitleText)
            } catch {
                guard !Task.isCancelled else { return }
                self.loadedSubtitleCues = []
                self.activeSubtitleText = nil
            }
        }
    }

    public var externalSubtitleURLForLoad: URL?

    public func shutdown() {
        pipelineGeneration += 1
        subtitleLoadTask?.cancel()
        shutdownPipelinesOnly()
        if let token = timeObserverToken {
            synchronizer.removeTimeObserver(token)
            timeObserverToken = nil
        }
        isPlaying = false
        status = .idle
        mediaInfo = nil
        loadedSubtitleCues = []
        activeSubtitleText = nil
    }

    // MARK: - Pipeline Orchestration

    private func shutdownPipelinesOnly() {
        processTracker.terminateAll()
        synchronizer.rate = 0
        isAwaitingFirstFrame = false
        audioReadyGeneration = nil
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true)
        audioRenderer?.flush()
        lastReportedVideoPTS = nil
        lastReportedAudioPTS = nil
        diagnostics.activeChildPIDs = []
    }

    private func startDecodePipelines(
        at startTime: CMTime,
        generation: Int,
        waitForFirstFrame: Bool
    ) async -> Bool {
        guard generation == pipelineGeneration, let info = mediaInfo, let ffmpeg = ffmpegURLProvider() else { return false }

        if info.isAudioOnly {
            if audioRenderer?.status == .failed {
                audioRendererDetached = true
            }
            guard selectedAudioStreamIndex != nil else { return false }
            let ok = await startAudioPipeline(
                at: startTime,
                generation: generation,
                waitForFirstBuffer: waitForFirstFrame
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
            useHardwareAccel: shouldAttemptHW,
            waitForFirstFrame: waitForFirstFrame
        )
        if !firstFrameSuccess && shouldAttemptHW && generation == pipelineGeneration {
            firstFrameSuccess = await startVideoPipeline(
                ffmpeg: ffmpeg,
                info: info,
                startTime: startTime,
                generation: generation,
                useHardwareAccel: false,
                waitForFirstFrame: waitForFirstFrame
            )
        } else if firstFrameSuccess && shouldAttemptHW {
            diagnostics.usedHardwareDecode = true
        }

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
        useHardwareAccel: Bool,
        waitForFirstFrame: Bool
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

        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = args
        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return false
        }

        let token = processTracker.register(process: process, isAudio: false)
        let handle = stdoutPipe.fileHandleForReading
        let sync = synchronizer
        let sendablePool = SendablePixelBufferPool(pixelBufferPool)

        return await withCheckedContinuation { continuation in
            let resumed = LockedFlag()
            func finishWait(_ ok: Bool) {
                if resumed.claim() {
                    continuation.resume(returning: ok)
                }
            }
            if !waitForFirstFrame {
                finishWait(true)
            }

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var buffer = Data()
                buffer.reserveCapacity(frameByteCount * 2)
                var frameIndex: Int64 = 0

                while !token.isCancelled {
                    // Backpressure: don't decode more than 1.5s ahead of playback clock
                    if frameIndex > 0 {
                        while !token.isCancelled {
                            let syncSec = sync.currentTime().seconds
                            let nextFrameSec = startTime.seconds + Double(frameIndex) * frameDur.seconds
                            let leadLimit = (sync.rate > 0) ? 1.5 : 0.45
                            if !syncSec.isFinite || nextFrameSec - syncSec <= leadLimit {
                                break
                            }
                            Thread.sleep(forTimeInterval: 0.015)
                        }
                    }
                    if token.isCancelled { break }

                    let chunk = (try? handle.read(upToCount: 65_536)) ?? Data()
                    if chunk.isEmpty {
                        break
                    }
                    buffer.append(chunk)

                    while buffer.count >= frameByteCount && !token.isCancelled {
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
                            let currentFrameCount = Int(frameIndex + 1)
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
                                _ = currentFrameCount
                            }
                            frameIndex += 1
                        }
                    }
                }

                try? handle.close()
                process.terminate()
                self?.processTracker.unregister(id: token.id)
                DispatchQueue.main.async { [weak self] in
                    if let self, self.pipelineGeneration == generation, frameIndex == 0 {
                        self.isAwaitingFirstFrame = false
                    }
                    self?.diagnostics.activeChildPIDs = self?.processTracker.activePIDs ?? []
                    finishWait(frameIndex > 0)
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

        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = args
        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return false
        }

        let token = processTracker.register(process: process, isAudio: true)
        let handle = stdoutPipe.fileHandleForReading
        let sync = synchronizer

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
            process.terminate()
            processTracker.unregister(id: token.id)
            return false
        }

        let isAudioOnly = info.isAudioOnly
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

                while !token.isCancelled {
                    while !token.isCancelled {
                        let syncSec = sync.currentTime().seconds
                        let nextAudioSec = startTime.seconds + Double(totalSamples) / Double(sampleRate)
                        let leadLimit = (sync.rate > 0) ? 1.5 : 0.45
                        if !syncSec.isFinite || nextAudioSec - syncSec <= leadLimit || totalSamples == 0 {
                            break
                        }
                        Thread.sleep(forTimeInterval: 0.015)
                    }
                    if token.isCancelled { break }

                    let chunk = (try? handle.read(upToCount: 32_768)) ?? Data()
                    if chunk.isEmpty { break }
                    buffer.append(chunk)

                    while buffer.count >= chunkByteCount && !token.isCancelled {
                        let pcmData = buffer.prefix(chunkByteCount)
                        buffer.removeFirst(chunkByteCount)

                        enqueuePCM(Data(pcmData), frameCount: framesPerChunk)
                    }
                }
                if !token.isCancelled {
                    let bytesPerFrame = channels * MemoryLayout<Float>.size
                    let frames = buffer.count / bytesPerFrame
                    if frames > 0 {
                        enqueuePCM(Data(buffer.prefix(frames * bytesPerFrame)), frameCount: frames)
                    }
                }

                try? handle.close()
                process.terminate()
                self?.processTracker.unregister(id: token.id)
                DispatchQueue.main.async { [weak self] in
                    if let self, self.pipelineGeneration == generation, isAudioOnly, totalSamples == 0 {
                        self.isAwaitingFirstFrame = false
                    }
                    self?.diagnostics.activeChildPIDs = self?.processTracker.activePIDs ?? []
                    finishWait(totalSamples > 0)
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
    let process: Process
    let isAudio: Bool
    private let lock = NSLock()
    private var cancelled = false

    init(process: Process, isAudio: Bool) {
        self.process = process
        self.isAudio = isAudio
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        let already = cancelled
        cancelled = true
        lock.unlock()
        guard !already else { return }
        if process.isRunning {
            let pid = process.processIdentifier
            let proc = process
            proc.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.8) {
                if proc.isRunning && pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }
    }
}

private final class ContinuousProcessTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [UUID: ContinuousProcessToken] = [:]

    deinit {
        terminateAll()
    }

    func register(process: Process, isAudio: Bool) -> ContinuousProcessToken {
        let token = ContinuousProcessToken(process: process, isAudio: isAudio)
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
        return tokens.values.compactMap { $0.process.isRunning ? $0.process.processIdentifier : nil }
    }
}
