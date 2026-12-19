import SwiftUI

struct ShortcutsSheetView: View {
    @Environment(\.dismiss) private var dismiss

    private let sections: [(title: String, items: [(String, String)])] = [
        ("Playback & Navigation", [
            ("Space", "Play / Pause"),
            ("J / L", "Slow down / Speed up playback (0.25× – 4×)"),
            ("M", "Mute / Unmute audio"),
            ("← / →", "Step backward / forward 1 frame"),
            ("⌥ + ← / →", "Jump ±1 second"),
            ("⇧ + ← / →", "Jump ±5 seconds (configurable in Settings)"),
            ("⇧⌥ + ← / →", "Jump ±30 seconds"),
            ("↑ / ↓", "Previous / Next keyframe"),
            ("Home / End", "Jump to start / end"),
            ("⌘ G", "Jump to timecode"),
            ("P", "Toggle Original / Edited preview")
        ]),
        ("Cutting & Timeline", [
            ("[ / ]", "Trim start / end to playhead"),
            ("C", "Split segment at playhead"),
            ("X", "Toggle kept / removed at playhead"),
            ("A / B", "Set selection start / end at playhead"),
            ("⇧ Drag", "Select a range on the timeline"),
            ("D / Delete", "Remove selected range"),
            ("K", "Keep a range or add it to the output"),
            ("I", "Invert kept and removed ranges"),
            ("S", "Toggle Snap to Keyframes"),
            ("⌘ B", "Toggle Storyboard view"),
            ("⌘ [ / ⌘ ]", "Move selected segment earlier / later"),
            ("Esc", "Clear A/B selection"),
            ("⌘ + / ⌘ - / ⌘ 0", "Zoom in / out / reset timeline"),
            ("⌘ Z / ⇧ ⌘ Z", "Undo / Redo")
        ]),
        ("Compilation & Folder", [
            ("⇧ ⌘ O", "Open folder as Compilation"),
            ("⌘ 1", "Toggle Clips sidebar / browse folder"),
            ("⌥ ↑ / ⌥ ↓", "Previous / Next clip in compilation"),
            ("V", "Include / Exclude current clip"),
            ("⌥ ⌘ ↑ / ⌥ ⌘ ↓", "Move current clip earlier / later")
        ]),
        ("Export, Tools & Windows", [
            ("R / ⇧ R", "Rotate 90° CW / CCW (lossless)"),
            ("⌘ O", "Open video"),
            ("⌥ ⌘ O", "Open .fastcut project"),
            ("⌥ ⌘ S / ⇧ ⌥ ⌘ S", "Save / Save As .fastcut project"),
            ("⌘ N", "New window"),
            ("⌘ S", "Review plan & Export"),
            ("⇧ ⌘ S", "Quick Export to background queue"),
            ("⇧ ⌘ E", "Save frame snapshot (PNG/JPEG/HEIC)"),
            ("⇧ ⌘ M", "Merge compatible videos"),
            ("⇧ ⌘ B", "Batch process multiple videos"),
            ("⌘ ,", "Open Settings"),
            ("F", "Toggle full screen"),
            ("? / ⌘ /", "Show keyboard shortcuts")
        ])
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Keyboard Shortcuts")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(sections, id: \.title) { section in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(section.title)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)

                            ForEach(section.items, id: \.0) { item in
                                HStack {
                                    Text(item.0)
                                        .font(.system(size: 11, weight: .semibold).monospaced())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
                                        .frame(width: 150, alignment: .leading)

                                    Text(item.1)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.white.opacity(0.82))

                                    Spacer()
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 420)
        }
        .padding(20)
        .frame(width: 480)
        .preferredColorScheme(.dark)
    }
}
