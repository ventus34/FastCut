import Darwin
import Foundation

/// Owns the child PID until it has been reaped. All signaling and waitpid calls
/// take the same lock, so a delayed escalation can never signal a recycled PID.
final class ChildProcess: @unchecked Sendable {
    struct FileIOActivity: Equatable {
        let bytesRead: UInt64
        let bytesWritten: UInt64
        let logicalWrites: UInt64
    }

    let pid: pid_t
    let stdout: FileHandle
    let stderr: FileHandle

    private let condition = NSCondition()
    private var exitCode: Int32?
    private var stopRequested = false
    private var terminationDeadline: SuspendingClock.Instant?
    private var exitSource: DispatchSourceProcess?

    init(executableURL: URL, arguments: [String], currentDirectoryURL: URL? = nil) throws {
        let stdoutPipe = try Self.makePipe()
        let stderrPipe = try Self.makePipe()

        var actions: posix_spawn_file_actions_t?
        try Self.check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }

        try Self.check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        for (pipe, destination) in [(stdoutPipe, STDOUT_FILENO), (stderrPipe, STDERR_FILENO)] {
            let writer = pipe.writer.fileDescriptor
            try Self.check(posix_spawn_file_actions_adddup2(&actions, writer, destination))
            try Self.check(posix_spawn_file_actions_addclose(&actions, writer))
            try Self.check(posix_spawn_file_actions_addclose(&actions, pipe.reader.fileDescriptor))
        }

        if let currentDirectoryURL {
            let result = currentDirectoryURL.withUnsafeFileSystemRepresentation { path in
                guard let path else { return EINVAL }
                return posix_spawn_file_actions_addchdir_np(&actions, path)
            }
            try Self.check(result)
        }

        var attributes: posix_spawnattr_t?
        try Self.check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }

        // Do not leak other FFmpeg pipes or application file descriptors into children.
        var signalMask = sigset_t()
        sigemptyset(&signalMask)
        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        sigaddset(&defaultSignals, SIGTERM)
        sigaddset(&defaultSignals, SIGINT)
        sigaddset(&defaultSignals, SIGPIPE)
        try Self.check(posix_spawnattr_setsigmask(&attributes, &signalMask))
        try Self.check(posix_spawnattr_setsigdefault(&attributes, &defaultSignals))
        try Self.check(posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        ))

        var argv = ([executableURL.path] + arguments).map { strdup($0) }
        defer { argv.forEach { free($0) } }
        guard argv.allSatisfy({ $0 != nil }) else { throw ProcessError.launchFailed("Out of memory.") }
        argv.append(nil)
        var environment = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") }
        defer { environment.forEach { free($0) } }
        guard environment.allSatisfy({ $0 != nil }) else { throw ProcessError.launchFailed("Out of memory.") }
        environment.append(nil)

        var childPID: pid_t = 0
        let result = executableURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { return EINVAL }
            return posix_spawn(&childPID, path, &actions, &attributes, &argv, &environment)
        }
        try Self.check(result)

        pid = childPID
        stdout = stdoutPipe.reader
        stderr = stderrPipe.reader
        try? stdoutPipe.writer.close()
        try? stderrPipe.writer.close()

        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        exitSource = source
        source.setEventHandler { [weak self] in
            _ = self?.isRunning
        }
        source.resume()
        // The child may already have exited before the process source was registered.
        _ = isRunning
    }

    var isRunning: Bool {
        condition.lock()
        defer { condition.unlock() }
        reapIfExited()
        return exitCode == nil
    }

    func fileIOActivity() -> FileIOActivity? {
        condition.lock()
        defer { condition.unlock() }
        reapIfExited()
        guard exitCode == nil else { return nil }
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return nil }
        return FileIOActivity(bytesRead: usage.ri_diskio_bytesread,
                              bytesWritten: usage.ri_diskio_byteswritten,
                              logicalWrites: usage.ri_logical_writes)
    }

    func waitUntilExit() -> Int32 {
        condition.lock()
        defer { condition.unlock() }
        while true {
            reapIfExited()
            if let exitCode { return exitCode }
            // Also handle a child that exited before the event source was registered.
            condition.wait(until: Date(timeIntervalSinceNow: 0.25))
        }
    }

    func waitForExit(timeout: TimeInterval) -> Int32? {
        let deadline = SuspendingClock.now.advanced(by: .seconds(timeout))
        condition.lock()
        defer { condition.unlock() }
        while true {
            reapIfExited()
            if let exitCode { return exitCode }
            if SuspendingClock.now >= deadline { return nil }
            condition.wait(until: Date(timeIntervalSinceNow: 0.1))
        }
    }

    func terminate(gracePeriod: TimeInterval = 1.5) {
        condition.lock()
        reapIfExited()
        guard exitCode == nil, !stopRequested else {
            condition.unlock()
            return
        }
        stopRequested = true
        terminationDeadline = SuspendingClock.now.advanced(by: .seconds(gracePeriod))
        kill(pid, SIGTERM)
        condition.broadcast()
        condition.unlock()

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + gracePeriod) { [self] in
            condition.lock()
            defer { condition.unlock() }
            reapIfExited()
        }
    }

    /// Reads one chunk after poll has reported data or EOF. Each pipe has a single reader.
    static func readAvailable(from descriptor: Int32, maxBytes: Int = 65_536) throws -> Data? {
        var data = Data(count: maxBytes)
        let count = data.withUnsafeMutableBytes { bytes in
            while true {
                let readCount = Darwin.read(descriptor, bytes.baseAddress, bytes.count)
                if readCount < 0 && errno == EINTR { continue }
                return readCount
            }
        }
        if count < 0 {
            throw ProcessError.ioFailed(String(cString: strerror(errno)))
        }
        guard count > 0 else { return nil }
        data.removeSubrange(count..<data.count)
        return data
    }

    /// Continuous playback uses separate readers for the raw media and diagnostic streams.
    func read(
        from handle: FileHandle,
        maxBytes: Int,
        inactivityTimeout: TimeInterval? = nil,
        shouldStop: () -> Bool
    ) throws -> Data? {
        var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let started = SuspendingClock.now
        while !shouldStop() {
            let running = isRunning
            let ready = poll(&descriptor, 1, running ? 200 : 0)
            if ready > 0 {
                return try Self.readAvailable(from: descriptor.fd, maxBytes: maxBytes)
            }
            if ready < 0 {
                if errno == EINTR { continue }
                throw ProcessError.ioFailed(String(cString: strerror(errno)))
            }
            // A custom FFmpeg wrapper can exit with a descendant still holding a pipe.
            if !running { break }
            // Exit can race a poll timeout. Check for any buffered bytes
            // once more before returning EOF.
            if !isRunning { continue }
            if let inactivityTimeout, started.duration(to: .now) >= .seconds(inactivityTimeout) {
                throw ProcessError.inactive(seconds: inactivityTimeout)
            }
        }
        return nil
    }

    /// Called only with condition held. A child cannot have its PID reused while
    /// it is running or has exited but has not been reaped.
    private func reapIfExited() {
        guard exitCode == nil else { return }
        var status: Int32 = 0
        var result: pid_t
        repeat {
            result = waitpid(pid, &status, WNOHANG)
        } while result < 0 && errno == EINTR
        if result == 0 {
            // A waiter also enforces the deadline if the dispatch timer is
            // delayed by other busy FFmpeg jobs. PID ownership is still locked.
            if let terminationDeadline, SuspendingClock.now >= terminationDeadline {
                kill(pid, SIGKILL)
                self.terminationDeadline = nil
            }
            return
        }

        if result == pid {
            let signal = status & 0x7f
            exitCode = signal == 0 ? (status >> 8) & 0xff : 128 + signal
        } else {
            // If ownership was lost, never attempt to signal this PID again.
            exitCode = -1
        }
        exitSource?.cancel()
        exitSource = nil
        condition.broadcast()
    }

    private static func check(_ result: Int32) throws {
        guard result == 0 else { throw ProcessError.launchFailed(String(cString: strerror(result))) }
    }

    private static func makePipe() throws -> (reader: FileHandle, writer: FileHandle) {
        var descriptors = [Int32](repeating: -1, count: 2)
        if pipe(&descriptors) != 0 { try check(errno) }
        do {
            for index in descriptors.indices {
                // A GUI launch can have closed standard descriptors. Keep our
                // source descriptors separate from the child's targets 0, 1, 2.
                if descriptors[index] <= STDERR_FILENO {
                    let duplicate = fcntl(descriptors[index], F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
                    if duplicate < 0 { try check(errno) }
                    close(descriptors[index])
                    descriptors[index] = duplicate
                } else if fcntl(descriptors[index], F_SETFD, FD_CLOEXEC) < 0 {
                    try check(errno)
                }
            }
        } catch {
            for descriptor in descriptors { close(descriptor) }
            throw error
        }
        return (
            FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true),
            FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        )
    }
}
