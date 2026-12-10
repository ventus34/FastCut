import CoreMedia
import SwiftUI

struct TimelineView: View {
    let appState: AppState

    private let keptColor = Color(red: 62.0 / 255.0, green: 109.0 / 255.0, blue: 88.0 / 255.0)
    private let removedColor = Color(red: 118.0 / 255.0, green: 59.0 / 255.0, blue: 65.0 / 255.0)
    private let selectionColor = Color(red: 245.0 / 255.0, green: 196.0 / 255.0, blue: 88.0 / 255.0)

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { outerGeometry in
                let viewportWidth = max(200, outerGeometry.size.width)
                let trackWidth = viewportWidth * CGFloat(appState.timelineZoom)

                ScrollView(.horizontal, showsIndicators: appState.timelineZoom > 1.05) {
                    timelineCanvas(width: trackWidth)
                        .frame(width: trackWidth, height: 74)
                }
            }
            .frame(height: 74)
            .padding(.horizontal, 16)

            if appState.timelineZoom > 1.01 || appState.isIndexingKeyframes || appState.previewExportPlan?.hasBoundaryShifts == true {
                timelineMetaRow
                    .padding(.horizontal, 16)
            }
        }
    }

    private func timelineCanvas(width: CGFloat) -> some View {
        let totalSeconds = max(0.001, appState.duration.seconds)

        return ZStack(alignment: .topLeading) {
            // 1. Top Ruler Ticks
            Canvas { context, size in
                let tickCount = max(12, min(120, Int((size.width / 28.0).rounded())))
                for i in 0...tickCount {
                    let x = size.width * CGFloat(i) / CGFloat(tickCount)
                    let isMajor = i % 4 == 0
                    let height: CGFloat = isMajor ? 8 : 4
                    let rect = CGRect(x: x - 0.5, y: 10 - height, width: 1, height: height)
                    context.fill(Path(rect), with: .color(.white.opacity(isMajor ? 0.5 : 0.25)))
                }
            }
            .frame(width: width, height: 12)

            // 2. Main Segment Track (Kept vs Removed + Hatching + Boundaries + Selection + Snapped Hints)
            Canvas { context, size in
                let trackRect = CGRect(x: 0, y: 0, width: size.width, height: 34)
                let rounded = Path(roundedRect: trackRect, cornerRadius: 3)
                context.clip(to: rounded)

                // Base background
                context.fill(rounded, with: .color(Color.white.opacity(0.08)))

                if let session = appState.session {
                    let startOffset = session.sourceRange.start.seconds

                    // Removed segments with burgundy fill + diagonal hatch pattern (not color-only)
                    for removed in session.removedRanges {
                        let x0 = CGFloat((removed.start.seconds - startOffset) / totalSeconds) * size.width
                        let x1 = CGFloat((removed.end.seconds - startOffset) / totalSeconds) * size.width
                        let rect = CGRect(x: x0, y: 0, width: max(1, x1 - x0), height: size.height)
                        context.fill(Path(rect), with: .color(removedColor))

                        // Diagonal hatch pattern inside removed region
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
                            layerCtx.stroke(hatch, with: .color(.black.opacity(0.28)), lineWidth: 1.2)
                        }
                    }

                    // Kept segments in sage green
                    for segment in session.segments {
                        let x0 = CGFloat((segment.start.seconds - startOffset) / totalSeconds) * size.width
                        let x1 = CGFloat((segment.end.seconds - startOffset) / totalSeconds) * size.width
                        let rect = CGRect(x: x0, y: 0, width: max(1, x1 - x0), height: size.height)
                        context.fill(Path(rect), with: .color(keptColor))
                    }

                    // Crisp white boundary dividers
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
                    if let sel = session.selection {
                        let x0 = CGFloat((sel.start.seconds - startOffset) / totalSeconds) * size.width
                        let x1 = CGFloat((sel.end.seconds - startOffset) / totalSeconds) * size.width
                        let selRect = CGRect(x: x0, y: 0, width: max(2, x1 - x0), height: size.height)
                        context.fill(Path(selRect), with: .color(selectionColor.opacity(0.28)))
                        context.stroke(Path(selRect), with: .color(selectionColor.opacity(0.9)), lineWidth: 1.5)
                    }

                    // Individual A and B pins
                    if let a = session.markA {
                        let ax = CGFloat((a.seconds - startOffset) / totalSeconds) * size.width
                        context.fill(Path(CGRect(x: ax - 1, y: 0, width: 2, height: size.height)), with: .color(selectionColor))
                    }
                    if let b = session.markB {
                        let bx = CGFloat((b.seconds - startOffset) / totalSeconds) * size.width
                        context.fill(Path(CGRect(x: bx - 1, y: 0, width: 2, height: size.height)), with: .color(selectionColor))
                    }
                } else {
                    context.fill(rounded, with: .color(keptColor.opacity(0.45)))
                }
            }
            .frame(width: width, height: 34)
            .offset(y: 18)

            // 3. Keyframe / Access-Point Dots Row
            Canvas { context, size in
                guard let points = appState.keyframeIndex?.points, !points.isEmpty else { return }
                let startOffset = appState.session?.sourceRange.start.seconds ?? 0
                var lastDrawnX: CGFloat = -100
                let minSpacing: CGFloat = 8.0

                for point in points {
                    let x = CGFloat((point.pts.seconds - startOffset) / totalSeconds) * size.width
                    if x - lastDrawnX >= minSpacing {
                        let dotRect = CGRect(x: x - 2, y: 4, width: 4, height: 4)
                        context.fill(Path(ellipseIn: dotRect), with: .color(.white.opacity(0.48)))
                        lastDrawnX = x
                    }
                }
            }
            .frame(width: width, height: 12)
            .offset(y: 58)

            // 4. Playhead Line & Triangle Cap
            playheadOverlay(width: width, totalSeconds: totalSeconds)
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let clampedX = min(max(0, value.location.x), width)
                    let fraction = Double(clampedX / width)
                    let startOffset = appState.session?.sourceRange.start.seconds ?? 0
                    let target = CMTime(seconds: startOffset + fraction * totalSeconds, preferredTimescale: 60_000)
                    appState.seek(to: target)
                }
        )
    }

    private func playheadOverlay(width: CGFloat, totalSeconds: Double) -> some View {
        let startOffset = appState.session?.sourceRange.start.seconds ?? 0
        let fraction = min(max(0.0, (appState.currentTime.seconds - startOffset) / totalSeconds), 1.0)
        let x = CGFloat(fraction) * width

        return ZStack(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: x - 5, y: 11))
                path.addLine(to: CGPoint(x: x + 5, y: 11))
                path.addLine(to: CGPoint(x: x, y: 18))
                path.closeSubpath()
            }
            .fill(Color.white)

            Rectangle()
                .fill(Color.white)
                .frame(width: 2, height: 44)
                .position(x: x, y: 16 + 22)
        }
        .allowsHitTesting(false)
    }

    private var timelineMetaRow: some View {
        HStack(spacing: 10) {
            if appState.isIndexingKeyframes {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Indexing keyframes…")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.55))
                }
            } else if appState.previewExportPlan?.hasBoundaryShifts == true {
                Label(
                    "Dashed markers indicate Stream Copy keyframe boundary alignment",
                    systemImage: "info.circle"
                )
                .font(.system(size: 10))
                .foregroundStyle(selectionColor.opacity(0.88))
            }

            Spacer()

            if appState.timelineZoom > 1.01 {
                Text(String(format: "%.1f× zoom", appState.timelineZoom))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
    }
}
