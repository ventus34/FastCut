import CoreMedia
import SwiftUI

struct TransportBarView: View {
    let appState: AppState

    private var isReady: Bool {
        appState.playbackController.status == .ready
    }

    private var isPreviewOnly: Bool {
        appState.playbackController.isPreviewOnly
    }

    var body: some View {
        HStack(spacing: 12) {
            // Left: Current timecode (clickable / ⌘G) + active A/B indicators
            HStack(spacing: 8) {
                if appState.isTimecodeJumpFocused {
                    TextField(
                        "HH:MM:SS.mmm",
                        text: Binding(
                            get: { appState.timecodeJumpText },
                            set: { appState.timecodeJumpText = $0 }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .frame(width: 112)
                    .onSubmit {
                        _ = appState.jumpToTimecode(appState.timecodeJumpText)
                    }
                    .onExitCommand {
                        appState.isTimecodeJumpFocused = false
                    }
                } else {
                    Button {
                        appState.focusTimecodeJump()
                    } label: {
                        Text(TimeFormatting.formatTimecode(appState.currentTime))
                            .font(.system(size: 13, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.92))
                    }
                    .buttonStyle(.plain)
                    .help("Click or press ⌘G to jump to timecode")
                    .accessibilityLabel("Playhead \(TimeFormatting.formatTimecode(appState.currentTime))")
                }

                if let markA = appState.session?.markA {
                    Button {
                        appState.scrub(to: markA)
                    } label: {
                        markBadge(label: "A", time: markA)
                    }
                    .buttonStyle(.plain)
                    .help("Jump to Mark A")
                }
                if let markB = appState.session?.markB {
                    Button {
                        appState.scrub(to: markB)
                    } label: {
                        markBadge(label: "B", time: markB)
                    }
                    .buttonStyle(.plain)
                    .help("Jump to Mark B")
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            // Center: Keyframe & Frame transport controls
            HStack(spacing: 8) {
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
                        .foregroundStyle(.white.opacity(isReady && !isPreviewOnly ? 0.95 : 0.3))
                        .frame(width: 28, height: 28)
                        .background(
                            Circle()
                                .strokeBorder(Color.white.opacity(isReady && !isPreviewOnly ? 0.65 : 0.2), lineWidth: 1.4)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!isReady || isPreviewOnly)
                .help(isPreviewOnly ? "Continuous playback unavailable in preview-only container" : "Play / Pause (Space)")
                .accessibilityLabel(appState.playbackController.isPlaying ? "Pause" : "Play")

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

                if !isPreviewOnly {
                    Menu {
                        ForEach(PlaybackController.supportedRates, id: \.self) { rate in
                            Button {
                                appState.setPlaybackRate(rate)
                            } label: {
                                HStack {
                                    Text(String(format: "%g×", rate))
                                    if abs(appState.playbackController.playbackRate - rate) < 0.01 {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Text(String(format: "%g×", appState.playbackController.playbackRate))
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(abs(appState.playbackController.playbackRate - 1.0) > 0.01 ? Color.cyan : .white.opacity(0.75))
                            .padding(.horizontal, 6)
                            .frame(height: 20)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Playback Speed (J slower / L faster)")

                    Button {
                        appState.toggleMute()
                    } label: {
                        Image(systemName: appState.playbackController.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(appState.playbackController.isMuted ? .orange : .white.opacity(0.75))
                            .frame(width: 22, height: 20)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .help("Toggle Mute (M)")

                    if appState.playbackController.availableAudioOptions.count > 1 {
                        Menu {
                            ForEach(appState.playbackController.availableAudioOptions) { option in
                                Button {
                                    appState.selectPreviewAudioTrack(at: option.id)
                                } label: {
                                    HStack {
                                        Text(option.displayName)
                                        if appState.playbackController.selectedPreviewAudioIndex == option.id {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "waveform.and.mic")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.75))
                                .frame(width: 22, height: 20)
                                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Select preview audio track")
                    }
                }

                if appState.session?.hasEdits == true && !isPreviewOnly {
                    Button {
                        appState.toggleSkipRemovedDuringPlayback()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "forward.frame")
                                .font(.system(size: 9, weight: .semibold))
                            Text("Skip Cuts")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(appState.skipRemovedDuringPlayback ? .black : .white.opacity(0.8))
                        .padding(.horizontal, 7)
                        .frame(height: 20)
                        .background(
                            appState.skipRemovedDuringPlayback
                                ? Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0)
                                : Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Skip removed sections during playback (P)")
                    .accessibilityLabel("Skip removed sections during playback")
                    .accessibilityValue(appState.skipRemovedDuringPlayback ? "On" : "Off")
                }
            }

            // Right: Rotation badge + Kept output duration + Source duration
            HStack(spacing: 8) {
                if let rot = appState.session?.rotationDeltaDegrees, rot != 0 {
                    Button {
                        appState.rotateClockwise()
                    } label: {
                        Label("\(rot)°", systemImage: "rotate.right")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.cyan)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.cyan.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .help("Lossless container rotation applied (R to rotate CW, ⇧R CCW)")
                }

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
        .accessibilityLabel(help)
    }
}
