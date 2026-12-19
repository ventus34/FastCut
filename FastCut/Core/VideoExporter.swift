import CoreMedia

struct VideoExporter: Sendable {
    let streamCopy: StreamCopyExporter
    let smartCut: SmartCutExporter
    let audioConverter: AudioConverterExporter

    init(
        streamCopy: StreamCopyExporter,
        smartCut: SmartCutExporter,
        audioConverter: AudioConverterExporter = AudioConverterExporter()
    ) {
        self.streamCopy = streamCopy
        self.smartCut = smartCut
        self.audioConverter = audioConverter
    }

    func export(
        plan: ExportPlan,
        mediaInfo: MediaInfo,
        keyframeIndex: KeyframeIndex?,
        sourceRange: CMTimeRange,
        allowOverwrite: Bool = true,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> ExportResult {
        switch plan.mode {
        case .streamCopy:
            return try await streamCopy.export(
                plan: plan,
                sourceRange: sourceRange,
                sourceMediaInfo: mediaInfo,
                allowOverwrite: allowOverwrite,
                onProgress: onProgress
            )
        case .smartCutExperimental:
            return try await smartCut.export(
                plan: plan,
                mediaInfo: mediaInfo,
                keyframeIndex: keyframeIndex,
                sourceRange: sourceRange,
                allowOverwrite: allowOverwrite,
                onProgress: onProgress
            )
        case .audioConvert:
            return try await audioConverter.export(
                plan: plan,
                sourceRange: sourceRange,
                sourceMediaInfo: mediaInfo,
                allowOverwrite: allowOverwrite,
                onProgress: onProgress
            )
        }
    }
}
