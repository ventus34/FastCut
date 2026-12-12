import AppKit
import SwiftUI

struct SettingsView: View {
    @Bindable var settings: AppSettings
    let onToolsChanged: () -> Void

    var body: some View {
        TabView {
            generalTab
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }

            playbackTab
                .tabItem {
                    Label("Playback & Timeline", systemImage: "play.rectangle")
                }

            toolsTab
                .tabItem {
                    Label("FFmpeg Tools", systemImage: "terminal")
                }
        }
        .padding(16)
        .frame(width: 500, height: 320)
        .preferredColorScheme(.dark)
    }

    private var generalTab: some View {
        Form {
            TextField("Single-file template", text: $settings.singleFileTemplate)
            TextField("Segment template", text: $settings.segmentFileTemplate)
            Text("Tokens: {name}, {index}, {label}, {start}, {end}")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)

            HStack {
                TextField("Default output folder (empty = source folder)", text: $settings.defaultOutputDirectoryPath)
                Button("Browse…") {
                    chooseDirectory()
                }
                if !settings.defaultOutputDirectoryPath.isEmpty {
                    Button("Clear") {
                        settings.defaultOutputDirectoryPath = ""
                    }
                }
            }

            Toggle("Reveal exported file in Finder automatically", isOn: $settings.revealInFinderAfterExport)
        }
        .padding(8)
    }

    private var playbackTab: some View {
        Form {
            Stepper(
                value: $settings.jumpSecondsStep,
                in: 1...60,
                step: 1
            ) {
                Text("Shift + Arrow jump step: \(Int(settings.jumpSecondsStep)) s")
            }

            Toggle("Snap markers & dragged cut edges to keyframes (S)", isOn: $settings.snapToKeyframes)
            Toggle("Show audio waveform on timeline", isOn: $settings.showWaveform)
            Toggle("Auto-remux MKV/TS into temporary native preview", isOn: $settings.autoRemuxPreviewForMKV)
        }
        .padding(8)
    }

    private var toolsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                HStack {
                    TextField("Custom ffmpeg path (optional)", text: $settings.customFFmpegPath)
                        .onChange(of: settings.customFFmpegPath) { _, _ in onToolsChanged() }
                    Button("Browse…") { chooseBinary { settings.customFFmpegPath = $0; onToolsChanged() } }
                }

                HStack {
                    TextField("Custom ffprobe path (optional)", text: $settings.customFFprobePath)
                        .onChange(of: settings.customFFprobePath) { _, _ in onToolsChanged() }
                    Button("Browse…") { chooseBinary { settings.customFFprobePath = $0; onToolsChanged() } }
                }
            }

            HStack(spacing: 10) {
                let ffmpegPath = ToolLocator.locate("ffmpeg")?.path
                Image(systemName: ffmpegPath != nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(ffmpegPath != nil ? .green : .red)
                Text(ffmpegPath.map { "Detected ffmpeg: \($0)" } ?? "ffmpeg not found. Install via Homebrew: brew install ffmpeg")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            HStack {
                Button("Copy `brew install ffmpeg`") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("brew install ffmpeg", forType: .string)
                }
                Spacer()
                Button("Reset Settings") {
                    settings.resetToDefaults()
                    onToolsChanged()
                }
            }
        }
        .padding(8)
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            settings.defaultOutputDirectoryPath = url.path
        }
    }

    private func chooseBinary(onPick: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            onPick(url.path)
        }
    }
}
