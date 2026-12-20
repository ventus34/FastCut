import Darwin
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
    case timedOut(seconds: TimeInterval)
    case inactive(seconds: TimeInterval)
    case stdoutLimitExceeded(bytes: Int)
    case ioFailed(String)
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
        case .timedOut(let seconds):
            return "The process did not finish within \(Int(seconds.rounded(.up))) seconds."
        case .inactive(let seconds):
            return "The process made no observable output or file I/O progress for \(Int(seconds.rounded(.up))) seconds."
        case .stdoutLimitExceeded(let bytes):
            return "The process produced more than \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)) of output."
        case .ioFailed(let detail):
            return "Could not read process output: \(detail)"
        case .cancelled:
            return "Operation was cancelled."
        }
    }
}

private final class ProcessExecutionState: @unchecked Sendable {
    private let lock = NSLock()
    private var process: ChildProcess?
    private var failure: ProcessError?

    var error: ProcessError? {
        lock.withLock { failure }
    }

    func attach(_ process: ChildProcess) {
        let shouldStop = lock.withLock {
            self.process = process
            return failure != nil
        }
        if shouldStop { process.terminate() }
    }

    func stop(_ error: ProcessError) {
        let child = lock.withLock {
            if failure == nil { failure = error }
            return process
        }
        child?.terminate()
    }
}

public final class ProcessRunner: Sendable {
    public init() {}

    /// The inactivity deadline applies to a stalled process, even for an export
    /// that legitimately runs for hours. Short probes can also set a total runtime deadline.
    public func run(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL? = nil,
        captureStdout: Bool = true,
        maxStderrBytes: Int = 262_144,
        maxStdoutBytes: Int = 64 * 1024 * 1024,
        timeout: TimeInterval? = nil,
        inactivityTimeout: TimeInterval? = 300,
        onStdoutLine: (@Sendable (String) -> Void)? = nil,
        onStdoutChunk: (@Sendable (Data) -> Void)? = nil
    ) async throws -> ProcessOutput {
        try Task.checkCancellation()
        let state = ProcessExecutionState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        continuation.resume(returning: try Self.execute(
                            executableURL: executableURL,
                            arguments: arguments,
                            currentDirectoryURL: currentDirectoryURL,
                            captureStdout: captureStdout,
                            maxStderrBytes: maxStderrBytes,
                            maxStdoutBytes: maxStdoutBytes,
                            timeout: timeout,
                            inactivityTimeout: inactivityTimeout,
                            onStdoutLine: onStdoutLine,
                            onStdoutChunk: onStdoutChunk,
                            state: state
                        ))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            state.stop(.cancelled)
        }
    }

    /// The synchronous encoder capability lookup is used by existing planners.
    /// It shares the same bounded collection and process ownership as async calls.
    func runSynchronously(executableURL: URL, arguments: [String], timeout: TimeInterval) throws -> ProcessOutput {
        try Self.execute(
            executableURL: executableURL,
            arguments: arguments,
            currentDirectoryURL: nil,
            captureStdout: true,
            maxStderrBytes: 262_144,
            maxStdoutBytes: 4 * 1024 * 1024,
            timeout: timeout,
            inactivityTimeout: nil,
            onStdoutLine: nil,
            onStdoutChunk: nil,
            state: ProcessExecutionState()
        )
    }

    private static func execute(
        executableURL: URL,
        arguments: [String],
        currentDirectoryURL: URL?,
        captureStdout: Bool,
        maxStderrBytes: Int,
        maxStdoutBytes: Int,
        timeout: TimeInterval?,
        inactivityTimeout: TimeInterval?,
        onStdoutLine: (@Sendable (String) -> Void)?,
        onStdoutChunk: (@Sendable (Data) -> Void)?,
        state: ProcessExecutionState
    ) throws -> ProcessOutput {
        if let error = state.error { throw error }
        let process = try ChildProcess(
            executableURL: executableURL, arguments: arguments, currentDirectoryURL: currentDirectoryURL
        )
        state.attach(process)

        let clock = SuspendingClock()
        let started = clock.now
        var lastActivity = started
        var lastIOCheck = started
        var lastFileIO = inactivityTimeout == nil ? nil : process.fileIOActivity()
        var drainedBytesAfterExit = 0
        let stderrLimit = max(1024, maxStderrBytes)
        let stdoutLimit = max(1, maxStdoutBytes)
        let lineLimit = min(stdoutLimit, 4 * 1024 * 1024)
        var stdout = Data()
        var stderr = Data()
        var partialLine = Data()

        func emitLine(_ line: Data) {
            if let text = String(data: line, encoding: .utf8) {
                onStdoutLine?(text.trimmingCharacters(in: CharacterSet(charactersIn: "\r")))
            }
        }

        func appendStdout(_ chunk: Data) throws {
            if captureStdout {
                guard chunk.count <= stdoutLimit - stdout.count else {
                    throw ProcessError.stdoutLimitExceeded(bytes: stdoutLimit)
                }
                stdout.append(chunk)
            }
            onStdoutChunk?(chunk)
            guard onStdoutLine != nil else { return }

            // Scan each chunk once, only retaining the incomplete line between reads.
            var start = chunk.startIndex
            while let newline = chunk[start...].firstIndex(of: 0x0A) {
                let piece = chunk[start..<newline]
                guard piece.count <= lineLimit - partialLine.count else {
                    throw ProcessError.stdoutLimitExceeded(bytes: lineLimit)
                }
                partialLine.append(piece)
                emitLine(partialLine)
                partialLine.removeAll(keepingCapacity: true)
                start = chunk.index(after: newline)
            }
            let remainder = chunk[start...]
            guard remainder.count <= lineLimit - partialLine.count else {
                throw ProcessError.stdoutLimitExceeded(bytes: lineLimit)
            }
            partialLine.append(remainder)
        }

        // Register both pipe readers before observing completion, including very
        // short-lived commands. poll drains stdout and stderr fairly.
        var descriptors = [
            pollfd(fd: process.stdout.fileDescriptor, events: Int16(POLLIN), revents: 0),
            pollfd(fd: process.stderr.fileDescriptor, events: Int16(POLLIN), revents: 0)
        ]
        do {
            while state.error == nil {
                let now = clock.now
                let running = process.isRunning
                if descriptors.allSatisfy({ $0.fd < 0 }), !running { break }
                if let timeout, timeout.isFinite, timeout > 0,
                   started.duration(to: now) >= .seconds(timeout), running {
                    state.stop(.timedOut(seconds: timeout))
                    break
                }
                if let inactivityTimeout, inactivityTimeout.isFinite, inactivityTimeout > 0, running {
                    // FFmpeg can become quiet during a valid long operation such
                    // as moving MP4 metadata to the beginning of a large file.
                    if lastIOCheck.duration(to: now) >= .seconds(min(1, inactivityTimeout / 4)) {
                        if let current = process.fileIOActivity() {
                            if let previous = lastFileIO, previous != current { lastActivity = now }
                            lastFileIO = current
                        }
                        lastIOCheck = now
                    }
                    if lastActivity.duration(to: now) >= .seconds(inactivityTimeout), process.isRunning {
                        state.stop(.inactive(seconds: inactivityTimeout))
                        break
                    }
                }

                // Once the child has exited, drain all data already available,
                // without waiting for any descendant that might retain a pipe.
                let ready = poll(&descriptors, nfds_t(descriptors.count), running ? 200 : 0)
                if ready < 0 {
                    if errno == EINTR { continue }
                    throw ProcessError.ioFailed(String(cString: strerror(errno)))
                }
                if ready == 0 {
                    // The child may have written its final bytes and exited
                    // just after poll timed out. Poll again before declaring EOF.
                    if !running { break }
                    continue
                }

                for index in descriptors.indices where descriptors[index].revents != 0 {
                    guard let chunk = try ChildProcess.readAvailable(from: descriptors[index].fd) else {
                        descriptors[index].fd = -1
                        continue
                    }
                    if !running {
                        drainedBytesAfterExit += chunk.count
                        // Bound continuous writes by descendants without a
                        // time limit that can expire while this thread is descheduled.
                        if drainedBytesAfterExit > 8 * 1024 * 1024 {
                            throw ProcessError.ioFailed("Output pipes stayed active after the process exited.")
                        }
                    }
                    lastActivity = clock.now
                    if index == 0 {
                        try appendStdout(chunk)
                    } else {
                        stderr.append(chunk)
                        if stderr.count > stderrLimit {
                            stderr.removeFirst(stderr.count - stderrLimit)
                        }
                    }
                }
            }
        } catch let error as ProcessError {
            state.stop(error)
        } catch {
            state.stop(.ioFailed(error.localizedDescription))
        }

        try? process.stdout.close()
        try? process.stderr.close()
        let exitCode = process.waitUntilExit()
        if let error = state.error { throw error }
        if !partialLine.isEmpty { emitLine(partialLine) }
        let stderrText = String(decoding: stderr, as: UTF8.self)
        guard exitCode == 0 else {
            throw ProcessError.nonZeroExit(code: exitCode, stderr: stderrText)
        }
        return ProcessOutput(exitCode: exitCode, stdout: stdout, stderr: stderrText, wasCancelled: false)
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
