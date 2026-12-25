import CoreMedia
import SwiftUI

@MainActor
private final class SegmentListModel: ObservableObject {
    @Published var editingLabels: [UUID: String] = [:]
}

struct SegmentListPopoverView: View {
    let appState: AppState
    @StateObject private var model = SegmentListModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Kept Segments")
                    .font(.system(size: 14.5, weight: .semibold))
                Spacer()
                if let session = appState.session, session.hasCustomOrder {
                    Text("Custom order")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.cyan)
                }
            }

            if let session = appState.session, !session.orderedSegments.isEmpty {
                let ordered = session.orderedSegments
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(Array(ordered.enumerated()), id: \.element.id) { index, seg in
                            HStack(spacing: 6) {
                                Button {
                                    appState.scrub(to: seg.start)
                                } label: {
                                    Text("#\(index + 1)")
                                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 28, height: 28, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("Jump to segment start")

                                VStack(alignment: .leading, spacing: 3) {
                                    TextField(
                                        "Segment label (optional)",
                                        text: Binding(
                                            get: { model.editingLabels[seg.id] ?? seg.label ?? "" },
                                            set: { model.editingLabels[seg.id] = $0 }
                                        )
                                    )
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12.5))
                                    .onSubmit {
                                        appState.setSegmentLabel(model.editingLabels[seg.id] ?? seg.label, for: seg.id)
                                    }

                                    Text("\(TimeFormatting.formatTimecode(seg.start)) → \(TimeFormatting.formatTimecode(seg.end)) (\(TimeFormatting.formatTimecode(seg.duration)))")
                                        .font(.system(size: 11.5).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }

                                Button {
                                    appState.moveSegmentOrder(id: seg.id, by: -1)
                                } label: {
                                    Image(systemName: "chevron.up")
                                        .font(.system(size: 11.5))
                                        .frame(width: 24, height: 24)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .disabled(index == 0)
                                .help("Move segment earlier")

                                Button {
                                    appState.moveSegmentOrder(id: seg.id, by: 1)
                                } label: {
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 11.5))
                                        .frame(width: 24, height: 24)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .disabled(index == ordered.count - 1)
                                .help("Move segment later")

                                Button {
                                    appState.removeSegment(id: seg.id)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.red.opacity(0.8))
                                        .frame(width: 24, height: 24)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .help("Remove segment")
                            }
                            .padding(7)
                            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .frame(maxHeight: 280)

                HStack {
                    Button("Copy YT Chapters") {
                        for seg in ordered {
                            if let edited = model.editingLabels[seg.id] {
                                appState.setSegmentLabel(edited, for: seg.id)
                            }
                        }
                        appState.copyYouTubeChapters()
                    }
                    .font(.system(size: 12.5))

                    Spacer()

                    Button("Apply Labels") {
                        for seg in ordered {
                            if let edited = model.editingLabels[seg.id] {
                                appState.setSegmentLabel(edited, for: seg.id)
                            }
                        }
                    }
                    .font(.system(size: 12.5))
                    .disabled(model.editingLabels.isEmpty)
                }
            } else {
                Text("No kept segments remaining.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            }
        }
        .padding(14)
        .frame(width: 430)
        .preferredColorScheme(.dark)
    }
}
