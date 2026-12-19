import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite("PersistentQueueAndPresetsTests")
struct PersistentQueueAndPresetsTests {
    private static func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func generateSampleMP4(at url: URL, durationSec: Double = 4.0) async throws {
        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let runner = ProcessRunner()
        _ = try await runner.run(
            executableURL: ffmpeg,
            arguments: [
                "-nostdin", "-hide_banner", "-y",
                "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=\(durationSec)",
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=\(durationSec)",
                "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000:duration=\(durationSec)",
                "-map", "0:v:0", "-map", "1:a:0", "-map", "2:a:0",
                "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "25",
                "-c:a", "aac", "-b:a", "96k",
                "-metadata:s:a:0", "language=pol",
                "-metadata:s:a:1", "language=eng",
                url.path
            ]
        )
    }

    // MARK: - 03.1 Persistent Queue

    private final class FreeSpaceGate: @unchecked Sendable {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private var reached = false

        var entered: Bool { lock.withLock { reached } }

        func check() -> Int64 {
            lock.withLock { reached = true }
            _ = semaphore.wait(timeout: .now() + 10)
            return Int64.max
        }

        func release() { semaphore.signal() }
    }

    @MainActor
    @Test
    func removingRunningJobWaitsForCleanupAndDoesNotPersistItAgain() async throws {
        let directory = try Self.makeTempDir("fastcut-remove-active")
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.mp4")
        try await Self.generateSampleMP4(at: source)
        let info = try await MediaProbe().probe(url: source)
        let session = EditSession(sourceURL: source, duration: info.duration)
        let destination = directory.appendingPathComponent("output.mp4")
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil,
                                          outputURL: destination, ffmpegAvailable: true)
        try #require(plan.canExport && plan.estimatedOutputBytes != nil)
        let gate = FreeSpaceGate()
        defer { gate.release() }
        let storage = directory.appendingPathComponent("queue.json")
        let queue = ExportJobQueue(storageURL: storage, diskCache: nil, freeSpaceProvider: { _ in gate.check() })
        let id = queue.enqueueExport(plan: plan, mediaInfo: info, keyframeIndex: nil, sourceRange: session.sourceRange)
        for _ in 0..<200 {
            if gate.entered { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(gate.entered)
        #expect(queue.runningJob?.id == id)
        queue.remove(id: id)
        #expect(queue.hasActiveJobs)
        gate.release()
        await queue.cancelAllAndWait()
        #expect(queue.jobs.isEmpty)
        #expect(!queue.hasActiveJobs)
        #expect(PersistentQueueStore(storageURL: storage).load()?.jobs.isEmpty == true)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @MainActor
    @Test
    func protectedQueueDestinationAppearingAfterPreflightIsPreserved() async throws {
        let directory = try Self.makeTempDir("fastcut-late-collision")
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.mp4")
        try await Self.generateSampleMP4(at: source)
        let info = try await MediaProbe().probe(url: source)
        let session = EditSession(sourceURL: source, duration: info.duration)
        let destination = directory.appendingPathComponent("output.mp4")
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil,
                                          outputURL: destination, ffmpegAvailable: true)
        try #require(plan.canExport && plan.estimatedOutputBytes != nil)
        let original = Data("Another program created this file".utf8)

        let storage = directory.appendingPathComponent("queue.json")
        let queue = ExportJobQueue(storageURL: storage, diskCache: nil, freeSpaceProvider: { _ in
            // Runs after the destination existence check and before launching FFmpeg.
            try? original.write(to: destination, options: .atomic)
            return Int64.max
        })
        let id = queue.enqueueExport(plan: plan, mediaInfo: info, keyframeIndex: nil,
                                     sourceRange: session.sourceRange, protectExistingDestination: true)
        for _ in 0..<400 {
            if !queue.hasActiveJobs { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let job = try #require(queue.jobs.first(where: { $0.id == id }))
        #expect(job.failureReason == .destinationExists)
        if case .failed = job.status {} else { Issue.record("Expected a destination collision") }
        #expect(try Data(contentsOf: destination) == original)
        #expect(PersistentQueueStore(storageURL: storage).load()?.jobs.first?.failureReason == .destinationExists)
    }

    @MainActor
    @Test
    func liveQueuedPayloadRejectsChangedSourceAndUnrelatedErrorText() async throws {
        let directory = try Self.makeTempDir("fastcut-live-validation")
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.mp4")
        try await Self.generateSampleMP4(at: source)
        let info = try await MediaProbe().probe(url: source)
        let session = EditSession(sourceURL: source, duration: info.duration)
        let destination = directory.appendingPathComponent("output.mp4")
        let plan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: nil,
                                          outputURL: destination, ffmpegAvailable: true)
        try #require(plan.canExport)

        let brokenFFmpeg = directory.appendingPathComponent("ffmpeg-error")
        try "#!/bin/sh\nprintf 'Encoder state already exists\\n' >&2\nexit 1\n".write(to: brokenFFmpeg, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: brokenFFmpeg.path)
        let queue = ExportJobQueue(
            exporter: StreamCopyExporter(ffmpegURL: brokenFFmpeg), storageURL: nil, diskCache: nil
        )
        let failedID = queue.enqueueExport(plan: plan, mediaInfo: info, keyframeIndex: nil, sourceRange: session.sourceRange)
        for _ in 0..<200 {
            if !queue.hasActiveJobs { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(queue.jobs.first(where: { $0.id == failedID })?.failureReason == .other)

        let changedID = queue.enqueueExport(plan: plan, mediaInfo: info, keyframeIndex: nil, sourceRange: session.sourceRange)
        // The worker is scheduled on the main actor and cannot start until this test yields.
        let handle = try FileHandle(forWritingTo: source)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        for _ in 0..<200 {
            if !queue.hasActiveJobs { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(queue.jobs.first(where: { $0.id == changedID })?.failureReason == .sourceModified)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @MainActor
    @Test
    func persistentQueueCrashRecoveryNoAutoRunAndInPlaceRetry() async throws {
        let tempDir = try Self.makeTempDir("fastcut-queue-recovery")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcURL = tempDir.appendingPathComponent("clip.mp4")
        try await Self.generateSampleMP4(at: srcURL, durationSec: 4.0)
        let probe = MediaProbe()
        let info = try await probe.probe(url: srcURL)
        let kf = try await KeyframeIndex.build(for: srcURL, mediaInfo: info)

        let session = EditSession(sourceURL: srcURL, duration: info.duration)
        let runningOut = tempDir.appendingPathComponent("running_out.mp4")
        let queuedOut = tempDir.appendingPathComponent("queued_out.mp4")
        let completedOut = tempDir.appendingPathComponent("completed_out.mp4")
        let cancelledOut = tempDir.appendingPathComponent("cancelled_out.mp4")

        func descriptor(output: URL) -> PersistedJobDescriptor {
            let plan = ExportPlanner.makePlan(
                session: session,
                mediaInfo: info,
                keyframeIndex: kf,
                outputURL: output,
                ffmpegAvailable: true
            )
            return .export(PersistedExportJobDescriptor.make(
                plan: plan,
                mediaInfo: info,
                sourceRange: session.sourceRange,
                session: session,
                protectExistingDestination: true
            ))
        }

        let storeURL = tempDir.appendingPathComponent("queue.json")
        let store = PersistentQueueStore(storageURL: storeURL)
        let runningID = UUID()
        let queuedID = UUID()
        let completedID = UUID()
        let cancelledID = UUID()
        let snapshot = PersistedQueueSnapshot(jobs: [
            PersistedQueueJob(id: runningID, title: "Running job", createdAt: Date(), attemptCount: 1, state: .running, descriptor: descriptor(output: runningOut)),
            PersistedQueueJob(id: queuedID, title: "Queued job", createdAt: Date(), attemptCount: 1, state: .queued, descriptor: descriptor(output: queuedOut)),
            PersistedQueueJob(id: completedID, title: "Completed job", createdAt: Date(), attemptCount: 1, state: .completed(outputPaths: [completedOut.path], fileSize: 1024), descriptor: descriptor(output: completedOut)),
            PersistedQueueJob(id: cancelledID, title: "Cancelled job", createdAt: Date(), attemptCount: 1, state: .cancelled, descriptor: descriptor(output: cancelledOut))
        ])
        store.save(snapshot)

        // Instantiate queue without auto-starting queued jobs to inspect exact recovery states
        let restored = ExportJobQueue(storageURL: storeURL, autoStartRecoveredQueued: false)
        #expect(restored.jobs.count == 4)

        let recoveredRunning = restored.jobs.first { $0.id == runningID }
        if case .interrupted = recoveredRunning?.status {
        } else {
            Issue.record("Expected running job after crash to become .interrupted")
        }
        #expect(restored.jobs.first { $0.id == queuedID }?.status == .queued)
        #expect(restored.jobs.first { $0.id == completedID }?.status == .completed(outputURLs: [completedOut], fileSize: 1024))
        #expect(restored.jobs.first { $0.id == cancelledID }?.status == .cancelled)
        #expect(!FileManager.default.fileExists(atPath: completedOut.path))
        #expect(!FileManager.default.fileExists(atPath: cancelledOut.path))

        // Retry interrupted job IN PLACE (must reuse same ID and not duplicate job count)
        restored.retry(id: runningID)
        #expect(restored.jobs.count == 4)
        #expect(restored.jobs.first { $0.id == runningID }?.attemptCount == 2)

        for _ in 0..<120 {
            if !restored.hasActiveJobs { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        if case .completed(let outs, let size) = restored.jobs.first(where: { $0.id == runningID })?.status {
            #expect(outs == [runningOut])
            #expect(size > 0)
            #expect(FileManager.default.fileExists(atPath: runningOut.path))
        } else {
            Issue.record("Retried job did not complete cleanly: \(String(describing: restored.jobs.first(where: { $0.id == runningID })?.status))")
        }

        if case .completed(let qOuts, _) = restored.jobs.first(where: { $0.id == queuedID })?.status {
            #expect(qOuts == [queuedOut])
            #expect(FileManager.default.fileExists(atPath: queuedOut.path))
        } else {
            Issue.record("Queued job did not complete cleanly")
        }
        #expect(!FileManager.default.fileExists(atPath: completedOut.path))
        #expect(!FileManager.default.fileExists(atPath: cancelledOut.path))
    }

    @MainActor
    @Test
    func persistentQueuePreflightGuardsSourceModificationMissingVolumeSpaceAndNameConflict() async throws {
        let tempDir = try Self.makeTempDir("fastcut-queue-preflight")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcURL = tempDir.appendingPathComponent("input.mp4")
        try await Self.generateSampleMP4(at: srcURL, durationSec: 3.0)
        let probe = MediaProbe()
        let info = try await probe.probe(url: srcURL)
        let kf = try await KeyframeIndex.build(for: srcURL, mediaInfo: info)
        let session = EditSession(sourceURL: srcURL, duration: info.duration)
        let outURL = tempDir.appendingPathComponent("dest.mp4")

        func waitUntilIdle(_ queue: ExportJobQueue) async {
            for _ in 0..<120 {
                if !queue.hasActiveJobs { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }

        // 1. Modified source since queue entry creation
        let modStoreURL = tempDir.appendingPathComponent("mod_queue.json")
        let oldIdentity = CacheFileIdentity(
            standardizedPath: srcURL.standardizedFileURL.path,
            fileSize: 123,
            modificationTimeNanoseconds: 1_000_000_000,
            systemFileNumber: nil,
            headTailHash: "stale-hash"
        )
        var modDesc = PersistedExportJobDescriptor.make(
            plan: ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: kf, outputURL: outURL, ffmpegAvailable: true),
            mediaInfo: info,
            sourceRange: session.sourceRange,
            session: session,
            protectExistingDestination: true
        )
        modDesc = PersistedExportJobDescriptor(
            sourcePath: modDesc.sourcePath,
            sourceIdentity: oldIdentity,
            sourceStart: modDesc.sourceStart,
            sourceDuration: modDesc.sourceDuration,
            segments: modDesc.segments,
            segmentOrderIndices: modDesc.segmentOrderIndices,
            selectedAudioStreamIndices: modDesc.selectedAudioStreamIndices,
            includeCompatibleSubtitles: modDesc.includeCompatibleSubtitles,
            rotationDeltaDegrees: modDesc.rotationDeltaDegrees,
            stripMetadata: modDesc.stripMetadata,
            externalAudioPath: nil,
            externalAudioIdentity: nil,
            replaceSourceAudioWithExternal: false,
            externalSubtitlePath: nil,
            externalSubtitleIdentity: nil,
            operation: modDesc.operation,
            mode: modDesc.mode,
            outputContainer: modDesc.outputContainer,
            outputPath: modDesc.outputPath,
            expectedOutputPaths: modDesc.expectedOutputPaths,
            segmentFilenameTemplate: nil,
            protectExistingDestination: true,
            maxPartBytes: nil
        )
        let modID = UUID()
        PersistentQueueStore(storageURL: modStoreURL).save(PersistedQueueSnapshot(jobs: [
            PersistedQueueJob(id: modID, title: "Modified check", createdAt: Date(), state: .interrupted("Paused"), descriptor: .export(modDesc))
        ]))
        let modQueue = ExportJobQueue(storageURL: modStoreURL, autoStartRecoveredQueued: false)
        modQueue.retry(id: modID, allowModifiedSource: false)
        await waitUntilIdle(modQueue)
        if case .failed(let msg) = modQueue.jobs.first?.status {
            #expect(msg.lowercased().contains("changed") || msg.lowercased().contains("modified"))
            #expect(modQueue.jobs.first?.failureReason == .sourceModified)
        } else {
            Issue.record("Expected failure when source identity changed")
        }

        // 2. Destination conflict protection & auto-rename recovery
        try Data("EXISTING_PROTECTED".utf8).write(to: outURL)
        modQueue.retry(id: modID, allowModifiedSource: true, resolveNameConflict: false)
        await waitUntilIdle(modQueue)
        if case .failed(let msg) = modQueue.jobs.first?.status {
            #expect(msg.lowercased().contains("already exists"))
            #expect(modQueue.jobs.first?.failureReason == .destinationExists)
        } else {
            Issue.record("Expected failure when destination already exists and protectExistingDestination=true")
        }
        #expect(try String(contentsOf: outURL, encoding: .utf8) == "EXISTING_PROTECTED")

        // Retry with resolveNameConflict: true must choose a non-colliding filename and keep original intact
        modQueue.retry(id: modID, allowModifiedSource: true, resolveNameConflict: true)
        await waitUntilIdle(modQueue)
        if case .completed(let outs, _) = modQueue.jobs.first?.status {
            #expect(outs.count == 1)
            #expect(outs[0].standardizedFileURL != outURL.standardizedFileURL)
            #expect(FileManager.default.fileExists(atPath: outs[0].path))
            #expect(try String(contentsOf: outURL, encoding: .utf8) == "EXISTING_PROTECTED")
        } else {
            Issue.record("Expected auto-renamed retry to succeed: \(String(describing: modQueue.jobs.first?.status))")
        }

        // 3. Low disk space guard
        let spaceQueue = ExportJobQueue(
            storageURL: nil,
            freeSpaceProvider: { _ in 128 }
        )
        let spacePlan = ExportPlanner.makePlan(session: session, mediaInfo: info, keyframeIndex: kf, outputURL: tempDir.appendingPathComponent("lowspace.mp4"), ffmpegAvailable: true)
        spaceQueue.enqueueExport(plan: spacePlan, mediaInfo: info, keyframeIndex: kf, sourceRange: session.sourceRange)
        await waitUntilIdle(spaceQueue)
        if case .failed(let msg) = spaceQueue.jobs.first?.status {
            #expect(msg.lowercased().contains("disk space") || msg.lowercased().contains("insufficient"))
        } else {
            Issue.record("Expected low disk space preflight failure")
        }

        // 4. Unmounted /Volumes/... source error message
        let unmountedStore = tempDir.appendingPathComponent("unmounted.json")
        let unmountedDesc = PersistedExportJobDescriptor(
            sourcePath: "/Volumes/UnmountedDrive_FastCutTest/clip.mp4",
            sourceIdentity: nil,
            sourceStart: RationalCMTimeDTO(.zero),
            sourceDuration: RationalCMTimeDTO(CMTime(seconds: 3, preferredTimescale: 600)),
            segments: [SavedSegmentDTO(start: RationalCMTimeDTO(.zero), duration: RationalCMTimeDTO(CMTime(seconds: 3, preferredTimescale: 600)), label: nil)],
            segmentOrderIndices: nil,
            selectedAudioStreamIndices: nil,
            includeCompatibleSubtitles: true,
            rotationDeltaDegrees: 0,
            stripMetadata: false,
            externalAudioPath: nil,
            externalAudioIdentity: nil,
            replaceSourceAudioWithExternal: false,
            externalSubtitlePath: nil,
            externalSubtitleIdentity: nil,
            operation: ExportOperation.singleFile.rawValue,
            mode: ExportMode.streamCopy.rawValue,
            outputContainer: OutputContainer.mp4.rawValue,
            outputPath: tempDir.appendingPathComponent("vol_out.mp4").path,
            expectedOutputPaths: [tempDir.appendingPathComponent("vol_out.mp4").path],
            segmentFilenameTemplate: nil,
            protectExistingDestination: true,
            maxPartBytes: nil
        )
        PersistentQueueStore(storageURL: unmountedStore).save(PersistedQueueSnapshot(jobs: [
            PersistedQueueJob(id: UUID(), title: "External volume", createdAt: Date(), state: .queued, descriptor: .export(unmountedDesc))
        ]))
        let unmountedQueue = ExportJobQueue(storageURL: unmountedStore, autoStartRecoveredQueued: true)
        await waitUntilIdle(unmountedQueue)
        if case .failed(let msg) = unmountedQueue.jobs.first?.status {
            #expect(msg.lowercased().contains("volume") || msg.lowercased().contains("not connected") || msg.lowercased().contains("not found"))
        } else {
            Issue.record("Expected unmounted volume preflight error")
        }
    }

    // MARK: - 03.2 Operation Presets

    @MainActor
    @Test
    func presetStoreCRUDPersistenceAndLanguageTrackResolution() throws {
        let tempDir = try Self.makeTempDir("fastcut-presets")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeURL = tempDir.appendingPathComponent("presets.json")
        let store1 = PresetStore(storageURL: storeURL, seedDefaultsIfEmpty: true)
        let initialCount = store1.presets.count
        #expect(initialCount >= 4)

        let created = store1.create(OperationPreset(
            name: "Podcast EN MKV",
            operation: .singleFile,
            mode: .streamCopy,
            outputContainer: .mkv,
            audioRule: .languages(["en"]),
            missingLanguagePolicy: .blockExport,
            subtitleRule: .omitAll,
            stripMetadata: true,
            filenameTemplate: "{name}_pod_en"
        ))
        #expect(store1.presets.count == initialCount + 1)

        var updated = created
        updated.name = "Podcast EN Clean"
        store1.update(updated)
        #expect(store1.presets.first { $0.id == created.id }?.name == "Podcast EN Clean")

        let dup = store1.duplicate(id: created.id)
        #expect(dup != nil)
        #expect(dup?.id != created.id)
        #expect(dup?.name == "Podcast EN Clean Copy")

        // Reload from disk and verify full persistence
        let store2 = PresetStore(storageURL: storeURL, seedDefaultsIfEmpty: false)
        #expect(store2.presets.count == initialCount + 2)
        #expect(store2.presets.contains { $0.id == created.id && $0.name == "Podcast EN Clean" })

        if let dup {
            store2.delete(id: dup.id)
        }
        let store3 = PresetStore(storageURL: storeURL, seedDefaultsIfEmpty: false)
        #expect(store3.presets.count == initialCount + 1)

        // Language-based audio selection across differing stream indices
        let video = VideoStreamInfo(
            index: 0,
            codecName: "h264",
            width: 1920,
            height: 1080,
            rFrameRate: Rational(numerator: 30, denominator: 1),
            timeBase: Rational(numerator: 1, denominator: 30000),
            duration: CMTime(seconds: 10, preferredTimescale: 600)
        )
        let fileA = MediaInfo(
            url: tempDir.appendingPathComponent("a.mp4"),
            formatName: "mp4",
            duration: CMTime(seconds: 10, preferredTimescale: 600),
            videoStreams: [video],
            audioStreams: [
                AudioStreamInfo(index: 1, codecName: "aac", sampleRate: 48_000, channels: 2, language: "eng"),
                AudioStreamInfo(index: 2, codecName: "aac", sampleRate: 48_000, channels: 2, language: "pol")
            ]
        )
        let fileB = MediaInfo(
            url: tempDir.appendingPathComponent("b.mp4"),
            formatName: "mp4",
            duration: CMTime(seconds: 10, preferredTimescale: 600),
            videoStreams: [video],
            audioStreams: [
                AudioStreamInfo(index: 1, codecName: "aac", sampleRate: 48_000, channels: 2, language: "jpn"),
                AudioStreamInfo(index: 3, codecName: "aac", sampleRate: 48_000, channels: 2, language: "eng")
            ]
        )
        let fileMissingEN = MediaInfo(
            url: tempDir.appendingPathComponent("c.mp4"),
            formatName: "mp4",
            duration: CMTime(seconds: 10, preferredTimescale: 600),
            videoStreams: [video],
            audioStreams: [
                AudioStreamInfo(index: 2, codecName: "aac", sampleRate: 48_000, channels: 2, language: "deu")
            ]
        )

        let rule = AudioTrackSelectionRule.languages(["en"])
        #expect(rule.resolve(in: fileA, missingPolicy: .blockExport).selectedIndices == [1])
        #expect(rule.resolve(in: fileB, missingPolicy: .blockExport).selectedIndices == [3])

        let blocked = rule.resolve(in: fileMissingEN, missingPolicy: .blockExport)
        #expect(blocked.isBlocking)
        #expect(blocked.missingLanguages == ["en"])

        let warnSkip = rule.resolve(in: fileMissingEN, missingPolicy: .warnAndSkipAudio)
        #expect(!warnSkip.isBlocking)
        #expect(warnSkip.selectedIndices.isEmpty)
        #expect(warnSkip.warningMessage != nil)

        let warnFallback = rule.resolve(in: fileMissingEN, missingPolicy: .warnAndKeepFirst)
        #expect(!warnFallback.isBlocking)
        #expect(warnFallback.selectedIndices == [2])
        #expect(warnFallback.warningMessage != nil)
    }

    @MainActor
    @Test
    func appStateApplyPresetUpdatesExportAndSessionSettings() async throws {
        let tempDir = try Self.makeTempDir("fastcut-apply-preset")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcURL = tempDir.appendingPathComponent("multi.mp4")
        try await Self.generateSampleMP4(at: srcURL, durationSec: 4.0)

        let suiteName = "FastCutPresetTest-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(
            sessionStore: SessionPersistenceStore(userDefaults: defaults),
            settings: AppSettings(userDefaults: defaults, diskCache: nil),
            exportQueue: ExportJobQueue(storageURL: nil, diskCache: nil),
            presetStore: PresetStore(storageURL: tempDir.appendingPathComponent("p.json")),
            diskCache: nil
        )
        defer { state.shutdownResources() }

        state.openVideo(url: srcURL)
        for _ in 0..<80 {
            if state.mediaInfo != nil && state.session != nil && !state.isIndexingKeyframes { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(state.mediaInfo != nil)

        // English track is stream index 2 in generateSampleMP4 (pol=1, eng=2)
        let engPreset = OperationPreset(
            name: "Keep English Only MKV",
            operation: .singleFile,
            mode: .streamCopy,
            outputContainer: .mkv,
            audioRule: .languages(["en"]),
            missingLanguagePolicy: .blockExport,
            subtitleRule: .omitAll,
            stripMetadata: true,
            filenameTemplate: "{name}_en_mkv"
        )
        let outcome = state.applyPreset(engPreset)
        #expect(outcome.canRun)
        #expect(state.session?.selectedAudioStreamIndices == [2])
        #expect(state.session?.stripMetadata == true)
        #expect(state.session?.includeCompatibleSubtitles == false)
        #expect(state.export.selectedOutputContainer == .mkv)

        // Apply rotation via first preset, then verify blocked preset does NOT mutate session,
        // and a 0° preset resets rotation cleanly.
        let rotPreset = OperationPreset(
            name: "Rotate 90 CW",
            operation: .singleFile,
            outputContainer: .mp4,
            audioRule: .all,
            rotationDeltaDegrees: -90
        )
        #expect(state.applyPreset(rotPreset).canRun)
        #expect(state.session?.rotationDeltaDegrees == -90)

        // Requesting Japanese must block when policy is .blockExport and leave session untouched!
        let sessionBeforeBlock = state.session
        let containerBeforeBlock = state.export.selectedOutputContainer
        let jpnPreset = OperationPreset(
            name: "Require Japanese",
            operation: .singleFile,
            outputContainer: .mov,
            audioRule: .languages(["jpn"]),
            missingLanguagePolicy: .blockExport,
            stripMetadata: false
        )
        let blockedOutcome = state.applyPreset(jpnPreset)
        #expect(!blockedOutcome.canRun)
        #expect(blockedOutcome.blockingReason != nil)
        #expect(state.session == sessionBeforeBlock)
        #expect(state.export.selectedOutputContainer == containerBeforeBlock)

        // Applying a 0° preset resets rotation back to 0°
        let zeroRotPreset = OperationPreset(
            name: "Reset Rotation",
            operation: .singleFile,
            outputContainer: .mp4,
            audioRule: .all,
            rotationDeltaDegrees: 0
        )
        #expect(state.applyPreset(zeroRotPreset).canRun)
        #expect(state.session?.rotationDeltaDegrees == 0)
    }

    @MainActor
    @Test
    func persistentQueueExecutesAndRecoversExactSizeSplitJob() async throws {
        let tempDir = try Self.makeTempDir("fastcut-queue-exactsplit")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcURL = tempDir.appendingPathComponent("sample.mp4")
        try await Self.generateSampleMP4(at: srcURL, durationSec: 4.0)
        let probe = MediaProbe()
        let info = try await probe.probe(url: srcURL)
        let kf = try await KeyframeIndex.build(for: srcURL, mediaInfo: info)
        let session = EditSession(sourceURL: srcURL, duration: info.duration)

        let outDir = tempDir.appendingPathComponent("out_parts", isDirectory: true)
        let storeURL = tempDir.appendingPathComponent("exact_queue.json")
        let queue1 = ExportJobQueue(storageURL: storeURL, diskCache: nil)

        let analyzer = PacketSizeAnalyzer()
        let bins = try await analyzer.buildGOPBins(
            for: srcURL,
            mediaInfo: info,
            sourceRange: session.sourceRange,
            includedStreamIndices: [0, 1, 2],
            keyframeIndex: kf
        )
        let maxSingle = bins.map {
            ContainerOverheadModel.forContainer("mp4").estimatedBytes(payloadBytes: $0.payloadBytes, packetCount: $0.packetCount)
        }.max() ?? 50_000
        let limit = max(maxSingle + 32_768, (info.fileSize ?? 120_000) / 2)

        let jobID = queue1.enqueueExactSizeSplit(
            sourceURL: srcURL,
            mediaInfo: info,
            keyframeIndex: kf,
            sourceRange: session.sourceRange,
            session: session,
            atoms: bins,
            targetBytes: limit,
            outputDirectory: outDir,
            containerExtension: "mp4",
            includedStreamIndices: [0, 1, 2],
            filenameTemplate: "{name}_q{index}"
        )

        for _ in 0..<120 {
            if !queue1.hasActiveJobs { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        guard case .completed(let outs, _) = queue1.jobs.first(where: { $0.id == jobID })?.status else {
            Issue.record("Expected queued exact size split job to complete")
            return
        }
        #expect(outs.count >= 2)
        for out in outs {
            let size = (try FileManager.default.attributesOfItem(atPath: out.path)[.size] as? NSNumber)?.int64Value ?? Int64.max
            #expect(size <= limit)
        }

        // Also verify persisted recovery of a maxPartBytes job via preflightExport
        let retryDir = tempDir.appendingPathComponent("retry_parts", isDirectory: true)
        let retryPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: info,
            keyframeIndex: kf,
            outputURL: retryDir,
            ffmpegAvailable: true,
            operation: .separateSegments
        )
        let desc = PersistedExportJobDescriptor.make(
            plan: retryPlan,
            mediaInfo: info,
            sourceRange: session.sourceRange,
            session: session,
            protectExistingDestination: true,
            segmentFilenameTemplate: "{name}_rec{index}",
            maxPartBytes: limit
        )
        let recoverStoreURL = tempDir.appendingPathComponent("recover_exact.json")
        PersistentQueueStore(storageURL: recoverStoreURL).save(PersistedQueueSnapshot(jobs: [
            PersistedQueueJob(id: UUID(), title: "Recovered Exact Split", createdAt: Date(), state: .queued, descriptor: .export(desc))
        ]))
        let queue2 = ExportJobQueue(storageURL: recoverStoreURL, autoStartRecoveredQueued: true, diskCache: nil)
        for _ in 0..<120 {
            if !queue2.hasActiveJobs { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        if case .completed(let recOuts, _) = queue2.jobs.first?.status {
            #expect(recOuts.count >= 2)
        } else {
            Issue.record("Recovered exact split job did not complete: \(String(describing: queue2.jobs.first?.status))")
        }
    }
}
