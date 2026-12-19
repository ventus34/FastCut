import AppKit
import SwiftUI

struct ExportQueuePopoverView: View {
    let appState: AppState

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useKB, .useMB, .useGB]
        f.countStyle = .file
        return f
    }()

    private var hasRetryableJobs: Bool {
        appState.exportQueue.jobs.contains { $0.status.canRetry }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Background Export Queue")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if hasRetryableJobs {
                    Button("Retry All") {
                        appState.exportQueue.retryAllRecoverable()
                    }
                    .font(.system(size: 11))
                }
                if appState.exportQueue.jobs.contains(where: { !$0.status.isActive }) {
                    Button("Clear Done") {
                        appState.exportQueue.clearFinished()
                    }
                    .font(.system(size: 11))
                }
            }

            if let error = appState.exportQueue.persistenceError {
                Label("Could not save export queue: \(error)", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if appState.exportQueue.jobs.isEmpty {
                Text("No background export or merge jobs.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(appState.exportQueue.jobs) { job in
                            jobRow(job)
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
        .padding(14)
        .frame(width: 400)
        .preferredColorScheme(.dark)
    }

    private func jobRow(_ job: ExportQueueJob) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(job.title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if job.attemptCount > 1 {
                    Text("#\(job.attemptCount)")
                        .font(.system(size: 9, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.white.opacity(0.08), in: Capsule())
                }
                Spacer()
                statusControls(job)
            }

            switch job.status {
            case .queued:
                Text("Queued…")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            case .running(let progress):
                ProgressView(value: progress.fractionCompleted)
                HStack {
                    Text(progress.stageDescription)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int((progress.fractionCompleted * 100).rounded()))%")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            case .interrupted(let reason):
                Text("Interrupted: \(reason)")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(reason)
            case .completed(_, let size):
                Text("Completed · \(Self.byteFormatter.string(fromByteCount: size))")
                    .font(.system(size: 10))
                    .foregroundStyle(Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0))
            case .cancelled:
                Text("Cancelled")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
            case .failed(let err):
                Text("Failed: \(err)")
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(err)
            }
        }
        .padding(8)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private func statusControls(_ job: ExportQueueJob) -> some View {
        switch job.status {
        case .queued, .running:
            Button("Cancel") {
                appState.exportQueue.cancel(id: job.id)
            }
            .font(.system(size: 10))
            .controlSize(.mini)
        case .completed(let urls, _):
            HStack(spacing: 6) {
                if let first = urls.first {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([first])
                    } label: {
                        Image(systemName: "arrow.up.forward.square")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.borderless)
                    .help("Reveal in Finder")

                    Button {
                        appState.openVideo(url: first)
                        appState.isShowingQueuePopover = false
                    } label: {
                        Image(systemName: "play.circle")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.borderless)
                    .help("Open in FastCut")
                }
            }
        case .interrupted, .failed:
            HStack(spacing: 4) {
                switch job.failureReason {
                case .sourceModified:
                    Button("Retry Anyway") {
                        appState.exportQueue.retry(id: job.id, allowModifiedSource: true)
                    }
                    .font(.system(size: 10))
                    .controlSize(.mini)
                case .destinationExists:
                    Button("Retry New Name") {
                        appState.exportQueue.retry(id: job.id, resolveNameConflict: true)
                    }
                    .font(.system(size: 10))
                    .controlSize(.mini)
                default:
                    Button("Retry") {
                        appState.exportQueue.retry(id: job.id)
                    }
                    .font(.system(size: 10))
                    .controlSize(.mini)
                }

                Button {
                    appState.exportQueue.remove(id: job.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10))
                }
                .buttonStyle(.borderless)
            }
        case .cancelled:
            HStack(spacing: 4) {
                Button("Retry") {
                    appState.exportQueue.retry(id: job.id)
                }
                .font(.system(size: 10))
                .controlSize(.mini)

                Button {
                    appState.exportQueue.remove(id: job.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10))
                }
                .buttonStyle(.borderless)
            }
        }
    }
}

private typealias ExportQueueJob = ExportJobQueue.Job
