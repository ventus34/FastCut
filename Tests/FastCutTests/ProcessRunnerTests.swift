import Darwin
import Foundation
import Testing
@testable import FastCut

@Suite
struct ProcessRunnerTests {
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []

        func append(_ line: String) {
            lock.withLock { values.append(line) }
        }

        var all: [String] { lock.withLock { values } }
    }

    private let shell = URL(fileURLWithPath: "/bin/sh")

    @Test
    func immediateChildExitKeepsBothStreamsAndFinalLine() async throws {
        for _ in 0..<12 {
            let lines = Lines()
            let output = try await ProcessRunner().run(
                executableURL: shell,
                arguments: ["-c", "printf 'first\\r\\n\\nlast'; printf 'diagnostic' >&2"],
                onStdoutLine: { lines.append($0) }
            )
            #expect(String(decoding: output.stdout, as: UTF8.self) == "first\r\n\nlast")
            #expect(output.stderr == "diagnostic")
            #expect(lines.all == ["first", "", "last"])
        }
    }

    @Test
    func concurrentChildrenPreserveOutputWrittenNearPollTimeout() async throws {
        try await withThrowingTaskGroup(of: ProcessOutput.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    try await ProcessRunner().run(
                        executableURL: URL(fileURLWithPath: "/bin/sh"),
                        arguments: ["-c", "/bin/sleep 0.2; printf 'last stdout'; printf 'last stderr' >&2"],
                        timeout: 15
                    )
                }
            }
            var completed = 0
            for try await output in group {
                #expect(String(decoding: output.stdout, as: UTF8.self) == "last stdout")
                #expect(output.stderr == "last stderr")
                completed += 1
            }
            #expect(completed == 16)
        }
    }

    @Test
    func streamsCompleteLinesWithoutAccumulatingStdout() async throws {
        let lines = Lines()
        let output = try await ProcessRunner().run(
            executableURL: URL(fileURLWithPath: "/usr/bin/awk"),
            arguments: ["BEGIN { for (i = 0; i < 20000; i++) printf \"packet-%d\\n\", i }"],
            captureStdout: false,
            onStdoutLine: { lines.append($0) }
        )
        #expect(output.stdout.isEmpty)
        #expect(lines.all == (0..<20000).map { "packet-\($0)" })
    }

    @Test
    func honorsWorkingDirectoryAndBoundsCapturedStdout() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FastCut-Runner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pwd = try await ProcessRunner().run(
            executableURL: URL(fileURLWithPath: "/bin/pwd"),
            arguments: [],
            currentDirectoryURL: dir
        )
        let path = String(decoding: pwd.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        #expect(URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath() == dir.resolvingSymlinksInPath())

        do {
            _ = try await ProcessRunner().run(
                executableURL: URL(fileURLWithPath: "/usr/bin/yes"),
                arguments: ["packet"], maxStdoutBytes: 4096, timeout: 5
            )
            Issue.record("Expected an output limit error")
        } catch ProcessError.stdoutLimitExceeded(let bytes) {
            #expect(bytes == 4096)
        }
    }

    @Test
    func wallClockAndInactivityDeadlinesTerminateStalledChildren() async throws {
        let runner = ProcessRunner()
        let started = ContinuousClock.now
        do {
            _ = try await runner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/yes"),
                arguments: ["working"], captureStdout: false, timeout: 0.2
            )
            Issue.record("Expected a wall-clock timeout")
        } catch ProcessError.timedOut {
            #expect(started.duration(to: .now) < .seconds(5))
        }

        do {
            _ = try await runner.run(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["60"], inactivityTimeout: 0.2
            )
            Issue.record("Expected an inactivity timeout")
        } catch ProcessError.inactive {
            #expect(started.duration(to: .now) < .seconds(7))
        }
    }

    @Test
    func quietFileWritingKeepsInactivityDeadlineAlive() async throws {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("FastCut-quiet-writer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destination) }
        let chunk = String(repeating: "x", count: 32_768)
        let output = try await ProcessRunner().run(
            executableURL: shell,
            arguments: [
                "-c",
                "exec 3> \"$1\"; i=0; while [ \"$i\" -lt 6 ]; do printf '%s' \"$2\" >&3; /bin/sleep 0.5; i=$((i + 1)); done",
                "writer", destination.path, chunk
            ],
            timeout: 10, inactivityTimeout: 1.5
        )
        #expect(output.stdout.isEmpty)
        #expect(try Data(contentsOf: destination).count == 6 * chunk.utf8.count)
    }

    @Test
    func cancellationEscalatesAndReapsChildThatIgnoresSIGTERM() async throws {
        let lines = Lines()
        let task = Task {
            try await ProcessRunner().run(
                executableURL: shell,
                arguments: ["-c", "trap '' TERM; printf '%s\\n' \"$$\"; exec /bin/sleep 60"],
                timeout: 10,
                onStdoutLine: { lines.append($0) }
            )
        }
        defer { task.cancel() }
        for _ in 0..<150 {
            if !lines.all.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let pid = try #require(lines.all.first.flatMap(Int32.init))
        task.cancel()
        let start = ContinuousClock.now
        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch ProcessError.cancelled {
            #expect(start.duration(to: .now) < .seconds(8))
        }
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        let reaped = result == -1 && errno == ECHILD
        #expect(reaped)
    }

    @Test
    func encoderProbesRefreshWhenExecutableChangesAndMatchCompleteNames() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FastCut-encoder-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("ffmpeg")
        func write(_ video: String, audio: String) throws {
            let script = "#!/bin/sh\nprintf ' V..... \(video)\\n A..... \(audio)\\n'\n"
            try script.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
        let exporter = CompilationExporter()
        try write("h264_videotoolbox_fake", audio: "aac")
        #expect(await exporter.isEncoderAvailable(name: "h264_videotoolbox", ffmpeg: executable) == false)
        #expect(AudioEncoderResolver.shared.encoders(ffmpegURL: executable) == ["aac"])

        try write("h264_videotoolbox", audio: "libopus")
        #expect(await exporter.isEncoderAvailable(name: "h264_videotoolbox", ffmpeg: executable))
        #expect(AudioEncoderResolver.shared.encoders(ffmpegURL: executable) == ["libopus"])
    }
}
