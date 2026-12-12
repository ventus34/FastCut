import AppKit
import Foundation
import Observation

@Observable
@MainActor
public final class AppManager {
    public static let shared = AppManager()

    public let settings: AppSettings
    public let exportQueue: ExportJobQueue
    public let sessionStore: SessionPersistenceStore
    public private(set) var recentSessions: [SavedSession] = []

    private final class WeakWindowRef {
        weak var state: AppState?
        init(_ state: AppState) { self.state = state }
    }

    private var windowRefs: [WeakWindowRef] = []

    public init(
        settings: AppSettings? = nil,
        exportQueue: ExportJobQueue? = nil,
        sessionStore: SessionPersistenceStore = SessionPersistenceStore()
    ) {
        let resolvedSettings = settings ?? AppSettings()
        let resolvedQueue = exportQueue ?? ExportJobQueue()
        self.settings = resolvedSettings
        self.exportQueue = resolvedQueue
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
            onSessionSaved: { [weak self] in
                self?.refreshRecentSessions()
            }
        )
        pruneWindows()
        windowRefs.append(WeakWindowRef(state))
        return state
    }

    public func register(_ state: AppState) {
        pruneWindows()
        if !windowRefs.contains(where: { $0.state === state }) {
            windowRefs.append(WeakWindowRef(state))
        }
    }

    public var activeWindowState: AppState? {
        pruneWindows()
        if let keyWindow = NSApp.keyWindow,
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

        let anyWindowExporting = states.contains { $0.export.isExporting || $0.merge.isMerging }
        let queueBusy = exportQueue.hasActiveJobs

        guard anyWindowExporting || queueBusy else {
            for state in states {
                state.shutdownResources()
            }
            return .terminateNow
        }

        let alert = NSAlert()
        alert.messageText = "Export or Merge in Progress"
        alert.informativeText = "FastCut is currently running a lossless FFmpeg operation. Quitting now will cancel it and clean up temporary files."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel & Quit")
        alert.addButton(withTitle: "Continue")

        guard alert.runModal() == .alertFirstButtonReturn else {
            return .terminateCancel
        }

        let exportTasks = states.compactMap { $0.export.cancelExport() }
        let mergeTasks = states.compactMap { $0.merge.cancelMerge() }

        Task { @MainActor in
            for t in exportTasks { await t.value }
            for t in mergeTasks { await t.value }
            await exportQueue.cancelAllAndWait()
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
