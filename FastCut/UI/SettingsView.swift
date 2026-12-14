import AppKit
import SwiftUI

@MainActor
private final class SettingsCacheModel: ObservableObject {
    @Published var cacheStats = DiskCacheStats(totalBytes: 0, entryCount: 0)
}

struct SettingsView: View {
    @Bindable var settings: AppSettings
    let onToolsChanged: () -> Void
    @StateObject private var cacheModel = SettingsCacheModel()

    private static let cacheSizeFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useKB, .useMB, .useGB]
        f.countStyle = .file
        return f
    }()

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

            cacheTab
                .tabItem {
                    Label("Cache", systemImage: "internaldrive")
                }

            toolsTab
                .tabItem {
                    Label("FFmpeg Tools", systemImage: "terminal")
                }
        }
        .padding(16)
        .frame(width: 520, height: 340)
        .preferredColorScheme(.dark)
        .task {
            cacheModel.cacheStats = await MediaDiskCache.shared.usageStats()
        }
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
            Picker("MKV / WebM / TS playback", selection: $settings.nonNativePlaybackPreference) {
                ForEach(NonNativePlaybackPreference.allCases) { pref in
                    Text(pref.displayName).tag(pref)
                }
            }
        }
        .padding(8)
    }

    private var cacheTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                Picker("Disk cache size limit", selection: $settings.diskCacheLimitMB) {
                    Text("128 MB").tag(128)
                    Text("256 MB").tag(256)
                    Text("512 MB").tag(512)
                    Text("1 GB").tag(1024)
                    Text("2 GB").tag(2048)
                }
            }

            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Cached keyframe indices, waveforms & thumbnails")
                        .font(.system(size: 11, weight: .medium))
                    Text("\(Self.cacheSizeFormatter.string(fromByteCount: cacheModel.cacheStats.totalBytes)) across \(cacheModel.cacheStats.entryCount) cached file(s)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh") {
                    Task {
                        cacheModel.cacheStats = await MediaDiskCache.shared.usageStats()
                    }
                }
                Button("Clear Disk Cache", role: .destructive) {
                    Task {
                        await MediaDiskCache.shared.clearAll()
                        cacheModel.cacheStats = await MediaDiskCache.shared.usageStats()
                    }
                }
            }
            .padding(10)
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))

            Text("Cache entries are verified by file identity and checksum; modified or corrupted entries are automatically re-analyzed.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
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
