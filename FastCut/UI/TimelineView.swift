import AppKit
import CoreMedia
import SwiftUI

struct TimelineView: View {
    let appState: AppState
    @GestureState private var draggedRange: CMTimeRange?

    private let keptColor = Color(red: 62.0 / 255.0, green: 109.0 / 255.0, blue: 88.0 / 255.0)
    private let removedColor = Color(red: 118.0 / 255.0, green: 59.0 / 255.0, blue: 65.0 / 255.0)
    private let selectionColor = Color(red: 245.0 / 255.0, green: 196.0 / 255.0, blue: 88.0 / 255.0)
    private let detectionColor = Color(red: 168.0 / 255.0, green: 118.0 / 255.0, blue: 240.0 / 255.0)

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { outerGeometry in
                let viewportWidth = max(200, outerGeometry.size.width)
                let trackWidth = viewportWidth * CGFloat(appState.timeline.zoom)
                let timelineFrame = outerGeometry.frame(in: .named("editorArea"))

                ScrollViewReader { scrollProxy in
                    ScrollView(.horizontal, showsIndicators: appState.timeline.zoom > 1.05) {
                        ZStack(alignment: .topLeading) {
                            GeometryReader { innerGeo in
                                let offsetX = max(0, -innerGeo.frame(in: .named("timelineScroll")).minX)
                                Color.clear.preference(
                                    key: TimelineViewportKey.self,
                                    value: TimelineViewportMeasurement(
                                        offsetX: offsetX, viewportWidth: viewportWidth, trackWidth: trackWidth
                                    )
                                )
                            }
                            .frame(width: 1, height: 1)
                            .allowsHitTesting(false)

                            autoScrollAnchors(width: trackWidth)
                            timelineCanvas(width: trackWidth, viewportWidth: viewportWidth, timelineFrame: timelineFrame)
                                .frame(width: trackWidth, height: 98)
                        }
                    }
                    .coordinateSpace(name: "timelineScroll")
                    .onPreferenceChange(TimelineViewportKey.self) { viewport in
                        appState.updateTimelineViewport(
                            scrollOffsetX: viewport.offsetX,
                            viewportWidth: viewport.viewportWidth,
                            trackWidth: viewport.trackWidth
                        )
                    }
                    .background(TimelineAutoScrollObserver(appState: appState, scrollProxy: scrollProxy))
                }
            }
            .frame(height: 98)
            .padding(.horizontal, 16)
            .gesture(
                MagnificationGesture()
                    .onChanged { value in
                        let base = appState.timeline.pinchStartZoom ?? appState.timeline.zoom
                        if appState.timeline.pinchStartZoom == nil {
                            appState.timeline.pinchStartZoom = base
                        }
                        appState.setTimelineZoom(base * Double(value))
                    }
                    .onEnded { _ in
                        appState.timeline.pinchStartZoom = nil
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Timeline")
            .accessibilityValue(timelineAccessibilityValue)

            if appState.session != nil {
                timelineMetaRow
                    .padding(.horizontal, 16)
            }
        }
        .onDisappear {
            appState.finishInteractiveDragIfNeeded()
            appState.timeline.pinchStartZoom = nil
        }
    }

    private func autoScrollAnchors(width: CGFloat) -> some View {
        let count = 24
        return HStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { idx in
                Color.clear
                    .frame(width: width / CGFloat(count), height: 1)
                    .id("anchor-\(idx)")
            }
        }
        .allowsHitTesting(false)
    }

    private var timelineAccessibilityValue: String {
        guard let session = appState.session else { return "Empty" }
        return "\(session.segments.count) kept segment(s), output duration \(TimeFormatting.formatTimecode(session.keptDuration)) of \(TimeFormatting.formatTimecode(session.duration))"
    }

    private func timelineCanvas(width: CGFloat, viewportWidth: CGFloat, timelineFrame: CGRect) -> some View {
        let totalSeconds = max(0.001, appState.duration.seconds)

        return ZStack(alignment: .topLeading) {
            // 1. Top Ruler Ticks + Chapter Markers
            Canvas { context, size in
                let tickCount = max(12, min(160, Int((size.width / 28.0).rounded())))
                for i in 0...tickCount {
                    let x = size.width * CGFloat(i) / CGFloat(tickCount)
                    let isMajor = i % 4 == 0
                    let height: CGFloat = isMajor ? 10 : 5
                    let rect = CGRect(x: x - 0.5, y: 14 - height, width: 1, height: height)
                    context.fill(Path(rect), with: .color(.white.opacity(isMajor ? 0.5 : 0.25)))
                }

                if let chapters = appState.mediaInfo?.chapters, !chapters.isEmpty {
                    let startOffset = appState.session?.sourceRange.start.seconds ?? 0
                    for chapter in chapters {
                        let cx = CGFloat((chapter.start.seconds - startOffset) / totalSeconds) * size.width
                        var marker = Path()
                        marker.move(to: CGPoint(x: cx, y: 0))
                        marker.addLine(to: CGPoint(x: cx + 5, y: 6))
                        marker.addLine(to: CGPoint(x: cx - 5, y: 6))
                        marker.closeSubpath()
                        context.fill(marker, with: .color(Color.cyan.opacity(0.9)))
                    }
                }
            }
            .frame(width: width, height: 16)

            // 2. Main Segment Track (Thumbnails + Waveform + Kept/Removed + Hatching + Detection + Boundaries + Selection)
            ZStack(alignment: .topLeading) {
                if !appState.timeline.overviewThumbnails.isEmpty || !appState.timeline.detailThumbnails.isEmpty {
                    thumbnailStrip(width: width)
                        .opacity(0.36)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }

                Canvas { context, size in
                    let trackRect = CGRect(x: 0, y: 0, width: size.width, height: 52)
                    let rounded = Path(roundedRect: trackRect, cornerRadius: 4)
                    context.clip(to: rounded)

                    if appState.timeline.overviewThumbnails.isEmpty && appState.timeline.detailThumbnails.isEmpty {
                        context.fill(rounded, with: .color(Color.white.opacity(0.08)))
                    }

                    // Audio waveform behind overlays (mapped to activeWaveformRange for crisp zoomed detail)
                    if (appState.settings.showWaveform || appState.mediaInfo?.isAudioOnly == true), !appState.timeline.activeWaveformPeaks.isEmpty {
                        let peaks = appState.timeline.activeWaveformPeaks
                        let startOffset = appState.session?.sourceRange.start.seconds ?? 0
                        let wfRange = appState.timeline.activeWaveformRange
                        let hasValidRange = wfRange.isValid && wfRange.duration.seconds > 0.01
                        let wfStartSec = hasValidRange ? wfRange.start.seconds : startOffset
                        let wfEndSec = hasValidRange ? wfRange.end.seconds : (startOffset + totalSeconds)
                        let x0 = CGFloat((wfStartSec - startOffset) / totalSeconds) * size.width
                        let x1 = CGFloat((wfEndSec - startOffset) / totalSeconds) * size.width
                        let spanWidth = max(1.0, x1 - x0)
                        let barWidth = spanWidth / CGFloat(peaks.count)
                        let midY = size.height / 2.0
                        let maxHalfH = size.height * 0.44

                        for (idx, peak) in peaks.enumerated() {
                            let bx = x0 + CGFloat(idx) * barWidth
                            if bx + barWidth < 0 || bx > size.width { continue }
                            let h = max(1.0, CGFloat(peak) * maxHalfH * 2.0)
                            let rect = CGRect(x: bx, y: midY - h / 2.0, width: max(1.0, barWidth * 0.8), height: h)
                            context.fill(Path(rect), with: .color(.white.opacity(0.28)))
                        }
                    }

                    if let session = appState.session {
                        let startOffset = session.sourceRange.start.seconds
                        let thumbPresent = !appState.timeline.overviewThumbnails.isEmpty || !appState.timeline.detailThumbnails.isEmpty

                        // Removed segments with burgundy fill + diagonal hatch pattern
                        for removed in session.removedRanges {
                            let x0 = CGFloat((removed.start.seconds - startOffset) / totalSeconds) * size.width
                            let x1 = CGFloat((removed.end.seconds - startOffset) / totalSeconds) * size.width
                            let rect = CGRect(x: x0, y: 0, width: max(1, x1 - x0), height: size.height)
                            context.fill(Path(rect), with: .color(removedColor.opacity(thumbPresent ? 0.68 : 0.92)))

                            var hatch = Path()
                            let step: CGFloat = 8
                            var hx = rect.minX - size.height
                            while hx < rect.maxX + size.height {
                                hatch.move(to: CGPoint(x: hx, y: size.height))
                                hatch.addLine(to: CGPoint(x: hx + size.height, y: 0))
                                hx += step
                            }
                            context.drawLayer { layerCtx in
                                layerCtx.clip(to: Path(rect))
                                layerCtx.stroke(hatch, with: .color(.black.opacity(0.32)), lineWidth: 1.2)
                            }
                        }

                        // Kept segments in sage green tint + selected segment highlight
                        for segment in session.segments {
                            let x0 = CGFloat((segment.start.seconds - startOffset) / totalSeconds) * size.width
                            let x1 = CGFloat((segment.end.seconds - startOffset) / totalSeconds) * size.width
                            let rect = CGRect(x: x0, y: 0, width: max(1, x1 - x0), height: size.height)
                            context.fill(Path(rect), with: .color(keptColor.opacity(thumbPresent ? 0.45 : 0.72)))
                            if appState.selectedSegmentID == segment.id {
                                context.stroke(Path(rect.insetBy(dx: 0.75, dy: 0.75)), with: .color(Color.cyan), lineWidth: 1.5)
                            }
                        }

                        // Detection preview overlay
                        if let detection = appState.pendingDetectionResult {
                            for range in detection.ranges {
                                let x0 = CGFloat((range.start.seconds - startOffset) / totalSeconds) * size.width
                                let x1 = CGFloat((range.end.seconds - startOffset) / totalSeconds) * size.width
                                let rect = CGRect(x: x0, y: 0, width: max(2, x1 - x0), height: size.height)
                                context.fill(Path(rect), with: .color(detectionColor.opacity(0.35)))
                                context.stroke(Path(rect), with: .color(detectionColor.opacity(0.9)), lineWidth: 1)
                            }
                            for point in detection.splitPoints {
                                let px = CGFloat((point.seconds - startOffset) / totalSeconds) * size.width
                                context.fill(
                                    Path(CGRect(x: px - 0.75, y: 0, width: 1.5, height: size.height)),
                                    with: .color(detectionColor.opacity(0.9))
                                )
                            }
                        }

                        // Crisp white boundary dividers + subtle handle grips
                        for segment in session.segments {
                            let x0 = CGFloat((segment.start.seconds - startOffset) / totalSeconds) * size.width
                            let x1 = CGFloat((segment.end.seconds - startOffset) / totalSeconds) * size.width
                            if segment.start > session.sourceRange.start {
                                context.fill(
                                    Path(CGRect(x: x0 - 1, y: 0, width: 2, height: size.height)),
                                    with: .color(.white.opacity(0.92))
                                )
                            }
                            if segment.end < session.sourceRange.end {
                                context.fill(
                                    Path(CGRect(x: x1 - 1, y: 0, width: 2, height: size.height)),
                                    with: .color(.white.opacity(0.92))
                                )
                            }
                        }

                        // Snapped boundary indicators when Stream Copy shifts cuts to keyframes
                        if let plan = appState.previewExportPlan {
                            for planned in plan.plannedSegments where !planned.isExact {
                                if !planned.startDelta.isApproximatelyEqual(to: .zero) {
                                    let sx = CGFloat((planned.actualRange.start.seconds - startOffset) / totalSeconds) * size.width
                                    var dash = Path()
                                    dash.move(to: CGPoint(x: sx, y: 0))
                                    dash.addLine(to: CGPoint(x: sx, y: size.height))
                                    context.stroke(
                                        dash,
                                        with: .color(selectionColor.opacity(0.9)),
                                        style: StrokeStyle(lineWidth: 1.5, dash: [3, 2])
                                    )
                                }
                                if !planned.endDelta.isApproximatelyEqual(to: .zero) {
                                    let ex = CGFloat((planned.actualRange.end.seconds - startOffset) / totalSeconds) * size.width
                                    var dash = Path()
                                    dash.move(to: CGPoint(x: ex, y: 0))
                                    dash.addLine(to: CGPoint(x: ex, y: size.height))
                                    context.stroke(
                                        dash,
                                        with: .color(selectionColor.opacity(0.9)),
                                        style: StrokeStyle(lineWidth: 1.5, dash: [3, 2])
                                    )
                                }
                            }
                        }

                        // Active A-B selection overlay
                        if let sel = draggedRange ?? session.selection {
                            let x0 = CGFloat((sel.start.seconds - startOffset) / totalSeconds) * size.width
                            let x1 = CGFloat((sel.end.seconds - startOffset) / totalSeconds) * size.width
                            let selRect = CGRect(x: x0, y: 0, width: max(2, x1 - x0), height: size.height)
                            context.fill(Path(selRect), with: .color(selectionColor.opacity(0.28)))
                            context.stroke(Path(selRect), with: .color(selectionColor.opacity(0.9)), lineWidth: 1.5)
                        }

                        // Individual A and B pins
                        if draggedRange == nil, let a = session.markA {
                            let ax = CGFloat((a.seconds - startOffset) / totalSeconds) * size.width
                            context.fill(Path(CGRect(x: ax - 1, y: 0, width: 2.5, height: size.height)), with: .color(selectionColor))
                        }
                        if draggedRange == nil, let b = session.markB {
                            let bx = CGFloat((b.seconds - startOffset) / totalSeconds) * size.width
                            context.fill(Path(CGRect(x: bx - 1, y: 0, width: 2.5, height: size.height)), with: .color(selectionColor))
                        }
                    } else {
                        context.fill(rounded, with: .color(keptColor.opacity(0.45)))
                    }
                }
            }
            .frame(width: width, height: 52)
            .offset(y: 20)

            // 3. Keyframe / Access-Point Dots Row
            TimelineKeyframeDotsView(appState: appState, width: width, selectionColor: selectionColor)
                .offset(y: 78)

            // 4. Isolated Hover Hairline (popup renders unclipped in MainWindowView overlay)
            TimelineHoverOverlayView(timeline: appState.timeline, width: width)

            // 5. Isolated Playhead Overlay (60 Hz updates do not trigger track redraws)
            TimelinePlayheadView(appState: appState, width: width)
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let location):
                let clampedX = min(max(0, location.x), width)
                let hoverTime = sourceTime(at: clampedX, width: width)
                let viewportX = min(max(0, clampedX - appState.timeline.scrollOffsetX), viewportWidth)
                appState.timeline.hoverX = clampedX
                appState.timeline.hoverTime = hoverTime
                appState.timeline.hoverEditorAnchorX = timelineFrame.minX + viewportX
                appState.timeline.hoverEditorAnchorY = timelineFrame.minY
                appState.timeline.hoverEditorBounds = timelineFrame
                appState.timeline.scheduleHoverPreview(
                    for: appState.sourceURL,
                    at: hoverTime,
                    isNativelyPlayable: appState.mediaInfo?.isAVPlayerNativelyPlayable != false,
                    isAudioOnly: appState.mediaInfo?.isAudioOnly == true
                )
            case .ended:
                appState.timeline.hoverX = nil
                appState.timeline.hoverTime = nil
                appState.timeline.hoverEditorAnchorX = nil
                appState.timeline.hoverEditorAnchorY = nil
                appState.timeline.hoverEditorBounds = nil
                appState.timeline.scheduleHoverPreview(
                    for: nil,
                    at: nil,
                    isNativelyPlayable: true,
                    isAudioOnly: false
                )
            }
        }
        .gesture(selectionDrag(width: width).exclusively(before: interactiveHandleOrScrub(width: width)))
        .contextMenu {
            Button("Split Segment at Playhead (C)") {
                appState.splitAtPlayhead()
            }
            Button("Toggle Segment at Playhead (X)") {
                appState.toggleSegmentAtPlayhead()
            }
            Divider()
            Button("Set Mark A Here (A)") {
                appState.setMarkA()
            }
            Button("Set Mark B Here (B)") {
                appState.setMarkB()
            }
            Button("Invert Kept / Removed (I)") {
                appState.invertSelection()
            }
        }
    }

    private func interactiveHandleOrScrub(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let forceSnap = NSEvent.modifierFlags.contains(.option)
                if appState.timeline.activeDragMode == nil {
                    let mode = hitTestHandle(at: value.startLocation.x, width: width)
                    appState.timeline.dragStartSession = appState.session
                    appState.timeline.activeDragMode = mode
                    appState.beginScrub(resumeIfPlaying: mode == .scrub)
                }

                let rawTime = sourceTime(at: value.location.x, width: width)
                let targetTime = appState.snappedTimeIfEnabled(rawTime, forceSnap: forceSnap)

                switch appState.timeline.activeDragMode {
                case .markA:
                    appState.setMarkAInteractive(targetTime)
                    appState.scrub(to: targetTime, coalescing: true)
                case .markB:
                    appState.setMarkBInteractive(targetTime)
                    appState.scrub(to: targetTime, coalescing: true)
                case .segmentStart(let id):
                    if let seg = appState.session?.segments.first(where: { $0.id == id }) {
                        appState.updateSegmentRangeInteractive(id: id, start: targetTime, end: seg.end)
                        appState.scrub(to: targetTime, coalescing: true)
                    }
                case .segmentEnd(let id):
                    if let seg = appState.session?.segments.first(where: { $0.id == id }) {
                        appState.updateSegmentRangeInteractive(id: id, start: seg.start, end: targetTime)
                        appState.scrub(to: targetTime, coalescing: true)
                    }
                case .scrub, .none:
                    appState.scrub(to: rawTime, coalescing: true)
                }
            }
            .onEnded { _ in
                appState.finishInteractiveDragIfNeeded()
            }
    }

    private func hitTestHandle(at x: CGFloat, width: CGFloat) -> TimelineDragMode {
        guard let session = appState.session, width > 0 else { return .scrub }
        let totalSeconds = max(0.001, appState.duration.seconds)
        let startOffset = session.sourceRange.start.seconds
        let tolerancePt: CGFloat = 7.5

        func xPos(for time: CMTime) -> CGFloat {
            CGFloat((time.seconds - startOffset) / totalSeconds) * width
        }

        if let a = session.markA, abs(xPos(for: a) - x) <= tolerancePt {
            return .markA
        }
        if let b = session.markB, abs(xPos(for: b) - x) <= tolerancePt {
            return .markB
        }
        for segment in session.segments {
            if segment.start > session.sourceRange.start, abs(xPos(for: segment.start) - x) <= tolerancePt {
                return .segmentStart(segment.id)
            }
            if segment.end < session.sourceRange.end, abs(xPos(for: segment.end) - x) <= tolerancePt {
                return .segmentEnd(segment.id)
            }
        }
        return .scrub
    }

    private func selectionDrag(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .modifiers(.shift)
            .updating($draggedRange) { value, range, _ in
                let forceSnap = NSEvent.modifierFlags.contains(.option)
                let start = appState.snappedTimeIfEnabled(sourceTime(at: value.startLocation.x, width: width), forceSnap: forceSnap)
                let end = appState.snappedTimeIfEnabled(sourceTime(at: value.location.x, width: width), forceSnap: forceSnap)
                range = CMTimeRange(start: min(start, end), end: max(start, end))
            }
            .onChanged { value in
                appState.scrub(to: sourceTime(at: value.location.x, width: width), coalescing: true)
            }
            .onEnded { value in
                appState.finishScrub()
                let forceSnap = NSEvent.modifierFlags.contains(.option)
                let start = appState.snappedTimeIfEnabled(sourceTime(at: value.startLocation.x, width: width), forceSnap: forceSnap)
                let end = appState.snappedTimeIfEnabled(sourceTime(at: value.location.x, width: width), forceSnap: forceSnap)
                appState.selectRange(from: start, to: end)
            }
    }

    private func sourceTime(at x: CGFloat, width: CGFloat) -> CMTime {
        let range = appState.session?.sourceRange ?? CMTimeRange(start: .zero, duration: appState.duration)
        return Self.sourceTime(at: x, width: width, in: range)
    }

    static func sourceTime(at x: CGFloat, width: CGFloat, in range: CMTimeRange) -> CMTime {
        guard width > 0, x > 0 else { return range.start }
        guard x < width else { return range.end }
        let offset = CMTime(seconds: Double(x / width) * range.duration.seconds, preferredTimescale: 60_000)
        return CMTimeAdd(range.start, offset).clamped(to: range)
    }

    private func thumbnailStrip(width: CGFloat) -> some View {
        let totalSeconds = max(0.001, appState.duration.seconds)
        let startOffset = appState.session?.sourceRange.start.seconds ?? 0
        let overview = appState.timeline.overviewThumbnails
        let details = appState.timeline.detailThumbnails

        return ZStack(alignment: .topLeading) {
            if !overview.isEmpty {
                let tileWidth = width / CGFloat(max(1, overview.count))
                HStack(spacing: 0) {
                    ForEach(overview) { item in
                        Image(decorative: item.image, scale: 1.0)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: tileWidth, height: 52)
                            .clipped()
                    }
                }
                .frame(width: width, height: 52, alignment: .leading)
            }

            if appState.timeline.zoom > 1.05 && !details.isEmpty {
                ForEach(details) { tile in
                    let x0 = CGFloat((tile.range.start.seconds - startOffset) / totalSeconds) * width
                    let w = max(2, CGFloat(tile.range.duration.seconds / totalSeconds) * width)
                    Image(decorative: tile.image, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: w, height: 52)
                        .clipped()
                        .offset(x: x0)
                }
            }
        }
        .frame(width: width, height: 52, alignment: .leading)
    }

    private var timelineMetaRow: some View {
        HStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                Text("⇧ Drag to select · Drag cut edges to trim")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)

                Text("⇧ Drag to select")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)

                EmptyView()
            }

            if appState.isIndexingKeyframes {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Indexing keyframes…")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            } else if appState.previewExportPlan?.hasBoundaryShifts == true {
                Label("Cuts aligned to keyframes", systemImage: "info.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(selectionColor.opacity(0.9))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Dashed markers show the actual Stream Copy boundaries")
            }

            if let detection = appState.pendingDetectionResult {
                HStack(spacing: 6) {
                    Text("\(detection.count) \(detection.kind.displayName.lowercased())")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(detectionColor)
                        .lineLimit(1)
                    Button("Clear") {
                        appState.clearDetection()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.72))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .contentShape(RoundedRectangle(cornerRadius: 4))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(detectionColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
                .fixedSize(horizontal: true, vertical: false)
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                Button {
                    appState.toggleSnapToKeyframes()
                } label: {
                    Label("Snap", systemImage: "magnet")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(appState.snapToKeyframes ? .black : .white.opacity(0.78))
                        .lineLimit(1)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            appState.snapToKeyframes ? selectionColor : Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help("Snap markers and handle drags to keyframes (S)")

                if appState.mediaInfo?.audioStreams.isEmpty == false {
                    Button {
                        appState.toggleShowWaveform()
                    } label: {
                        Image(systemName: "waveform")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(appState.settings.showWaveform ? Color.cyan : .white.opacity(0.68))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Toggle audio waveform on timeline")
                }

                if let session = appState.session {
                    let count = session.segments.count
                    Button {
                        appState.isShowingStoryboard.toggle()
                        if appState.isShowingStoryboard {
                            appState.scheduleStoryboardThumbnailsIfNeeded()
                        }
                    } label: {
                        Label("Storyboard", systemImage: "rectangle.grid.2x2")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(appState.isShowingStoryboard ? .black : .white.opacity(0.84))
                            .lineLimit(1)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(
                                appState.isShowingStoryboard ? Color.cyan : Color.white.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 5)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Toggle Storyboard View (⌘B)")

                    Button {
                        appState.isShowingSegmentsPopover.toggle()
                    } label: {
                        Text(count == 1 ? "1 segment" : "\(count) segments")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.84))
                            .lineLimit(1)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Manage, label & reorder segments")
                    .popover(isPresented: Binding(
                        get: { appState.isShowingSegmentsPopover },
                        set: { appState.isShowingSegmentsPopover = $0 }
                    )) {
                        SegmentListPopoverView(appState: appState)
                    }
                }

                if appState.timeline.zoom > 1.01 {
                    Button {
                        appState.resetZoom()
                    } label: {
                        Text(String(format: "%.1f× · Reset", appState.timeline.zoom))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.78))
                            .lineLimit(1)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .help("Reset Timeline Zoom (⌘0)")
                }
            }
            .layoutPriority(1)
        }
        .padding(.vertical, 2)
    }
}

private struct TimelineViewportMeasurement: Equatable {
    let offsetX: CGFloat
    let viewportWidth: CGFloat
    let trackWidth: CGFloat
}

private struct TimelineViewportKey: PreferenceKey {
    static let defaultValue = TimelineViewportMeasurement(offsetX: 0, viewportWidth: 0, trackWidth: 0)
    static func reduce(value: inout TimelineViewportMeasurement, nextValue: () -> TimelineViewportMeasurement) {
        value = nextValue()
    }
}

private struct TimelineKeyframeDotsView: View {
    let appState: AppState
    let width: CGFloat
    let selectionColor: Color

    var body: some View {
        let totalSeconds = max(0.001, appState.duration.seconds)
        let fullRange = appState.session?.sourceRange ?? CMTimeRange(start: .zero, duration: appState.duration)
        let visible = appState.timeline.visibleRange
        let index = appState.keyframeIndex
        let spacing = CMTime(seconds: totalSeconds * 8 / Double(max(1, width)), preferredTimescale: 60_000)
        let drawRange = fullRange.start == .zero && visible.isValid && visible.duration > .zero
            ? CMTimeRangeGetIntersection(
                CMTimeRange(start: CMTimeSubtract(visible.start, spacing), end: CMTimeAdd(visible.end, spacing)),
                otherRange: fullRange
            )
            : fullRange

        Canvas { context, size in
            guard let index, !index.isEmpty, size.width > 0 else { return }
            for point in index.pointsForDisplay(in: drawRange, minimumSpacing: spacing) {
                let x = CGFloat((point.pts.seconds - fullRange.start.seconds) / totalSeconds) * size.width
                let dotRect = CGRect(x: x - 2.5, y: 4.5, width: 5, height: 5)
                let dotColor = point.safety == .openGOPWithLeadingFrames
                    ? selectionColor.opacity(0.85)
                    : Color.white.opacity(0.48)
                context.fill(Path(ellipseIn: dotRect), with: .color(dotColor))
            }
        }
        .frame(width: width, height: 14)
    }
}

private struct TimelineAutoScrollObserver: View {
    let appState: AppState
    let scrollProxy: ScrollViewProxy

    private var currentScrollBucket: Int {
        let totalSeconds = max(0.001, appState.duration.seconds)
        let startOffset = appState.session?.sourceRange.start.seconds ?? 0
        let fraction = min(max(0.0, (appState.currentTime.seconds - startOffset) / totalSeconds), 0.999)
        return Int((fraction * 24.0).rounded(.down))
    }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: currentScrollBucket) { _, bucket in
                guard appState.timeline.zoom > 1.05, appState.playbackController.isPlaying else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    scrollProxy.scrollTo("anchor-\(bucket)", anchor: .center)
                }
            }
            .onChange(of: appState.timeline.zoom) { _, newZoom in
                guard newZoom > 1.05 else { return }
                scrollProxy.scrollTo("anchor-\(currentScrollBucket)", anchor: .center)
            }
    }
}

private struct TimelinePlayheadView: View {
    let appState: AppState
    let width: CGFloat

    var body: some View {
        let totalSeconds = max(0.001, appState.duration.seconds)
        let startOffset = appState.session?.sourceRange.start.seconds ?? 0
        let fraction = min(max(0.0, (appState.currentTime.seconds - startOffset) / totalSeconds), 1.0)
        let x = CGFloat(fraction) * width

        ZStack(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: x - 6, y: 12))
                path.addLine(to: CGPoint(x: x + 6, y: 12))
                path.addLine(to: CGPoint(x: x, y: 20))
                path.closeSubpath()
            }
            .fill(Color.white)

            Rectangle()
                .fill(Color.white)
                .frame(width: 2, height: 60)
                .position(x: x, y: 50)
        }
        .allowsHitTesting(false)
    }
}

private struct TimelineHoverOverlayView: View {
    let timeline: TimelineCoordinator
    let width: CGFloat

    var body: some View {
        if let hoverX = timeline.hoverX {
            Rectangle()
                .fill(Color.white.opacity(0.42))
                .frame(width: 1, height: 54)
                .position(x: hoverX, y: 47)
                .allowsHitTesting(false)
        }
    }
}

struct TimelineHoverPreviewPopup: View {
    let timeline: TimelineCoordinator
    let isAudioOnly: Bool

    private let previewWidth: CGFloat = 176
    private let previewHeight: CGFloat = 99
    private let cardPadding: CGFloat = 5

    var body: some View {
        if let anchorX = timeline.hoverEditorAnchorX,
           let anchorY = timeline.hoverEditorAnchorY,
           let bounds = timeline.hoverEditorBounds,
           let hoverTime = timeline.hoverTime {
            if !isAudioOnly, let image = timeline.hoverPreviewImage {
                let cardWidth = previewWidth + cardPadding * 2
                let cardHeight = previewHeight + 22 + cardPadding * 2
                let halfW = cardWidth / 2
                let clampedX = min(max(bounds.minX + halfW, anchorX), max(bounds.minX + halfW, bounds.maxX - halfW))
                let targetY = max(8 + cardHeight / 2, anchorY - cardHeight / 2 - 10)

                VStack(spacing: 4) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: previewWidth, height: previewHeight)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    Text(TimeFormatting.formatTimecode(hoverTime))
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)
                }
                .padding(cardPadding)
                .background(Color.black.opacity(0.92), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                .shadow(color: .black.opacity(0.55), radius: 10, y: 4)
                .position(x: clampedX, y: targetY)
                .allowsHitTesting(false)
            } else {
                let pillHalfW: CGFloat = 52
                let clampedX = min(max(bounds.minX + pillHalfW, anchorX), max(bounds.minX + pillHalfW, bounds.maxX - pillHalfW))
                let targetY = max(20, anchorY - 18)

                Text(TimeFormatting.formatTimecode(hoverTime))
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.90), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.white.opacity(0.2), lineWidth: 1))
                    .shadow(color: .black.opacity(0.45), radius: 6, y: 2)
                    .position(x: clampedX, y: targetY)
                    .allowsHitTesting(false)
            }
        }
    }
}
