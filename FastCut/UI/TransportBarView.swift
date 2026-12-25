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
                    .font(.system(size: 14, weight: .medium).monospacedDigit())
                    .frame(width: 132)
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
                            .font(.system(size: 15, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.94))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .contentShape(RoundedRectangle(cornerRadius: 5))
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
            let isAudioOnly = appState.mediaInfo?.isAudioOnly == true
            HStack(spacing: 10) {
                if !isAudioOnly {
                    transportIconButton(
                        systemName: "backward.end",
                        help: "Previous Keyframe (↑)",
                        disabled: !isReady
                    ) {
                        appState.jumpToPreviousKeyframe()
                    }
                }

                transportIconButton(
                    systemName: "chevron.left",
                    help: isAudioOnly ? "Step Back 50 ms (←)" : "Previous Frame (←)",
                    disabled: !isReady
                ) {
                    appState.playbackController.stepFrames(-1)
                }

                Button {
                    appState.playbackController.togglePlayPause()
                } label: {
                    Image(systemName: appState.playbackController.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white.opacity(isReady && !isPreviewOnly ? 0.96 : 0.3))
                        .frame(width: 38, height: 38)
                        .background(
                            Circle()
                                .fill(Color.white.opacity(isReady && !isPreviewOnly ? 0.10 : 0.03))
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(isReady && !isPreviewOnly ? 0.72 : 0.22), lineWidth: 1.5)
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!isReady || isPreviewOnly)
                .help(isPreviewOnly ? "Continuous playback unavailable in preview-only container" : "Play / Pause (Space)")
                .accessibilityLabel(appState.playbackController.isPlaying ? "Pause" : "Play")

                transportIconButton(
                    systemName: "chevron.right",
                    help: isAudioOnly ? "Step Forward 50 ms (→)" : "Next Frame (→)",
                    disabled: !isReady
                ) {
                    appState.playbackController.stepFrames(1)
                }

                if !isAudioOnly {
                    transportIconButton(
                        systemName: "forward.end",
                        help: "Next Keyframe (↓)",
                        disabled: !isReady
                    ) {
                        appState.jumpToNextKeyframe()
                    }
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
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(abs(appState.playbackController.playbackRate - 1.0) > 0.01 ? Color.cyan : .white.opacity(0.82))
                            .padding(.horizontal, 8)
                            .frame(height: 26)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Playback Speed (J slower / L faster)")

                    Button {
                        appState.toggleMute()
                    } label: {
                        Image(systemName: appState.playbackController.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(appState.playbackController.isMuted ? .orange : .white.opacity(0.82))
                            .frame(minWidth: 30, minHeight: 26)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .help("Toggle Mute (M)")

                    if let streams = appState.mediaInfo?.audioStreams, streams.count > 1 {
                        Menu {
                            ForEach(streams, id: \.index) { stream in
                                Button {
                                    appState.selectAudioStream(streamIndex: stream.index)
                                } label: {
                                    HStack {
                                        Text("#\(stream.index) \(stream.detailDescription)")
                                        if appState.activeAudioStreamIndex == stream.index {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "waveform.and.mic")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.82))
                                .frame(minWidth: 30, minHeight: 26)
                                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                                .contentShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Select preview & analysis audio track")
                    }

                    if appState.playbackController.availableSubtitleTracks.count > 1 {
                        Menu {
                            ForEach(appState.playbackController.availableSubtitleTracks) { option in
                                Button {
                                    appState.playbackController.selectSubtitleTrack(id: option.id)
                                } label: {
                                    HStack {
                                        Text(option.displayName)
                                        if appState.playbackController.selectedSubtitleTrackID == option.id {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "captions.bubble")
                                .font(.system(size: 12))
                                .foregroundStyle(
                                    appState.playbackController.selectedSubtitleTrackID != SubtitleTrackOption.offID
                                        ? Color.cyan
                                        : .white.opacity(0.82)
                                )
                                .frame(minWidth: 30, minHeight: 26)
                                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                                .contentShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("Select preview subtitle track")
                    }
                } else if let streams = appState.mediaInfo?.audioStreams, streams.count > 1 {
                    Menu {
                        ForEach(streams, id: \.index) { stream in
                            Button {
                                appState.selectAudioStream(streamIndex: stream.index)
                            } label: {
                                HStack {
                                    Text("#\(stream.index) \(stream.detailDescription)")
                                    if appState.activeAudioStreamIndex == stream.index {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "waveform.and.mic")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.82))
                            .frame(minWidth: 30, minHeight: 26)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Select audio track for waveform & silence detection")
                }

                if appState.session != nil {
                    previewModeSwitcher
                }

                if appState.compilation.isActive {
                    Button {
                        appState.toggleCompilationPreview()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: appState.isCompilationPreviewActive ? "stop.fill" : "play.rectangle.on.rectangle")
                                .font(.system(size: 11, weight: .semibold))
                            Text(appState.isCompilationPreviewActive ? "Stop Comp" : "Play Comp")
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(appState.isCompilationPreviewActive ? .black : .cyan)
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                        .background(
                            appState.isCompilationPreviewActive ? Color.cyan : Color.cyan.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Play all included clips sequentially using their current trims")
                }

                if let program = appState.activePreviewProgram,
                   program.mode == .exportPreview,
                   program.isSeparateFiles,
                   program.totalFileCount > 0 {
                    separateFileSelector(program)
                }

                if !appState.currentJoinPoints.isEmpty || (appState.previewExportPlan?.operation == .separateSegments && appState.session?.hasEdits == true) {
                    Button {
                        appState.openJoinInspector()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "rectangle.split.2x1")
                                .font(.system(size: 11, weight: .semibold))
                            Text("Joins")
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(.white.opacity(0.86))
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Inspect cut boundaries & joins side-by-side")
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(2)

            // Right: Rotation badge + Kept output duration + Source duration
            HStack(spacing: 8) {
                if let rot = appState.session?.rotationDeltaDegrees, rot != 0 {
                    Button {
                        appState.rotateClockwise()
                    } label: {
                        Label("\(rot)°", systemImage: "rotate.right")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(.cyan)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 9)
                            .frame(height: 26)
                            .background(Color.cyan.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Lossless container rotation applied (R to rotate CW, ⇧R CCW)")
                }

                if let session = appState.session, session.hasEdits {
                    Text("Out \(TimeFormatting.formatTimecode(session.keptDuration))")
                        .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
                }

                Text(TimeFormatting.formatTimecode(appState.duration))
                    .font(.system(size: 15, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var previewModeSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(PlaybackPreviewMode.allCases) { mode in
                let selected = appState.previewMode == mode
                Button {
                    appState.setPreviewMode(mode)
                } label: {
                    Text(mode.shortLabel)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? .black : .white.opacity(0.8))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .background(
                            selected
                                ? (mode == .exportPreview ? Color.cyan : Color(red: 114.0 / 255.0, green: 201.0 / 255.0, blue: 156.0 / 255.0))
                                : Color.clear,
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help(mode == .original
                      ? "Play original source"
                      : (mode == .edited ? "Play requested segments in assembly order (P)" : "Simulate current export plan (\(appState.export.operation.displayName) · \(appState.export.mode.displayName))"))
            }
        }
        .padding(3)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("Playback Preview Mode")
        .accessibilityValue(appState.previewMode.displayName)
    }

    private func separateFileSelector(_ program: PreviewPlaybackProgram) -> some View {
        let name = program.items.first?.outputFileName ?? "Part \(program.selectedFileIndex + 1)"
        return HStack(spacing: 2) {
            Button {
                appState.selectPreviewFile(at: program.selectedFileIndex - 1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(program.selectedFileIndex <= 0)

            Text("File \(program.selectedFileIndex + 1)/\(program.totalFileCount): \(name)")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 170)

            Button {
                appState.selectPreviewFile(at: program.selectedFileIndex + 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(program.selectedFileIndex >= program.totalFileCount - 1)
        }
        .foregroundStyle(.cyan)
        .padding(.horizontal, 4)
        .frame(height: 26)
        .background(Color.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
        .help("Separate files export — inspect each output file individually (not joined)")
    }

    private func markBadge(label: String, time: CMTime) -> some View {
        Text("\(label) \(TimeFormatting.formatTimecode(time))")
            .font(.system(size: 12, weight: .medium).monospacedDigit())
            .foregroundStyle(Color(red: 245.0 / 255.0, green: 205.0 / 255.0, blue: 110.0 / 255.0))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
            .contentShape(RoundedRectangle(cornerRadius: 5))
    }

    private func transportIconButton(
        systemName: String,
        help: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(disabled ? 0.28 : 0.88))
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
        .accessibilityLabel(help)
    }
}
