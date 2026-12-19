import CoreMedia
import Foundation

public enum SilencePreset: String, CaseIterable, Identifiable, Sendable {
    case podcast
    case interview
    case gameplay
    case screenRecording
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .podcast: return "Podcast"
        case .interview: return "Interview"
        case .gameplay: return "Gameplay"
        case .screenRecording: return "Screen Recording"
        case .custom: return "Custom"
        }
    }

    public var defaultParameters: SilenceRemovalParameters? {
        switch self {
        case .podcast:
            return SilenceRemovalParameters(
                noiseDB: -38,
                minSilenceDuration: 0.6,
                preSpeechMargin: 0.15,
                postSpeechMargin: 0.20,
                minKeptFragmentDuration: 0.40
            )
        case .interview:
            return SilenceRemovalParameters(
                noiseDB: -35,
                minSilenceDuration: 0.8,
                preSpeechMargin: 0.20,
                postSpeechMargin: 0.25,
                minKeptFragmentDuration: 0.50
            )
        case .gameplay:
            return SilenceRemovalParameters(
                noiseDB: -42,
                minSilenceDuration: 1.5,
                preSpeechMargin: 0.25,
                postSpeechMargin: 0.30,
                minKeptFragmentDuration: 0.80
            )
        case .screenRecording:
            return SilenceRemovalParameters(
                noiseDB: -45,
                minSilenceDuration: 1.2,
                preSpeechMargin: 0.20,
                postSpeechMargin: 0.25,
                minKeptFragmentDuration: 0.60
            )
        case .custom:
            return nil
        }
    }
}

public struct SilenceRemovalParameters: Equatable, Sendable {
    public var noiseDB: Double
    public var minSilenceDuration: Double
    public var preSpeechMargin: Double
    public var postSpeechMargin: Double
    public var minKeptFragmentDuration: Double

    public init(
        noiseDB: Double = -35.0,
        minSilenceDuration: Double = 0.8,
        preSpeechMargin: Double = 0.15,
        postSpeechMargin: Double = 0.20,
        minKeptFragmentDuration: Double = 0.40
    ) {
        self.noiseDB = noiseDB
        self.minSilenceDuration = max(0.05, minSilenceDuration)
        self.preSpeechMargin = max(0, preSpeechMargin)
        self.postSpeechMargin = max(0, postSpeechMargin)
        self.minKeptFragmentDuration = max(0, minKeptFragmentDuration)
    }
}

public struct SilenceHit: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let index: Int
    public let rawRange: CMTimeRange
    public let cutRange: CMTimeRange
    public var isSelected: Bool
    public let note: String?

    public init(
        id: UUID = UUID(),
        index: Int,
        rawRange: CMTimeRange,
        cutRange: CMTimeRange,
        isSelected: Bool = true,
        note: String? = nil
    ) {
        self.id = id
        self.index = index
        self.rawRange = rawRange
        self.cutRange = cutRange
        self.isSelected = isSelected
        self.note = note
    }

    public static func == (lhs: SilenceHit, rhs: SilenceHit) -> Bool {
        lhs.id == rhs.id
            && lhs.index == rhs.index
            && CMTimeRangeEqual(lhs.rawRange, rhs.rawRange)
            && CMTimeRangeEqual(lhs.cutRange, rhs.cutRange)
            && lhs.isSelected == rhs.isSelected
            && lhs.note == rhs.note
    }
}

public struct SilenceSavingsEvaluation: Equatable, Sendable {
    public let requestedSavings: CMTime
    public let actualExportSavings: CMTime
    public let selectedCount: Int
    public let collapsedGapCount: Int
    public let candidateSession: EditSession
    public let candidatePlan: ExportPlan?

    public init(
        requestedSavings: CMTime,
        actualExportSavings: CMTime,
        selectedCount: Int,
        collapsedGapCount: Int,
        candidateSession: EditSession,
        candidatePlan: ExportPlan?
    ) {
        self.requestedSavings = requestedSavings
        self.actualExportSavings = actualExportSavings
        self.selectedCount = selectedCount
        self.collapsedGapCount = collapsedGapCount
        self.candidateSession = candidateSession
        self.candidatePlan = candidatePlan
    }

    public static func == (lhs: SilenceSavingsEvaluation, rhs: SilenceSavingsEvaluation) -> Bool {
        CMTimeCompare(lhs.requestedSavings, rhs.requestedSavings) == 0
            && CMTimeCompare(lhs.actualExportSavings, rhs.actualExportSavings) == 0
            && lhs.selectedCount == rhs.selectedCount
            && lhs.collapsedGapCount == rhs.collapsedGapCount
            && lhs.candidateSession == rhs.candidateSession
            && lhs.candidatePlan == rhs.candidatePlan
    }
}

public struct SilenceRemovalPlanner: Sendable {
    private struct MutableCut {
        let raw: CMTimeRange
        var startSec: Double
        var endSec: Double
        var note: String?
    }

    public static func buildHits(
        rawSilences: [CMTimeRange],
        sourceRange: CMTimeRange,
        parameters: SilenceRemovalParameters,
        preservingSelectionByRawRange previousHits: [SilenceHit] = []
    ) -> [SilenceHit] {
        guard sourceRange.isValid, sourceRange.duration.seconds > 0.05 else { return [] }
        let srcStart = sourceRange.start.seconds
        let srcEnd = sourceRange.end.seconds
        let minCutDuration = 0.02

        let sortedRaw = rawSilences
            .compactMap { range -> CMTimeRange? in
                let clamped = CMTimeRangeGetIntersection(range, otherRange: sourceRange)
                guard clamped.isValid, clamped.duration.seconds > minCutDuration else { return nil }
                return clamped
            }
            .sorted { CMTimeCompare($0.start, $1.start) < 0 }

        var mergedRaw: [CMTimeRange] = []
        for r in sortedRaw {
            if let last = mergedRaw.last, r.start.seconds <= last.end.seconds + 0.01 {
                let newEnd = max(last.end, r.end)
                mergedRaw[mergedRaw.count - 1] = CMTimeRange(start: last.start, end: newEnd)
            } else {
                mergedRaw.append(r)
            }
        }

        var cuts: [MutableCut] = []
        for raw in mergedRaw {
            let touchesStart = abs(raw.start.seconds - srcStart) <= 0.02
            let touchesEnd = abs(raw.end.seconds - srcEnd) <= 0.02
            let cutStart = touchesStart ? srcStart : (raw.start.seconds + parameters.postSpeechMargin)
            let cutEnd = touchesEnd ? srcEnd : (raw.end.seconds - parameters.preSpeechMargin)
            guard cutEnd - cutStart > minCutDuration else { continue }

            var notes: [String] = []
            if touchesStart { notes.append("Leading edge") }
            if touchesEnd { notes.append("Trailing edge") }
            cuts.append(MutableCut(
                raw: raw,
                startSec: cutStart,
                endSec: cutEnd,
                note: notes.isEmpty ? nil : notes.joined(separator: " · ")
            ))
        }

        let minKept = parameters.minKeptFragmentDuration
        if minKept > 0.02 && !cuts.isEmpty {
            var didAdjust = true
            var guardIterations = 0
            while didAdjust && !cuts.isEmpty && guardIterations < 32 {
                didAdjust = false
                guardIterations += 1

                // Leading kept fragment [srcStart, cuts[0].startSec)
                if cuts[0].startSec > srcStart + 0.01 {
                    let gap = cuts[0].startSec - srcStart
                    if gap < minKept {
                        let needed = minKept - gap
                        cuts[0].startSec = min(cuts[0].endSec, cuts[0].startSec + needed)
                        cuts[0].note = appendNote(cuts[0].note, "Extended edge speech")
                        didAdjust = true
                    }
                }

                // Interior kept fragments [cuts[i].endSec, cuts[i+1].startSec)
                if cuts.count >= 2 {
                    for i in 0..<(cuts.count - 1) {
                        let gap = cuts[i + 1].startSec - cuts[i].endSec
                        if gap > 0.001 && gap < minKept {
                            let deficit = minKept - gap
                            let leftRoom = max(0, cuts[i].endSec - cuts[i].startSec)
                            let rightRoom = max(0, cuts[i + 1].endSec - cuts[i + 1].startSec)
                            let half = deficit * 0.5
                            let takeLeft = min(leftRoom, half + max(0, half - rightRoom))
                            let takeRight = min(rightRoom, deficit - takeLeft)
                            if takeLeft > 0 || takeRight > 0 {
                                cuts[i].endSec -= takeLeft
                                cuts[i + 1].startSec += takeRight
                                cuts[i].note = appendNote(cuts[i].note, "Protected short speech")
                                cuts[i + 1].note = appendNote(cuts[i + 1].note, "Protected short speech")
                                didAdjust = true
                            }
                        }
                    }
                }

                // Trailing kept fragment [cuts[last].endSec, srcEnd)
                if let lastIdx = cuts.indices.last, cuts[lastIdx].endSec < srcEnd - 0.01 {
                    let gap = srcEnd - cuts[lastIdx].endSec
                    if gap < minKept {
                        let needed = minKept - gap
                        cuts[lastIdx].endSec = max(cuts[lastIdx].startSec, cuts[lastIdx].endSec - needed)
                        cuts[lastIdx].note = appendNote(cuts[lastIdx].note, "Extended edge speech")
                        didAdjust = true
                    }
                }

                let countBefore = cuts.count
                cuts.removeAll { ($0.endSec - $0.startSec) <= minCutDuration }
                if cuts.count != countBefore {
                    didAdjust = true
                }
            }
        }

        return cuts.enumerated().map { idx, cut in
            let cutRange = CMTimeRange(
                start: CMTime(seconds: cut.startSec, preferredTimescale: 60_000),
                end: CMTime(seconds: cut.endSec, preferredTimescale: 60_000)
            )
            let wasSelected = previousHits.first(where: {
                abs($0.rawRange.start.seconds - cut.raw.start.seconds) < 0.05
                    && abs($0.rawRange.end.seconds - cut.raw.end.seconds) < 0.05
            })?.isSelected ?? true
            return SilenceHit(
                index: idx,
                rawRange: cut.raw,
                cutRange: cutRange,
                isSelected: wasSelected,
                note: cut.note
            )
        }
    }

    public static func evaluateSavings(
        hits: [SilenceHit],
        currentSession: EditSession,
        mediaInfo: MediaInfo?,
        keyframeIndex: KeyframeIndex?,
        operation: ExportOperation,
        mode: ExportMode,
        outputContainer: OutputContainer?,
        ffmpegAvailable: Bool,
        audioConversion: AudioConversionSettings? = nil
    ) -> SilenceSavingsEvaluation {
        let selectedHits = hits.filter(\.isSelected)
        var candidateSession = currentSession
        for hit in selectedHits {
            _ = candidateSession.removeRange(hit.cutRange)
        }

        let requestedSavings = max(.zero, CMTimeSubtract(currentSession.keptDuration, candidateSession.keptDuration))

        guard let mediaInfo else {
            return SilenceSavingsEvaluation(
                requestedSavings: requestedSavings,
                actualExportSavings: requestedSavings,
                selectedCount: selectedHits.count,
                collapsedGapCount: 0,
                candidateSession: candidateSession,
                candidatePlan: nil
            )
        }

        let outputExt: String
        if mode == .audioConvert {
            outputExt = (audioConversion ?? AudioConversionSettings()).format.fileExtension
        } else if mediaInfo.isAudioOnly || operation == .extractAudio {
            let selected = mediaInfo.audioStreams.filter { currentSession.isAudioStreamSelected($0.index) }
            outputExt = AudioExtractContainer.preferred(for: selected)?.fileExtension ?? mediaInfo.containerExtension
        } else {
            outputExt = (outputContainer ?? mediaInfo.defaultOutputContainer).fileExtension
        }
        let placeholder = currentSession.sourceURL
            .deletingPathExtension()
            .appendingPathExtension("silence_eval.\(outputExt)")

        let baselinePlan = ExportPlanner.makePlan(
            session: currentSession,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: placeholder,
            ffmpegAvailable: ffmpegAvailable,
            operation: operation,
            mode: mode,
            outputContainer: outputContainer,
            audioConversion: audioConversion
        )

        let candidatePlan = ExportPlanner.makePlan(
            session: candidateSession,
            mediaInfo: mediaInfo,
            keyframeIndex: keyframeIndex,
            outputURL: placeholder,
            ffmpegAvailable: ffmpegAvailable,
            operation: operation,
            mode: mode,
            outputContainer: outputContainer,
            audioConversion: audioConversion
        )

        let actualSavings: CMTime
        if baselinePlan.plannedOutputDuration.isValidNumeric && candidatePlan.plannedOutputDuration.isValidNumeric {
            actualSavings = max(.zero, CMTimeSubtract(baselinePlan.plannedOutputDuration, candidatePlan.plannedOutputDuration))
        } else {
            actualSavings = requestedSavings
        }

        return SilenceSavingsEvaluation(
            requestedSavings: requestedSavings,
            actualExportSavings: actualSavings,
            selectedCount: selectedHits.count,
            collapsedGapCount: candidatePlan.impact.collapsedGapCount,
            candidateSession: candidateSession,
            candidatePlan: candidatePlan
        )
    }

    private static func appendNote(_ existing: String?, _ addition: String) -> String {
        guard let existing, !existing.isEmpty else { return addition }
        if existing.contains(addition) { return existing }
        return "\(existing) · \(addition)"
    }
}
