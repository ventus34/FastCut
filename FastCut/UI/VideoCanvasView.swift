import AVFoundation
import AppKit
import SwiftUI

struct VideoCanvasView: View {
    let player: AVPlayer
    let playbackStatus: PlaybackStatus
    let isPreviewOnly: Bool
    let previewFrameImage: NSImage?
    let isLoadingPreviewFrame: Bool
    let containerName: String

    var body: some View {
        ZStack {
            if isPreviewOnly {
                if let previewFrameImage {
                    Image(nsImage: previewFrameImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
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
                                .font(.system(size: 10))
                            Text("\(containerName.uppercased()) Frame Preview · Stream Copy Ready")
                                .font(.system(size: 11, weight: .medium))
                            if isLoadingPreviewFrame {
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
            } else {
                PlayerLayerRepresentable(player: player)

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
                        Text("Playback unavailable in AVPlayer")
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
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 20.0 / 255.0, green: 20.0 / 255.0, blue: 20.0 / 255.0))
    }
}

private struct PlayerLayerRepresentable: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerHostView {
        let view = PlayerHostView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: PlayerHostView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }
}

private final class PlayerHostView: NSView {
    let playerLayer = AVPlayerLayer()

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
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}
