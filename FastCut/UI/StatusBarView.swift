import SwiftUI

struct StatusBarView: View {
    let appState: AppState

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter
    }()

    var body: some View {
        HStack(spacing: 10) {
            leftInfo
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            rightInfo
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(Color.black.opacity(0.68))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.white.opacity(0.08))
                .frame(height: 1)
        }
    }

    private var leftInfo: some View {
        HStack(spacing: 8) {
            Button {
                appState.openVideoPicker()
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 22, height: 18)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            .help("Open Video (⌘O)")
            .accessibilityLabel("Open Video")

            if let info = appState.mediaInfo {
                responsiveMediaDetails(info)
                    .help(buildTooltip(for: info))
            } else if appState.isProbing {
                Text("Analyzing video…")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
            } else if let url = appState.sourceURL {
                Text(url.lastPathComponent)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            } else {
                Text("No video open")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
    }

    private func responsiveMediaDetails(_ info: MediaInfo) -> some View {
        let sizeText = info.fileSize.flatMap { $0 > 0 ? Self.byteFormatter.string(fromByteCount: $0) : nil }
        let fullText = [info.statusBarSummary, sizeText].compactMap { $0 }.joined(separator: " · ")

        return ViewThatFits(in: .horizontal) {
            Text(fullText)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)

            Text(info.statusBarSummary)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)

            if let v = info.primaryVideo {
                Text("\(v.displayDimensions) · \(v.displayCodecName)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
        }
    }

    private var rightInfo: some View {
        HStack(spacing: 8) {
            if let info = appState.mediaInfo {
                Text(info.audioSummary)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.62))
            }

            streamCopyStatusBadge

            Button {
                appState.isShowingShortcutsSheet = true
            } label: {
                Text("?")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 18, height: 18)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Keyboard Shortcuts (?)")
            .accessibilityLabel("Keyboard Shortcuts")
        }
    }

    private var streamCopyStatusBadge: some View {
        let plan = appState.previewExportPlan
        let color: Color
        let text: String
        let helpText: String

        if !appState.ffmpegAvailable {
            color = Color.red.opacity(0.9)
            text = "FFmpeg Missing"
            helpText = "Install FFmpeg (e.g. brew install ffmpeg) or set FASTCUT_FFMPEG_PATH."
        } else if let plan, !plan.blockingIssues.isEmpty {
            color = Color.orange.opacity(0.95)
            text = "Stream Copy Blocked"
            helpText = plan.blockingIssues.map(\.message).joined(separator: "\n")
        } else if let plan, plan.hasBoundaryShifts {
            color = Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0)
            text = "Stream Copy (Aligned)"
            helpText = "Lossless Stream Copy ready. Cuts will align to verified keyframes."
        } else {
            color = Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0)
            text = "Stream Copy"
            helpText = "Lossless Stream Copy ready (no re-encoding)."
        }

        return Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(color)
            .help(helpText)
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
            if v.rotationDegrees != 0 {
                lines.append("Rotation: \(v.rotationDegrees)°")
            }
            lines.append("Time Base: \(v.timeBase.numerator)/\(v.timeBase.denominator)")
        }
        lines.append("Streams: \(info.videoStreams.count) video, \(info.audioStreams.count) audio, \(info.auxiliaryStreams.count) aux")
        return lines.joined(separator: "\n")
    }
}
