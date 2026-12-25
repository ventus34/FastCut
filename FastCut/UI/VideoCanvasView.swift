import AVFoundation
import AppKit
import SwiftUI

struct VideoCanvasView: View {
    let player: AVPlayer
    let playbackStatus: PlaybackStatus
    let isPreviewOnly: Bool
    let isRemuxingPreview: Bool
    let previewFrameImage: NSImage?
    let isLoadingPreviewFrame: Bool
    let containerName: String
    let rotationDeltaDegrees: Int
    var previewProgram: PreviewPlaybackProgram? = nil
    var backendKind: PlaybackBackendKind = .avPlayer
    var continuousDisplayLayer: AVSampleBufferDisplayLayer? = nil
    var activeSubtitleText: String? = nil

    var body: some View {
        ZStack {
            if isPreviewOnly {
                if let previewFrameImage {
                    Image(nsImage: previewFrameImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .rotationEffect(.degrees(Double(-rotationDeltaDegrees)))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "film.stack")
                            .font(.system(size: 32, weight: .light))
                            .foregroundStyle(.white.opacity(0.45))
                        Text("Scrub or step keyframes to preview frames")
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                }

                VStack {
                    HStack {
                        HStack(spacing: 6) {
                            Image(systemName: "eye")
                                .font(.system(size: 11.5))
                            Text(isRemuxingPreview
                                 ? "Preparing Native \(containerName.uppercased()) Preview…"
                                 : "\(containerName.uppercased()) Frame Preview · Stream Copy Ready")
                                .font(.system(size: 12.5, weight: .medium))
                            if isLoadingPreviewFrame || isRemuxingPreview {
                                ProgressView()
                                    .controlSize(.mini)
                            }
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
            } else if backendKind == .ffmpegContinuous, let displayLayer = continuousDisplayLayer {
                SampleBufferLayerRepresentable(displayLayer: displayLayer, rotationDeltaDegrees: rotationDeltaDegrees)

                statusOverlay(unavailableTitle: "Continuous playback unavailable")

                VStack {
                    HStack {
                        HStack(spacing: 6) {
                            Image(systemName: "play.tv")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.cyan)
                            Text("\(containerName.uppercased()) Continuous Engine · Source Untouched")
                                .font(.system(size: 12.5, weight: .medium))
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
            } else {
                PlayerLayerRepresentable(player: player, rotationDeltaDegrees: rotationDeltaDegrees)

                statusOverlay(unavailableTitle: "Playback unavailable in AVPlayer")
            }

            if let subtitleText = activeSubtitleText, !subtitleText.isEmpty {
                VStack {
                    Spacer()
                    Text(subtitleText)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 6))
                        .padding(.horizontal, 36)
                        .padding(.bottom, 22)
                }
                .allowsHitTesting(false)
            }

            if let program = previewProgram, program.mode != .original {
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
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 20.0 / 255.0, green: 20.0 / 255.0, blue: 20.0 / 255.0))
    }

    @ViewBuilder
    private func statusOverlay(unavailableTitle: String) -> some View {
        switch playbackStatus {
        case .loading:
            ProgressView()
                .controlSize(.regular)
                .tint(.white.opacity(0.75))
        case .failed(let message):
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.white.opacity(0.6))
                Text(unavailableTitle)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
            .padding(20)
            .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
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
            if program.isSeparateFiles {
                let name = program.items.first?.outputFileName ?? "Part \(program.selectedFileIndex + 1)"
                text = "Export Preview · Separate File \(program.selectedFileIndex + 1)/\(program.totalFileCount) (\(name))"
            } else if program.operation == .extractAudio {
                text = "Export Preview · Audio Only (\(program.containerExtension.uppercased()))"
            } else if program.operation == .remuxOnly {
                text = "Export Preview · Remux (\(program.containerExtension.uppercased()))"
            } else {
                text = "Export Preview · Plan Simulation (\(program.exportMode.displayName) · \(program.containerExtension.uppercased()))"
            }
        }
        return HStack(spacing: 5) {
            Circle()
                .fill(program.mode == .exportPreview ? Color.cyan : Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0))
                .frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.72), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }
}

private struct SampleBufferLayerRepresentable: NSViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer
    let rotationDeltaDegrees: Int

    func makeNSView(context: Context) -> SampleBufferHostView {
        let view = SampleBufferHostView(displayLayer: displayLayer)
        view.rotationDeltaDegrees = rotationDeltaDegrees
        return view
    }

    func updateNSView(_ nsView: SampleBufferHostView, context: Context) {
        if nsView.rotationDeltaDegrees != rotationDeltaDegrees {
            nsView.rotationDeltaDegrees = rotationDeltaDegrees
        }
    }
}

private final class SampleBufferHostView: NSView {
    let displayLayer: AVSampleBufferDisplayLayer
    var rotationDeltaDegrees: Int = 0 {
        didSet {
            needsLayout = true
        }
    }

    init(displayLayer: AVSampleBufferDisplayLayer) {
        self.displayLayer = displayLayer
        super.init(frame: .zero)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor(red: 20.0 / 255.0, green: 20.0 / 255.0, blue: 20.0 / 255.0, alpha: 1.0).cgColor
        displayLayer.videoGravity = .resizeAspect
        layer?.addSublayer(displayLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let normalized = EditSession.normalizeRotation(rotationDeltaDegrees)
        let swapped = abs(normalized) == 90
        displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        displayLayer.bounds = swapped
            ? CGRect(x: 0, y: 0, width: bounds.height, height: bounds.width)
            : CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        displayLayer.transform = CATransform3DMakeRotation(CGFloat(normalized) * .pi / 180.0, 0, 0, 1)
        CATransaction.commit()
    }
}

private struct PlayerLayerRepresentable: NSViewRepresentable {
    let player: AVPlayer
    let rotationDeltaDegrees: Int

    func makeNSView(context: Context) -> PlayerHostView {
        let view = PlayerHostView()
        view.playerLayer.player = player
        view.rotationDeltaDegrees = rotationDeltaDegrees
        return view
    }

    func updateNSView(_ nsView: PlayerHostView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
        if nsView.rotationDeltaDegrees != rotationDeltaDegrees {
            nsView.rotationDeltaDegrees = rotationDeltaDegrees
        }
    }
}

private final class PlayerHostView: NSView {
    let playerLayer = AVPlayerLayer()
    var rotationDeltaDegrees: Int = 0 {
        didSet {
            needsLayout = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor(red: 20.0 / 255.0, green: 20.0 / 255.0, blue: 20.0 / 255.0, alpha: 1.0).cgColor

        playerLayer.videoGravity = .resizeAspect
        playerLayer.needsDisplayOnBoundsChange = true
        layer?.addSublayer(playerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let normalized = EditSession.normalizeRotation(rotationDeltaDegrees)
        let swapped = abs(normalized) == 90
        playerLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        playerLayer.bounds = swapped
            ? CGRect(x: 0, y: 0, width: bounds.height, height: bounds.width)
            : CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        playerLayer.transform = CATransform3DMakeRotation(CGFloat(normalized) * .pi / 180.0, 0, 0, 1)
        CATransaction.commit()
    }
}
