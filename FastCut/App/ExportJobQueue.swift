import CoreMedia
import Foundation
import Observation

@Observable
@MainActor
public final class ExportJobQueue {
    public enum JobStatus: Equatable, Sendable {
        case queued
        case running(ExportProgress)
        case interrupted(String)
        case completed(outputURLs: [URL], fileSize: Int64)
        case cancelled
        case failed(String)

        public var isActive: Bool {
            switch self {
            case .queued, .running:
                return true
            case .interrupted, .completed, .cancelled, .failed:
                return false
            }
        }

        public var canRetry: Bool {
            switch self {
            case .interrupted, .failed, .cancelled:
                return true
            case .queued, .running, .completed:
                return false
            }
        }
    }

    public enum JobPayload: Sendable {
        case export(
            plan: ExportPlan,
            mediaInfo: MediaInfo,
            keyframeIndex: KeyframeIndex?,
            sourceRange: CMTimeRange
        )
        case exactSizeSplit(
            sourceURL: URL,
            mediaInfo: MediaInfo,
            sourceRange: CMTimeRange,
            atoms: [GOPByteBin],
            targetBytes: Int64,
            outputDirectory: URL,
            containerExtension: String,
            includedStreamIndices: [Int],
            stripMetadata: Bool,
            filenameTemplate: String
        )
        case merge(plan: MergePlan)
        case compilation(plan: CompilationExportPlan)
    }

    public struct Job: Identifiable, Sendable {
        public let id: UUID
        public var title: String
        public let createdAt: Date
        public var attemptCount: Int
        public var status: JobStatus
        public var failureReason: PersistedJobFailureReason?
        public var descriptor: PersistedJobDescriptor
        fileprivate var payload: JobPayload?
        fileprivate var allowModifiedSource: Bool = false
        fileprivate var resolveNameConflict: Bool = false

        fileprivate var allowOverwrite: Bool {
            switch descriptor {
            case .export(let desc): return !desc.protectExistingDestination
            case .merge(let desc): return !desc.protectExistingDestination
            case .compilation(let desc): return !desc.protectExistingDestination
            }
        }

        public init(
            id: UUID = UUID(),
            title: String,
            createdAt: Date = Date(),
            attemptCount: Int = 1,
            status: JobStatus = .queued,
            failureReason: PersistedJobFailureReason? = nil,
            descriptor: PersistedJobDescriptor,
            payload: JobPayload? = nil
        ) {
            self.id = id
            self.title = title
            self.createdAt = createdAt
            self.attemptCount = attemptCount
            self.status = status
            self.failureReason = failureReason
            self.descriptor = descriptor
            self.payload = payload
        }
    }

    private enum PreflightError: Error, LocalizedError, Sendable {
        case validationFailed(String, reason: PersistedJobFailureReason = .other)

        var errorDescription: String? {
            switch self {
            case .validationFailed(let message, _):
                return message
            }
        }

        var failureReason: PersistedJobFailureReason {
            switch self {
            case .validationFailed(_, let reason):
                return reason
            }
        }
    }

    public private(set) var jobs: [Job] = []
    public private(set) var persistenceError: String?
    public var onJobCompleted: (@MainActor (Job) -> Void)?

    private let videoExporter: VideoExporter
    private let merger: StreamCopyMerger
    private let compilationExporter: CompilationExporter
    private let mediaProbe: MediaProbe
    private let diskCache: MediaDiskCache?
    private let store: PersistentQueueStore
    private let freeSpaceProvider: @Sendable (URL) -> Int64?
    private let ffmpegAvailableProvider: @Sendable () -> Bool

    private var workerTask: Task<Void, Never>?
    private var activeTask: Task<ExportResult, Error>?
    private var isPausingForTermination = false
    private var cancellationRequests = Set<UUID>()
    private var removalRequests = Set<UUID>()
    private var persistenceRevision = 0

    public init(
        exporter: StreamCopyExporter = StreamCopyExporter(),
        smartCutExporter: SmartCutExporter = SmartCutExporter(),
        merger: StreamCopyMerger = StreamCopyMerger(),
        compilationExporter: CompilationExporter = CompilationExporter(),
        storageURL: URL? = nil,
        autoStartRecoveredQueued: Bool = true,
        mediaProbe: MediaProbe = MediaProbe(),
        diskCache: MediaDiskCache? = .shared,
        freeSpaceProvider: (@Sendable (URL) -> Int64?)? = nil,
        ffmpegAvailableProvider: @escaping @Sendable () -> Bool = { ToolLocator.locate("ffmpeg") != nil }
    ) {
        self.videoExporter = VideoExporter(streamCopy: exporter, smartCut: smartCutExporter)
        self.merger = merger
        self.compilationExporter = compilationExporter
        self.mediaProbe = mediaProbe
        self.diskCache = diskCache
        self.store = PersistentQueueStore(storageURL: storageURL)
        self.freeSpaceProvider = freeSpaceProvider ?? { url in
            Self.defaultAvailableDiskBytes(at: url)
        }
        self.ffmpegAvailableProvider = ffmpegAvailableProvider

        restorePersistedJobs(autoStartQueued: autoStartRecoveredQueued)
    }

    public var hasActiveJobs: Bool {
        workerTask != nil || jobs.contains { $0.status.isActive }
    }

    public var activeCount: Int {
        jobs.filter { $0.status.isActive }.count
    }

    public var interruptedCount: Int {
        jobs.filter {
            if case .interrupted = $0.status { return true }
            return false
        }.count
    }

    public var failedCount: Int {
        jobs.filter {
            if case .failed = $0.status { return true }
            return false
        }.count
    }

    public var runningJob: Job? {
        jobs.first {
            if case .running = $0.status { return true }
            return false
        }
    }

    @discardableResult
    public func enqueueExport(
        plan: ExportPlan,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        sourceRange: CMTimeRange,
        session: EditSession? = nil,
        segmentFilenameTemplate: String? = nil,
        protectExistingDestination: Bool = false
    ) -> UUID {
        let title = plan.operation == .separateSegments
            ? "\(plan.sourceURL.deletingPathExtension().lastPathComponent) (\(plan.plannedSegments.count) parts)"
            : plan.outputURL.lastPathComponent
        let descriptor = PersistedExportJobDescriptor.make(
            plan: plan,
            mediaInfo: mediaInfo,
            sourceRange: sourceRange,
            session: session,
            protectExistingDestination: protectExistingDestination,
            segmentFilenameTemplate: segmentFilenameTemplate
        )
        let job = Job(
            title: title,
            descriptor: .export(descriptor),
            payload: .export(plan: plan, mediaInfo: mediaInfo, keyframeIndex: keyframeIndex, sourceRange: sourceRange)
        )
        jobs.append(job)
        persistSnapshot()
        startWorkerIfNeeded()
        return job.id
    }

    @discardableResult
    public func enqueueExactSizeSplit(
        sourceURL: URL,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        sourceRange: CMTimeRange,
        session: EditSession,
        atoms: [GOPByteBin],
        targetBytes: Int64,
        outputDirectory: URL,
        containerExtension: String,
        includedStreamIndices: [Int],
        filenameTemplate: String,
        protectExistingDestination: Bool = true
    ) -> UUID {
        let dirURL = URL(fileURLWithPath: outputDirectory.path, isDirectory: true)
        let syntheticPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: dirURL,
            ffmpegAvailable: true,
            operation: .separateSegments,
            mode: .streamCopy,
            outputContainer: OutputContainer(rawValue: containerExtension),
            segmentFilenameTemplate: filenameTemplate
        )
        let descriptor = PersistedExportJobDescriptor.make(
            plan: syntheticPlan,
            mediaInfo: mediaInfo,
            sourceRange: sourceRange,
            session: session,
            protectExistingDestination: protectExistingDestination,
            segmentFilenameTemplate: filenameTemplate,
            maxPartBytes: targetBytes
        )
        let title = "\(sourceURL.deletingPathExtension().lastPathComponent) (Exact Split)"
        let job = Job(
            title: title,
            descriptor: .export(descriptor),
            payload: .exactSizeSplit(
                sourceURL: sourceURL,
                mediaInfo: mediaInfo,
                sourceRange: sourceRange,
                atoms: atoms,
                targetBytes: targetBytes,
                outputDirectory: dirURL,
                containerExtension: containerExtension,
                includedStreamIndices: includedStreamIndices,
                stripMetadata: session.stripMetadata,
                filenameTemplate: filenameTemplate
            )
        )
        jobs.append(job)
        persistSnapshot()
        startWorkerIfNeeded()
        return job.id
    }

    @discardableResult
    public func enqueueMerge(
        plan: MergePlan,
        protectExistingDestination: Bool = false
    ) -> UUID {
        let descriptor = PersistedMergeJobDescriptor.make(
            plan: plan,
            protectExistingDestination: protectExistingDestination
        )
        let job = Job(
            title: plan.outputURL.lastPathComponent,
            descriptor: .merge(descriptor),
            payload: .merge(plan: plan)
        )
        jobs.append(job)
        persistSnapshot()
        startWorkerIfNeeded()
        return job.id
    }

    @discardableResult
    public func enqueueCompilation(
        plan: CompilationExportPlan,
        protectExistingDestination: Bool = false
    ) -> UUID {
        let descriptor = PersistedCompilationJobDescriptor.make(
            plan: plan,
            protectExistingDestination: protectExistingDestination
        )
        let job = Job(
            title: plan.outputURL.lastPathComponent,
            descriptor: .compilation(descriptor),
            payload: .compilation(plan: plan)
        )
        jobs.append(job)
        persistSnapshot()
        startWorkerIfNeeded()
        return job.id
    }

    public func startPending() {
        startWorkerIfNeeded()
    }

    public func retry(
        id: UUID,
        allowModifiedSource: Bool = false,
        resolveNameConflict: Bool = false
    ) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }),
              jobs[idx].status.canRetry else {
            return
        }
        jobs[idx].attemptCount += 1
        jobs[idx].status = .queued
        jobs[idx].failureReason = nil
        jobs[idx].payload = nil
        jobs[idx].allowModifiedSource = allowModifiedSource
        jobs[idx].resolveNameConflict = resolveNameConflict
        switch jobs[idx].descriptor {
        case .export(var exp):
            exp.protectExistingDestination = true
            jobs[idx].descriptor = .export(exp)
        case .merge(var mrg):
            mrg.protectExistingDestination = true
            jobs[idx].descriptor = .merge(mrg)
        case .compilation(var comp):
            comp.protectExistingDestination = true
            jobs[idx].descriptor = .compilation(comp)
        }
        persistSnapshot()
        startWorkerIfNeeded()
    }

    public func retryAllRecoverable() {
        var anyQueued = false
        for idx in jobs.indices where jobs[idx].status.canRetry {
            jobs[idx].attemptCount += 1
            jobs[idx].status = .queued
            jobs[idx].failureReason = nil
            jobs[idx].payload = nil
            jobs[idx].allowModifiedSource = false
            jobs[idx].resolveNameConflict = false
            switch jobs[idx].descriptor {
            case .export(var exp):
                exp.protectExistingDestination = true
                jobs[idx].descriptor = .export(exp)
            case .merge(var mrg):
                mrg.protectExistingDestination = true
                jobs[idx].descriptor = .merge(mrg)
            case .compilation(var comp):
                comp.protectExistingDestination = true
                jobs[idx].descriptor = .compilation(comp)
            }
            anyQueued = true
        }
        if anyQueued {
            persistSnapshot()
            startWorkerIfNeeded()
        }
    }

    public func cancel(id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        switch jobs[idx].status {
        case .queued:
            jobs[idx].status = .cancelled
            persistSnapshot()
        case .running:
            cancellationRequests.insert(id)
            activeTask?.cancel()
        case .interrupted, .completed, .cancelled, .failed:
            break
        }
    }

    public func remove(id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        if case .running = job.status {
            // Keep the worker visible until FFmpeg has stopped and cleaned up.
            removalRequests.insert(id)
            cancel(id: id)
            return
        }
        jobs.removeAll { $0.id == id }
        persistSnapshot()
    }

    public func clearFinished() {
        jobs.removeAll { !$0.status.isActive }
        persistSnapshot()
    }

    public func cancelAllAndWait() async {
        for idx in jobs.indices where jobs[idx].status == .queued {
            jobs[idx].status = .cancelled
        }
        if let runningJob {
            cancellationRequests.insert(runningJob.id)
        }
        persistSnapshot()
        activeTask?.cancel()
        await workerTask?.value
    }

    public func pauseActiveForTermination() async {
        isPausingForTermination = true
        for idx in jobs.indices {
            if case .running = jobs[idx].status {
                jobs[idx].status = .interrupted("Paused before completion when FastCut quit. Retry to run from the beginning.")
            }
        }
        persistSnapshot()
        activeTask?.cancel()
        await workerTask?.value
        isPausingForTermination = false
        persistSnapshot()
    }

    // MARK: - Persistence & Recovery

    private func restorePersistedJobs(autoStartQueued: Bool) {
        guard let snapshot = store.load() else { return }
        var restored: [Job] = []
        var mutated = false

        for item in snapshot.jobs {
            var status: JobStatus
            switch item.state {
            case .queued:
                status = .queued
            case .running:
                status = .interrupted("Interrupted when FastCut closed unexpectedly. Retry to run from the beginning.")
                mutated = true
            case .interrupted(let message):
                status = .interrupted(message)
            case .completed(let outputPaths, let fileSize):
                status = .completed(outputURLs: outputPaths.map { URL(fileURLWithPath: $0) }, fileSize: fileSize)
            case .cancelled:
                status = .cancelled
            case .failed(let message):
                status = .failed(message)
            }

            var descriptor = item.descriptor
            switch descriptor {
            case .export(var exp):
                if !exp.protectExistingDestination {
                    exp.protectExistingDestination = true
                    mutated = true
                }
                descriptor = .export(exp)
            case .merge(var mrg):
                if !mrg.protectExistingDestination {
                    mrg.protectExistingDestination = true
                    mutated = true
                }
                descriptor = .merge(mrg)
            case .compilation(var comp):
                if !comp.protectExistingDestination {
                    comp.protectExistingDestination = true
                    mutated = true
                }
                descriptor = .compilation(comp)
            }

            restored.append(
                Job(
                    id: item.id,
                    title: item.title,
                    createdAt: item.createdAt,
                    attemptCount: max(1, item.attemptCount),
                    status: status,
                    failureReason: item.failureReason,
                    descriptor: descriptor,
                    payload: nil
                )
            )
        }

        jobs = restored
        if mutated {
            persistSnapshot()
        }
        if autoStartQueued && jobs.contains(where: { $0.status == .queued }) {
            startWorkerIfNeeded()
        }
    }

    private func snapshot() -> PersistedQueueSnapshot {
        let persistedJobs = jobs.map { job in
            let state: PersistedJobState
            switch job.status {
            case .queued:
                state = .queued
            case .running:
                state = .running
            case .interrupted(let message):
                state = .interrupted(message)
            case .completed(let urls, let fileSize):
                state = .completed(outputPaths: urls.map(\.path), fileSize: fileSize)
            case .cancelled:
                state = .cancelled
            case .failed(let message):
                state = .failed(message)
            }
            return PersistedQueueJob(
                id: job.id,
                title: job.title,
                createdAt: job.createdAt,
                attemptCount: job.attemptCount,
                state: state,
                failureReason: job.failureReason,
                descriptor: job.descriptor
            )
        }
        return PersistedQueueSnapshot(jobs: persistedJobs)
    }

    // User actions retain synchronous durability. Worker state transitions write
    // on the same serial I/O queue and wait without blocking the main actor.
    private func persistSnapshot() {
        guard store.storageURL != nil else { return }
        persistenceRevision += 1
        persistenceError = store.save(snapshot())
    }

    private func persistWorkerSnapshot() async {
        guard store.storageURL != nil else { return }
        persistenceRevision += 1
        let revision = persistenceRevision
        let snapshot = snapshot()
        let error: String? = await withCheckedContinuation { continuation in
            store.saveInBackground(snapshot) { error in
                continuation.resume(returning: error)
            }
        }
        if persistenceRevision == revision {
            persistenceError = error
        }
    }

    // MARK: - Worker Execution

    private func startWorkerIfNeeded() {
        guard workerTask == nil, !isPausingForTermination else { return }
        workerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !self.isPausingForTermination,
                  let nextIndex = self.jobs.firstIndex(where: { $0.status == .queued }) {
                let job = self.jobs[nextIndex]
                let initialProgress = ExportProgress(
                    fractionCompleted: 0,
                    stageDescription: job.payload == nil ? "Validating sources & destination…" : "Starting…",
                    currentSegment: 1,
                    totalSegments: 1
                )
                self.jobs[nextIndex].status = .running(initialProgress)
                await self.persistWorkerSnapshot()

                let updates = QueueProgressBuffer()
                let onProgress: @Sendable (ExportProgress) -> Void = { [weak self, jobID = job.id, attempt = job.attemptCount] update in
                    guard updates.submit(update) else { return }
                    Task { @MainActor [weak self] in
                        if let progress = updates.take() {
                            self?.updateProgress(jobID: jobID, attempt: attempt, progress: progress)
                        }
                    }
                }

                let status: JobStatus
                var failureReason: PersistedJobFailureReason? = nil
                do {
                    guard !self.isPausingForTermination, !self.cancellationRequests.contains(job.id) else {
                        throw CancellationError()
                    }
                    let task = Task.detached(priority: .userInitiated) { [self] in
                        try await self.runJob(job, onProgress: onProgress)
                    }
                    self.activeTask = task
                    let result = try await task.value
                    status = .completed(outputURLs: result.outputURLs, fileSize: result.fileSize)
                } catch is CancellationError, ProcessError.cancelled {
                    if self.isPausingForTermination {
                        status = .interrupted("Paused before completion when FastCut quit. Retry to run from the beginning.")
                    } else {
                        status = .cancelled
                    }
                } catch let preflight as PreflightError {
                    failureReason = preflight.failureReason
                    status = .failed(preflight.localizedDescription)
                } catch StreamCopyExportError.destinationExists(let url) {
                    failureReason = .destinationExists
                    status = .failed(StreamCopyExportError.destinationExists(url).localizedDescription)
                } catch {
                    failureReason = .other
                    status = .failed(error.localizedDescription)
                }

                self.activeTask = nil
                self.cancellationRequests.remove(job.id)
                if self.removalRequests.remove(job.id) != nil {
                    self.jobs.removeAll { $0.id == job.id }
                    await self.persistWorkerSnapshot()
                } else if let idx = self.jobs.firstIndex(where: { $0.id == job.id }) {
                    self.jobs[idx].status = status
                    self.jobs[idx].failureReason = failureReason
                    await self.persistWorkerSnapshot()
                    if status != .cancelled, !self.isPausingForTermination,
                       let current = self.jobs.first(where: { $0.id == job.id }),
                       current.attemptCount == job.attemptCount, current.status == status {
                        self.onJobCompleted?(current)
                    }
                }
            }
            self.workerTask = nil
        }
    }

    private nonisolated func runJob(
        _ job: Job,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportResult {
        try Task.checkCancellation()
        try validateInputs(job.descriptor, allowModifiedSource: job.allowModifiedSource)
        let resolvedPayload: JobPayload
        if let existing = job.payload {
            try self.validateLivePayloadDestination(existing, descriptor: job.descriptor, resolveConflict: job.resolveNameConflict)
            resolvedPayload = existing
        } else {
            resolvedPayload = try await self.preflightValidate(
                descriptor: job.descriptor,
                resolveNameConflict: job.resolveNameConflict
            )
            try validateInputs(job.descriptor, allowModifiedSource: job.allowModifiedSource)
        }

        try Task.checkCancellation()
        switch resolvedPayload {
        case .export(let plan, let mediaInfo, let keyframeIndex, let sourceRange):
            return try await self.videoExporter.export(
                plan: plan,
                mediaInfo: mediaInfo,
                keyframeIndex: keyframeIndex,
                sourceRange: sourceRange,
                allowOverwrite: job.allowOverwrite,
                onProgress: onProgress
            )
        case .exactSizeSplit(
            let sourceURL,
            let mediaInfo,
            let sourceRange,
            let atoms,
            let targetBytes,
            let outputDirectory,
            let containerExtension,
            let includedStreamIndices,
            let stripMetadata,
            let filenameTemplate
        ):
            let exporter = ExactSizeSplitExporter()
            let result = try await exporter.export(
                sourceURL: sourceURL,
                mediaInfo: mediaInfo,
                sourceRange: sourceRange,
                atoms: atoms,
                targetBytes: targetBytes,
                outputDirectory: outputDirectory,
                containerExtension: containerExtension,
                includedStreamIndices: includedStreamIndices,
                stripMetadata: stripMetadata,
                filenameTemplate: filenameTemplate,
                onProgress: onProgress
            )
            return ExportResult(
                outputURL: result.outputURLs[0],
                outputURLs: result.outputURLs,
                verifiedMediaInfo: mediaInfo,
                fileSize: result.partSizes.reduce(0, +)
            )
        case .merge(let plan):
            return try await self.merger.merge(plan: plan, allowOverwrite: job.allowOverwrite, onProgress: onProgress)
        case .compilation(let plan):
            return try await self.compilationExporter.export(plan: plan, allowOverwrite: job.allowOverwrite, onProgress: onProgress)
        }
    }

    private func updateProgress(jobID: UUID, attempt: Int, progress: ExportProgress) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }),
              jobs[idx].attemptCount == attempt, !cancellationRequests.contains(jobID),
              case .running = jobs[idx].status else {
            return
        }
        jobs[idx].status = .running(progress)
    }

    // MARK: - Pre-flight Validation

    private nonisolated func validateLivePayloadDestination(
        _ payload: JobPayload,
        descriptor: PersistedJobDescriptor,
        resolveConflict: Bool
    ) throws {
        switch (payload, descriptor) {
        case (.export(let plan, _, _, _), .export(let desc)):
            try checkDestinationParentAvailable(for: plan.outputURL)
            if desc.protectExistingDestination && !resolveConflict,
               let existing = OutputFiles.firstExisting(plan.outputFileURLs) {
                throw StreamCopyExportError.destinationExists(existing)
            }
            try checkExportDiskSpace(plan)
        case (.exactSizeSplit(_, let mediaInfo, _, _, let targetBytes, let outputDir, _, _, _, _), .export):
            try checkDestinationParentAvailable(for: outputDir)
            // ExactSizeSplitExporter validates the actual generated filenames.
            try checkEstimatedDiskSpace(for: outputDir, estimated: mediaInfo.fileSize, additional: targetBytes)
        case (.merge(let plan), .merge(let desc)):
            try checkDestinationParentAvailable(for: plan.outputURL)
            if desc.protectExistingDestination && !resolveConflict,
               let existing = OutputFiles.firstExisting([plan.outputURL]) {
                throw StreamCopyExportError.destinationExists(existing)
            }
            try checkEstimatedDiskSpace(for: plan.outputURL, estimated: plan.estimatedOutputBytes, multiplier: 1.25)
        case (.compilation(let plan), .compilation(let desc)):
            try checkDestinationParentAvailable(for: plan.outputURL)
            if desc.protectExistingDestination && !resolveConflict,
               let existing = OutputFiles.firstExisting([plan.outputURL]) {
                throw StreamCopyExportError.destinationExists(existing)
            }
            try checkEstimatedDiskSpace(for: plan.outputURL, estimated: plan.estimatedOutputBytes, multiplier: 2.15)
        default:
            break
        }
    }

    private nonisolated func validateInputs(_ descriptor: PersistedJobDescriptor, allowModifiedSource: Bool) throws {
        func check(_ path: String, _ role: String, _ identity: CacheFileIdentity?) throws {
            try Task.checkCancellation()
            let url = URL(fileURLWithPath: path).standardizedFileURL
            try checkFileAvailable(url: url, role: role)
            if !allowModifiedSource, let identity, CacheFileIdentity.compute(for: url) != identity {
                throw PreflightError.validationFailed(
                    "\(role) “\(url.lastPathComponent)” changed since this job was queued. Use “Retry Anyway” to re-run with the updated file.",
                    reason: .sourceModified
                )
            }
        }

        switch descriptor {
        case .export(let desc):
            try check(desc.sourcePath, "Source file", desc.sourceIdentity)
            if let path = desc.externalAudioPath { try check(path, "External audio", desc.externalAudioIdentity) }
            if let path = desc.externalSubtitlePath { try check(path, "External subtitle", desc.externalSubtitleIdentity) }
        case .merge(let desc):
            for (index, path) in desc.clipPaths.enumerated() {
                let identity = index < desc.clipIdentities.count ? desc.clipIdentities[index] : nil
                try check(path, "Merge clip #\(index + 1)", identity)
            }
        case .compilation(let desc):
            for (index, clip) in desc.clips.enumerated() {
                try check(clip.sourcePath, "Compilation clip #\(index + 1)", clip.sourceIdentity)
                if let path = clip.externalAudioPath { try check(path, "External audio", clip.externalAudioIdentity) }
            }
        }
    }

    private nonisolated func preflightValidate(
        descriptor: PersistedJobDescriptor,
        resolveNameConflict: Bool
    ) async throws -> JobPayload {
        guard ffmpegAvailableProvider() else {
            throw PreflightError.validationFailed("FFmpeg executable was not found.")
        }

        switch descriptor {
        case .export(let desc):
            return try await preflightExport(
                descriptor: desc,
                resolveNameConflict: resolveNameConflict
            )
        case .merge(let desc):
            return try await preflightMerge(
                descriptor: desc,
                resolveNameConflict: resolveNameConflict
            )
        case .compilation(let desc):
            return try await preflightCompilation(
                descriptor: desc,
                resolveNameConflict: resolveNameConflict
            )
        }
    }

    private nonisolated func preflightExport(
        descriptor: PersistedExportJobDescriptor,
        resolveNameConflict: Bool
    ) async throws -> JobPayload {
        let sourceURL = URL(fileURLWithPath: descriptor.sourcePath).standardizedFileURL
        let operation = ExportOperation(rawValue: descriptor.operation) ?? .singleFile
        let mode = ExportMode(rawValue: descriptor.mode) ?? .streamCopy
        let mediaInfo = try await mediaProbe.probe(
            url: sourceURL,
            includeAudioPackets: mode == .audioConvert || operation == .remuxOnly ? false : (operation == .extractAudio ? true : nil)
        )
        var session = descriptor.toEditSession()
        let effectiveDuration = mediaInfo.duration > .zero ? mediaInfo.duration : session.duration
        if effectiveDuration > .zero {
            session = session.withSourceDuration(effectiveDuration)
        }

        let externalAudioInfo: MediaInfo?
        if let extAudioURL = session.externalAudioURL {
            externalAudioInfo = try await mediaProbe.probe(url: extAudioURL, includeAudioPackets: false)
        } else {
            externalAudioInfo = nil
        }

        let outputContainer = OutputContainer(rawValue: descriptor.outputContainer)

        let isAudioExport = mediaInfo.isAudioOnly || operation == .extractAudio || mode == .audioConvert
        let needsKeyframes = !isAudioExport && ((descriptor.maxPartBytes ?? 0) > 0 || (operation != .remuxOnly && session.orderedSegments.contains { seg in
            !seg.start.isApproximatelyEqual(to: session.sourceRange.start)
                || !seg.end.isApproximatelyEqual(to: session.sourceRange.end)
        }))
        var keyframeIndex: KeyframeIndex? = nil
        if !isAudioExport && (needsKeyframes || mode == .smartCutExperimental) {
            if let diskCache, let cached = await diskCache.loadKeyframeIndex(for: sourceURL, mediaInfo: mediaInfo) {
                keyframeIndex = cached
            } else {
                let built = try await KeyframeIndex.build(for: sourceURL, mediaInfo: mediaInfo)
                if let diskCache {
                    await diskCache.storeKeyframeIndex(built, for: sourceURL, mediaInfo: mediaInfo)
                }
                keyframeIndex = built
            }
        }

        var outputURL = URL(fileURLWithPath: descriptor.outputPath)
        if operation == .separateSegments {
            outputURL = URL(fileURLWithPath: outputURL.path, isDirectory: true)
        }
        try checkDestinationParentAvailable(for: outputURL)

        var effectiveTemplate = descriptor.segmentFilenameTemplate
        var plan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: outputURL,
            ffmpegAvailable: true,
            operation: operation,
            mode: mode,
            outputContainer: outputContainer,
            segmentFilenameTemplate: effectiveTemplate,
            externalAudioInfo: externalAudioInfo,
            audioConversion: descriptor.audioConversion
        )

        if let maxPartBytes = descriptor.maxPartBytes, maxPartBytes > 0 {
            guard let kf = keyframeIndex, !kf.isEmpty else {
                throw PreflightError.validationFailed(ExactSizeSplitError.missingKeyframeIndex.localizedDescription)
            }
            let template = effectiveTemplate ?? "{name}_part{index}"
            let included = plan.includedStreamIndices.filter { $0 < 10_000 }
            let atoms = try await PacketSizeAnalyzer().buildGOPBins(
                for: sourceURL,
                mediaInfo: mediaInfo,
                sourceRange: session.sourceRange,
                includedStreamIndices: Set(included),
                keyframeIndex: kf
            )
            if case .success(let previewPlan) = SplitCalculator.planExactSizeSplit(
                atoms: atoms,
                targetBytes: maxPartBytes,
                containerExtension: plan.containerExtension
            ) {
                let stem = sourceURL.deletingPathExtension().lastPathComponent
                let candidateURLs = previewPlan.parts.enumerated().map { idx, part in
                    let filename = AppSettings.renderFilename(
                        template: template,
                        sourceStem: stem,
                        index: idx + 1,
                        label: nil,
                        start: part.range.start,
                        end: part.range.end,
                        ext: plan.containerExtension
                    )
                    return outputURL.appendingPathComponent(filename)
                }
                if let collision = OutputFiles.firstExisting(candidateURLs) {
                    if resolveNameConflict {
                        let stamp = Int(Date().timeIntervalSince1970)
                        effectiveTemplate = "\(template)_retry\(stamp)"
                    } else if descriptor.protectExistingDestination {
                        throw PreflightError.validationFailed(
                            "Segment destination “\(collision.lastPathComponent)” already exists.",
                            reason: .destinationExists
                        )
                    }
                }
            }
            try checkEstimatedDiskSpace(for: outputURL, estimated: plan.estimatedOutputBytes, additional: maxPartBytes)
            return .exactSizeSplit(
                sourceURL: sourceURL,
                mediaInfo: mediaInfo,
                sourceRange: session.sourceRange,
                atoms: atoms,
                targetBytes: maxPartBytes,
                outputDirectory: outputURL,
                containerExtension: plan.containerExtension,
                includedStreamIndices: included,
                stripMetadata: session.stripMetadata,
                filenameTemplate: effectiveTemplate ?? "{name}_part{index}"
            )
        }

        if operation != .separateSegments {
            let candidateOut = plan.outputURL
            if OutputFiles.firstExisting([candidateOut]) != nil {
                if resolveNameConflict {
                    outputURL = ExportCoordinator.uniqueURL(candidateOut)
                    plan = ExportPlanner.makePlan(
                        session: session,
                        mediaInfo: mediaInfo,
                        keyframeIndex: keyframeIndex,
                        outputURL: outputURL,
                        ffmpegAvailable: true,
                        operation: operation,
                        mode: mode,
                        outputContainer: outputContainer,
                        segmentFilenameTemplate: effectiveTemplate,
                        externalAudioInfo: externalAudioInfo,
                        audioConversion: descriptor.audioConversion
                    )
                } else if descriptor.protectExistingDestination {
                    throw PreflightError.validationFailed(
                        "Destination file “\(candidateOut.lastPathComponent)” already exists. Use “Retry New Name” to save alongside it.",
                        reason: .destinationExists
                    )
                }
            }
        } else if let collision = OutputFiles.firstExisting(plan.outputFileURLs) {
            if resolveNameConflict {
                let baseTemplate = effectiveTemplate ?? "{name}_part{index}"
                let stamp = Int(Date().timeIntervalSince1970)
                effectiveTemplate = "\(baseTemplate)_retry\(stamp)"
                plan = ExportPlanner.makePlan(
                    session: session,
                    mediaInfo: mediaInfo,
                    keyframeIndex: keyframeIndex,
                    outputURL: outputURL,
                    ffmpegAvailable: true,
                    operation: operation,
                    mode: mode,
                    outputContainer: outputContainer,
                    segmentFilenameTemplate: effectiveTemplate,
                    externalAudioInfo: externalAudioInfo,
                    audioConversion: descriptor.audioConversion
                )
            } else {
                throw PreflightError.validationFailed(
                    "Segment destination “\(collision.lastPathComponent)” already exists.",
                    reason: .destinationExists
                )
            }
        }

        if !plan.canExport {
            if case .destinationExists(let url)? = plan.blockingIssues.first {
                throw StreamCopyExportError.destinationExists(url)
            }
            let reason = plan.blockingIssues.first?.message ?? "Export plan is no longer valid."
            throw PreflightError.validationFailed(reason)
        }

        try checkExportDiskSpace(plan)

        return .export(plan: plan, mediaInfo: mediaInfo, keyframeIndex: keyframeIndex, sourceRange: session.sourceRange)
    }

    private nonisolated func preflightMerge(
        descriptor: PersistedMergeJobDescriptor,
        resolveNameConflict: Bool
    ) async throws -> JobPayload {
        var clips: [MergeClip] = []
        for path in descriptor.clipPaths {
            try Task.checkCancellation()
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let info = try await mediaProbe.probe(url: url, includeAudioPackets: false)
            clips.append(MergeClip(url: url, mediaInfo: info))
        }

        var outputURL = URL(fileURLWithPath: descriptor.outputPath)
        try checkDestinationParentAvailable(for: outputURL)

        if OutputFiles.firstExisting([outputURL]) != nil {
            if resolveNameConflict {
                outputURL = ExportCoordinator.uniqueURL(outputURL)
            } else if descriptor.protectExistingDestination {
                throw PreflightError.validationFailed(
                    "Destination file “\(outputURL.lastPathComponent)” already exists. Use “Retry New Name” to save alongside it.",
                    reason: .destinationExists
                )
            }
        }

        let plan = MergePlanner.makePlan(
            clips: clips,
            outputURL: outputURL,
            ffmpegAvailable: true
        )
        if !plan.canMerge {
            let reason = plan.blockingIssues.first?.message ?? "Merge plan is no longer compatible."
            throw PreflightError.validationFailed(reason)
        }

        try checkEstimatedDiskSpace(for: outputURL, estimated: plan.estimatedOutputBytes, multiplier: 1.25)

        return .merge(plan: plan)
    }

    private nonisolated func preflightCompilation(
        descriptor: PersistedCompilationJobDescriptor,
        resolveNameConflict: Bool
    ) async throws -> JobPayload {
        var clips: [CompilationClip] = []
        for clipDesc in descriptor.clips {
            try Task.checkCancellation()
            let url = URL(fileURLWithPath: clipDesc.sourcePath).standardizedFileURL
            let info = try await mediaProbe.probe(url: url, includeAudioPackets: false)
            let session = clipDesc.toEditSession(resolvedURL: url, fallbackDuration: info.duration)
            var clip = CompilationClip(
                url: url,
                isIncluded: true,
                mediaInfo: info,
                session: session,
                recordedDate: clipDesc.recordedDate ?? info.metadata.creationDate
            )
            if descriptor.exportMode == .streamCopy && clip.requiresKeyframeIndex {
                if let diskCache, let cached = await diskCache.loadKeyframeIndex(for: url, mediaInfo: info),
                   cached.isVerifiedForExport, cached.isComplete, !cached.isEmpty {
                    clip.keyframeIndex = cached
                } else {
                    let index = try await KeyframeIndex.build(for: url, mediaInfo: info)
                    clip.keyframeIndex = index
                    if let diskCache, index.isComplete, index.isVerifiedForExport {
                        await diskCache.storeKeyframeIndex(index, for: url, mediaInfo: info)
                    }
                }
            }
            clips.append(clip)
        }

        var outputURL = URL(fileURLWithPath: descriptor.outputPath)
        try checkDestinationParentAvailable(for: outputURL)

        if OutputFiles.firstExisting([outputURL]) != nil {
            if resolveNameConflict {
                outputURL = ExportCoordinator.uniqueURL(outputURL)
            } else if descriptor.protectExistingDestination {
                throw PreflightError.validationFailed(
                    "Destination file “\(outputURL.lastPathComponent)” already exists. Use “Retry New Name” to save alongside it.",
                    reason: .destinationExists
                )
            }
        }

        let plan = CompilationPlanner.makePlan(
            clips: clips,
            outputURL: outputURL,
            exportMode: descriptor.exportMode,
            chapterMode: descriptor.chapterMode,
            normalization: descriptor.normalization,
            ffmpegAvailable: true,
            additionalProtectedInputURLs: (descriptor.protectedInputPaths ?? []).map { URL(fileURLWithPath: $0) }
        )
        if !plan.canExport {
            let reason = plan.generalBlockingIssues.first
                ?? plan.blockingStreamCopyIssues.first?.message
                ?? "Compilation plan is no longer valid."
            throw PreflightError.validationFailed(reason)
        }

        try checkEstimatedDiskSpace(for: outputURL, estimated: plan.estimatedOutputBytes, multiplier: 2.15)

        return .compilation(plan: plan)
    }

    private nonisolated func checkFileAvailable(url: URL, role: String) throws {
        if let volumeName = Self.missingExternalVolumeName(for: url) {
            throw PreflightError.validationFailed(
                "\(role) “\(url.lastPathComponent)” is on disconnected volume “\(volumeName)”.",
                reason: .missingVolume
            )
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue, FileManager.default.isReadableFile(atPath: url.path) else {
            throw PreflightError.validationFailed("\(role) “\(url.lastPathComponent)” is missing or unreadable at \(url.path).")
        }
    }

    private nonisolated func checkDestinationParentAvailable(for destinationURL: URL) throws {
        if let volumeName = Self.missingExternalVolumeName(for: destinationURL) {
            throw PreflightError.validationFailed(
                "Destination volume “\(volumeName)” is disconnected or unavailable.",
                reason: .missingVolume
            )
        }
        let targetDir = destinationURL.hasDirectoryPath
            ? destinationURL
            : destinationURL.deletingLastPathComponent()
        if targetDir.path.hasPrefix("/Volumes/"),
           let volumeName = Self.missingExternalVolumeName(for: targetDir) {
            throw PreflightError.validationFailed(
                "Destination volume “\(volumeName)” is disconnected.",
                reason: .missingVolume
            )
        }
    }

    private nonisolated func checkExportDiskSpace(_ plan: ExportPlan) throws {
        let multiplier = (plan.requiresConcatenation || plan.mode == .smartCutExperimental) ? 2.15 : 1.15
        try checkEstimatedDiskSpace(for: plan.outputURL, estimated: plan.estimatedOutputBytes, multiplier: multiplier)
    }

    private nonisolated func checkEstimatedDiskSpace(
        for destinationURL: URL, estimated: Int64?, multiplier: Double = 1, additional: Int64 = 0
    ) throws {
        guard let estimated, estimated > 0 else { return }
        let bytes = Double(estimated) * multiplier + Double(max(0, additional)) + 16 * 1024 * 1024
        let required = bytes >= Double(Int64.max) ? Int64.max : Int64(bytes.rounded(.up))
        try checkDiskSpace(for: destinationURL, requiredBytes: required)
    }

    private nonisolated func checkDiskSpace(for destinationURL: URL, requiredBytes: Int64) throws {
        let probeURL = nearestExistingDirectory(for: destinationURL)
        guard let available = freeSpaceProvider(probeURL) else { return }
        if available < requiredBytes {
            let formatter = ByteCountFormatter()
            formatter.allowedUnits = [.useMB, .useGB]
            formatter.countStyle = .file
            let availStr = formatter.string(fromByteCount: available)
            let reqStr = formatter.string(fromByteCount: requiredBytes)
            throw PreflightError.validationFailed(
                "Insufficient free disk space in “\(probeURL.lastPathComponent)” (\(availStr) available, ~\(reqStr) required).",
                reason: .insufficientSpace
            )
        }
    }

    private nonisolated func nearestExistingDirectory(for url: URL) -> URL {
        var candidate = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
        let fm = FileManager.default
        while !fm.fileExists(atPath: candidate.path) && candidate.path != "/" {
            candidate = candidate.deletingLastPathComponent()
        }
        return candidate
    }

    private nonisolated static func missingExternalVolumeName(for url: URL) -> String? {
        let comps = url.standardizedFileURL.pathComponents
        guard comps.count >= 3, comps[1] == "Volumes" else { return nil }
        let volumeName = comps[2]
        let volumeRoot = "/Volumes/\(volumeName)"
        return FileManager.default.fileExists(atPath: volumeRoot) ? nil : volumeName
    }

    private nonisolated static func defaultAvailableDiskBytes(at url: URL) -> Int64? {
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let standard = values.volumeAvailableCapacity {
            return Int64(standard)
        }
        return nil
    }
}


/// At most one main-actor delivery per job is queued at any time.
private final class QueueProgressBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: ExportProgress?
    private var deliveryScheduled = false

    func submit(_ progress: ExportProgress) -> Bool {
        lock.withLock {
            latest = progress
            guard !deliveryScheduled else { return false }
            deliveryScheduled = true
            return true
        }
    }

    func take() -> ExportProgress? {
        lock.withLock {
            defer {
                latest = nil
                deliveryScheduled = false
            }
            return latest
        }
    }
}
