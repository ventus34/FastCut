import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MainWindowView: View {
    let appState: AppState
    let appManager: AppManager

    private let canvasBackground = Color(red: 26.0 / 255.0, green: 26.0 / 255.0, blue: 26.0 / 255.0)
    private let deckBackground = Color(red: 22.0 / 255.0, green: 22.0 / 255.0, blue: 22.0 / 255.0)
    private let exportGreen = Color(red: 56.0 / 255.0, green: 105.0 / 255.0, blue: 83.0 / 255.0)

    init(appState: AppState, appManager: AppManager? = nil) {
        self.appState = appState
        self.appManager = appManager ?? AppManager.shared
    }

    var body: some View {
        windowWithEditorSheets
            .sheet(
                isPresented: Binding(
                    get: { appState.isShowingPresetsSheet },
                    set: { appState.isShowingPresetsSheet = $0 }
                )
            ) {
                PresetsManagerSheetView(appState: appState)
            }
            .sheet(
                isPresented: Binding(
                    get: { appState.batch.isShowingSheet },
                    set: { if !$0 { appState.batch.dismissSheet() } }
                )
            ) {
                BatchOperationsSheetView(appState: appState)
            }
            .sheet(
                isPresented: Binding(
                    get: { appState.pendingMultiFileURLs != nil },
                    set: { if !$0 { appState.pendingMultiFileURLs = nil } }
                )
            ) {
                if let urls = appState.pendingMultiFileURLs {
                    MultiFileActionSheetView(appState: appState, urls: urls)
                }
            }
    }

    private var windowContent: some View {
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
        .background(WindowAccessor { window in
            appState.attachWindow(window)
        })
        .onDrop(
            of: [.fileURL],
            isTargeted: Binding(
                get: { appState.isDropTargeted },
                set: { appState.isDropTargeted = $0 }
            ),
            perform: handleDrop(providers:)
        )
        .onAppear {
            appManager.register(appState)
            appState.startKeyboardMonitoring()
        }
        .onDisappear {
            appState.stopKeyboardMonitoring()
        }
    }

    private var windowWithExportSheets: some View {
        windowContent
        .sheet(
            isPresented: Binding(
                get: { appState.export.isShowingSheet },
                set: { if !$0 { appState.export.dismissSheet() } }
            )
        ) {
            ExportSheetView(appState: appState)
        }
        .sheet(
            item: Binding(
                get: { appState.export.pendingQuickExport },
                set: { if $0 == nil { appState.cancelPendingQuickExport() } }
            )
        ) { pending in
            QuickExportConfirmationSheetView(appState: appState, pending: pending)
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
                get: { appState.compilation.isShowingExportSheet },
                set: { if !$0 { appState.compilation.dismissExportSheet() } }
            )
        ) {
            CompilationExportSheetView(appState: appState)
        }
    }

    private var windowWithEditorSheets: some View {
        windowWithExportSheets
        .sheet(
            isPresented: Binding(
                get: { appState.isShowingDetectionSheet },
                set: { appState.isShowingDetectionSheet = $0 }
            )
        ) {
            DetectionSheetView(appState: appState)
        }
        .sheet(
            isPresented: Binding(
                get: { appState.isShowingSplitSheet },
                set: { appState.isShowingSplitSheet = $0 }
            )
        ) {
            SplitSheetView(appState: appState)
        }
        .sheet(
            isPresented: Binding(
                get: { appState.isShowingShortcutsSheet },
                set: { appState.isShowingShortcutsSheet = $0 }
            )
        ) {
            ShortcutsSheetView()
        }
        .sheet(
            isPresented: Binding(
                get: { appState.isShowingJoinInspector },
                set: { appState.isShowingJoinInspector = $0 }
            )
        ) {
            JoinInspectorSheetView(appState: appState)
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        if appState.sourceURL == nil {
            emptyState
        } else {
            HStack(spacing: 0) {
                if appState.compilation.isActive && appState.compilation.isSidebarVisible {
                    CompilationSidebarView(appState: appState)
                }

                VStack(spacing: 0) {
                    if let banner = appState.projectWarningBanner {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.orange)
                            Text(banner)
                                .font(.system(size: 12.5))
                                .foregroundStyle(.white.opacity(0.92))
                                .lineLimit(2)
                            Spacer()
                            Button("Dismiss") {
                                appState.projectWarningBanner = nil
                            }
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.orange.opacity(0.16))
                    }

                    if appState.mediaInfo?.isAudioOnly == true {
                        AudioCanvasView(appState: appState)
                    } else {
                        VideoCanvasView(
                            player: appState.playbackController.player,
                            playbackStatus: appState.playbackController.status,
                            isPreviewOnly: appState.playbackController.isPreviewOnly,
                            isRemuxingPreview: appState.isRemuxingPreview,
                            previewFrameImage: appState.timeline.previewFrameImage,
                            isLoadingPreviewFrame: appState.timeline.isLoadingPreviewFrame,
                            containerName: appState.mediaInfo?.containerExtension ?? "",
                            rotationDeltaDegrees: appState.session?.rotationDeltaDegrees ?? 0,
                            previewProgram: appState.activePreviewProgram,
                            backendKind: appState.playbackController.backendKind,
                            continuousDisplayLayer: appState.playbackController.continuousEngine.displayLayer,
                            activeSubtitleText: appState.playbackController.activeSubtitleText
                        )
                    }

                    if appState.isShowingStoryboard && appState.mediaInfo?.isAudioOnly != true {
                        StoryboardView(appState: appState)
                    }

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
                .coordinateSpace(name: "editorArea")
                .overlay(alignment: .topLeading) {
                    TimelineHoverPreviewPopup(
                        timeline: appState.timeline,
                        isAudioOnly: appState.mediaInfo?.isAudioOnly == true
                    )
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.and.film")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.white.opacity(0.35))

            Text("Drop video, audio, or a folder here or press ⌘O to open")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))

            Text("Lossless Stream Copy & Audio Conversion · MP4, MOV, MKV, WebM, TS, MP3, M4A, FLAC, WAV, OGG, Opus, AIFF")
                .font(.system(size: 13.5))
                .foregroundStyle(.white.opacity(0.5))

            HStack(spacing: 10) {
                Button("Open Media…") {
                    appState.openVideoPicker()
                }
                .keyboardShortcut(.defaultAction)

                Button("Open Folder…") {
                    appState.openFolderPicker()
                }

                Button("Open Project…") {
                    appState.openProjectPicker()
                }

                Button("Merge Files…") {
                    appState.openMergeSheet()
                }

                Button("Batch Process…") {
                    appState.openBatchSheet()
                }
            }
            .padding(.top, 4)

            resumeBanner
            recentSessionsList
        }
    }

    @ViewBuilder
    private var recentSessionsList: some View {
        let recent = Array(appManager.recentSessions.prefix(5))
        if !recent.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Recent Sessions")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))

                ForEach(recent) { saved in
                    HStack(spacing: 8) {
                        Button {
                            appState.resumeSavedSession(saved)
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.white.opacity(0.55))
                                Text(saved.sourceURL.lastPathComponent)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text("· \(saved.segments.count) seg")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.white.opacity(0.52))
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(saved.sourcePath)

                        Spacer(minLength: 4)

                        Button {
                            appManager.removeRecentSession(path: saved.sourcePath)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.white.opacity(0.5))
                                .frame(width: 24, height: 24)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.borderless)
                        .help("Remove from recent sessions")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .frame(width: 390)
            .padding(.top, 8)
        }
    }

    @ViewBuilder
    private var resumeBanner: some View {
        switch appState.resumeAvailability {
        case .available(let saved):
            if appManager.recentSessions.isEmpty {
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
                            .font(.system(size: 11))
                            .frame(width: 24, height: 24)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.borderless)
                    .help("Dismiss saved session")
                }
                .padding(.top, 4)
            }

        case .sourceModified(let saved):
            HStack(spacing: 8) {
                Text("Source modified since last session: \(saved.sourceURL.lastPathComponent)")
                    .font(.system(size: 12.5))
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
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.5))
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
        ViewThatFits(in: .horizontal) {
            actionBarContent(spacing: 8, horizontalPadding: 11)
            actionBarContent(spacing: 5, horizontalPadding: 8)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 14)
    }

    private func actionBarContent(spacing: CGFloat, horizontalPadding: CGFloat) -> some View {
        let addsToExistingSegments = appState.session.map { $0.hasEdits && !$0.segments.isEmpty } == true
        return HStack(spacing: spacing) {
            deckButton(title: "[ Start", horizontalPadding: horizontalPadding, help: "Trim Start to Playhead ([)") {
                appState.trimStartToPlayhead()
            }

            deckButton(title: "End ]", horizontalPadding: horizontalPadding, help: "Trim End to Playhead (])") {
                appState.trimEndToPlayhead()
            }

            deckIconButton(systemName: "scissors", help: "Split Segment at Playhead (C)") {
                appState.splitAtPlayhead()
            }

            Rectangle()
                .fill(Color.white.opacity(0.1))
                .frame(width: 1, height: 22)
                .padding(.horizontal, 1)

            deckButton(title: "A · Start", horizontalPadding: horizontalPadding, help: "Mark Selection Start at Playhead (A)") {
                appState.setMarkA()
            }

            deckButton(title: "B · End", horizontalPadding: horizontalPadding, help: "Mark Selection End at Playhead (B)") {
                appState.setMarkB()
            }

            deckButton(
                title: addsToExistingSegments ? "Add Segment" : "Keep Segment",
                disabled: !appState.canRemoveOrKeep,
                horizontalPadding: horizontalPadding,
                help: addsToExistingSegments ? "Add selected range to the output (K)" : "Keep selected range for export (K)"
            ) {
                appState.keepSelection()
            }

            deckButton(
                title: "Remove",
                disabled: !appState.canRemoveOrKeep,
                horizontalPadding: horizontalPadding,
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
                .frame(width: 1, height: 22)
                .padding(.horizontal, 1)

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

            Spacer(minLength: 8)

            deckToggleIconButton(
                systemName: "sidebar.left",
                isActive: appState.compilation.isActive && appState.compilation.isSidebarVisible,
                help: appState.compilation.isActive ? "Toggle Clips Sidebar (⌘1)" : "Browse Folder Clips & Build Compilation (⌘1)"
            ) {
                appState.toggleClipsSidebar()
            }

            if appState.mediaInfo?.isAudioOnly != true {
                deckToggleIconButton(
                    systemName: "rectangle.grid.2x2",
                    isActive: appState.isShowingStoryboard,
                    help: appState.isShowingStoryboard ? "Hide Storyboard (⌘B)" : "Show Storyboard (⌘B)"
                ) {
                    appState.toggleStoryboard()
                }
            }

            toolsMenu(horizontalPadding: horizontalPadding)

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

            if appState.export.lastExportedURL != nil || appState.compilation.lastExportedURL != nil {
                deckIconButton(
                    systemName: "arrow.up.forward.square",
                    help: "Reveal Last Export in Finder"
                ) {
                    if appState.compilation.isActive, let url = appState.compilation.lastExportedURL {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } else {
                        appState.export.revealLastExportInFinder()
                    }
                }
            }

            Button {
                appState.openExportSheet()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 13, weight: .medium))
                    Text(appState.compilation.isActive ? "Export Compilation" : "Export")
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(.white.opacity(appState.session != nil ? 0.96 : 0.4))
                .padding(.horizontal, 16)
                .frame(height: 34)
                .background(
                    exportGreen.opacity(appState.session != nil ? 1.0 : 0.4),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(appState.session == nil)
            .help(appState.compilation.isActive ? "Export Compilation (⌘S)" : "Review Export Plan & Export (⌘S) · Quick Export (⇧⌘S)")
        }
    }

    private func toolsMenu(horizontalPadding: CGFloat = 11) -> some View {
        let isAudioOnly = appState.mediaInfo?.isAudioOnly == true
        return Menu {
            Button(isAudioOnly ? "Auto-Detect Silence…" : "Auto-Detect Silence / Black / Scenes…") {
                appState.isShowingDetectionSheet = true
            }
            Button("Split by Chapters / Duration / Size…") {
                appState.isShowingSplitSheet = true
            }
            Divider()
            Button("Manage Presets…") {
                appState.isShowingPresetsSheet = true
            }
            Button("Batch Process Media… (⇧⌘B)") {
                appState.openBatchSheet()
            }
            if !isAudioOnly {
                Button(appState.isShowingStoryboard ? "Hide Storyboard (⌘B)" : "Show Storyboard (⌘B)") {
                    appState.toggleStoryboard()
                }
            }
            Divider()
            if !isAudioOnly {
                Button("Rotate 90° Clockwise (R)") {
                    appState.rotateClockwise()
                }
                Button("Rotate 90° Counter-Clockwise (⇧R)") {
                    appState.rotateCounterClockwise()
                }
            }
            Button("Invert Kept / Removed (I)") {
                appState.invertSelection()
            }
            Divider()
            if !isAudioOnly {
                Menu("Save Frame Snapshot") {
                    ForEach(SnapshotFormat.allCases) { fmt in
                        Button(fmt.displayName) {
                            appState.exportSnapshot(format: fmt)
                        }
                    }
                }
            }
            Button("Copy YouTube Chapters") {
                appState.copyYouTubeChapters()
            }
            Divider()
            Menu("Export Cut List") {
                Button("JSON…") { appState.exportCutList(format: .json) }
                Button("CSV…") { appState.exportCutList(format: .csv) }
                Button("EDL (CMX 3600)…") { appState.exportCutList(format: .edl) }
            }
            Button("Import Cut List (JSON / CSV)…") {
                appState.importCutList()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "wrench.and.screwdriver")
                    .font(.system(size: 12, weight: .medium))
                Text("Tools")
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(.white.opacity(0.88))
            .padding(.horizontal, horizontalPadding)
            .frame(height: 34)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Detection, Split, Rotate, Snapshot & Cut List Tools")
    }

    private func deckButton(
        title: String,
        disabled: Bool = false,
        horizontalPadding: CGFloat = 11,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.white.opacity(disabled ? 0.32 : 0.9))
                .padding(.horizontal, horizontalPadding)
                .frame(height: 34)
                .background(
                    Color.white.opacity(disabled ? 0.03 : 0.06),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.white.opacity(disabled ? 0.06 : 0.14), lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(disabled)
        .help(help)
    }

    private func deckToggleIconButton(
        systemName: String,
        isActive: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(isActive ? Color.cyan : .white.opacity(0.88))
                .frame(width: 34, height: 34)
                .background(
                    isActive ? Color.cyan.opacity(0.16) : Color.white.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(isActive ? Color.cyan.opacity(0.55) : Color.white.opacity(0.14), lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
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
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.white.opacity(disabled ? 0.28 : 0.88))
                .frame(width: 34, height: 34)
                .background(
                    Color.white.opacity(disabled ? 0.03 : 0.06),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.white.opacity(disabled ? 0.06 : 0.14), lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }

    private func toastPill(_ toast: ToastMessage) -> some View {
        Text(toast.text)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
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
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }

        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []

        for provider in fileProviders {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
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
                if let resolvedURL {
                    lock.lock()
                    urls.append(resolvedURL)
                    lock.unlock()
                }
            }
        }

        group.notify(queue: .main) {
            appState.handleDroppedURLs(urls)
        }
        return true
    }
}

private struct WindowAccessor: NSViewRepresentable {
    let onWindow: @MainActor (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            onWindow(view?.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            onWindow(nsView?.window)
        }
    }
}
