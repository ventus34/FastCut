import AppKit
import SwiftUI

private struct FocusedAppStateKey: FocusedValueKey {
    typealias Value = AppState
}

extension FocusedValues {
    var appState: AppState? {
        get { self[FocusedAppStateKey.self] }
        set { self[FocusedAppStateKey.self] = newValue }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        let url = URL(fileURLWithPath: filename)
        if url.pathExtension.lowercased() == "fastcut" {
            _ = AppManager.shared.activeWindowState?.openProject(url: url)
        } else {
            AppManager.shared.activeWindowState?.openVideo(url: url)
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let target = AppManager.shared.activeWindowState else { return }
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

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        AppManager.shared.prepareToTerminate {
            sender.reply(toApplicationShouldTerminate: true)
        }
    }
}

@main
struct FastCutApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @FocusedValue(\.appState) private var focusedAppState
    @Environment(\.openWindow) private var openWindow
    private let appManager = AppManager.shared

    var body: some Scene {
        WindowGroup(id: "main") {
            WindowRootView(appManager: appManager)
                .frame(minWidth: 780, minHeight: 540)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 1280, height: 840)
        .commands {
            let isBusy = focusedAppState?.isModalOrBusy == true
            let hasSession = focusedAppState?.session != nil

            CommandGroup(replacing: .newItem) {
                Button("New Window") {
                    openWindow(id: "main")
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("Open Media…") {
                    focusedAppState?.openVideoPicker()
                }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(focusedAppState == nil || isBusy)

                Button("Open Folder / Compilation…") {
                    focusedAppState?.openFolderPicker()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(focusedAppState == nil || isBusy)

                Button("Open Project…") {
                    focusedAppState?.openProjectPicker()
                }
                .keyboardShortcut("o", modifiers: [.command, .option])
                .disabled(focusedAppState == nil || isBusy)

                Button("Save Project") {
                    focusedAppState?.saveProject()
                }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(!hasSession || isBusy)

                Button("Save Project As…") {
                    focusedAppState?.saveProjectAs()
                }
                .keyboardShortcut("s", modifiers: [.command, .option, .shift])
                .disabled(!hasSession || isBusy)

                Menu("Open Recent") {
                    if appManager.recentSessions.isEmpty {
                        Text("No Recent Files")
                    } else {
                        ForEach(appManager.recentSessions) { saved in
                            Button(saved.sourceURL.lastPathComponent) {
                                focusedAppState?.resumeSavedSession(saved)
                            }
                            .disabled(focusedAppState == nil || isBusy)
                        }
                    }
                }
                .disabled(focusedAppState == nil || isBusy)

                Button("Merge Compatible Files…") {
                    focusedAppState?.openMergeSheet()
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(focusedAppState == nil || isBusy)

                Button("Batch Process Media…") {
                    focusedAppState?.openBatchSheet()
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(focusedAppState == nil || isBusy)

                Menu("Run Preset") {
                    if appManager.presetStore.presets.isEmpty {
                        Text("No Presets")
                    } else {
                        ForEach(appManager.presetStore.presets) { preset in
                            Button(preset.name) {
                                focusedAppState?.runPreset(preset)
                            }
                        }
                    }
                }
                .disabled(!hasSession || isBusy)

                Divider()

                Button(focusedAppState?.compilation.isActive == true ? "Export Compilation…" : "Export (Stream Copy)…") {
                    focusedAppState?.openExportSheet()
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!hasSession || isBusy)

                if focusedAppState?.compilation.isActive == true {
                    Button("Export Current Clip Only…") {
                        focusedAppState?.openSingleClipExportSheet()
                    }
                    .disabled(!hasSession || isBusy)
                }

                Button("Quick Export to Queue") {
                    focusedAppState?.quickExport()
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!hasSession || isBusy)

                Button("Remux Container…") {
                    focusedAppState?.openExportSheet(initialOperation: .remuxOnly)
                }
                .disabled(!hasSession || isBusy)

                Button("Extract Audio…") {
                    focusedAppState?.openExportSheet(initialOperation: .extractAudio)
                }
                .disabled(!hasSession || isBusy)

                Divider()

                Button("Save Frame Snapshot…") {
                    focusedAppState?.exportSnapshot()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!hasSession || isBusy || focusedAppState?.mediaInfo?.isAudioOnly == true)
            }

            CommandGroup(replacing: .undoRedo) {
                Button(focusedAppState?.history.nextUndoDescription.map { "Undo \($0)" } ?? "Undo") {
                    focusedAppState?.undo()
                }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(focusedAppState?.canUndo != true || isBusy)

                Button(focusedAppState?.history.nextRedoDescription.map { "Redo \($0)" } ?? "Redo") {
                    focusedAppState?.redo()
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(focusedAppState?.canRedo != true || isBusy)
            }

            CommandMenu("Edit Cut") {
                Button("Set Mark A (Start)") {
                    focusedAppState?.setMarkA()
                }
                .disabled(!hasSession || isBusy)

                Button("Set Mark B (End)") {
                    focusedAppState?.setMarkB()
                }
                .disabled(!hasSession || isBusy)

                Button("Clear Selection") {
                    focusedAppState?.clearSelection()
                }
                .disabled((focusedAppState?.session?.markA == nil && focusedAppState?.session?.markB == nil) || isBusy)

                Divider()

                Button("Trim Start to Playhead") {
                    focusedAppState?.trimStartToPlayhead()
                }
                .disabled(!hasSession || isBusy)

                Button("Trim End to Playhead") {
                    focusedAppState?.trimEndToPlayhead()
                }
                .disabled(!hasSession || isBusy)

                Button("Split Segment at Playhead") {
                    focusedAppState?.splitAtPlayhead()
                }
                .disabled(!hasSession || isBusy)

                Button("Toggle Segment at Playhead") {
                    focusedAppState?.toggleSegmentAtPlayhead()
                }
                .disabled(!hasSession || isBusy)

                Divider()

                Button("Remove Selection") {
                    focusedAppState?.removeSelection()
                }
                .disabled(focusedAppState?.canRemoveOrKeep != true || isBusy)

                Button("Keep / Add Segment") {
                    focusedAppState?.keepSelection()
                }
                .disabled(focusedAppState?.canRemoveOrKeep != true || isBusy)

                Button("Keep Only Selection") {
                    focusedAppState?.keepOnlySelection()
                }
                .disabled(focusedAppState?.canRemoveOrKeep != true || isBusy)

                Button("Invert Kept / Removed") {
                    focusedAppState?.invertSelection()
                }
                .disabled(!hasSession || isBusy)

                Divider()

                Button("Reset All Cuts") {
                    focusedAppState?.resetEdits()
                }
                .disabled(focusedAppState?.session?.hasEdits != true || isBusy)
            }

            CommandMenu("Playback") {
                Picker(
                    "Preview Mode",
                    selection: Binding(
                        get: { focusedAppState?.previewMode ?? .original },
                        set: { focusedAppState?.setPreviewMode($0) }
                    )
                ) {
                    ForEach(PlaybackPreviewMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .disabled(!hasSession || isBusy)

                Button("Inspect Joins…") {
                    focusedAppState?.openJoinInspector()
                }
                .disabled(!hasSession || isBusy)

                Button(focusedAppState?.isShowingStoryboard == true ? "Hide Storyboard" : "Show Storyboard") {
                    focusedAppState?.toggleStoryboard()
                }
                .keyboardShortcut("b", modifiers: .command)
                .disabled(!hasSession || isBusy)

                Button("Toggle Clips Sidebar") {
                    focusedAppState?.toggleClipsSidebar()
                }
                .keyboardShortcut("1", modifiers: .command)
                .disabled(!hasSession || isBusy)

                if focusedAppState?.compilation.isActive == true {
                    Button(focusedAppState?.isCompilationPreviewActive == true ? "Stop Compilation Preview" : "Play Compilation Preview") {
                        focusedAppState?.toggleCompilationPreview()
                    }
                    .disabled(isBusy)

                    Button("Include / Exclude Current Clip") {
                        focusedAppState?.toggleCurrentClipIncluded()
                    }
                    .disabled(isBusy)

                    Button("Previous Clip") {
                        focusedAppState?.selectPreviousCompilationClip()
                    }
                    .keyboardShortcut(.upArrow, modifiers: .option)
                    .disabled(isBusy)

                    Button("Next Clip") {
                        focusedAppState?.selectNextCompilationClip()
                    }
                    .keyboardShortcut(.downArrow, modifiers: .option)
                    .disabled(isBusy)

                    Button("Move Clip Earlier") {
                        focusedAppState?.moveCurrentCompilationClip(by: -1)
                    }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                    .disabled(isBusy)

                    Button("Move Clip Later") {
                        focusedAppState?.moveCurrentCompilationClip(by: 1)
                    }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    .disabled(isBusy)
                }

                Button("Move Selected Segment Earlier") {
                    focusedAppState?.moveSelectedSegmentOrder(by: -1)
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!hasSession || isBusy)

                Button("Move Selected Segment Later") {
                    focusedAppState?.moveSelectedSegmentOrder(by: 1)
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!hasSession || isBusy)

                Divider()

                Button(focusedAppState?.skipRemovedDuringPlayback == true ? "Disable Skip Removed Sections" : "Skip Removed Sections") {
                    focusedAppState?.toggleSkipRemovedDuringPlayback()
                }
                .disabled(!hasSession || isBusy)

                Button("Jump to Timecode…") {
                    focusedAppState?.focusTimecodeJump()
                }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(!hasSession || isBusy)

                Button(focusedAppState?.playbackController.isMuted == true ? "Unmute" : "Mute") {
                    focusedAppState?.toggleMute()
                }
                .disabled(!hasSession || isBusy)

                Divider()

                Button("Zoom In Timeline") {
                    focusedAppState?.zoomIn()
                }
                .keyboardShortcut("=", modifiers: .command)
                .disabled(!hasSession || isBusy)

                Button("Zoom Out Timeline") {
                    focusedAppState?.zoomOut()
                }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(!hasSession || isBusy)

                Button("Reset Timeline Zoom") {
                    focusedAppState?.resetZoom()
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled((focusedAppState?.timeline.zoom ?? 1.0) <= 1.01 || isBusy)
            }

            CommandMenu("Tools") {
                Button("Detect Silence / Black Frames / Scenes…") {
                    focusedAppState?.isShowingDetectionSheet = true
                }
                .disabled(!hasSession || isBusy)

                Button("Split by Chapters / Duration / Size…") {
                    focusedAppState?.isShowingSplitSheet = true
                }
                .disabled(!hasSession || isBusy)

                Button("Manage Presets…") {
                    focusedAppState?.isShowingPresetsSheet = true
                }
                .disabled(focusedAppState == nil || isBusy)

                Divider()

                Button("Rotate 90° Clockwise (Lossless)") {
                    focusedAppState?.rotateClockwise()
                }
                .disabled(!hasSession || isBusy)

                Button("Rotate 90° Counter-Clockwise (Lossless)") {
                    focusedAppState?.rotateCounterClockwise()
                }
                .disabled(!hasSession || isBusy)

                Divider()

                Button("Copy YouTube Chapters") {
                    focusedAppState?.copyYouTubeChapters()
                }
                .disabled(!hasSession || isBusy)

                Menu("Export Cut List") {
                    Button("Export JSON…") { focusedAppState?.exportCutList(format: .json) }
                    Button("Export CSV…") { focusedAppState?.exportCutList(format: .csv) }
                    Button("Export EDL (CMX 3600)…") { focusedAppState?.exportCutList(format: .edl) }
                }
                .disabled(!hasSession || isBusy)

                Button("Import Cut List (JSON / CSV)…") {
                    focusedAppState?.importCutList()
                }
                .disabled(!hasSession || isBusy)
            }

            CommandGroup(replacing: .help) {
                Button("Keyboard Shortcuts") {
                    focusedAppState?.isShowingShortcutsSheet.toggle()
                }
                .keyboardShortcut("/", modifiers: .command)
                .disabled(focusedAppState == nil)
            }
        }

        Settings {
            SettingsView(settings: appManager.settings) {
                appManager.refreshToolsAcrossWindows()
            }
        }
    }
}

private final class WindowStateHolder: ObservableObject {
    let appState: AppState

    @MainActor
    init(appManager: AppManager) {
        self.appState = appManager.makeWindowState()
    }
}

private struct WindowRootView: View {
    let appManager: AppManager
    @StateObject private var holder: WindowStateHolder

    init(appManager: AppManager) {
        self.appManager = appManager
        _holder = StateObject(wrappedValue: WindowStateHolder(appManager: appManager))
    }

    var body: some View {
        MainWindowView(appState: holder.appState, appManager: appManager)
            .navigationTitle(holder.appState.windowTitle)
            .focusedSceneValue(\.appState, holder.appState)
    }
}
