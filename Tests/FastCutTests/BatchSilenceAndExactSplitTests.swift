import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite("BatchSilenceAndExactSplitTests")
struct BatchSilenceAndExactSplitTests {
    private static func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 03.3 Batch Operations

    @MainActor
    @Test
    func batchOperationsHandle100FilesDisambiguationIsolationEdgeTrimSplitAndVerification() async throws {
        let tempDir = try Self.makeTempDir("fastcut-batch")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let runner = ProcessRunner()

        // Base H.264/AAC MP4 fixture (6s: 1s black lead + 4s colorbars/tone + 1s black tail)
        let baseA = tempDir.appendingPathComponent("base_h264.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "color=black:s=320x180:r=25:d=1.0",
            "-f", "lavfi", "-i", "testsrc2=s=320x180:r=25:d=4.0",
            "-f", "lavfi", "-i", "color=black:s=320x180:r=25:d=1.0",
            "-f", "lavfi", "-i", "sine=f=500:r=48000:d=6.0",
            "-filter_complex", "[0:v][1:v][2:v]concat=n=3:v=1:a=0[v]",
            "-map", "[v]", "-map", "3:a",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "25", "-sc_threshold", "0",
            "-c:a", "aac", "-b:a", "96k",
            "-metadata:s:a:0", "language=eng",
            baseA.path
        ])

        // Second file missing English audio (only Polish)
        let baseNoEN = tempDir.appendingPathComponent("no_en.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-i", baseA.path,
            "-c", "copy",
            "-metadata:s:a:0", "language=pol",
            baseNoEN.path
        ])

        // 1. Scale test: 100 files across folders, including duplicate basenames ("clip.mp4" in 100 subdirs!)
        let scaleInputDir = tempDir.appendingPathComponent("scale100", isDirectory: true)
        let scaleOutputDir = tempDir.appendingPathComponent("scale100_out", isDirectory: true)
        var scaleURLs: [URL] = []
        for i in 0..<100 {
            let sub = scaleInputDir.appendingPathComponent("folder_\(i)", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            let url = sub.appendingPathComponent("clip.mp4")
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: baseA)
            scaleURLs.append(url)
        }

        let remuxConfig = BatchOperationConfig(
            operation: .remuxOnly,
            mode: .streamCopy,
            outputContainer: .mkv,
            audioRule: .all,
            stripMetadata: true,
            outputDirectoryURL: scaleOutputDir,
            filenameTemplate: "{name}_batch"
        )
        let plan100 = await BatchPlanner.planBatch(urls: scaleURLs, config: remuxConfig, maxConcurrent: 4)
        #expect(plan100.totalCount == 100)
        #expect(plan100.runnableCount == 100)
        let allPlannedPaths = plan100.items.flatMap(\.plannedOutputURLs).map(\.standardizedFileURL.path)
        #expect(allPlannedPaths.count == 100)
        #expect(Set(allPlannedPaths).count == 100) // Zero filename collisions across all 100 identical basenames!

        // 2. Execution test with edge black removal, trim, duplicate basenames, missing EN language, and incompatible VP9-in-MOV
        let vp9InMKV = tempDir.appendingPathComponent("vp9_clip.mkv")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=2",
            "-c:v", "libvpx-vp9", "-crf", "35", "-b:v", "0", "-g", "25", "-an",
            vp9InMKV.path
        ])

        let sub1 = tempDir.appendingPathComponent("mixed/one", isDirectory: true)
        let sub2 = tempDir.appendingPathComponent("mixed/two", isDirectory: true)
        let mixedOutDir = tempDir.appendingPathComponent("mixed_out", isDirectory: true)
        try FileManager.default.createDirectory(at: sub1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sub2, withIntermediateDirectories: true)

        let dup1 = sub1.appendingPathComponent("same.mp4")
        let dup2 = sub2.appendingPathComponent("same.mp4")
        try FileManager.default.copyItem(at: baseA, to: dup1)
        try FileManager.default.copyItem(at: baseA, to: dup2)

        let mixedConfig = BatchOperationConfig(
            operation: .singleFile,
            mode: .streamCopy,
            outputContainer: .mov,
            trimStartSeconds: 0.0,
            trimEndSeconds: 0.0,
            removeEdgeBlackFrames: true,
            blackMinDuration: 0.3,
            blackPixelThreshold: 0.15,
            audioRule: .languages(["eng"]),
            missingLanguagePolicy: .blockExport,
            outputDirectoryURL: mixedOutDir,
            filenameTemplate: "{name}_trimmed"
        )
        let mixedPlan = await BatchPlanner.planBatch(
            urls: [dup1, dup2, baseNoEN, vp9InMKV],
            config: mixedConfig,
            diskCache: nil
        )
        #expect(mixedPlan.totalCount == 4)
        #expect(mixedPlan.runnableCount == 2)
        #expect(mixedPlan.blockedCount == 2)

        // Enqueue via BatchCoordinator into ExportJobQueue and execute
        let queue = ExportJobQueue(storageURL: nil, diskCache: nil)
        let coordinator = BatchCoordinator(diskCache: nil)
        coordinator.config = mixedConfig
        coordinator.addFiles(urls: [dup1, dup2, baseNoEN, vp9InMKV])
        let builtPlan = await BatchPlanner.planBatch(urls: coordinator.sourceURLs, config: mixedConfig, diskCache: nil)
        #expect(builtPlan.selectedRunnableItems.count == 2)

        var expectedFiles: [URL] = []
        for item in builtPlan.selectedRunnableItems {
            guard let ep = item.exportPlan, let info = item.mediaInfo, let sess = item.session else { continue }
            expectedFiles.append(contentsOf: ep.outputFileURLs)
            queue.enqueueExport(
                plan: ep,
                mediaInfo: info,
                keyframeIndex: item.keyframeIndex,
                sourceRange: sess.sourceRange,
                session: sess,
                segmentFilenameTemplate: item.segmentFilenameTemplate,
                protectExistingDestination: true
            )
        }
        for _ in 0..<180 {
            if !queue.hasActiveJobs { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        let completedJobs = queue.jobs.filter {
            if case .completed = $0.status { return true }
            return false
        }
        #expect(completedJobs.count == 2)
        #expect(Set(expectedFiles.map(\.path)).count == 2)
        let probe = MediaProbe()
        for url in expectedFiles {
            #expect(FileManager.default.fileExists(atPath: url.path))
            let verified = try await probe.probe(url: url)
            // 1s leading & 1s trailing black trimmed -> ~4s instead of 6s
            #expect(verified.duration.seconds <= 4.5)
        }

        // 3. Batch Split + Audio extraction planning validation
        let splitPlan = await BatchPlanner.planBatch(
            urls: [dup1, dup2],
            config: BatchOperationConfig(
                operation: .separateSegments,
                splitChunkSeconds: 2.0,
                outputDirectoryURL: tempDir.appendingPathComponent("split_out", isDirectory: true),
                filenameTemplate: "custom_part{index}"
            ),
            diskCache: nil
        )
        #expect(splitPlan.runnableCount == 2)
        let splitPaths = splitPlan.items.flatMap(\.plannedOutputURLs).map(\.standardizedFileURL.path)
        #expect(splitPaths.count >= 4)
        #expect(Set(splitPaths).count == splitPaths.count)

        let audioPlan = await BatchPlanner.planBatch(
            urls: [dup1],
            config: BatchOperationConfig(
                operation: .extractAudio,
                audioRule: .languages(["eng"]),
                outputDirectoryURL: tempDir.appendingPathComponent("audio_out", isDirectory: true),
                filenameTemplate: "{name}_aud"
            ),
            diskCache: nil
        )
        #expect(audioPlan.runnableCount == 1)
        #expect(audioPlan.items.first?.plannedOutputURLs.first?.pathExtension == "m4a")
    }

    // MARK: - 03.4 Selective Silence Removal

    @MainActor
    @Test
    func selectiveSilenceRemovalMoreThan40HitsMarginsShortSpeechProtectionDeselectAndUndo() async throws {
        let tempDir = try Self.makeTempDir("fastcut-silence")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let runner = ProcessRunner()

        // Generate 45 alternating bursts + 45 pauses (>40 hits!) plus edge silences:
        // Total = 46s: leading 0.7s silence, then 45 cycles of (0.20s speech tone + 0.80s silence) + trailing 0.3s speech
        // Total: 46 hits (including edge silence and interior pauses); 25fps H.264 gop=25
        let videoURL = tempDir.appendingPathComponent("45_pauses.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=25:duration=45",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=45",
            "-af", "volume='if(lt(mod(t,1.0),0.35),1,0)':eval=frame",
            "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-g", "25", "-sc_threshold", "0",
            "-c:a", "aac", "-b:a", "96k",
            videoURL.path
        ])

        let suiteName = "FastCutSilenceTests-\(UUID().uuidString)"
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

        state.openVideo(url: videoURL)
        for _ in 0..<100 {
            if state.mediaInfo != nil && state.session != nil && !state.isIndexingKeyframes { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(state.mediaInfo != nil)
        #expect(state.keyframeIndex != nil)

        // 1. Real silence detection with >40 hits: ensure ALL >40 hits are retained (zero artificial 40-item cap!)
        let detector = MediaDetector()
        let detected = try await detector.detectSilence(
            url: videoURL,
            duration: state.mediaInfo!.duration,
            audioStreamIndex: state.activeAudioStreamIndex,
            noiseDB: -35,
            minDuration: 0.45
        )
        #expect(detected.ranges.count > 40)

        let rawSourceRange = state.session!.sourceRange
        let hits = SilenceRemovalPlanner.buildHits(
            rawSilences: detected.ranges,
            sourceRange: rawSourceRange,
            parameters: SilenceRemovalParameters(
                noiseDB: -35,
                minSilenceDuration: 0.45,
                preSpeechMargin: 0.10,
                postSpeechMargin: 0.10,
                minKeptFragmentDuration: 0.30
            )
        )
        #expect(hits.count > 40)

        // 2. Unit validation of edge handling, margins, and minKeptFragmentDuration short speech protection
        let synthRange = CMTimeRange(start: .zero, end: CMTime(seconds: 10, preferredTimescale: 600))
        let synthSilences = [
            CMTimeRange(start: CMTime(seconds: 0, preferredTimescale: 600), end: CMTime(seconds: 1.0, preferredTimescale: 600)),   // leading edge
            CMTimeRange(start: CMTime(seconds: 1.15, preferredTimescale: 600), end: CMTime(seconds: 2.5, preferredTimescale: 600)), // short 0.15s speech [1.0, 1.15] between leading and #2!
            CMTimeRange(start: CMTime(seconds: 8.8, preferredTimescale: 600), end: CMTime(seconds: 10.0, preferredTimescale: 600))  // trailing edge
        ]
        let protectedHits = SilenceRemovalPlanner.buildHits(
            rawSilences: synthSilences,
            sourceRange: synthRange,
            parameters: SilenceRemovalParameters(
                noiseDB: -38,
                minSilenceDuration: 0.5,
                preSpeechMargin: 0.10,
                postSpeechMargin: 0.15,
                minKeptFragmentDuration: 0.50
            )
        )
        #expect(protectedHits.count == 3)
        // Leading edge stays anchored at 0.0, trailing edge extends to 10.0
        #expect(abs(protectedHits[0].cutRange.start.seconds - 0.0) < 0.01)
        #expect(abs(protectedHits[2].cutRange.end.seconds - 10.0) < 0.01)
        // Gap between cut 0 and cut 1 must be protected to >= minKeptFragmentDuration (0.50s)
        let keptGap = protectedHits[1].cutRange.start.seconds - protectedHits[0].cutRange.end.seconds
        #expect(keptGap >= 0.49)

        // 3. Evaluate savings vs actual export savings in AppState (with single-step undo & deselected hits)
        #expect(SilencePreset.podcast.defaultParameters != nil)
        state.runDetection(kind: .silence, noiseDB: -35, minDuration: 0.45)
        for _ in 0..<120 {
            if !state.isDetecting && state.pendingDetectionResult != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(state.pendingDetectionResult != nil)
        state.updateSilenceParameters(SilenceRemovalParameters(
            noiseDB: -35,
            minSilenceDuration: 0.45,
            preSpeechMargin: 0.05,
            postSpeechMargin: 0.05,
            minKeptFragmentDuration: 0.30
        ))
        let builtHits = state.silenceHits
        #expect(builtHits.count > 40)

        // Deselect half the hits -> verify candidate count & savings shrink accordingly
        for hit in builtHits.prefix(15) {
            state.setSilenceHitSelected(id: hit.id, selected: false)
        }
        let afterDeselectSelected = state.silenceHits.filter(\.isSelected).count
        #expect(afterDeselectSelected == builtHits.count - 15)
        let eval = try #require(state.silenceSavings)
        #expect(eval.selectedCount == afterDeselectSelected)
        #expect(eval.requestedSavings.seconds > 0)

        // Audition window around first selected hit (~hit +/- 0.5s)
        let candidateFirstSelected = state.silenceHits.first { $0.isSelected }
        let firstSelected = try #require(candidateFirstSelected)
        state.auditionSilenceHit(id: firstSelected.id)
        if let audWin = state.playbackController.auditionRangeWindow {
            #expect(audWin.start <= firstSelected.cutRange.start)
            #expect(audWin.end >= firstSelected.cutRange.end)
        }
        state.playbackController.stopAudition()

        // Apply all remaining selected silence cuts as ONE undoable action
        let preApplySession = state.session!
        state.applySelectedSilenceRemoval()
        #expect(state.history.canUndo)
        let afterApplySession = state.session!
        #expect(afterApplySession.keptDuration < preApplySession.keptDuration)

        // Undo in a single step restores original session completely
        state.undo()
        #expect(state.session?.segments.count == preApplySession.segments.count)
        #expect(abs((state.session?.keptDuration.seconds ?? 0) - preApplySession.keptDuration.seconds) < 0.001)

        // Redo and export with actual Stream Copy (or Smart Cut) and compare exported duration vs plan
        state.redo()
        let outURL = tempDir.appendingPathComponent("silence_removed.mp4")
        let exportPlan = ExportPlanner.makePlan(
            session: state.session!,
            mediaInfo: state.mediaInfo!,
            keyframeIndex: state.keyframeIndex,
            outputURL: outURL,
            ffmpegAvailable: true,
            operation: .singleFile,
            mode: .streamCopy
        )
        #expect(exportPlan.canExport)
        let res = try await StreamCopyExporter().export(
            plan: exportPlan,
            sourceRange: state.session!.sourceRange,
            sourceMediaInfo: state.mediaInfo!,
            onProgress: { _ in }
        )
        #expect(abs(res.verifiedMediaInfo.duration.seconds - exportPlan.plannedOutputDuration.seconds) <= 0.3)
    }

    // MARK: - 03.5 Exact Size-Limit Splitting

    @Test
    func exactSizeLimitSplitEnforcesDiskLimitRollbackContinuityAndAtomicOversizeFailure() async throws {
        let tempDir = try Self.makeTempDir("fastcut-exactsize")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        guard let ffmpeg = ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }
        let runner = ProcessRunner()

        // Create 8-second VBR fixture with 1s GOPs (8 GOPs: low-detail intro + high-motion noise middle + end)
        let srcURL = tempDir.appendingPathComponent("vbr_source.mp4")
        _ = try await runner.run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-hide_banner", "-y",
            "-f", "lavfi", "-i", "color=blue:s=640x360:r=25:d=2",
            "-f", "lavfi", "-i", "testsrc2=s=640x360:r=25:d=6",
            "-filter_complex", "[1:v]noise=alls=80:allf=t+u[hi];[0:v][hi]concat=n=2:v=1:a=0[v]",
            "-f", "lavfi", "-i", "sine=f=660:r=48000:d=8",
            "-map", "[v]", "-map", "2:a",
            "-c:v", "libx264", "-preset", "ultrafast", "-crf", "22", "-g", "25", "-sc_threshold", "0", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-b:a", "96k",
            srcURL.path
        ])

        let probe = MediaProbe()
        let info = try await probe.probe(url: srcURL)
        let kf = try await KeyframeIndex.build(for: srcURL, mediaInfo: info)
        let sourceRange = CMTimeRange(start: .zero, end: info.duration)

        let analyzer = PacketSizeAnalyzer()
        let bins = try await analyzer.buildGOPBins(
            for: srcURL,
            mediaInfo: info,
            sourceRange: sourceRange,
            includedStreamIndices: [0, 1],
            keyframeIndex: kf
        )
        #expect(bins.count >= 6)

        // Choose a target byte limit larger than max single GOP + overhead, but small enough to require >= 3 parts
        let maxSingleGOPBytes = bins.map {
            ContainerOverheadModel.forContainer("mp4").estimatedBytes(payloadBytes: $0.payloadBytes, packetCount: $0.packetCount)
        }.max() ?? 100_000
        let totalSourceSize = info.fileSize ?? 500_000
        let limitBytes = max(maxSingleGOPBytes + 32_768, totalSourceSize / 3)

        let planResult = SplitCalculator.planExactSizeSplit(atoms: bins, targetBytes: limitBytes, containerExtension: "mp4")
        guard case .success(let splitPlan) = planResult else {
            Issue.record("Expected exact size plan to succeed, got \(planResult)")
            return
        }
        #expect(splitPlan.parts.count >= 2)

        let outDir = tempDir.appendingPathComponent("parts", isDirectory: true)
        let exporter = ExactSizeSplitExporter()
        let exportResult = try await exporter.export(
            sourceURL: srcURL,
            mediaInfo: info,
            sourceRange: sourceRange,
            atoms: bins,
            targetBytes: limitBytes,
            outputDirectory: outDir,
            containerExtension: "mp4",
            includedStreamIndices: [0, 1],
            filenameTemplate: "{name}_sz{index}"
        )

        #expect(exportResult.outputURLs.count == exportResult.partSizes.count)
        #expect(exportResult.outputURLs.count >= 2)

        var totalExportedDuration = 0.0
        for (idx, partURL) in exportResult.outputURLs.enumerated() {
            let attrs = try FileManager.default.attributesOfItem(atPath: partURL.path)
            let actualBytes = (attrs[.size] as? NSNumber)?.int64Value ?? Int64.max
            #expect(actualBytes == exportResult.partSizes[idx])
            #expect(actualBytes <= limitBytes) // Strict byte limit on disk!

            let partInfo = try await probe.probe(url: partURL)
            totalExportedDuration += partInfo.duration.seconds
            #expect(partInfo.primaryVideo != nil)
        }
        // Check continuity across parts (~total duration of source)
        #expect(abs(totalExportedDuration - info.duration.seconds) <= 0.35)

        // Rollback test: inject a tight artificially small container overhead model? Better: verify with tight limit equal to max single bin * 0.99
        // Fails BEFORE writing any partial output files when 1 GOP cannot fit in limitBytes!
        let failDir = tempDir.appendingPathComponent("should_stay_empty", isDirectory: true)
        let impossibleLimit = max(Int64(1024), maxSingleGOPBytes / 2)
        await #expect(throws: ExactSizeSplitError.self) {
            _ = try await exporter.export(
                sourceURL: srcURL,
                mediaInfo: info,
                sourceRange: sourceRange,
                atoms: bins,
                targetBytes: impossibleLimit,
                outputDirectory: failDir,
                containerExtension: "mp4",
                includedStreamIndices: [0, 1]
            )
        }
        let leaked = (try? FileManager.default.contentsOfDirectory(at: failDir, includingPropertiesForKeys: nil)) ?? []
        #expect(leaked.isEmpty)

        // Pre-flight destination collision check must fail BEFORE exporting when part 01 already exists
        let collisionDir = tempDir.appendingPathComponent("collision_dir", isDirectory: true)
        try FileManager.default.createDirectory(at: collisionDir, withIntermediateDirectories: true)
        let existingPart = collisionDir.appendingPathComponent("vbr_source_sz01.mp4")
        try Data("KEEP_ME".utf8).write(to: existingPart)
        await #expect(throws: StreamCopyExportError.self) {
            _ = try await exporter.export(
                sourceURL: srcURL,
                mediaInfo: info,
                sourceRange: sourceRange,
                atoms: bins,
                targetBytes: limitBytes,
                outputDirectory: collisionDir,
                containerExtension: "mp4",
                includedStreamIndices: [0, 1],
                filenameTemplate: "{name}_sz{index}"
            )
        }
        #expect(try String(contentsOf: existingPart, encoding: .utf8) == "KEEP_ME")
    }
}
