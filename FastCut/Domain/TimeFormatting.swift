import CoreMedia
import Foundation

public struct Rational: Equatable, Hashable, Sendable, CustomStringConvertible {
    public let numerator: Int64
    public let denominator: Int64

    public init(numerator: Int64, denominator: Int64) {
        self.numerator = numerator
        self.denominator = denominator
    }

    public init?(parsing string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "N/A", trimmed != "0/0" else {
            return nil
        }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count == 1, let num = Int64(parts[0]) {
            self.numerator = num
            self.denominator = 1
            return
        }
        if parts.count == 2,
           let num = Int64(parts[0]),
           let den = Int64(parts[1]),
           den != 0 {
            self.numerator = num
            self.denominator = den
            return
        }
        return nil
    }

    public var isValid: Bool {
        denominator > 0
    }

    public var description: String { "\(numerator)/\(denominator)" }

    public var doubleValue: Double {
        guard denominator != 0 else { return 0 }
        return Double(numerator) / Double(denominator)
    }

    public func cmTime(forTicks ticks: Int64) -> CMTime {
        guard denominator > 0 else { return .invalid }
        if denominator <= Int64(Int32.max) {
            let clampedDen = Int32(denominator)
            if numerator == 1 {
                return CMTime(value: ticks, timescale: clampedDen)
            }
            // Avoid overflow when multiplying ticks * numerator
            let (scaled, overflow) = ticks.multipliedReportingOverflow(by: numerator)
            if !overflow {
                return CMTime(value: scaled, timescale: clampedDen)
            }
        }
        let seconds = Double(ticks) * (Double(numerator) / Double(denominator))
        return CMTime(seconds: seconds, preferredTimescale: 90_000)
    }
}

public extension CMTime {
    /// 1 millisecond tolerance used only for UI matching / boundary proximity checks.
    static let fastCutTolerance = CMTime(value: 1, timescale: 1_000)

    var isValidNumeric: Bool {
        isValid && !isIndefinite && flags.contains(.valid) && timescale > 0
    }

    func clamped(to range: CMTimeRange) -> CMTime {
        guard range.isValid else { return self }
        if self < range.start { return range.start }
        if self > range.end { return range.end }
        return self
    }

    func isApproximatelyEqual(to other: CMTime, tolerance: CMTime = .fastCutTolerance) -> Bool {
        guard isValidNumeric, other.isValidNumeric else { return false }
        let diff = CMTimeAbsoluteValue(CMTimeSubtract(self, other))
        return CMTimeCompare(diff, tolerance) <= 0
    }
}

public enum TimeFormatting {
    public static func formatTimecode(_ time: CMTime) -> String {
        guard time.isValidNumeric else { return "00:00:00.000" }
        let totalMilliseconds = max(0, Int64((time.seconds * 1000.0).rounded()))
        let milliseconds = totalMilliseconds % 1000
        let totalSeconds = totalMilliseconds / 1000
        let seconds = totalSeconds % 60
        let totalMinutes = totalSeconds / 60
        let minutes = totalMinutes % 60
        let hours = totalMinutes / 60
        return String(format: "%02lld:%02lld:%02lld.%03lld", hours, minutes, seconds, milliseconds)
    }

    public static func formatSignedDelta(_ delta: CMTime) -> String {
        guard delta.isValidNumeric else { return "Exact" }
        let ms = Int64((delta.seconds * 1000.0).rounded())
        if ms == 0 {
            return "Exact"
        }
        let sign = ms > 0 ? "+" : "-"
        let absSeconds = Double(abs(ms)) / 1000.0
        return String(format: "%@%.3f s", sign, absSeconds)
    }

    public static func formatFPS(_ fps: Double) -> String {
        guard fps.isFinite, fps > 0 else { return "—" }
        let roundedInt = fps.rounded()
        if abs(fps - roundedInt) < 0.01 {
            return "\(Int(roundedInt)) fps"
        }
        return String(format: "%.2f fps", fps)
    }

    public static func formatFFmpegSeconds(_ time: CMTime) -> String {
        guard time.isValidNumeric else { return "0" }
        // High-precision decimal representation derived directly from rational CMTime
        let clamped = max(0.0, Double(time.value) / Double(time.timescale))
        return String(format: "%.6f", clamped)
    }

    public static func parseTimecode(_ text: String) -> CMTime? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.replacingOccurrences(of: ",", with: ".")
        let parts = normalized.split(separator: ":", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 3 else { return nil }

        let totalSeconds: Double
        switch parts.count {
        case 1:
            guard let s = Double(parts[0]), s.isFinite, s >= 0 else { return nil }
            totalSeconds = s
        case 2:
            guard let m = Double(parts[0]), let s = Double(parts[1]),
                  m.isFinite, s.isFinite, m >= 0, s >= 0 else { return nil }
            totalSeconds = m * 60.0 + s
        case 3:
            guard let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]),
                  h.isFinite, m.isFinite, s.isFinite, h >= 0, m >= 0, s >= 0 else { return nil }
            totalSeconds = h * 3600.0 + m * 60.0 + s
        default:
            return nil
        }

        return CMTime(seconds: totalSeconds, preferredTimescale: 60_000)
    }
}
