import SwiftUI

struct ShortcutsSheetView: View {
    @Environment(\.dismiss) private var dismiss

    private let shortcuts: [(String, String)] = [
        ("Space", "Play / Pause"),
        ("← / →", "Step backward / forward 1 frame"),
        ("Shift + ← / →", "Jump backward / forward 5 seconds"),
        ("↑ / ↓", "Previous / Next keyframe"),
        ("Home / End", "Jump to start / end"),
        ("A / B", "Set selection start / end at playhead"),
        ("⇧ Drag", "Select a range on the timeline"),
        ("D / Delete", "Remove selected range"),
        ("K", "Keep a range or add it to the output"),
        ("Esc", "Clear A/B selection"),
        ("P", "Toggle Skip Removed Sections playback"),
        ("⌘ + / ⌘ - / ⌘ 0", "Zoom in / out / reset timeline"),
        ("⌘ Z / ⇧ ⌘ Z", "Undo / Redo"),
        ("⌘ O", "Open video"),
        ("⌘ S", "Export (Stream Copy / Smart Cut)"),
        ("⇧ ⌘ M", "Merge compatible videos"),
        ("F", "Toggle full screen"),
        ("? / ⌘ /", "Show keyboard shortcuts")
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

            VStack(spacing: 6) {
                ForEach(shortcuts, id: \.0) { item in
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
        .padding(20)
        .frame(width: 440)
        .preferredColorScheme(.dark)
    }
}
