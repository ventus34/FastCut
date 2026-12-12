import CoreMedia
import Foundation
import Observation

@Observable
@MainActor
public final class ExportJobQueue {
    public enum JobStatus: Equatable, Sendable {
        case queued
        case running(ExportProgress)
        case completed(outputURLs: [URL], fileSize: Int64)
        case cancelled
        case failed(String)

        public var isActive: Bool {
            switch self {
            case .queued, .running:
                return true
            case .completed, .cancelled, .failed:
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
        case merge(plan: MergePlan)
    }

    public struct Job: Identifiable {
        public let id: UUID
        public let title: String
        public let createdAt: Date
        public var status: JobStatus
        fileprivate let payload: JobPayload

        public init(
            id: UUID = UUID(),
            title: String,
            createdAt: Date = Date(),
            status: JobStatus = .queued,
            payload: JobPayload
        ) {
            self.id = id
            self.title = title
            self.createdAt = createdAt
            self.status = status
            self.payload = payload
        }
    }

    public private(set) var jobs: [Job] = []
    public var onJobCompleted: (@MainActor (Job) -> Void)?

    private let exporter: StreamCopyExporter
    private let smartCutExporter: SmartCutExporter
    private let merger: StreamCopyMerger
    private var workerTask: Task<Void, Never>?
    private var activeJobID: UUID?
    private var activeTask: Task<ExportResult, Error>?

    public init(
        exporter: StreamCopyExporter = StreamCopyExporter(),
        smartCutExporter: SmartCutExporter = SmartCutExporter(),
        merger: StreamCopyMerger = StreamCopyMerger()
    ) {
        self.exporter = exporter
        self.smartCutExporter = smartCutExporter
        self.merger = merger
    }

    public var hasActiveJobs: Bool {
        jobs.contains { $0.status.isActive }
    }

    public var activeCount: Int {
        jobs.filter { $0.status.isActive }.count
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
        sourceRange: CMTimeRange
    ) -> UUID {
        let title = plan.operation == .separateSegments
            ? "\(plan.sourceURL.deletingPathExtension().lastPathComponent) (\(plan.plannedSegments.count) parts)"
            : plan.outputURL.lastPathComponent
        let job = Job(
            title: title,
            payload: .export(plan: plan, mediaInfo: mediaInfo, keyframeIndex: keyframeIndex, sourceRange: sourceRange)
        )
        jobs.append(job)
        startWorkerIfNeeded()
        return job.id
    }

    @discardableResult
    public func enqueueMerge(plan: MergePlan) -> UUID {
        let job = Job(
            title: plan.outputURL.lastPathComponent,
            payload: .merge(plan: plan)
        )
        jobs.append(job)
        startWorkerIfNeeded()
        return job.id
    }

    public func cancel(id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        switch jobs[idx].status {
        case .queued:
            jobs[idx].status = .cancelled
        case .running:
            if activeJobID == id {
                activeTask?.cancel()
            }
        case .completed, .cancelled, .failed:
            break
        }
    }

    public func remove(id: UUID) {
        cancel(id: id)
        jobs.removeAll { $0.id == id && !$0.status.isActive }
    }

    public func clearFinished() {
        jobs.removeAll { !$0.status.isActive }
    }

    public func cancelAllAndWait() async {
        for idx in jobs.indices where jobs[idx].status == .queued {
            jobs[idx].status = .cancelled
        }
        activeTask?.cancel()
        await workerTask?.value
    }

    private func startWorkerIfNeeded() {
        guard workerTask == nil else { return }
        workerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while let nextIndex = self.jobs.firstIndex(where: { $0.status == .queued }) {
                let job = self.jobs[nextIndex]
                self.activeJobID = job.id
                let initialProgress = ExportProgress(
                    fractionCompleted: 0,
                    stageDescription: "Starting…",
                    currentSegment: 1,
                    totalSegments: 1
                )
                self.jobs[nextIndex].status = .running(initialProgress)

                let task = Task<ExportResult, Error> { [weak self] in
                    guard let self else { throw CancellationError() }
                    switch job.payload {
                    case .export(let plan, let mediaInfo, let keyframeIndex, let sourceRange):
                        if plan.mode == .smartCutExperimental {
                            return try await self.smartCutExporter.export(
                                plan: plan,
                                mediaInfo: mediaInfo,
                                keyframeIndex: keyframeIndex,
                                sourceRange: sourceRange
                            ) { [weak self] update in
                                Task { @MainActor [weak self] in
                                    self?.updateProgress(jobID: job.id, progress: update)
                                }
                            }
                        } else {
                            return try await self.exporter.export(
                                plan: plan,
                                sourceRange: sourceRange,
                                sourceMediaInfo: mediaInfo
                            ) { [weak self] update in
                                Task { @MainActor [weak self] in
                                    self?.updateProgress(jobID: job.id, progress: update)
                                }
                            }
                        }
                    case .merge(let plan):
                        return try await self.merger.merge(plan: plan) { [weak self] update in
                            Task { @MainActor [weak self] in
                                self?.updateProgress(jobID: job.id, progress: update)
                            }
                        }
                    }
                }
                self.activeTask = task

                do {
                    let result = try await task.value
                    if let idx = self.jobs.firstIndex(where: { $0.id == job.id }) {
                        self.jobs[idx].status = .completed(outputURLs: result.outputURLs, fileSize: result.fileSize)
                        self.onJobCompleted?(self.jobs[idx])
                    }
                } catch is CancellationError {
                    if let idx = self.jobs.firstIndex(where: { $0.id == job.id }) {
                        self.jobs[idx].status = .cancelled
                    }
                } catch let procErr as ProcessError where Self.isCancelledProcessError(procErr) {
                    if let idx = self.jobs.firstIndex(where: { $0.id == job.id }) {
                        self.jobs[idx].status = .cancelled
                    }
                } catch {
                    if let idx = self.jobs.firstIndex(where: { $0.id == job.id }) {
                        self.jobs[idx].status = .failed(error.localizedDescription)
                        self.onJobCompleted?(self.jobs[idx])
                    }
                }

                self.activeJobID = nil
                self.activeTask = nil
            }
            self.workerTask = nil
        }
    }

    private func updateProgress(jobID: UUID, progress: ExportProgress) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }),
              case .running = jobs[idx].status else {
            return
        }
        jobs[idx].status = .running(progress)
    }

    private static func isCancelledProcessError(_ error: ProcessError) -> Bool {
        if case .cancelled = error { return true }
        return false
    }
}
