import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite
struct PlaybackReliabilityTests {
    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FastCut-playback-reliability-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func executable(_ contents: String, at url: URL) throws {
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func quote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func audioFixture(in directory: URL) async throws -> MediaInfo {
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let source = directory.appendingPathComponent("audio.wav")
        _ = try await ProcessRunner().run(executableURL: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=5",
            "-c:a", "pcm_s16le", source.path
        ])
        return try await MediaProbe().probe(url: source)
    }

    @MainActor
    @Test
    func decoderFailureAndFirstBufferTimeoutReachPlaybackStatus() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let info = try await audioFixture(in: directory)
        let wrapper = directory.appendingPathComponent("fake-ffmpeg")
        try executable("#!/bin/sh\nprintf 'synthetic decoder error\\n' >&2\nexit 42\n", at: wrapper)

        let engine = FFmpegContinuousPlaybackEngine(ffmpegURLProvider: { wrapper }, decodeTimeout: 1)
        defer { engine.shutdown() }
        #expect(await engine.load(mediaInfo: info, audioStreamIndex: info.primaryAudio?.index) == false)
        if case .failed(let reason) = engine.status {
            #expect(reason.contains("synthetic decoder error"))
        } else {
            Issue.record("Decoder exit did not reach playback status")
        }
        #expect(engine.diagnostics.lastDecodeError?.contains("synthetic decoder error") == true)
        #expect(engine.diagnostics.activeChildPIDs.isEmpty)

        try executable("#!/bin/sh\nexec /bin/sleep 60\n", at: wrapper)
        let started = ContinuousClock.now
        #expect(await engine.load(mediaInfo: info, audioStreamIndex: info.primaryAudio?.index) == false)
        if case .failed(let reason) = engine.status {
            #expect(reason.contains("seconds"))
        } else {
            Issue.record("Decoder stall did not reach playback status")
        }
        #expect(started.duration(to: .now) < .seconds(5))
        #expect(engine.diagnostics.activeChildPIDs.isEmpty)
    }

    @MainActor
    @Test
    func rapidScrubbingStartsOnlyFinalDecoderAndPlayDoesNotDuplicateStartup() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let info = try await audioFixture(in: directory)
        let ffmpeg = try #require(ToolLocator.locate("ffmpeg"))
        let wrapper = directory.appendingPathComponent("counting-ffmpeg")
        let log = directory.appendingPathComponent("launches.log")
        try executable(
            "#!/bin/sh\nprintf '%s\\n' \"$$\" >> \(quote(log.path))\nexec \(quote(ffmpeg.path)) \"$@\"\n",
            at: wrapper
        )

        let engine = FFmpegContinuousPlaybackEngine(ffmpegURLProvider: { wrapper })
        defer { engine.shutdown() }
        try #require(await engine.load(mediaInfo: info, audioStreamIndex: info.primaryAudio?.index))
        let initialLaunches = try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline).count
        #expect(initialLaunches == 1)

        for step in 1...40 {
            engine.scrub(to: CMTime(value: Int64(step), timescale: 20))
        }
        let target = CMTime(value: 2, timescale: 1)
        #expect(engine.currentTime == target)
        engine.finishPendingSeek()
        engine.play()

        for _ in 0..<200 {
            if engine.diagnostics.lastSeekLatencyMs != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(engine.diagnostics.lastSeekLatencyMs != nil)
        #expect(engine.status == .ready)
        #expect(engine.currentTime >= target)
        let launches = try String(contentsOf: log, encoding: .utf8).split(whereSeparator: \.isNewline)
        #expect(launches.count == 2)
        engine.shutdown()
    }
}
