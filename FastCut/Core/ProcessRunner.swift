import Foundation

public struct ToolLocator: Sendable {
    public static func locate(_ toolName: String) -> URL? {
        let envKey: String?
        let settingsKey: String?
        switch toolName {
        case "ffmpeg":
            envKey = "FASTCUT_FFMPEG_PATH"
            settingsKey = "FastCut.settings.customFFmpegPath"
        case "ffprobe":
            envKey = "FASTCUT_FFPROBE_PATH"
            settingsKey = "FastCut.settings.customFFprobePath"
        default:
            envKey = nil
            settingsKey = nil
        }

        if let envKey,
           let customPath = ProcessInfo.processInfo.environment[envKey],
           !customPath.isEmpty,
           FileManager.default.isExecutableFile(atPath: customPath) {
            return URL(fileURLWithPath: customPath)
        }

        if let settingsKey,
           let userPath = UserDefaults.standard.string(forKey: settingsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !userPath.isEmpty,
           FileManager.default.isExecutableFile(atPath: userPath) {
            return URL(fileURLWithPath: userPath)
        }

        var candidates: [URL] = []

        if let resourceURL = Bundle.main.resourceURL {
            candidates.append(resourceURL.appendingPathComponent("bin/\(toolName)"))
            candidates.append(resourceURL.appendingPathComponent(toolName))
        }

        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(execDir.appendingPathComponent(toolName))
        }

        candidates.append(URL(fileURLWithPath: "/opt/homebrew/bin/\(toolName)"))
        candidates.append(URL(fileURLWithPath: "/usr/local/bin/\(toolName)"))
        candidates.append(URL(fileURLWithPath: "/usr/bin/\(toolName)"))

        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append(URL(fileURLWithPath: String(dir)).appendingPathComponent(toolName))
            }
        }

        for candidate in candidates {
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }
}

public struct ProcessOutput: Sendable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: String
    public let wasCancelled: Bool
}

public enum ProcessError: Error, LocalizedError, Sendable {
    case executableNotFound(String)
    case launchFailed(String)
    case nonZeroExit(code: Int32, stderr: String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .executableNotFound(let name):
            return "Required tool '\(name)' was not found."
        case .launchFailed(let message):
            return "Failed to launch process: \(message)"
        case .nonZeroExit(let code, let stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "Process exited with status \(code)."
            }
            let lastLine = trimmed.split(whereSeparator: \.isNewline).last.map(String.init) ?? trimmed
            return "Process exited with status \(code): \(lastLine)"
        case .cancelled:
            return "Operation was cancelled."
        }
    }
}

private final class ProcessExecutionState: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var didLaunch = false
    private var didTerminate = false
    private var cancelled = false
    private var resumed = false
    private var stdoutData = Data()
    private var stderrTail = Data()
    private var stdoutLineBuffer = Data()
    private let captureStdout: Bool
    private let maxStderrBytes: Int
    private let onStdoutLine: (@Sendable (String) -> Void)?
    private let onStdoutChunk: (@Sendable (Data) -> Void)?

    init(
        captureStdout: Bool,
        maxStderrBytes: Int,
        onStdoutLine: (@Sendable (String) -> Void)?,
        onStdoutChunk: (@Sendable (Data) -> Void)? = nil
    ) {
        self.captureStdout = captureStdout
        self.maxStderrBytes = max(1024, maxStderrBytes)
        self.onStdoutLine = onStdoutLine
        self.onStdoutChunk = onStdoutChunk
    }

    func setProcess(_ process: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.process = process
        return cancelled
    }

    func processDidLaunch() {
        lock.lock()
        didLaunch = true
        let procToKill = (cancelled && !didTerminate) ? process : nil
        lock.unlock()
        stop(procToKill)
    }

    func markTerminated() {
        lock.lock()
        didTerminate = true
        lock.unlock()
    }

    var hasTerminated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return didTerminate
    }

    func markCancelled() {
        lock.lock()
        let procToKill = !cancelled && didLaunch && !didTerminate ? process : nil
        cancelled = true
        lock.unlock()
        stop(procToKill)
    }

    private func stop(_ procToKill: Process?) {
        guard let procToKill, !hasTerminated else { return }
        procToKill.terminate()
        let pid = procToKill.processIdentifier
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, !self.hasTerminated, pid > 0 else { return }
            kill(pid, SIGKILL)
        }
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func appendStdout(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        if let onStdoutChunk {
            onStdoutChunk(chunk)
        }
        var linesToEmit: [String] = []

        lock.lock()
        if captureStdout {
            stdoutData.append(chunk)
        }
        if onStdoutLine != nil {
            stdoutLineBuffer.append(chunk)
            while let newlineRange = stdoutLineBuffer.firstRange(of: Data([0x0A])) {
                let lineData = stdoutLineBuffer.subdata(in: 0..<newlineRange.lowerBound)
                stdoutLineBuffer.removeSubrange(0..<newlineRange.upperBound)
                if let line = String(data: lineData, encoding: .utf8) {
                    linesToEmit.append(line.trimmingCharacters(in: CharacterSet(charactersIn: "\r")))
                }
            }
        }
        lock.unlock()

        if let onStdoutLine {
            for line in linesToEmit {
                onStdoutLine(line)
            }
        }
    }

    func flushRemainingStdoutLine() {
        var remainingLine: String?
        lock.lock()
        if onStdoutLine != nil, !stdoutLineBuffer.isEmpty {
            remainingLine = String(data: stdoutLineBuffer, encoding: .utf8)?
                .trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            stdoutLineBuffer.removeAll(keepingCapacity: false)
        }
        lock.unlock()

        if let onStdoutLine, let remainingLine, !remainingLine.isEmpty {
            onStdoutLine(remainingLine)
        }
    }

    func appendStderr(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        stderrTail.append(chunk)
        if stderrTail.count > maxStderrBytes {
            let excess = stderrTail.count - maxStderrBytes
            stderrTail.removeFirst(excess)
        }
        lock.unlock()
    }

    func takeResult(exitCode: Int32) -> (shouldResume: Bool, output: ProcessOutput) {
        lock.lock()
        defer { lock.unlock() }
        if resumed {
            return (false, ProcessOutput(exitCode: exitCode, stdout: Data(), stderr: "", wasCancelled: cancelled))
        }
        resumed = true
        let stderrString = String(data: stderrTail, encoding: .utf8)
            ?? String(decoding: stderrTail, as: UTF8.self)
        let output = ProcessOutput(
            exitCode: exitCode,
            stdout: stdoutData,
            stderr: stderrString,
            wasCancelled: cancelled
        )
        return (true, output)
    }

    func tryClaimResume() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if resumed { return false }
        resumed = true
        return true
    }
}

public final class ProcessRunner: Sendable {
    public init() {}

    public func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        captureStdout: Bool = true,
        maxStderrBytes: Int = 262_144,
        onStdoutLine: (@Sendable (String) -> Void)? = nil,
        onStdoutChunk: (@Sendable (Data) -> Void)? = nil
    ) async throws -> ProcessOutput {
        try Task.checkCancellation()

        let state = ProcessExecutionState(
            captureStdout: captureStdout,
            maxStderrBytes: maxStderrBytes,
            onStdoutLine: onStdoutLine,
            onStdoutChunk: onStdoutChunk
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                process.executableURL = executableURL
                process.arguments = arguments
                if let currentDirectoryURL {
                    process.currentDirectoryURL = currentDirectoryURL
                }

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                process.standardInput = FileHandle.nullDevice

                if state.setProcess(process) {
                    if state.tryClaimResume() {
                        continuation.resume(throwing: ProcessError.cancelled)
                    }
                    return
                }

                let ioGroup = DispatchGroup()
                let stdoutHandle = stdoutPipe.fileHandleForReading
                let stderrHandle = stderrPipe.fileHandleForReading

                process.terminationHandler = { terminatedProcess in
                    state.markTerminated()
                    ioGroup.notify(queue: .global(qos: .userInitiated)) {
                        try? stdoutHandle.close()
                        try? stderrHandle.close()

                        let (shouldResume, output) = state.takeResult(exitCode: terminatedProcess.terminationStatus)
                        guard shouldResume else { return }

                        if output.wasCancelled {
                            continuation.resume(throwing: ProcessError.cancelled)
                        } else if output.exitCode != 0 {
                            continuation.resume(throwing: ProcessError.nonZeroExit(code: output.exitCode, stderr: output.stderr))
                        } else {
                            continuation.resume(returning: output)
                        }
                    }
                }

                do {
                    try process.run()
                } catch {
                    try? stdoutHandle.close()
                    try? stderrHandle.close()
                    if state.tryClaimResume() {
                        continuation.resume(throwing: ProcessError.launchFailed(error.localizedDescription))
                    }
                    return
                }

                ioGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        while let data = try stdoutHandle.read(upToCount: 65_536), !data.isEmpty {
                            state.appendStdout(data)
                        }
                    } catch {}
                    state.flushRemainingStdoutLine()
                    ioGroup.leave()
                }

                ioGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        while let data = try stderrHandle.read(upToCount: 65_536), !data.isEmpty {
                            state.appendStderr(data)
                        }
                    } catch {}
                    ioGroup.leave()
                }

                state.processDidLaunch()
            }
        } onCancel: {
            state.markCancelled()
        }
    }
}

final class FFmpegProgressParser: @unchecked Sendable {
    private let lock = NSLock()
    private let startedAt = Date()
    private var bytesWritten: Int64?
    private var speedMultiplier: Double?
    private var currentOutTimeUs: Double?
    private var fallbackOutTimeMsAsUs: Double?

    func parseLine(
        _ line: String,
        durationMicros: Double,
        baseFraction: Double = 0.0,
        sliceFraction: Double = 1.0,
        stage: String,
        current: Int,
        total: Int
    ) -> ExportProgress? {
        lock.lock()
        defer { lock.unlock() }

        if line.hasPrefix("total_size=") {
            let val = line.dropFirst("total_size=".count)
            if let bytes = Int64(val) {
                bytesWritten = bytes
            }
            return nil
        }

        if line.hasPrefix("speed=") {
            let raw = line.dropFirst("speed=".count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "x", with: "")
            if let spd = Double(raw), spd.isFinite, spd > 0 {
                speedMultiplier = spd
            }
            return nil
        }

        if line.hasPrefix("out_time_us=") {
            if let us = Double(line.dropFirst("out_time_us=".count)), us.isFinite {
                currentOutTimeUs = us
            }
            return nil
        }

        if line.hasPrefix("out_time_ms=") {
            if let ms = Double(line.dropFirst("out_time_ms=".count)), ms.isFinite {
                fallbackOutTimeMsAsUs = ms
            }
            return nil
        }

        guard line == "progress=continue" || line == "progress=end" else {
            return nil
        }

        let resolvedUs = currentOutTimeUs ?? fallbackOutTimeMsAsUs ?? 0
        currentOutTimeUs = nil
        fallbackOutTimeMsAsUs = nil

        let safeDurationUs = max(1.0, durationMicros)
        let localFraction = line == "progress=end"
            ? 1.0
            : min(1.0, max(0.0, resolvedUs / safeDurationUs))
        let fraction = min(1.0, max(baseFraction, baseFraction + localFraction * sliceFraction))

        let elapsed = Date().timeIntervalSince(startedAt)
        let eta: Double?
        if fraction >= 0.05 && fraction < 0.99 && elapsed >= 0.5 {
            let totalEstimated = elapsed / fraction
            eta = max(0, totalEstimated - elapsed)
        } else {
            eta = nil
        }

        return ExportProgress(
            fractionCompleted: fraction,
            stageDescription: stage,
            currentSegment: current,
            totalSegments: total,
            bytesWritten: bytesWritten,
            speedMultiplier: speedMultiplier,
            elapsedSeconds: elapsed,
            estimatedRemainingSeconds: eta
        )
    }
}
