import AppKit
import CoreMedia
import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class CompilationSidebarDragModel: ObservableObject {
    @Published var draggingClipID: UUID?
}

struct CompilationSidebarView: View {
    let appState: AppState
    @StateObject private var dragModel = CompilationSidebarDragModel()

    private let sidebarBackground = Color(red: 20.0 / 255.0, green: 20.0 / 255.0, blue: 20.0 / 255.0)
    private let exportGreen = Color(red: 56.0 / 255.0, green: 105.0 / 255.0, blue: 83.0 / 255.0)
    private let keptAccent = Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0)

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "d MMM HH:mm"
        return f
    }()

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useMB, .useGB]
        f.countStyle = .file
        return f
    }()

    private var comp: CompilationCoordinator {
        appState.compilation
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            filterAndSortBar

            Divider()
                .overlay(Color.white.opacity(0.08))

            clipList

            Divider()
                .overlay(Color.white.opacity(0.08))

            footer
        }
        .frame(width: 310)
        .background(sidebarBackground)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(width: 1)
        }
        .overlay {
            if comp.isDropTargeted {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.accentColor.opacity(0.9), lineWidth: 2)
                    .background(Color.accentColor.opacity(0.08))
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(
            of: [.fileURL],
            isTargeted: Binding(
                get: { comp.isDropTargeted },
                set: { comp.isDropTargeted = $0 }
            ),
            perform: handleDrop(providers:)
        )
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "film.stack")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.cyan)

            Text("Compilation")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))

            Text("\(comp.includedClips.count)/\(comp.clips.count)")
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.78))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.white.opacity(0.09), in: Capsule())

            Spacer()

            Menu {
                Button("Add Clips…") {
                    comp.addClipsWithPanel()
                }
                Button("Add Folder…") {
                    comp.addFolderWithPanel()
                }
                Divider()
                Button("Quick Merge Dialog…") {
                    let urls = comp.includedClips.map(\.url)
                    appState.openMergeSheet(with: urls)
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.84))
                    .frame(width: 26, height: 26)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(RoundedRectangle(cornerRadius: 5))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Add clips or folder to compilation")

            Button {
                appState.closeCompilationWorkspace()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.65))
                    .frame(width: 26, height: 26)
                    .contentShape(RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .help("Exit compilation mode")
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private var filterAndSortBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                ForEach(CompilationFilter.allCases) { item in
                    if item == .incompatible && comp.incompatibleCount == 0 && comp.filter != .incompatible {
                        EmptyView()
                    } else {
                        let selected = comp.filter == item
                        Button {
                            comp.filter = item
                        } label: {
                            Text(filterTitle(for: item))
                                .font(.system(size: 11.5, weight: selected ? .semibold : .medium).monospacedDigit())
                                .lineLimit(1)
                                .foregroundStyle(
                                    selected
                                        ? Color.black
                                        : (item == .incompatible ? Color.orange : Color.white.opacity(0.75))
                                )
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    selected
                                        ? (item == .incompatible ? Color.orange : Color.white.opacity(0.88))
                                        : Color.white.opacity(0.06),
                                    in: RoundedRectangle(cornerRadius: 5)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 6) {
                Menu {
                    ForEach(CompilationSortMode.allCases) { mode in
                        Button {
                            comp.applySort(mode)
                        } label: {
                            HStack {
                                Text(mode.displayName)
                                if comp.sortMode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 10.5))
                        Text("Sort: \(comp.sortMode.shortLabel)")
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.82))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(RoundedRectangle(cornerRadius: 5))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Spacer()

                if comp.isProbingAny {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Scanning…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private func filterTitle(for item: CompilationFilter) -> String {
        switch item {
        case .all: return "All"
        case .included: return "In \(comp.includedClips.count)"
        case .edited: return "Edited \(comp.editedCount)"
        case .incompatible: return "⚠ \(comp.incompatibleCount)"
        }
    }

    private var clipList: some View {
        let items = comp.filteredClips
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 4) {
                    if items.isEmpty {
                        Text(comp.filter == .all ? "Drop clips or folders here." : "No clips match this filter.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 24)
                    } else {
                        ForEach(items) { clip in
                            clipRow(clip)
                                .id(clip.id)
                                .onDrag {
                                    dragModel.draggingClipID = clip.id
                                    return NSItemProvider(object: clip.id.uuidString as NSString)
                                }
                                .onDrop(
                                    of: [.text],
                                    delegate: CompilationClipDropDelegate(
                                        targetClipID: clip.id,
                                        appState: appState,
                                        dragModel: dragModel
                                    )
                                )
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .onChange(of: comp.activeClipID) { _, newID in
                if let newID {
                    withAnimation(.easeOut(duration: 0.14)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
        }
    }

    private func clipRow(_ clip: CompilationClip) -> some View {
        let isSelected = comp.activeClipID == clip.id
        let includedNum = comp.includedNumber(for: clip.id)
        let blockingIssues = comp.blockingIssues(for: clip.id)
        let isCompatible = blockingIssues.isEmpty
        let thumb = comp.thumbnails[clip.id]

        return HStack(spacing: 7) {
            Button {
                comp.toggleIncluded(id: clip.id)
            } label: {
                Image(systemName: clip.isIncluded ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(clip.isIncluded ? keptAccent : Color.white.opacity(0.32))
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(clip.isIncluded ? "Exclude clip from compilation (V)" : "Include clip in compilation (V)")

            ZStack(alignment: .bottomLeading) {
                Group {
                    if let thumb {
                        Image(decorative: thumb, scale: 1.0)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Rectangle()
                            .fill(Color.white.opacity(0.06))
                            .overlay {
                                Image(systemName: clip.isAudioOnly ? "waveform" : "film")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.white.opacity(0.34))
                            }
                    }
                }
                .frame(width: 68, height: 40)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 4))

                if let num = includedNum {
                    Text("\(num)")
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 3))
                        .padding(2)
                }
            }
            .opacity(clip.isIncluded ? 1.0 : 0.45)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(clip.url.lastPathComponent)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(clip.isIncluded ? .white.opacity(0.92) : .white.opacity(0.45))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 2)

                    if clip.isIncluded && clip.mediaInfo != nil {
                        Circle()
                            .fill(isCompatible ? keptAccent : Color.orange)
                            .frame(width: 7, height: 7)
                            .help(
                                isCompatible
                                    ? "Compatible for lossless Stream Copy"
                                    : blockingIssues.map(\.message).joined(separator: "\n")
                            )
                    } else if clip.probeError != nil {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                            .help(clip.probeError ?? "Probe failed")
                    }
                }

                HStack(spacing: 4) {
                    if let date = clip.displayDate {
                        Text(Self.dateFormatter.string(from: date))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.48))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 2)

                    if clip.mediaInfo != nil {
                        durationBadge(for: clip)
                    } else if clip.probeError == nil {
                        Text("…")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }

                if clip.isEdited || (!isCompatible && clip.isIncluded) {
                    HStack(spacing: 4) {
                        if clip.keptSegmentCount > 1 {
                            tagPill("\(clip.keptSegmentCount) seg", color: .cyan)
                        } else if clip.hasTimeEdits {
                            tagPill("Trim", color: keptAccent)
                        }
                        if let rot = clip.session?.rotationDeltaDegrees, rot != 0 {
                            tagPill("↻\(rot)°", color: .cyan)
                        }
                        if clip.isIncluded, let firstBad = blockingIssues.first {
                            tagPill(firstBad.shortBadge, color: .orange)
                                .help(blockingIssues.map(\.message).joined(separator: "\n"))
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(
            isSelected ? Color.cyan.opacity(0.16) : Color.white.opacity(0.03),
            in: RoundedRectangle(cornerRadius: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(isSelected ? Color.cyan.opacity(0.85) : Color.clear, lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 6))
        .onTapGesture {
            appState.selectCompilationClip(id: clip.id)
        }
        .contextMenu {
            if clip.isMissing {
                Button("Locate Offline Clip…") {
                    appState.relinkCompilationClip(id: clip.id)
                }
                Divider()
            }
            if let audio = clip.session?.externalAudioURL {
                if clip.offlineExternalAudioReference != nil || !FileManager.default.fileExists(atPath: audio.path) {
                    Button("Locate Offline Audio…") {
                        appState.relinkCompilationExternalTrack(id: clip.id, isAudio: true)
                    }
                }
                Button("Remove External Audio") {
                    appState.removeCompilationExternalTrack(id: clip.id, isAudio: true)
                }
            }
            if let subtitle = clip.session?.externalSubtitleURL {
                if clip.offlineExternalSubtitleReference != nil || !FileManager.default.fileExists(atPath: subtitle.path) {
                    Button("Locate Offline Subtitles…") {
                        appState.relinkCompilationExternalTrack(id: clip.id, isAudio: false)
                    }
                }
                Button("Remove External Subtitles") {
                    appState.removeCompilationExternalTrack(id: clip.id, isAudio: false)
                }
            }
            if !clip.externalTrackURLs.isEmpty { Divider() }
            Button(clip.isIncluded ? "Exclude from Compilation (V)" : "Include in Compilation (V)") {
                comp.toggleIncluded(id: clip.id)
            }
            if !isCompatible && clip.isIncluded {
                Button("Use as Reference (Move to #1)") {
                    comp.setAsReference(id: clip.id)
                }
            }
            Divider()
            Button("Move Up") {
                comp.moveClip(id: clip.id, by: -1)
            }
            Button("Move Down") {
                comp.moveClip(id: clip.id, by: 1)
            }
            Divider()
            if clip.isEdited {
                Button("Reset Clip Edits") {
                    appState.resetCompilationClipEdits(id: clip.id)
                }
            }
            Button("Export This Clip Only…") {
                appState.selectCompilationClip(id: clip.id)
                appState.openSingleClipExportSheet()
            }
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([clip.url])
            }
            Divider()
            Button("Remove from Compilation", role: .destructive) {
                appState.removeCompilationClip(id: clip.id)
            }
        }
    }

    private func durationBadge(for clip: CompilationClip) -> some View {
        let orig = clip.originalDuration
        let eff = clip.effectiveDuration
        let changed = clip.hasTimeEdits && abs(orig.seconds - eff.seconds) > 0.05
        return Group {
            if changed {
                Text("\(TimeFormatting.formatShortDuration(orig)) → \(TimeFormatting.formatShortDuration(eff))")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(keptAccent)
            } else {
                Text(TimeFormatting.formatShortDuration(eff))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.65))
            }
        }
    }

    private func tagPill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 3))
    }

    private var footer: some View {
        let totalDur = comp.plan?.totalDuration ?? comp.totalOutputDuration
        let estBytes = comp.plan?.estimatedOutputBytes
        let incompatible = comp.incompatibleCount
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Total \(TimeFormatting.formatTimecode(totalDur))")
                    .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.92))
                Spacer()
                if let estBytes, estBytes > 0 {
                    Text("~\(Self.byteFormatter.string(fromByteCount: estBytes))")
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.58))
                }
            }

            if incompatible > 0 && comp.exportMode == .streamCopy {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                    Text("\(incompatible) clip\(incompatible == 1 ? "" : "s") differ for Stream Copy")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange.opacity(0.95))
                        .lineLimit(1)
                    Spacer()
                    Button("Exclude") {
                        comp.excludeIncompatibleClips()
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .controlSize(.small)
                }
            } else {
                HStack(spacing: 5) {
                    Circle()
                        .fill(comp.exportMode == .streamCopy ? keptAccent : Color.cyan)
                        .frame(width: 7, height: 7)
                    Text(comp.exportMode == .streamCopy ? "Stream Copy ready" : "Normalize (VideoToolbox)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.68))
                }
            }

            Button {
                appState.openCompilationExportSheet()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 13, weight: .medium))
                    Text("Export Compilation…")
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white.opacity(comp.includedClips.isEmpty ? 0.45 : 0.96))
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(
                    exportGreen.opacity(comp.includedClips.isEmpty ? 0.4 : 1.0),
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .disabled(comp.includedClips.isEmpty)
        }
        .padding(10)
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
                let resolved: URL?
                if let data = item as? Data {
                    resolved = URL(dataRepresentation: data, relativeTo: nil)
                } else if let url = item as? URL {
                    resolved = url
                } else if let nsurl = item as? NSURL {
                    resolved = nsurl as URL
                } else {
                    resolved = nil
                }
                if let resolved {
                    lock.lock()
                    urls.append(resolved)
                    lock.unlock()
                }
            }
        }

        group.notify(queue: .main) {
            let added = appState.compilation.append(urls: urls)
            if added > 0 {
                appState.showToast("Added \(added) clip(s) to compilation")
            }
        }
        return true
    }
}

private struct CompilationClipDropDelegate: DropDelegate {
    let targetClipID: UUID
    let appState: AppState
    let dragModel: CompilationSidebarDragModel

    func dropEntered(info: DropInfo) {
        guard let draggedID = dragModel.draggingClipID,
              draggedID != targetClipID,
              let targetIndex = appState.compilation.clips.firstIndex(where: { $0.id == targetClipID }) else {
            return
        }
        appState.compilation.reorderClipInteractive(id: draggedID, toIndex: targetIndex)
    }

    func performDrop(info: DropInfo) -> Bool {
        dragModel.draggingClipID = nil
        return true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }
}

private extension TimeFormatting {
    static func formatShortDuration(_ time: CMTime) -> String {
        let total = max(0, Int(time.seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}
