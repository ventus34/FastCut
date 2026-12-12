import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let appState = AppState()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        appState.openVideo(url: URL(fileURLWithPath: filename))
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let first = urls.first {
            appState.openVideo(url: first)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        appState.prepareToTerminate {
            sender.reply(toApplicationShouldTerminate: true)
        }
    }
}

@main
struct FastCutApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private var appState: AppState { appDelegate.appState }

    var body: some Scene {
        WindowGroup {
            MainWindowView(appState: appState)
                .frame(minWidth: 760, minHeight: 520)
                .preferredColorScheme(.dark)
                .navigationTitle(appState.windowTitle)
        }
        .defaultSize(width: 1280, height: 840)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Video…") {
                    appState.openVideoPicker()
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("Merge Compatible Videos…") {
                    appState.openMergeSheet()
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])

                Divider()

                Button("Export (Stream Copy)…") {
                    appState.openExportSheet(initialOperation: .singleFile)
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(appState.session == nil)

                Button("Remux Container…") {
                    appState.openExportSheet(initialOperation: .remuxOnly)
                }
                .disabled(appState.session == nil)

                Button("Extract Audio…") {
                    appState.openExportSheet(initialOperation: .extractAudio)
                }
                .disabled(appState.session == nil)
            }

            CommandGroup(replacing: .undoRedo) {
                Button(appState.history.nextUndoDescription.map { "Undo \($0)" } ?? "Undo") {
                    appState.undo()
                }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!appState.canUndo)

                Button(appState.history.nextRedoDescription.map { "Redo \($0)" } ?? "Redo") {
                    appState.redo()
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!appState.canRedo)
            }

            CommandMenu("Edit Cut") {
                Button("Set Mark A (Start)") {
                    appState.setMarkA()
                }
                .disabled(appState.session == nil)

                Button("Set Mark B (End)") {
                    appState.setMarkB()
                }
                .disabled(appState.session == nil)

                Button("Clear Selection") {
                    appState.clearSelection()
                }
                .disabled(appState.session?.markA == nil && appState.session?.markB == nil)

                Divider()

                Button("Remove Selection") {
                    appState.removeSelection()
                }
                .disabled(!appState.canRemoveOrKeep)

                Button("Keep / Add Segment") {
                    appState.keepSelection()
                }
                .disabled(!appState.canRemoveOrKeep)

                Button("Keep Only Selection") {
                    appState.keepOnlySelection()
                }
                .disabled(!appState.canRemoveOrKeep)

                Divider()

                Button("Reset All Cuts") {
                    appState.resetEdits()
                }
                .disabled(appState.session?.hasEdits != true)
            }

            CommandMenu("Playback") {
                Button(appState.skipRemovedDuringPlayback ? "Disable Skip Removed Sections" : "Skip Removed Sections") {
                    appState.toggleSkipRemovedDuringPlayback()
                }
                .disabled(appState.session == nil)

                Divider()

                Button("Zoom In Timeline") {
                    appState.zoomIn()
                }
                .keyboardShortcut("=", modifiers: .command)
                .disabled(appState.session == nil)

                Button("Zoom Out Timeline") {
                    appState.zoomOut()
                }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(appState.session == nil)

                Button("Reset Timeline Zoom") {
                    appState.resetZoom()
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(appState.timeline.zoom <= 1.01)
            }

            CommandGroup(replacing: .help) {
                Button("Keyboard Shortcuts") {
                    appState.isShowingShortcutsSheet = true
                }
                .keyboardShortcut("/", modifiers: .command)
            }
        }
    }
}
