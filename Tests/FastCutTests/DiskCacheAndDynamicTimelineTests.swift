import CoreGraphics
import CoreMedia
import Darwin
import Foundation
import Testing
@testable import FastCut

@Suite
final class DiskCacheAndDynamicTimelineTests {
    private let tempDir: URL
    private let cacheDir: URL

    init() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FastCutCacheTimeline-\(UUID().uuidString)", isDirectory: true)
        cacheDir = tempDir.appendingPathComponent("Cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func t(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 1000)
    }

    private func currentResidentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }

    private func pixel(_ image: CGImage) throws -> [UInt8] {
        let context = try #require(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let data = try #require(context.data)
        return Array(UnsafeRawBufferPointer(start: data, count: 4))
    }

    @Test
    func storyboardThumbnailsKeepDistinctTargetsAndInvalidateOnFileReplacement() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let source = tempDir.appendingPathComponent("alternating.mp4")
        let runner = ProcessRunner()
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-y",
            "-f", "lavfi", "-i", "color=c=red:size=64x64:rate=240:duration=2",
            "-vf", "drawbox=x=0:y=0:w=iw:h=ih:color=blue:t=fill:enable='mod(n,2)'",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", source.path
        ])
        let cache = MediaDiskCache(directory: cacheDir)
        let generator = ThumbnailGenerator(diskCache: cache)
        let targets = [
            (UUID(), CMTime(value: 240, timescale: 240)),
            (UUID(), CMTime(value: 241, timescale: 240)),
            (UUID(), CMTime(value: 240, timescale: 240)),
            (UUID(), CMTime(value: 10055, timescale: 10_000))
        ]
        let thumbnails = await generator.extractThumbnailsAtTimes(for: source, duration: t(2), targets: targets)
        try #require(thumbnails.map(\.0) == targets.map(\.0))
        let red = try pixel(thumbnails[0].1)
        let blue = try pixel(thumbnails[1].1)
        #expect(Int(red[0]) > Int(red[2]) + 60)
        #expect(Int(blue[2]) > Int(blue[0]) + 60)
        #expect(try pixel(thumbnails[2].1) == red)

        let warmGenerator = ThumbnailGenerator(diskCache: cache)
        let warm = await warmGenerator.extractThumbnailsAtTimes(for: source, duration: t(2), targets: targets)
        try #require(warm.map(\.0) == targets.map(\.0))
        let warmBlue = try pixel(warm[1].1)
        #expect(Int(warmBlue[2]) > Int(warmBlue[0]) + 60)

        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-y",
            "-f", "lavfi", "-i", "color=c=lime:size=64x64:rate=240:duration=2",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", source.path
        ])
        let updated = await generator.extractThumbnailsAtTimes(for: source, duration: t(2), targets: [targets[0]])
        let green = try pixel(#require(updated.first?.1))
        #expect(Int(green[1]) > Int(green[0]) + 60)
        #expect(Int(green[1]) > Int(green[2]) + 60)
    }

    @Test
    func waveformCacheHandlesReplacedFileDurationAndSymlinkIdentity() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let source = tempDir.appendingPathComponent("audio.wav")
        let runner = ProcessRunner()
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-v", "error", "-y", "-f", "lavfi", "-i", "anullsrc=r=48000:cl=mono",
            "-t", "1", "-c:a", "pcm_s16le", source.path
        ])
        let alias = tempDir.appendingPathComponent("alias.wav")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)
        let original = try #require(CacheFileIdentity.compute(for: source))
        let linked = try #require(CacheFileIdentity.compute(for: alias))
        #expect(original.fileSize == linked.fileSize)
        #expect(original.headTailHash == linked.headTailHash)

        let cache = MediaDiskCache(directory: cacheDir)
        let generator = WaveformGenerator(diskCache: cache)
        let silence = try #require(await generator.generatePyramid(for: source, audioStreamIndex: 0, duration: t(1)))
        #expect(silence.levels.last?.max() == 0)
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-v", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1",
            "-c:a", "pcm_s16le", source.path
        ])
        let signal = try #require(await generator.generatePyramid(for: source, audioStreamIndex: 0, duration: t(1)))
        #expect((signal.levels.last?.max() ?? 0) > 0.05)

        let changedDuration = try #require(await generator.generatePyramid(for: source, audioStreamIndex: 0, duration: t(0.5)))
        #expect(changedDuration.durationSeconds == 0.5)
    }

    @MainActor
    @Test
    func smallViewportChangesAccumulateBeforeRefreshing() {
        let timeline = TimelineCoordinator(diskCache: nil)
        func update(_ seconds: Double) {
            timeline.updateViewport(
                visibleRange: CMTimeRange(start: t(seconds), duration: t(10)),
                viewportWidth: 1000, url: nil, duration: t(100), audioStreamIndex: nil
            )
        }
        update(0)
        update(0.004)
        #expect(timeline.visibleRange.start == .zero)
        update(0.008)
        #expect(timeline.visibleRange.start == .zero)
        update(0.012)
        #expect(timeline.visibleRange.start == t(0.012))
    }

    @Test
    func waveformPyramidProvidesMultiResolutionLODAndRejectsUnverifiedExportIndex() {
        let level0 = [Float](repeating: 0.2, count: 600)
        var level2 = [Float](repeating: 0.2, count: 9600)
        // Put a sharp spike at 50% only visible at high resolution
        level2[4800] = 0.95
        let pyramid = WaveformPyramid(durationSeconds: 120.0, levels: [level0, level2])

        let fullSlice = pyramid.slice(for: CMTimeRange(start: t(0), end: t(120)), targetBuckets: 500)
        #expect(fullSlice.peaks.count == 600)
        #expect(!fullSlice.needsHigherDetail)

        // Zoomed to 3.75s window (32x) -> picks finer level2 and preserves spike 0.95
        let zoomedSlice = pyramid.slice(for: CMTimeRange(start: t(58), end: t(61.75)), targetBuckets: 500)
        #expect(zoomedSlice.peaks.contains { $0 > 0.9 })

        // Deep zoom (1s out of 120s) -> needsHigherDetail triggers FFmpeg window slice
        let ultraZoom = pyramid.slice(for: CMTimeRange(start: t(60), end: t(61)), targetBuckets: 600)
        #expect(ultraZoom.needsHigherDetail)

        // ExportPlanner must reject an unverified KeyframeIndex for interior cuts
        let src = tempDir.appendingPathComponent("gate.mp4")
        let video = VideoStreamInfo(index: 0, codecName: "h264", width: 1280, height: 720, timeBase: Rational(numerator: 1, denominator: 1000))
        let info = MediaInfo(url: src, formatName: "mp4", duration: t(10), videoStreams: [video], audioStreams: [])
        var session = EditSession(sourceURL: src, duration: t(10))
        let didRemove = session.removeRange(CMTimeRange(start: t(2), end: t(4)))
        #expect(didRemove)

        let unverified = KeyframeIndex(
            points: [0.0, 2.0, 4.0, 6.0].map { AccessPoint(pts: t($0)) },
            timeBase: Rational(numerator: 1, denominator: 1000),
            isComplete: true,
            isVerifiedForExport: false
        )
        let blockedPlan = ExportPlanner.makePlan(
            session: session, mediaInfo: info, keyframeIndex: unverified,
            outputURL: tempDir.appendingPathComponent("out.mp4"), ffmpegAvailable: true
        )
        #expect(!blockedPlan.canExport)
        #expect(blockedPlan.blockingIssues.contains(.missingKeyframeIndex))
    }

    @Test
    func diskCacheValidatesChecksumsInvalidatesModifiedFilesEvictsLRUAndClears() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let ffprobe = try #require(ToolLocator.locate("ffprobe"))
        let runner = ProcessRunner()
        let probe = MediaProbe(runner: runner, ffprobeURL: ffprobe)

        let src = tempDir.appendingPathComponent("cached_clip.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-y", "-f", "lavfi", "-i", "testsrc2=duration=4:size=160x90:rate=25",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=4:sample_rate=48000",
            "-c:v", "libx264", "-g", "25", "-c:a", "aac", src.path
        ])
        let info = try await probe.probe(url: src)
        let kf = try await KeyframeIndex.build(for: src, mediaInfo: info, runner: runner, ffprobeURL: ffprobe)

        let cache = MediaDiskCache(directory: cacheDir, maxBytes: 8 * 1024 * 1024)
        await cache.storeKeyframeIndex(kf, for: src, mediaInfo: info)

        let loaded = await cache.loadKeyframeIndex(for: src, mediaInfo: info)
        #expect(loaded != nil)
        #expect(loaded?.isVerifiedForExport == true)
        #expect(loaded?.points.count == kf.points.count)

        let statsAfterStore = await cache.usageStats()
        #expect(statsAfterStore.entryCount == 1)
        #expect(statsAfterStore.totalBytes > 0)

        // Corrupt the cache file -> load returns nil and deletes corrupted entry
        let files = try FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)
        let cacheFile = try #require(files.first)
        try Data("corrupted-json".utf8).write(to: cacheFile)
        let corruptedLoaded = await cache.loadKeyframeIndex(for: src, mediaInfo: info)
        #expect(corruptedLoaded == nil)
        #expect(!FileManager.default.fileExists(atPath: cacheFile.path))

        // Re-store, then modify the source file -> identity mismatch invalidates entry
        await cache.storeKeyframeIndex(kf, for: src, mediaInfo: info)
        let srcCopy = tempDir.appendingPathComponent("cached_clip_mod.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-y", "-f", "lavfi", "-i", "testsrc2=duration=5:size=160x90:rate=25",
            "-c:v", "libx264", "-g", "25", srcCopy.path
        ])
        let modData = try Data(contentsOf: srcCopy)
        try modData.write(to: src)
        let modInfo = try await probe.probe(url: src)
        let staleLoaded = await cache.loadKeyframeIndex(for: src, mediaInfo: modInfo)
        #expect(staleLoaded == nil)

        // Verify LRU eviction with small maxBytes
        let smallDir = tempDir.appendingPathComponent("SmallLRU", isDirectory: true)
        let smallCache = MediaDiskCache(directory: smallDir, maxBytes: 4 * 1024 * 1024)
        let bigPyramid = WaveformPyramid(durationSeconds: 300, levels: [[Float](repeating: 0.5, count: 24_000)])
        for idx in 0..<40 {
            let dummy = tempDir.appendingPathComponent("dummy_\(idx).mp4")
            try Data("dummy-\(idx)".utf8).write(to: dummy)
            await smallCache.storeWaveformPyramid(bigPyramid, for: dummy, audioStreamIndex: idx, signature: "wf_\(idx)")
        }
        let lruStats = await smallCache.usageStats()
        #expect(lruStats.totalBytes <= 4 * 1024 * 1024)
        #expect(lruStats.entryCount < 40)

        await smallCache.clearAll()
        let clearedStats = await smallCache.usageStats()
        #expect(clearedStats.entryCount == 0)
        #expect(clearedStats.totalBytes == 0)
    }

    @Test
    func benchmarkColdVsWarmCacheAnd32xZoomOn60s1080pVideo() async throws {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let ffprobe = try #require(ToolLocator.locate("ffprobe"))
        let runner = ProcessRunner()
        let probe = MediaProbe(runner: runner, ffprobeURL: ffprobe)

        let benchSrc = tempDir.appendingPathComponent("bench_60s_1080p.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-y",
            "-f", "lavfi", "-i", "testsrc2=duration=60:size=1920x1080:rate=30",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=60:sample_rate=48000",
            "-c:v", "libx264", "-preset", "ultrafast", "-g", "30", "-c:a", "aac", "-b:a", "128k",
            benchSrc.path
        ])
        let info = try await probe.probe(url: benchSrc)
        #expect(info.duration.seconds > 59.0)

        let benchCacheDir = tempDir.appendingPathComponent("BenchCache", isDirectory: true)
        let coldCache = MediaDiskCache(directory: benchCacheDir, maxBytes: 256 * 1024 * 1024)
        let coldThumbGen = ThumbnailGenerator(runner: runner, ffmpegURL: ffmpeg, diskCache: coldCache)
        let coldWfGen = WaveformGenerator(runner: runner, ffmpegURL: ffmpeg, diskCache: coldCache)

        let rssBeforeCold = currentResidentMemoryMB()

        // 1. Cold run
        let tThumbColdStart = ContinuousClock.now
        let coldThumbs = await coldThumbGen.generateOverviewStrip(for: benchSrc, duration: info.duration, count: 14) { _ in }
        let thumbColdMs = Double(tThumbColdStart.duration(to: .now).components.seconds) * 1000.0
            + Double(tThumbColdStart.duration(to: .now).components.attoseconds) / 1e15
        #expect(coldThumbs.count == 14)

        let tKfColdStart = ContinuousClock.now
        let coldKF = try await KeyframeIndex.build(for: benchSrc, mediaInfo: info, runner: runner, ffprobeURL: ffprobe)
        await coldCache.storeKeyframeIndex(coldKF, for: benchSrc, mediaInfo: info)
        let kfColdMs = Double(tKfColdStart.duration(to: .now).components.seconds) * 1000.0
            + Double(tKfColdStart.duration(to: .now).components.attoseconds) / 1e15
        #expect(!coldKF.isEmpty)

        let tWfColdStart = ContinuousClock.now
        let coldPyramid = await coldWfGen.generatePyramid(for: benchSrc, audioStreamIndex: 1, duration: info.duration)
        let wfColdMs = Double(tWfColdStart.duration(to: .now).components.seconds) * 1000.0
            + Double(tWfColdStart.duration(to: .now).components.attoseconds) / 1e15
        #expect(coldPyramid != nil)

        // 32x zoom detail extraction on cold generator
        let tZoomStart = ContinuousClock.now
        let detailTiles = await coldThumbGen.generateViewportStrip(
            for: benchSrc,
            duration: info.duration,
            visibleRange: CMTimeRange(start: t(20), duration: t(1.875)),
            viewportWidth: 1000,
            zoom: 32.0
        ) { _ in }
        let detailSlice = await coldWfGen.generateWindowSlice(
            for: benchSrc,
            audioStreamIndex: 1,
            range: CMTimeRange(start: t(20), duration: t(1.875)),
            targetBuckets: 850
        )
        let zoomMs = Double(tZoomStart.duration(to: .now).components.seconds) * 1000.0
            + Double(tZoomStart.duration(to: .now).components.attoseconds) / 1e15
        #expect(!detailTiles.isEmpty)
        #expect(detailTiles.count < 36) // Bounded to viewport + overscan, NOT whole movie!
        #expect((detailSlice?.peaks.count ?? 0) >= 800)
        let rssAfterCold = currentResidentMemoryMB()

        // 2. Warm run (brand new MediaDiskCache + generators simulating app restart)
        let warmCache = MediaDiskCache(directory: benchCacheDir, maxBytes: 256 * 1024 * 1024)
        let warmThumbGen = ThumbnailGenerator(runner: runner, ffmpegURL: ffmpeg, diskCache: warmCache)
        let warmWfGen = WaveformGenerator(runner: runner, ffmpegURL: ffmpeg, diskCache: warmCache)

        let tThumbWarmStart = ContinuousClock.now
        let warmThumbs = await warmThumbGen.generateOverviewStrip(for: benchSrc, duration: info.duration, count: 14) { _ in }
        let thumbWarmMs = Double(tThumbWarmStart.duration(to: .now).components.seconds) * 1000.0
            + Double(tThumbWarmStart.duration(to: .now).components.attoseconds) / 1e15
        #expect(warmThumbs.count == 14)

        let tKfWarmStart = ContinuousClock.now
        let warmKF = await warmCache.loadKeyframeIndex(for: benchSrc, mediaInfo: info)
        let kfWarmMs = Double(tKfWarmStart.duration(to: .now).components.seconds) * 1000.0
            + Double(tKfWarmStart.duration(to: .now).components.attoseconds) / 1e15
        #expect(warmKF?.points.count == coldKF.points.count)
        #expect(warmKF?.isVerifiedForExport == true)

        let tWfWarmStart = ContinuousClock.now
        let warmPyramid = await warmWfGen.generatePyramid(for: benchSrc, audioStreamIndex: 1, duration: info.duration)
        let wfWarmMs = Double(tWfWarmStart.duration(to: .now).components.seconds) * 1000.0
            + Double(tWfWarmStart.duration(to: .now).components.attoseconds) / 1e15
        #expect(warmPyramid == coldPyramid)
        let rssAfterWarm = currentResidentMemoryMB()

        // 3. Modified source invalidation check (re-remux changes mtime & head/tail bytes)
        let remuxedTmp = tempDir.appendingPathComponent("bench_mod.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-y", "-i", benchSrc.path, "-t", "58", "-c", "copy", remuxedTmp.path
        ])
        try FileManager.default.removeItem(at: benchSrc)
        try FileManager.default.moveItem(at: remuxedTmp, to: benchSrc)
        let modInfo = try await probe.probe(url: benchSrc)
        let invalidatedKF = await warmCache.loadKeyframeIndex(for: benchSrc, mediaInfo: modInfo)
        #expect(invalidatedKF == nil)

        let tModReanalyze = ContinuousClock.now
        let rebuiltKF = try await KeyframeIndex.build(for: benchSrc, mediaInfo: modInfo, runner: runner, ffprobeURL: ffprobe)
        let modKfMs = Double(tModReanalyze.duration(to: .now).components.seconds) * 1000.0
            + Double(tModReanalyze.duration(to: .now).components.attoseconds) / 1e15
        #expect(!rebuiltKF.isEmpty)

        print("""
        BENCHMARK_60S_1080P:
          thumbColdMs=\(String(format: "%.1f", Double(thumbColdMs))) thumbWarmMs=\(String(format: "%.1f", thumbWarmMs))
          kfColdMs=\(String(format: "%.1f", kfColdMs)) kfWarmMs=\(String(format: "%.1f", kfWarmMs)) kfModifiedMs=\(String(format: "%.1f", modKfMs))
          wfColdMs=\(String(format: "%.1f", wfColdMs)) wfWarmMs=\(String(format: "%.1f", wfWarmMs))
          zoom32xDetailMs=\(String(format: "%.1f", zoomMs)) detailTileCount=\(detailTiles.count)
          rssBeforeColdMB=\(String(format: "%.1f", rssBeforeCold)) rssAfterColdMB=\(String(format: "%.1f", rssAfterCold)) rssAfterWarmMB=\(String(format: "%.1f", rssAfterWarm))
        """)
    }
}
