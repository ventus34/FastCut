import CoreMedia
import SwiftUI

struct TransportBarView: View {
    let appState: AppState

    private var isReady: Bool {
        appState.playbackController.status == .ready
    }

    var body: some View {
        HStack(spacing: 12) {
            // Left: Current timecode + active A/B indicators
            HStack(spacing: 8) {
                Text(TimeFormatting.formatTimecode(appState.currentTime))
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.92))

                if let markA = appState.session?.markA {
                    markBadge(label: "A", time: markA)
                }
                if let markB = appState.session?.markB {
                    markBadge(label: "B", time: markB)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            // Center: Keyframe & Frame transport controls
            HStack(spacing: 10) {
                transportIconButton(
                    systemName: "backward.end",
                    help: "Previous Keyframe (↑)",
                    disabled: !isReady
                ) {
                    appState.jumpToPreviousKeyframe()
                }

                transportIconButton(
                    systemName: "chevron.left",
                    help: "Previous Frame (←)",
                    disabled: !isReady
                ) {
                    appState.playbackController.stepFrames(-1)
                }

                Button {
                    appState.playbackController.togglePlayPause()
                } label: {
                    Image(systemName: appState.playbackController.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(isReady ? 0.95 : 0.35))
                        .frame(width: 28, height: 28)
                        .background(
                            Circle()
                                .strokeBorder(Color.white.opacity(isReady ? 0.65 : 0.2), lineWidth: 1.4)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!isReady)
                .help("Play / Pause (Space)")

                transportIconButton(
                    systemName: "chevron.right",
                    help: "Next Frame (→)",
                    disabled: !isReady
                ) {
                    appState.playbackController.stepFrames(1)
                }

                transportIconButton(
                    systemName: "forward.end",
                    help: "Next Keyframe (↓)",
                    disabled: !isReady
                ) {
                    appState.jumpToNextKeyframe()
                }
            }

            // Right: Source duration + Kept output duration
            HStack(spacing: 8) {
                if let session = appState.session, session.hasEdits {
                    Text("Out \(TimeFormatting.formatTimecode(session.keptDuration))")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                }

                Text(TimeFormatting.formatTimecode(appState.duration))
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private func markBadge(label: String, time: CMTime) -> some View {
        Text("\(label) \(TimeFormatting.formatTimecode(time))")
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(Color(red: 245.0 / 255.0, green: 205.0 / 255.0, blue: 110.0 / 255.0))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
    }

    private func transportIconButton(
        systemName: String,
        help: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(disabled ? 0.28 : 0.85))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }
}
