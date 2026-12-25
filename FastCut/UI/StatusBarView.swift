import AppKit
import SwiftUI

struct StatusBarView: View {
    let appState: AppState
    @Environment(\.openSettings) private var openSettings

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter
    }()

    private let hdrAccent = Color(red: 245.0 / 255.0, green: 196.0 / 255.0, blue: 88.0 / 255.0)

    var body: some View {
        HStack(spacing: 12) {
            leftInfo
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            rightInfo
                .fixedSize()
        }
        .padding(.horizontal, 14)
        .frame(height: 36)
        .background(Color.black.opacity(0.68))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 1)
        }
    }

    private var leftInfo: some View {
        HStack(spacing: 10) {
            Button {
                appState.openVideoPicker()
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(width: 28, height: 24)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .help("Open Media (⌘O)")
            .accessibilityLabel("Open Media")

            if let info = appState.mediaInfo {
                responsiveMediaDetails(info)
                    .help(buildTooltip(for: info))
            } else if appState.isProbing {
                Text("Analyzing media…")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.6))
            } else if let url = appState.sourceURL {
                Text(url.lastPathComponent)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            } else {
                Text("No media open")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
    }

    @ViewBuilder
    private func responsiveMediaDetails(_ info: MediaInfo) -> some View {
        let sizeText = info.fileSize.flatMap { $0 > 0 ? Self.byteFormatter.string(fromByteCount: $0) : nil }

        if let video = info.primaryVideo, video.hdrFormat != .sdr,
           let hdrFull = video.hdrStatusFullText,
           let hdrCompact = video.hdrStatusCompactText {
            let baseSummary = info.statusBarSummaryWithoutHDRBadge
            let baseWithSize = [baseSummary, sizeText].compactMap { $0 }.joined(separator: " · ")

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(baseWithSize)
                        .font(.system(size: 12.5).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                    hdrPill(hdrFull)
                }

                HStack(spacing: 8) {
                    Text(baseSummary)
                        .font(.system(size: 12.5).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                    hdrPill(hdrFull)
                }

                HStack(spacing: 8) {
                    Text(baseSummary)
                        .font(.system(size: 12.5).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                    hdrPill(hdrCompact)
                }

                HStack(spacing: 8) {
                    Text("\(video.displayDimensions) · \(video.displayCodecName)")
                        .font(.system(size: 12.5).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                    hdrPill(hdrCompact)
                }

                Text("\(video.displayDimensions) · \(video.displayCodecName)")
                    .font(.system(size: 12.5).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
            }
        } else {
            let fullText = [info.statusBarSummary, sizeText].compactMap { $0 }.joined(separator: " · ")

            ViewThatFits(in: .horizontal) {
                Text(fullText)
                    .font(.system(size: 12.5).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)

                Text(info.statusBarSummary)
                    .font(.system(size: 12.5).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)

                if let v = info.primaryVideo {
                    Text("\(v.displayDimensions) · \(v.displayCodecName)")
                        .font(.system(size: 12.5).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                }
            }
        }
    }

    private func hdrPill(_ text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "sun.max.fill")
                .font(.system(size: 10.5, weight: .semibold))
            Text(text)
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .lineLimit(1)
        }
        .foregroundStyle(hdrAccent)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(hdrAccent.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(hdrAccent.opacity(0.32), lineWidth: 1))
        .fixedSize(horizontal: true, vertical: false)
    }

    private var rightInfo: some View {
        HStack(spacing: 10) {
            if !appState.exportQueue.jobs.isEmpty {
                queueBadge
            }

            if let info = appState.mediaInfo {
                Text(info.audioSummary)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
            }

            streamCopyStatusBadge

            Button {
                appState.isShowingShortcutsSheet = true
            } label: {
                Text("?")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 24, height: 24)
                    .background(Color.white.opacity(0.10), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Keyboard Shortcuts (?)")
            .accessibilityLabel("Keyboard Shortcuts")
        }
    }

    private var queueBadge: some View {
        let jobs = appState.exportQueue.jobs
        let activeCount = appState.exportQueue.activeCount
        let interruptedCount = appState.exportQueue.interruptedCount
        let failedCount = appState.exportQueue.failedCount
        let attentionCount = interruptedCount + failedCount
        let runningProgress: Int? = {
            if let running = appState.exportQueue.runningJob,
               case .running(let prog) = running.status {
                return Int((prog.fractionCompleted * 100).rounded())
            }
            return nil
        }()

        let label: String
        if activeCount > 0 {
            if let pct = runningProgress {
                label = "Queue \(activeCount) · \(pct)%"
            } else {
                label = "Queue \(activeCount)"
            }
        } else if interruptedCount > 0 {
            label = "\(interruptedCount) Interrupted"
        } else if failedCount > 0 {
            label = "\(failedCount) Failed"
        } else {
            label = "\(jobs.count) Job\(jobs.count == 1 ? "" : "s")"
        }

        let badgeColor: Color = activeCount > 0
            ? Color.cyan
            : (attentionCount > 0 ? Color.orange : .white.opacity(0.84))

        return Button {
            appState.isShowingQueuePopover.toggle()
        } label: {
            HStack(spacing: 5) {
                if activeCount > 0 {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: attentionCount > 0 ? "exclamationmark.triangle.fill" : "tray.full")
                        .font(.system(size: 11))
                }
                Text(label)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .lineLimit(1)
            }
            .foregroundStyle(badgeColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
            .contentShape(RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .help("View background export queue")
        .popover(isPresented: Binding(
            get: { appState.isShowingQueuePopover },
            set: { appState.isShowingQueuePopover = $0 }
        )) {
            ExportQueuePopoverView(appState: appState)
        }
    }

    @ViewBuilder
    private var streamCopyStatusBadge: some View {
        let plan = appState.previewExportPlan
        if !appState.ffmpegAvailable {
            Button {
                openSettings()
            } label: {
                Text("FFmpeg Missing · Configure")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.red.opacity(0.95))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .contentShape(RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .help("Click to configure FFmpeg path in Settings (⌘,), or run: brew install ffmpeg")
        } else {
            let badge = streamCopyBadgeMetadata(plan: plan)
            Text(badge.text)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(badge.color)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .help(badge.helpText)
        }
    }

    private func streamCopyBadgeMetadata(plan: ExportPlan?) -> (color: Color, text: String, helpText: String) {
        if let plan, !plan.blockingIssues.isEmpty {
            return (
                Color.orange.opacity(0.95),
                plan.mode == .audioConvert ? "Convert Blocked" : "Stream Copy Blocked",
                plan.blockingIssues.map(\.message).joined(separator: "\n")
            )
        }
        if let plan, plan.mode == .audioConvert, let conv = plan.audioConversion {
            return (
                Color.cyan,
                "Audio Convert (\(conv.format.shortName))",
                "Export will convert audio to \(conv.shortDescription)."
            )
        }
        if let plan, plan.hasBoundaryShifts {
            return (
                Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0),
                "Stream Copy (Aligned)",
                "Lossless Stream Copy ready. Cuts will align to verified keyframes."
            )
        }
        return (
            Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0),
            "Stream Copy",
            "Lossless Stream Copy ready (no re-encoding)."
        )
    }

    private func buildTooltip(for info: MediaInfo) -> String {
        var lines: [String] = [info.url.lastPathComponent]
        lines.append(info.statusBarSummary)
        if let size = info.fileSize, size > 0 {
            lines.append("Size: \(Self.byteFormatter.string(fromByteCount: size))")
        }
        lines.append("Container: \(info.formatLongName ?? info.formatName)")
        if let v = info.primaryVideo {
            if let pix = v.pixelFormat {
                lines.append("Pixel Format: \(pix)")
            }
            let hdrLines = v.hdrTooltipLines
            if !hdrLines.isEmpty {
                lines.append(contentsOf: hdrLines)
            }
            if v.rotationDegrees != 0 {
                lines.append("Rotation: \(v.rotationDegrees)°")
            }
            lines.append("Time Base: \(v.timeBase.numerator)/\(v.timeBase.denominator)")
        }
        if !info.chapters.isEmpty {
            lines.append("Chapters: \(info.chapters.count)")
        }
        lines.append("Streams: \(info.videoStreams.count) video, \(info.audioStreams.count) audio, \(info.auxiliaryStreams.count) aux")
        return lines.joined(separator: "\n")
    }
}
