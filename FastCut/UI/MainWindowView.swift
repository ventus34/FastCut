import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MainWindowView: View {
    let appState: AppState

    private let canvasBackground = Color(red: 26.0 / 255.0, green: 26.0 / 255.0, blue: 26.0 / 255.0)
    private let deckBackground = Color(red: 22.0 / 255.0, green: 22.0 / 255.0, blue: 22.0 / 255.0)
    private let exportGreen = Color(red: 56.0 / 255.0, green: 105.0 / 255.0, blue: 83.0 / 255.0)

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                canvasBackground
                    .ignoresSafeArea()

                mainContent

                if appState.isDropTargeted {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 2)
                        .background(Color.accentColor.opacity(0.08))
                        .padding(8)
                        .allowsHitTesting(false)
                }

                VStack {
                    if let toast = appState.toast {
                        toastPill(toast)
                            .padding(.top, 16)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    Spacer()
                }
                .allowsHitTesting(false)
                .animation(.easeOut(duration: 0.16), value: appState.toast?.id)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            StatusBarView(appState: appState)
        }
        .background(canvasBackground)
        .onDrop(
            of: [.fileURL],
            isTargeted: Binding(
                get: { appState.isDropTargeted },
                set: { appState.isDropTargeted = $0 }
            ),
            perform: handleDrop(providers:)
        )
        .onAppear {
            appState.startKeyboardMonitoring()
        }
        .onDisappear {
            appState.stopKeyboardMonitoring()
        }
        .sheet(
            isPresented: Binding(
                get: { appState.export.isShowingSheet },
                set: { if !$0 { appState.export.dismissSheet() } }
            )
        ) {
            ExportSheetView(appState: appState)
        }
        .sheet(
            isPresented: Binding(
                get: { appState.merge.isShowingSheet },
                set: { if !$0 { appState.merge.dismissSheet() } }
            )
        ) {
            MergeClipsSheetView(appState: appState)
        }
        .sheet(
            isPresented: Binding(
                get: { appState.isShowingShortcutsSheet },
                set: { appState.isShowingShortcutsSheet = $0 }
            )
        ) {
            ShortcutsSheetView()
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        if appState.sourceURL == nil {
            emptyState
        } else {
            VStack(spacing: 0) {
                VideoCanvasView(
                    player: appState.playbackController.player,
                    playbackStatus: appState.playbackController.status,
                    isPreviewOnly: appState.playbackController.isPreviewOnly,
                    previewFrameImage: appState.timeline.previewFrameImage,
                    isLoadingPreviewFrame: appState.timeline.isLoadingPreviewFrame,
                    containerName: appState.mediaInfo?.containerExtension ?? ""
                )

                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(height: 1)

                VStack(spacing: 0) {
                    TransportBarView(appState: appState)
                    TimelineView(appState: appState)
                    actionBar
                }
                .background(deckBackground)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "film")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(.white.opacity(0.35))

            Text("Drop a video here or press ⌘O to open")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white.opacity(0.75))

            Text("Lossless Stream Copy trimming for MP4, MOV, M4V, MKV, and WebM")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.45))

            HStack(spacing: 10) {
                Button("Open Video…") {
                    appState.openVideoPicker()
                }
                .keyboardShortcut(.defaultAction)

                Button("Merge Videos…") {
                    appState.openMergeSheet()
                }
            }
            .padding(.top, 4)

            resumeBanner
        }
    }

    @ViewBuilder
    private var resumeBanner: some View {
        switch appState.resumeAvailability {
        case .available(let saved):
            HStack(spacing: 8) {
                Button {
                    appState.resumeLastSession()
                } label: {
                    Text("Resume “\(saved.sourceURL.lastPathComponent)” (\(saved.segments.count) seg)")
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .help(saved.sourcePath)

                Button {
                    appState.dismissResumePrompt()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10))
                }
                .buttonStyle(.borderless)
                .help("Dismiss saved session")
            }
            .padding(.top, 4)

        case .sourceModified(let saved):
            HStack(spacing: 8) {
                Text("Source modified since last session: \(saved.sourceURL.lastPathComponent)")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                Button("Resume Anyway") {
                    appState.resumeLastSession()
                }
                .controlSize(.small)
                Button("Dismiss") {
                    appState.dismissResumePrompt()
                }
                .controlSize(.small)
            }
            .padding(.top, 4)

        case .sourceMissing(let saved):
            HStack(spacing: 8) {
                Text("Last file unavailable: \(saved.sourceURL.lastPathComponent)")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
                Button("Dismiss") {
                    appState.dismissResumePrompt()
                }
                .controlSize(.small)
            }
            .padding(.top, 4)

        case .none:
            EmptyView()
        }
    }

    private var actionBar: some View {
        let addsToExistingSegments = appState.session.map { $0.hasEdits && !$0.segments.isEmpty } == true
        return HStack(spacing: 8) {
            deckButton(title: "A · Start", help: "Mark Selection Start at Playhead (A)") {
                appState.setMarkA()
            }

            deckButton(title: "B · End", help: "Mark Selection End at Playhead (B)") {
                appState.setMarkB()
            }

            deckButton(
                title: addsToExistingSegments ? "Add Segment" : "Keep Segment",
                disabled: !appState.canRemoveOrKeep,
                help: addsToExistingSegments ? "Add selected range to the output (K)" : "Keep selected range for export (K)"
            ) {
                appState.keepSelection()
            }

            deckButton(
                title: "Remove",
                disabled: !appState.canRemoveOrKeep,
                help: "Remove Selected Range (D / Delete)"
            ) {
                appState.removeSelection()
            }

            if appState.session?.markA != nil || appState.session?.markB != nil {
                deckIconButton(systemName: "xmark", help: "Clear A/B Markers (Esc)") {
                    appState.clearSelection()
                }
            }

            Rectangle()
                .fill(Color.white.opacity(0.1))
                .frame(width: 1, height: 18)
                .padding(.horizontal, 2)

            deckIconButton(
                systemName: "arrow.uturn.backward",
                disabled: !appState.canUndo,
                help: appState.history.nextUndoDescription.map { "Undo \($0) (⌘Z)" } ?? "Undo (⌘Z)"
            ) {
                appState.undo()
            }

            deckIconButton(
                systemName: "arrow.uturn.forward",
                disabled: !appState.canRedo,
                help: appState.history.nextRedoDescription.map { "Redo \($0) (⇧⌘Z)" } ?? "Redo (⇧⌘Z)"
            ) {
                appState.redo()
            }

            Spacer()

            HStack(spacing: 4) {
                deckIconButton(
                    systemName: "minus.magnifyingglass",
                    disabled: appState.timeline.zoom <= 1.01,
                    help: "Zoom Out Timeline (⌘-)"
                ) {
                    appState.zoomOut()
                }
                deckIconButton(
                    systemName: "plus.magnifyingglass",
                    disabled: appState.timeline.zoom >= 31.9,
                    help: "Zoom In Timeline (⌘+)"
                ) {
                    appState.zoomIn()
                }
            }

            if appState.export.lastExportedURL != nil {
                deckIconButton(
                    systemName: "arrow.up.forward.square",
                    help: "Reveal Last Export in Finder"
                ) {
                    appState.export.revealLastExportInFinder()
                }
            }

            Button {
                appState.openExportSheet()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 11, weight: .medium))
                    Text("Export")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(.white.opacity(appState.session != nil ? 0.95 : 0.4))
                .padding(.horizontal, 14)
                .frame(height: 28)
                .background(
                    exportGreen.opacity(appState.session != nil ? 1.0 : 0.4),
                    in: RoundedRectangle(cornerRadius: 6)
                )
            }
            .buttonStyle(.plain)
            .disabled(appState.session == nil)
            .help("Review Export Plan & Export (⌘S)")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private func deckButton(
        title: String,
        disabled: Bool = false,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(disabled ? 0.32 : 0.88))
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(
                    Color.white.opacity(disabled ? 0.03 : 0.06),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.white.opacity(disabled ? 0.06 : 0.14), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }

    private func deckIconButton(
        systemName: String,
        disabled: Bool = false,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(disabled ? 0.28 : 0.85))
                .frame(width: 28, height: 28)
                .background(
                    Color.white.opacity(disabled ? 0.03 : 0.06),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.white.opacity(disabled ? 0.06 : 0.14), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }

    private func toastPill(_ toast: ToastMessage) -> some View {
        Text(toast.text)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(toast.isError ? Color.red.opacity(0.86) : Color.black.opacity(0.78))
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(toast.isError ? 0.25 : 0.14), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }

        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let resolvedURL: URL?
            if let data = item as? Data {
                resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
            } else if let url = item as? URL {
                resolvedURL = url
            } else if let nsurl = item as? NSURL {
                resolvedURL = nsurl as URL
            } else if let str = item as? String {
                resolvedURL = URL(string: str)
            } else {
                resolvedURL = nil
            }

            guard let url = resolvedURL else { return }
            Task { @MainActor in
                appState.handleDroppedURL(url)
            }
        }
        return true
    }
}
