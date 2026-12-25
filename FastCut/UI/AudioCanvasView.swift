import CoreMedia
import SwiftUI

@MainActor
private final class AudioCanvasScrubModel: ObservableObject {
    var isScrubbingWaveform = false
}

struct AudioCanvasView: View {
    let appState: AppState
    @StateObject private var scrubModel = AudioCanvasScrubModel()

    private let keptColor = Color(red: 62.0 / 255.0, green: 109.0 / 255.0, blue: 88.0 / 255.0)
    private let removedColor = Color(red: 118.0 / 255.0, green: 59.0 / 255.0, blue: 65.0 / 255.0)
    private let selectionColor = Color(red: 245.0 / 255.0, green: 196.0 / 255.0, blue: 88.0 / 255.0)
    private let accentCyan = Color.cyan

    var body: some View {
        ZStack {
            VStack(spacing: 22) {
                Spacer(minLength: 12)

                metadataHeader

                largeWaveformCard
                    .padding(.horizontal, 28)

                Spacer(minLength: 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if appState.playbackController.backendKind == .ffmpegContinuous {
                VStack {
                    HStack {
                        HStack(spacing: 6) {
                            Image(systemName: "waveform.circle")
                                .font(.system(size: 10))
                                .foregroundStyle(.cyan)
                            Text("\((appState.mediaInfo?.containerExtension ?? "").uppercased()) Audio Engine · Source Untouched")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.68), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                        .padding(12)

                        Spacer()
                    }
                    Spacer()
                }
                .allowsHitTesting(false)
            }

            if let program = appState.activePreviewProgram, program.mode != .original {
                VStack {
                    HStack {
                        Spacer()
                        previewBadge(program)
                            .padding(12)
                    }
                    Spacer()
                }
                .allowsHitTesting(false)
            }

            statusOverlay
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 20.0 / 255.0, green: 20.0 / 255.0, blue: 20.0 / 255.0))
    }

    private var metadataHeader: some View {
        HStack(spacing: 20) {
            ZStack {
                if let cover = appState.coverArtImage {
                    Image(nsImage: cover)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 112, height: 112)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(
                            LinearGradient(
                                colors: [Color.white.opacity(0.08), Color.white.opacity(0.03)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 112, height: 112)
                        .overlay(
                            Image(systemName: "waveform")
                                .font(.system(size: 38, weight: .light))
                                .foregroundStyle(.white.opacity(0.45))
                        )
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)

            VStack(alignment: .leading, spacing: 6) {
                let title = appState.mediaInfo?.metadata.title
                    ?? appState.sourceURL?.lastPathComponent
                    ?? "Audio File"
                Text(title)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.94))
                    .lineLimit(2)

                if let subtitle = buildArtistAlbumLine() {
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                }

                if let info = appState.mediaInfo, let audio = info.primaryAudio {
                    HStack(spacing: 6) {
                        specPill(info.containerExtension.uppercased())
                        specPill(audio.displayCodecName)
                        if let sr = audio.sampleRate {
                            specPill(sr % 1000 == 0 ? "\(sr / 1000) kHz" : String(format: "%.1f kHz", Double(sr) / 1000.0))
                        }
                        if let ch = audio.channels {
                            specPill(ch == 1 ? "Mono" : (ch == 2 ? "Stereo" : "\(ch)ch"))
                        }
                        if let bps = audio.bitRate ?? info.bitRate, bps > 0 {
                            specPill("\(Int((Double(bps) / 1000.0).rounded())) kbps")
                        }
                        if info.attachedPictureStream != nil {
                            specPill("Cover Art", tint: .cyan)
                        }
                    }
                    .padding(.top, 2)
                }

                if let plan = appState.previewExportPlan, plan.mode == .audioConvert, let conv = plan.audioConversion {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10))
                        Text("Convert → \(conv.shortDescription)")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(accentCyan)
                    .padding(.top, 2)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 36)
        .frame(maxWidth: 920)
    }

    private func buildArtistAlbumLine() -> String? {
        guard let meta = appState.mediaInfo?.metadata else { return nil }
        var parts: [String] = []
        if let artist = meta.artist { parts.append(artist) }
        if let album = meta.album { parts.append(album) }
        if let date = meta.date { parts.append(date) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func specPill(_ text: String, tint: Color = .white) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(tint.opacity(0.85))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.09), in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(tint.opacity(0.14), lineWidth: 0.75))
    }

    private var largeWaveformCard: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let height = max(1, geo.size.height)
            let totalSeconds = max(0.001, appState.duration.seconds)
            let startOffset = appState.session?.sourceRange.start.seconds ?? 0

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.white.opacity(0.035))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.10), lineWidth: 1))

                Canvas { context, size in
                    let bounds = CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1)
                    context.clip(to: Path(roundedRect: bounds, cornerRadius: 9))

                    let midY = size.height / 2.0
                    context.fill(
                        Path(CGRect(x: 0, y: midY - 0.5, width: size.width, height: 1)),
                        with: .color(.white.opacity(0.10))
                    )

                    if let session = appState.session {
                        for seg in session.segments {
                            let x0 = CGFloat((seg.start.seconds - startOffset) / totalSeconds) * size.width
                            let x1 = CGFloat((seg.end.seconds - startOffset) / totalSeconds) * size.width
                            context.fill(
                                Path(CGRect(x: x0, y: 0, width: max(1, x1 - x0), height: size.height)),
                                with: .color(keptColor.opacity(0.18))
                            )
                        }
                        for rem in session.removedRanges {
                            let x0 = CGFloat((rem.start.seconds - startOffset) / totalSeconds) * size.width
                            let x1 = CGFloat((rem.end.seconds - startOffset) / totalSeconds) * size.width
                            context.fill(
                                Path(CGRect(x: x0, y: 0, width: max(1, x1 - x0), height: size.height)),
                                with: .color(removedColor.opacity(0.28))
                            )
                        }
                    }

                    let peaks = appState.timeline.overviewWaveformPeaks
                    if !peaks.isEmpty {
                        let barStep = size.width / CGFloat(peaks.count)
                        let barWidth = max(1.0, barStep * 0.72)
                        let maxHalfH = size.height * 0.43
                        let playheadSec = appState.currentTime.seconds

                        for (idx, peak) in peaks.enumerated() {
                            let bx = CGFloat(idx) * barStep
                            if bx + barStep < 0 || bx > size.width { continue }
                            let barTime = startOffset + (Double(idx) / Double(peaks.count)) * totalSeconds
                            let halfH = max(1.5, CGFloat(min(1.0, max(0.0, peak))) * maxHalfH)
                            let rect = CGRect(x: bx, y: midY - halfH, width: barWidth, height: halfH * 2.0)
                            let color: Color = barTime <= playheadSec
                                ? accentCyan.opacity(0.85)
                                : Color.white.opacity(0.45)
                            context.fill(Path(roundedRect: rect, cornerRadius: 0.75), with: .color(color))
                        }
                    }

                    if let sel = appState.session?.selection {
                        let x0 = CGFloat((sel.start.seconds - startOffset) / totalSeconds) * size.width
                        let x1 = CGFloat((sel.end.seconds - startOffset) / totalSeconds) * size.width
                        context.fill(
                            Path(CGRect(x: x0, y: 0, width: max(1, x1 - x0), height: size.height)),
                            with: .color(selectionColor.opacity(0.18))
                        )
                        context.stroke(
                            Path(CGRect(x: x0, y: 1, width: max(1, x1 - x0), height: size.height - 2)),
                            with: .color(selectionColor.opacity(0.85)),
                            lineWidth: 1.5
                        )
                    }

                    let px = CGFloat((appState.currentTime.seconds - startOffset) / totalSeconds) * size.width
                    context.fill(
                        Path(CGRect(x: max(0, min(size.width - 2, px - 1)), y: 0, width: 2, height: size.height)),
                        with: .color(.white.opacity(0.95))
                    )
                }

                if appState.timeline.overviewWaveformPeaks.isEmpty {
                    VStack(spacing: 6) {
                        if appState.timeline.isGeneratingWaveform {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(appState.timeline.isGeneratingWaveform ? "Generating audio waveform…" : "Audio waveform unavailable")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    .frame(width: width, height: height)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !scrubModel.isScrubbingWaveform {
                            scrubModel.isScrubbingWaveform = true
                            appState.beginScrub(resumeIfPlaying: true)
                        }
                        let fraction = max(0.0, min(1.0, Double(value.location.x / width)))
                        let targetSec = startOffset + fraction * totalSeconds
                        appState.scrub(to: CMTime(seconds: targetSec, preferredTimescale: 60_000), coalescing: true)
                    }
                    .onEnded { _ in
                        scrubModel.isScrubbingWaveform = false
                        appState.finishScrub()
                    }
            )
        }
        .frame(maxWidth: 960, minHeight: 150, maxHeight: 210)
    }

    @ViewBuilder
    private var statusOverlay: some View {
        switch appState.playbackController.status {
        case .loading:
            ProgressView()
                .controlSize(.regular)
                .tint(.white.opacity(0.75))
        case .failed(let message):
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(.white.opacity(0.6))
                Text("Audio playback unavailable")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            .padding(20)
            .background(Color.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
        case .idle, .ready:
            EmptyView()
        }
    }

    private func previewBadge(_ program: PreviewPlaybackProgram) -> some View {
        let text: String
        switch program.mode {
        case .original:
            text = "Original"
        case .edited:
            text = "Edited Preview · \(program.items.count) seg"
        case .exportPreview:
            if program.exportMode == .audioConvert {
                text = "Export Preview · Convert Audio (\(program.containerExtension.uppercased()))"
            } else if program.isSeparateFiles {
                let name = program.items.first?.outputFileName ?? "Part \(program.selectedFileIndex + 1)"
                text = "Export Preview · File \(program.selectedFileIndex + 1)/\(program.totalFileCount) (\(name))"
            } else {
                text = "Export Preview · Audio Stream Copy (\(program.containerExtension.uppercased()))"
            }
        }
        return HStack(spacing: 5) {
            Circle()
                .fill(program.mode == .exportPreview ? Color.cyan : Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0))
                .frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.72), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }
}
