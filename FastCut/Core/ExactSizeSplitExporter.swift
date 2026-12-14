import CoreMedia
import Foundation

public struct ExactSizeSplitExportResult: Equatable, Sendable {
    public let outputURLs: [URL]
    public let partSizes: [Int64]
    public let partRanges: [CMTimeRange]
    public let rollbackCount: Int

    public init(
        outputURLs: [URL],
        partSizes: [Int64],
        partRanges: [CMTimeRange],
        rollbackCount: Int
    ) {
        self.outputURLs = outputURLs
        self.partSizes = partSizes
        self.partRanges = partRanges
        self.rollbackCount = rollbackCount
    }

    public static func == (lhs: ExactSizeSplitExportResult, rhs: ExactSizeSplitExportResult) -> Bool {
        lhs.outputURLs == rhs.outputURLs
            && lhs.partSizes == rhs.partSizes
            && lhs.rollbackCount == rhs.rollbackCount
            && lhs.partRanges.count == rhs.partRanges.count
            && zip(lhs.partRanges, rhs.partRanges).allSatisfy { CMTimeRangeEqual($0, $1) }
    }
}

public final class ExactSizeSplitExporter: Sendable {
    private let runner: ProcessRunner
    private let probe: MediaProbe
    private let verifier: ExportVerifier
    private let ffmpegURL: URL?

    public init(
        runner: ProcessRunner = ProcessRunner(),
        probe: MediaProbe? = nil,
        ffmpegURL: URL? = nil,
        ffprobeURL: URL? = nil
    ) {
        self.runner = runner
        let resolvedProbe = probe ?? MediaProbe(runner: runner, ffprobeURL: ffprobeURL)
        self.probe = resolvedProbe
        self.verifier = ExportVerifier(probe: resolvedProbe)
        self.ffmpegURL = ffmpegURL
    }

    public func export(
        sourceURL: URL,
        mediaInfo: MediaInfo,
        sourceRange: CMTimeRange,
        atoms: [GOPByteBin],
        targetBytes: Int64,
        outputDirectory: URL,
        containerExtension: String,
        includedStreamIndices: [Int],
        stripMetadata: Bool = false,
        filenameTemplate: String = "{name}_part{index}",
        onProgress: @escaping @Sendable (ExportProgress) -> Void = { _ in }
    ) async throws -> ExactSizeSplitExportResult {
        guard targetBytes > 0 else {
            throw ExactSizeSplitError.invalidTargetLimit
        }
        guard !atoms.isEmpty else {
            throw ExactSizeSplitError.noPacketsFound
        }
        guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
            throw StreamCopyExportError.ffmpegNotFound
        }

        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let tempDir = outputDirectory.appendingPathComponent(".fastcut-exactsplit-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempDir)
        }

        let ext = containerExtension.isEmpty ? mediaInfo.defaultOutputContainer.fileExtension : containerExtension
        let overheadModel = ContainerOverheadModel.forContainer(ext)
        let streamIndices = includedStreamIndices.filter { $0 < 10_000 }
        let stem = sourceURL.deletingPathExtension().lastPathComponent

        if case .success(let previewPlan) = SplitCalculator.planExactSizeSplit(
            atoms: atoms,
            targetBytes: targetBytes,
            containerExtension: ext
        ) {
            let initialDestinations = Self.renderDestinations(
                ranges: previewPlan.parts.map(\.range),
                template: filenameTemplate,
                sourceStem: stem,
                outputDirectory: outputDirectory,
                ext: ext
            )
            try OutputFiles.requireAvailable(initialDestinations, protecting: [sourceURL])
        }

        var tempOutputs: [URL] = []
        var partSizes: [Int64] = []
        var partRanges: [CMTimeRange] = []
        var rollbackCount = 0
        var cursor = 0

        // Build a synthetic baseline ExportPlan for ExportVerifier checks
        var session = EditSession(sourceURL: sourceURL, duration: sourceRange.duration, startTime: sourceRange.start)
        session.stripMetadata = stripMetadata
        session.selectedAudioStreamIndices = Set(streamIndices.filter { idx in
            mediaInfo.audioStreams.contains(where: { $0.index == idx })
        })
        let syntheticPlan = ExportPlanner.makePlan(
            session: session,
            mediaInfo: mediaInfo,
            keyframeIndex: nil,
            outputURL: outputDirectory.appendingPathComponent("\(stem)_part01.\(ext)"),
            ffmpegAvailable: true,
            operation: .singleFile,
            mode: .streamCopy,
            outputContainer: OutputContainer(rawValue: ext)
        )

        while cursor < atoms.count {
            try Task.checkCancellation()

            var endAtom = cursor
            var accumPayload = atoms[cursor].payloadBytes
            var accumPackets = atoms[cursor].packetCount
            let singleEst = overheadModel.estimatedBytes(payloadBytes: accumPayload, packetCount: accumPackets)
            if Double(singleEst) > Double(targetBytes) * 1.15 {
                throw ExactSizeSplitError.indivisibleSegmentExceedsLimit(
                    range: atoms[cursor].range,
                    estimatedOrActualBytes: singleEst,
                    limitBytes: targetBytes
                )
            }

            while endAtom + 1 < atoms.count {
                let next = atoms[endAtom + 1]
                let candPayload = accumPayload + next.payloadBytes
                let candPackets = accumPackets + next.packetCount
                let candEst = overheadModel.estimatedBytes(payloadBytes: candPayload, packetCount: candPackets)
                if candEst <= targetBytes {
                    endAtom += 1
                    accumPayload = candPayload
                    accumPackets = candPackets
                } else {
                    break
                }
            }

            var acceptedURL: URL?
            var acceptedSize: Int64 = 0
            var acceptedRange = CMTimeRange(start: atoms[cursor].range.start, end: atoms[endAtom].range.end)

            while true {
                try Task.checkCancellation()
                let candidateRange = CMTimeRange(start: atoms[cursor].range.start, end: atoms[endAtom].range.end)
                let partIndex = partRanges.count
                let tempFile = tempDir.appendingPathComponent("part_\(partIndex)_try_\(endAtom).\(ext)")
                let plannedSeg = PlannedSegment(index: partIndex, requestedRange: candidateRange, actualRange: candidateRange)

                let baseFrac = Double(cursor) / Double(atoms.count) * 0.92
                onProgress(ExportProgress(
                    fractionCompleted: baseFrac,
                    stageDescription: "Exporting & verifying size of part \(partIndex + 1)…",
                    currentSegment: partIndex + 1,
                    totalSegments: max(partIndex + 1, 1)
                ))

                let args = StreamCopyExporter.singleSegmentArguments(
                    sourceURL: sourceURL,
                    outputURL: tempFile,
                    segment: plannedSeg,
                    sourceRange: sourceRange,
                    streamIndices: streamIndices,
                    containerExtension: ext,
                    sourceVideo: mediaInfo.primaryVideo,
                    rotationDegreesOverride: nil,
                    stripMetadata: stripMetadata
                )
                _ = try await runner.run(executableURL: ffmpeg, arguments: args, captureStdout: false)
                try StreamCopyHDR.restoreMOVMetadata(in: tempFile, video: mediaInfo.primaryVideo)

                let report = try await verifier.verifyExport(
                    tempURL: tempFile,
                    source: mediaInfo,
                    plan: syntheticPlan,
                    expectedDurationOverride: candidateRange.duration
                )
                let actualBytes = report.fileSize

                if actualBytes <= targetBytes {
                    acceptedURL = tempFile
                    acceptedSize = actualBytes
                    acceptedRange = candidateRange
                    break
                }

                try? fm.removeItem(at: tempFile)
                if endAtom > cursor {
                    let excess = actualBytes - targetBytes
                    var steppedBack: Int64 = 0
                    var nextEnd = endAtom
                    while nextEnd > cursor && steppedBack < excess {
                        steppedBack += max(1, atoms[nextEnd].payloadBytes)
                        nextEnd -= 1
                    }
                    endAtom = min(endAtom - 1, nextEnd)
                    rollbackCount += 1
                } else {
                    throw ExactSizeSplitError.indivisibleSegmentExceedsLimit(
                        range: candidateRange,
                        estimatedOrActualBytes: actualBytes,
                        limitBytes: targetBytes
                    )
                }
            }

            if let acceptedURL {
                tempOutputs.append(acceptedURL)
                partSizes.append(acceptedSize)
                partRanges.append(acceptedRange)
            }
            cursor = endAtom + 1
        }

        let destinations = Self.renderDestinations(
            ranges: partRanges,
            template: filenameTemplate,
            sourceStem: stem,
            outputDirectory: outputDirectory,
            ext: ext
        )

        try OutputFiles.requireAvailable(destinations, protecting: [sourceURL])
        try OutputFiles.publishNewFiles(Array(zip(tempOutputs, destinations)), protecting: [sourceURL])

        let totalBytes = partSizes.reduce(0, +)
        onProgress(ExportProgress(
            fractionCompleted: 1.0,
            stageDescription: "Done",
            currentSegment: destinations.count,
            totalSegments: destinations.count,
            bytesWritten: totalBytes
        ))

        return ExactSizeSplitExportResult(
            outputURLs: destinations,
            partSizes: partSizes,
            partRanges: partRanges,
            rollbackCount: rollbackCount
        )
    }

    private static func renderDestinations(
        ranges: [CMTimeRange],
        template: String,
        sourceStem: String,
        outputDirectory: URL,
        ext: String
    ) -> [URL] {
        var usedNames = Set<String>()
        return ranges.enumerated().map { idx, range in
            var filename = AppSettings.renderFilename(
                template: template,
                sourceStem: sourceStem,
                index: idx + 1,
                label: nil,
                start: range.start,
                end: range.end,
                ext: ext
            )
            if !usedNames.insert(filename.lowercased()).inserted {
                let base = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
                filename = "\(base)_\(idx + 1).\(ext)"
                usedNames.insert(filename.lowercased())
            }
            return outputDirectory.appendingPathComponent(filename)
        }
    }
}
