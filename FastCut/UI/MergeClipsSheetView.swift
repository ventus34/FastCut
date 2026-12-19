import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class MergeClipsDragModel: ObservableObject {
    @Published var draggingClipID: UUID?
}

struct MergeClipsSheetView: View {
    let appState: AppState
    @StateObject private var dragModel = MergeClipsDragModel()

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useKB, .useMB, .useGB]
        f.countStyle = .file
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            Divider()

            clipListSection

            if let plan = appState.merge.plan {
                summaryRow(plan)

                if !plan.issues.isEmpty {
                    issuesSection(plan.issues)
                }
            }

            if let progress = appState.merge.progress, appState.merge.isMerging {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: progress.fractionCompleted)
                    HStack {
                        Text(progress.stageDescription)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(buildProgressStats(progress))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let error = appState.merge.error {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            Divider()

            footer
        }
        .padding(20)
        .frame(width: 580)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("Merge Compatible Clips (Stream Copy)")
                    .font(.system(size: 15, weight: .semibold))
                Text("Joins compatible video or audio files losslessly without re-encoding.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !appState.merge.clips.isEmpty {
                Menu("Sort") {
                    Button("Name (A–Z)") {
                        let sorted = appState.merge.clips.map(\.url).sorted {
                            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                        }
                        appState.openMergeSheet(with: sorted)
                    }
                    Button("Recorded Date (Oldest)") {
                        let sorted = appState.merge.clips.sorted { lhs, rhs in
                            let ld = lhs.mediaInfo?.metadata.creationDate ?? FolderScanner.fallbackFileDate(for: lhs.url) ?? .distantFuture
                            let rd = rhs.mediaInfo?.metadata.creationDate ?? FolderScanner.fallbackFileDate(for: rhs.url) ?? .distantFuture
                            if ld != rd { return ld < rd }
                            return lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent) == .orderedAscending
                        }.map(\.url)
                        appState.openMergeSheet(with: sorted)
                    }
                }
                .controlSize(.small)
                .disabled(appState.merge.isMerging)

                Button("Clear") {
                    appState.merge.clearClips()
                }
                .disabled(appState.merge.isMerging)
            }
            Button("Add Clips…") {
                appState.merge.addClips()
            }
            .disabled(appState.merge.isMerging)
        }
    }

    private var clipListSection: some View {
        ScrollView {
            VStack(spacing: 6) {
                if appState.merge.clips.isEmpty {
                    Text("No clips selected yet. Drop files here or click “Add Clips…” to add two or more matching files.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 24)
                        .frame(maxWidth: .infinity)
                } else {
                    ForEach(Array(appState.merge.clips.enumerated()), id: \.element.id) { index, clip in
                        HStack(spacing: 8) {
                            Text("\(index + 1).")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 22, alignment: .leading)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(clip.url.lastPathComponent)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                if let info = clip.mediaInfo {
                                    Text("\(info.statusBarSummary) · \(TimeFormatting.formatTimecode(info.duration))")
                                        .font(.system(size: 10).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                } else if let err = clip.probeError {
                                    Text(err)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.red)
                                } else {
                                    Text("Probing…")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Spacer()

                            Button {
                                appState.merge.moveClipUp(id: clip.id)
                            } label: {
                                Image(systemName: "chevron.up")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.borderless)
                            .disabled(index == 0 || appState.merge.isMerging)

                            Button {
                                appState.merge.moveClipDown(id: clip.id)
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.borderless)
                            .disabled(index == appState.merge.clips.count - 1 || appState.merge.isMerging)

                            Button {
                                appState.merge.removeClip(id: clip.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 10))
                            }
                            .buttonStyle(.borderless)
                            .disabled(appState.merge.isMerging)
                        }
                        .padding(8)
                        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                        .onDrag {
                            dragModel.draggingClipID = clip.id
                            return NSItemProvider(object: clip.id.uuidString as NSString)
                        }
                        .onDrop(
                            of: [.text],
                            delegate: MergeClipDropDelegate(
                                targetClipID: clip.id,
                                appState: appState,
                                dragModel: dragModel
                            )
                        )
                    }
                }
            }
        }
        .frame(height: 230)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(appState.merge.isDropTargeted ? Color.accentColor : Color.white.opacity(0.08), lineWidth: appState.merge.isDropTargeted ? 2 : 1)
        )
        .onDrop(
            of: [.fileURL],
            isTargeted: Binding(
                get: { appState.merge.isDropTargeted },
                set: { appState.merge.isDropTargeted = $0 }
            ),
            perform: handleClipDrop(providers:)
        )
    }

    private func summaryRow(_ plan: MergePlan) -> some View {
        HStack {
            Text("Total Duration: \(TimeFormatting.formatTimecode(plan.totalDuration))")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
            Spacer()
            let sizeStr = plan.estimatedOutputBytes.map { "~\(Self.byteFormatter.string(fromByteCount: $0)) · " } ?? ""
            Text("\(sizeStr)\(plan.clips.count) clip(s) · \(plan.containerExtension.uppercased())")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
    }

    private func issuesSection(_ issues: [MergeCompatibilityIssue]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(issues) { issue in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: issue.isBlocking ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(issue.isBlocking ? .red : .orange)
                    Text("\(issue.clipName): \(issue.message)")
                        .font(.system(size: 11))
                        .foregroundStyle(issue.isBlocking ? .red.opacity(0.95) : .white.opacity(0.85))
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
    }

    private func buildProgressStats(_ progress: ExportProgress) -> String {
        var parts = ["\(Int((progress.fractionCompleted * 100).rounded()))%"]
        if let bytes = progress.bytesWritten, bytes > 0 {
            parts.append(Self.byteFormatter.string(fromByteCount: bytes))
        }
        if let speed = progress.speedMultiplier {
            parts.append(String(format: "%.1f×", speed))
        }
        if let eta = progress.estimatedRemainingSeconds {
            parts.append(String(format: "~%.0fs left", eta))
        }
        return parts.joined(separator: " · ")
    }

    private var footer: some View {
        HStack {
            if appState.merge.isMerging {
                Button("Cancel Merge", role: .destructive) {
                    appState.merge.cancelMerge()
                }
            } else {
                Button("Close") {
                    appState.merge.dismissSheet()
                }
                .keyboardShortcut(.cancelAction)
            }

            Spacer()

            if !appState.merge.isMerging {
                if !appState.merge.clips.isEmpty {
                    Button("Trim in Compilation…") {
                        let urls = appState.merge.clips.map(\.url)
                        appState.merge.dismissSheet()
                        appState.openCompilation(urls: urls, folderURL: urls.first?.deletingLastPathComponent(), preserveOrder: true)
                    }
                }

                Button("Queue in Background") {
                    appState.chooseDestinationAndMerge(runInBackground: true)
                }
                .disabled(appState.merge.plan?.canMerge != true)
            }

            Button("Merge & Save…") {
                appState.chooseDestinationAndMerge(runInBackground: false)
            }
            .keyboardShortcut(.defaultAction)
            .disabled(appState.merge.isMerging || appState.merge.plan?.canMerge != true)
        }
    }

    private func handleClipDrop(providers: [NSItemProvider]) -> Bool {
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
            appState.merge.addClips(urls: urls)
        }
        return true
    }
}

private struct MergeClipDropDelegate: DropDelegate {
    let targetClipID: UUID
    let appState: AppState
    let dragModel: MergeClipsDragModel

    func dropEntered(info: DropInfo) {
        guard let draggedID = dragModel.draggingClipID,
              draggedID != targetClipID,
              let fromIdx = appState.merge.clips.firstIndex(where: { $0.id == draggedID }),
              let toIdx = appState.merge.clips.firstIndex(where: { $0.id == targetClipID }) else {
            return
        }
        appState.merge.moveClips(fromOffsets: IndexSet(integer: fromIdx), toOffset: toIdx > fromIdx ? toIdx + 1 : toIdx)
    }

    func performDrop(info: DropInfo) -> Bool {
        dragModel.draggingClipID = nil
        return true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }
}
