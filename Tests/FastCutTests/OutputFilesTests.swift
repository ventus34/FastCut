import CoreMedia
import Foundation
import Testing
@testable import FastCut

@Suite
struct OutputFilesTests {
    @Test
    func rejectsAliasesOfInputBeforePlanningAndPublishing() throws {
        let files = FileManager.default
        let dir = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: dir) }

        let source = dir.appendingPathComponent("source.mp4")
        let original = Data("original".utf8)
        try original.write(to: source)
        let symbolicLink = dir.appendingPathComponent("symlink.mp4")
        try files.createSymbolicLink(at: symbolicLink, withDestinationURL: source)
        let hardLink = dir.appendingPathComponent("hardlink.mp4")
        try files.linkItem(at: source, to: hardLink)
        let artifact = dir.appendingPathComponent("replacement.mp4")
        try Data("replacement".utf8).write(to: artifact)

        let media = MediaInfo(url: source, formatName: "mp4", duration: CMTime(value: 2, timescale: 1),
                              videoStreams: [], audioStreams: [])
        let session = EditSession(sourceURL: source, duration: media.duration)
        for alias in [symbolicLink, hardLink] {
            let export = ExportPlanner.makePlan(session: session, mediaInfo: media, keyframeIndex: nil,
                                                outputURL: alias, ffmpegAvailable: true)
            #expect(export.blockingIssues.contains(.outputMatchesSource))
            let merge = MergePlanner.makePlan(clips: [MergeClip(url: source, mediaInfo: media)],
                                              outputURL: alias, ffmpegAvailable: true)
            #expect(merge.blockingIssues.contains { $0.message.contains("overwrite") })
            #expect(throws: StreamCopyExportError.self) {
                try OutputFiles.publish(artifact, to: alias, protecting: [source])
            }
        }
        #expect(try Data(contentsOf: source) == original)
    }

    @Test
    func leavesExistingFilesAloneAndRollsBackIncompleteBatch() throws {
        let files = FileManager.default
        let dir = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: dir) }

        let newFile = dir.appendingPathComponent("temporary.mp4")
        try Data("new".utf8).write(to: newFile)
        let firstPart = dir.appendingPathComponent("part01.mp4")
        let secondPart = dir.appendingPathComponent("part02.mp4")
        let oldBytes = Data("previous export".utf8)
        try oldBytes.write(to: secondPart)
        let missing = dir.appendingPathComponent("missing.tmp")
        let outputs = [(artifact: newFile, destination: firstPart), (artifact: missing, destination: secondPart)]

        #expect(throws: StreamCopyExportError.self) {
            try OutputFiles.publishNewFiles(outputs, protecting: [])
        }
        #expect(!files.fileExists(atPath: firstPart.path))
        #expect(try Data(contentsOf: secondPart) == oldBytes)

        try files.removeItem(at: secondPart)
        #expect(throws: StreamCopyExportError.self) {
            try OutputFiles.publishNewFiles(outputs, protecting: [])
        }
        #expect(!files.fileExists(atPath: firstPart.path))
        #expect(!files.fileExists(atPath: secondPart.path))
    }
}
