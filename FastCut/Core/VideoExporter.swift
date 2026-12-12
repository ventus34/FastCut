import CoreMedia

struct VideoExporter: Sendable {
    let streamCopy: StreamCopyExporter
    let smartCut: SmartCutExporter

    func export(
        plan: ExportPlan,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        sourceRange: CMTimeRange,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportResult {
        switch plan.mode {
        case .streamCopy:
            return try await streamCopy.export(
                plan: plan,
                sourceRange: sourceRange,
                sourceMediaInfo: mediaInfo,
                onProgress: onProgress
            )
        case .smartCutExperimental:
            return try await smartCut.export(
                plan: plan,
                mediaInfo: mediaInfo,
                keyframeIndex: keyframeIndex,
                sourceRange: sourceRange,
                onProgress: onProgress
            )
        }
    }
}
