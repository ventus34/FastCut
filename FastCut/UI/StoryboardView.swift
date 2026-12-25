import CoreMedia
import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class StoryboardViewModel: ObservableObject {
    @Published var isGridExpanded: Bool = false
    @Published var editingLabels: [UUID: String] = [:]
    @Published var draggingSegmentID: UUID?
    @Published var dragStartSession: EditSession?
}

struct StoryboardView: View {
    let appState: AppState
    @StateObject private var model = StoryboardViewModel()
    @FocusState private var isStoryboardContainerFocused: Bool
    @FocusState private var focusedLabelID: UUID?

    var body: some View {
        if let session = appState.session {
            let ordered = session.orderedSegments
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Image(systemName: "rectangle.grid.2x2")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.cyan)
                    Text("Storyboard · \(ordered.count) Segment(s)")
                        .font(.system(size: 12.5, weight: .semibold))

                    if session.hasCustomOrder {
                        Text("Custom Order")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.cyan)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.cyan.opacity(0.15), in: Capsule())

                        Button("Reset Order") {
                            appState.resetSegmentOrder()
                        }
                        .font(.system(size: 11.5))
                        .controlSize(.small)
                    }

                    Text("Drag or ⌘[ / ⌘] to reorder · ←/→ select · Space audition · Del remove")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer()

                    Button {
                        model.isGridExpanded.toggle()
                    } label: {
                        Image(systemName: model.isGridExpanded ? "rectangle.split.3x1" : "square.grid.2x2")
                            .font(.system(size: 12.5))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help(model.isGridExpanded ? "Collapse to strip" : "Expand to grid")

                    Button {
                        appState.isShowingStoryboard = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11.5, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Hide Storyboard (⌘B)")
                }
                .padding(.horizontal, 16)

                if ordered.isEmpty {
                    Text("No kept segments remaining.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                } else if model.isGridExpanded {
                    ScrollView {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 196, maximum: 230), spacing: 10)],
                            spacing: 10
                        ) {
                            ForEach(Array(ordered.enumerated()), id: \.element.id) { index, seg in
                                segmentTile(seg: seg, index: index, total: ordered.count)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 4)
                    }
                    .frame(height: 250)
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        LazyHStack(spacing: 10) {
                            ForEach(Array(ordered.enumerated()), id: \.element.id) { index, seg in
                                segmentTile(seg: seg, index: index, total: ordered.count)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 4)
                    }
                    .frame(height: 184)
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 6)
            .background(Color(red: 20.0 / 255.0, green: 20.0 / 255.0, blue: 20.0 / 255.0))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(height: 1)
            }
            .focusable()
            .focused($isStoryboardContainerFocused)
            .onChange(of: isStoryboardContainerFocused) { _, focused in
                appState.isStoryboardFocused = focused
            }
            .onChange(of: focusedLabelID) { oldID, newID in
                if let oldID, oldID != newID, let draft = model.editingLabels.removeValue(forKey: oldID) {
                    appState.setSegmentLabel(draft, for: oldID)
                }
            }
            .onChange(of: appState.session?.segments) { _, _ in
                for key in Array(model.editingLabels.keys) where key != focusedLabelID {
                    model.editingLabels.removeValue(forKey: key)
                }
            }
            .onKeyPress(.leftArrow) {
                guard focusedLabelID == nil else { return .ignored }
                appState.selectAdjacentSegment(delta: -1)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                guard focusedLabelID == nil else { return .ignored }
                appState.selectAdjacentSegment(delta: 1)
                return .handled
            }
            .onKeyPress(.space) {
                guard focusedLabelID == nil else { return .ignored }
                if let selectedID = appState.selectedSegmentID {
                    appState.auditionSegment(id: selectedID)
                    return .handled
                }
                return .ignored
            }
            .onKeyPress(.delete) {
                guard focusedLabelID == nil else { return .ignored }
                if appState.selectedSegmentID != nil {
                    appState.removeSelectedSegment()
                    return .handled
                }
                return .ignored
            }
            .onAppear {
                appState.scheduleStoryboardThumbnailsIfNeeded()
            }
            .onDisappear {
                appState.isStoryboardFocused = false
                if let activeID = focusedLabelID, let draft = model.editingLabels.removeValue(forKey: activeID) {
                    appState.setSegmentLabel(draft, for: activeID)
                }
            }
        }
    }

    private func segmentTile(seg: VideoSegment, index: Int, total: Int) -> some View {
        let isSelected = appState.selectedSegmentID == seg.id
        let isAuditioning = appState.auditioningSegmentID == seg.id && appState.playbackController.isPlaying
        let thumb = appState.timeline.segmentThumbnails[seg.id]

        return VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .topLeading) {
                Group {
                    if let thumb {
                        Image(decorative: thumb, scale: 1.0)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Rectangle()
                            .fill(Color.white.opacity(0.07))
                            .overlay {
                                Image(systemName: "film")
                                    .font(.system(size: 16))
                                    .foregroundStyle(.white.opacity(0.35))
                            }
                    }
                }
                .frame(width: 184, height: 96)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 5))

                HStack {
                    Text("#\(index + 1)")
                        .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))

                    Spacer()

                    Text(TimeFormatting.formatTimecode(seg.duration))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
                }
                .padding(5)

                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            appState.auditionSegment(id: seg.id)
                        } label: {
                            Image(systemName: isAuditioning ? "stop.fill" : "play.fill")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(Color.black.opacity(0.78), in: Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(appState.playbackController.isPreviewOnly)
                        .help("Audition segment")
                        .padding(5)
                    }
                }
            }

            HStack(spacing: 4) {
                TextField(
                    "Segment \(index + 1)",
                    text: Binding(
                        get: { model.editingLabels[seg.id] ?? seg.label ?? "" },
                        set: { model.editingLabels[seg.id] = $0 }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
                .focused($focusedLabelID, equals: seg.id)
                .onSubmit {
                    let draft = model.editingLabels.removeValue(forKey: seg.id) ?? seg.label
                    appState.setSegmentLabel(draft, for: seg.id)
                    focusedLabelID = nil
                }
            }

            HStack(spacing: 2) {
                Text("\(TimeFormatting.formatTimecode(seg.start)) → \(TimeFormatting.formatTimecode(seg.end))")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 2)

                Button {
                    appState.moveSegmentOrder(id: seg.id, by: -1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(index == 0)
                .help("Move earlier (⌘[)")

                Button {
                    appState.moveSegmentOrder(id: seg.id, by: 1)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(index >= total - 1)
                .help("Move later (⌘])")

                Button {
                    appState.removeSegment(id: seg.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(.red.opacity(0.85))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("Remove segment")
            }
        }
        .padding(8)
        .frame(width: 200)
        .background(
            isSelected ? Color.cyan.opacity(0.14) : Color.white.opacity(0.05),
            in: RoundedRectangle(cornerRadius: 7)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(isSelected ? Color.cyan : Color.white.opacity(0.10), lineWidth: isSelected ? 1.5 : 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onTapGesture {
            appState.selectSegment(id: seg.id, scrubToStart: true)
        }
        .onDrag {
            model.dragStartSession = appState.session
            model.draggingSegmentID = seg.id
            return NSItemProvider(object: seg.id.uuidString as NSString)
        }
        .onDrop(
            of: [.text],
            delegate: StoryboardDropDelegate(
                targetSegmentID: seg.id,
                targetIndex: index,
                appState: appState,
                model: model
            )
        )
    }
}

private struct StoryboardDropDelegate: DropDelegate {
    let targetSegmentID: UUID
    let targetIndex: Int
    let appState: AppState
    let model: StoryboardViewModel

    func dropEntered(info: DropInfo) {
        guard let draggedID = model.draggingSegmentID,
              draggedID != targetSegmentID else {
            return
        }
        appState.reorderSegmentInteractive(id: draggedID, toIndex: targetIndex)
    }

    func performDrop(info: DropInfo) -> Bool {
        if let prev = model.dragStartSession {
            appState.commitInteractiveEdit(previousSession: prev, actionDescription: "Reorder segments")
            model.dragStartSession = nil
        }
        model.draggingSegmentID = nil
        return true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }
}
