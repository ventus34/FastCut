import AppKit
import SwiftUI

struct MultiFileActionSheetView: View {
    let appState: AppState
    let urls: [URL]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Opened \(urls.count) Media Files")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Choose whether to combine these files into one timeline or process each file separately in a batch.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(urls, id: \.path) { url in
                        HStack(spacing: 6) {
                            Image(systemName: MediaInfo.supportedAudioExtensions.contains(url.pathExtension.lowercased()) ? "waveform" : "film")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            Text(url.lastPathComponent)
                                .font(.system(size: 11))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(url.pathExtension.uppercased())
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
                    }
                }
            }
            .frame(maxHeight: 150)

            Divider()

            HStack(spacing: 10) {
                Button("Cancel") {
                    appState.pendingMultiFileURLs = nil
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Batch Process Separately…") {
                    let files = urls
                    appState.pendingMultiFileURLs = nil
                    appState.openBatchSheet(with: files)
                }

                Button("Quick Merge…") {
                    let files = urls
                    appState.pendingMultiFileURLs = nil
                    appState.openMergeSheet(with: files)
                }

                Button("Build Compilation…") {
                    let files = urls
                    appState.pendingMultiFileURLs = nil
                    appState.openCompilation(urls: files, folderURL: files.first?.deletingLastPathComponent(), preserveOrder: true)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500)
        .preferredColorScheme(.dark)
    }
}
