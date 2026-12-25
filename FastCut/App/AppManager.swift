import AppKit
import Foundation
import Observation

@Observable
@MainActor
public final class AppManager {
    public static let shared = AppManager()

    public let settings: AppSettings
    public let exportQueue: ExportJobQueue
    public let presetStore: PresetStore
    public let sessionStore: SessionPersistenceStore
    public private(set) var recentSessions: [SavedSession] = []

    private final class WeakWindowRef {
        weak var state: AppState?
        init(_ state: AppState) { self.state = state }
    }

    private var windowRefs: [WeakWindowRef] = []
    private var pendingOpenURLs: [URL] = []

    public init(
        settings: AppSettings? = nil,
        exportQueue: ExportJobQueue? = nil,
        presetStore: PresetStore? = nil,
        sessionStore: SessionPersistenceStore = SessionPersistenceStore()
    ) {
        let resolvedSettings = settings ?? AppSettings()
        let resolvedQueue = exportQueue ?? ExportJobQueue(
            storageURL: PersistentQueueStore.defaultStorageURL,
            autoStartRecoveredQueued: true
        )
        let resolvedPresets = presetStore ?? PresetStore(storageURL: PresetStore.defaultStorageURL)
        self.settings = resolvedSettings
        self.exportQueue = resolvedQueue
        self.presetStore = resolvedPresets
        self.sessionStore = sessionStore
        self.recentSessions = sessionStore.loadRecentSessions()

        self.exportQueue.onJobCompleted = { [weak self] job in
            guard let self else { return }
            switch job.status {
            case .completed(let urls, _):
                if self.settings.revealInFinderAfterExport, let first = urls.first {
                    NSWorkspace.shared.activateFileViewerSelecting([first])
                }
                self.activeWindowState?.showToast("Finished: \(job.title)")
                if let first = urls.first {
                    self.activeWindowState?.export.recordLastExportedURL(first)
                }
            case .failed(let message):
                self.activeWindowState?.showToast("Export failed: \(message)", isError: true)
            case .interrupted(let message):
                self.activeWindowState?.showToast("Interrupted: \(message)", isError: true)
            default:
                break
            }
        }
    }

    public func makeWindowState() -> AppState {
        let state = AppState(
            sessionStore: sessionStore,
            settings: settings,
            exportQueue: exportQueue,
            presetStore: presetStore,
            onSessionSaved: { [weak self] in
                self?.refreshRecentSessions()
            }
        )
        pruneWindows()
        windowRefs.append(WeakWindowRef(state))
        flushPendingOpenURLsIfNeeded(to: state)
        return state
    }

    public func register(_ state: AppState) {
        pruneWindows()
        if !windowRefs.contains(where: { $0.state === state }) {
            windowRefs.append(WeakWindowRef(state))
        }
        flushPendingOpenURLsIfNeeded(to: state)
    }

    public func handleOpenURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if let target = activeWindowState {
            deliverOpenURLs(urls, to: target)
        } else {
            pendingOpenURLs.append(contentsOf: urls)
        }
    }

    private func deliverOpenURLs(_ urls: [URL], to target: AppState) {
        if urls.count >= 2 {
            target.pendingMultiFileURLs = urls
        } else if let first = urls.first {
            if first.pathExtension.lowercased() == "fastcut" {
                _ = target.openProject(url: first)
            } else {
                target.openVideo(url: first)
            }
        }
    }

    private func flushPendingOpenURLsIfNeeded(to state: AppState) {
        guard !pendingOpenURLs.isEmpty else { return }
        let queued = pendingOpenURLs
        pendingOpenURLs.removeAll()
        Task { @MainActor [weak self, weak state] in
            guard let self, let state else { return }
            self.deliverOpenURLs(queued, to: state)
        }
    }

    public var activeWindowState: AppState? {
        pruneWindows()
        if let keyWindow = NSApp?.keyWindow,
           let matched = windowRefs.compactMap(\.state).first(where: { $0.attachedWindow === keyWindow }) {
            return matched
        }
        return windowRefs.compactMap(\.state).last
    }

    public func refreshRecentSessions() {
        recentSessions = sessionStore.loadRecentSessions()
    }

    public func removeRecentSession(path: String) {
        sessionStore.removeRecentSession(path: path)
        refreshRecentSessions()
        for ref in windowRefs {
            ref.state?.refreshResumeAvailability()
        }
    }

    public func refreshToolsAcrossWindows() {
        for ref in windowRefs {
            ref.state?.refreshToolAvailability()
        }
    }

    public func prepareToTerminate(completion: @escaping @MainActor () -> Void) -> NSApplication.TerminateReply {
        pruneWindows()
        let states = windowRefs.compactMap(\.state)
        for state in states {
            state.persistCurrentSession()
        }

        let anyWindowExporting = states.contains {
            $0.export.isExporting || $0.merge.isMerging || $0.compilation.isExporting || $0.split.isExportingExactSplit
        }
        let queueBusy = exportQueue.hasActiveJobs

        guard anyWindowExporting || queueBusy else {
            for state in states {
                state.shutdownResources()
            }
            return .terminateNow
        }

        let alert = NSAlert()
        alert.messageText = "Export or Merge in Progress"
        alert.informativeText = queueBusy && !anyWindowExporting
            ? "FastCut has active background queue jobs. You can pause the queue so pending jobs resume on next launch, or cancel all jobs."
            : "FastCut is currently running a lossless FFmpeg operation. Pausing saves pending queue jobs for recovery; cancelling discards active tasks."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Pause Queue & Quit")
        alert.addButton(withTitle: "Cancel All & Quit")
        alert.addButton(withTitle: "Continue")

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn else {
            return .terminateCancel
        }
        let pauseQueue = response == .alertFirstButtonReturn

        let exportTasks = states.compactMap { $0.export.cancelExport() }
        let mergeTasks = states.compactMap { $0.merge.cancelMerge() }
        let compilationTasks = states.compactMap { $0.compilation.cancelExport() }
        let splitTasks = states.compactMap { $0.split.cancelExactSizeSplit() }

        Task { @MainActor in
            for t in exportTasks { await t.value }
            for t in mergeTasks { await t.value }
            for t in compilationTasks { await t.value }
            for t in splitTasks { await t.value }
            if pauseQueue {
                await exportQueue.pauseActiveForTermination()
            } else {
                await exportQueue.cancelAllAndWait()
            }
            for state in states {
                state.shutdownResources()
            }
            completion()
        }
        return .terminateLater
    }

    private func pruneWindows() {
        windowRefs.removeAll { $0.state == nil }
    }
}
