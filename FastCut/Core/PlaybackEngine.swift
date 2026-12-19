import CoreMedia
import Foundation

public enum PlaybackBackendKind: String, Equatable, Sendable {
    case avPlayer
    case ffmpegContinuous
    case framePreviewOnly
}

public enum NonNativePlaybackPreference: String, CaseIterable, Identifiable, Codable, Sendable {
    case continuousEngine
    case temporaryMOVRemux
    case framePreviewOnly

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .continuousEngine:
            return "Continuous Engine (No Disk Copy)"
        case .temporaryMOVRemux:
            return "Temporary MOV Remux (MKV/TS)"
        case .framePreviewOnly:
            return "Frame Preview Only"
        }
    }
}

public struct PlaybackDiagnostics: Equatable, Sendable {
    public var backend: PlaybackBackendKind = .avPlayer
    public var lastLoadLatencyMs: Double?
    public var lastSeekLatencyMs: Double?
    public var lastAVSyncDeltaMs: Double?
    public var framesDecoded: Int = 0
    public var tempDiskBytes: Int64 = 0
    public var activeChildPIDs: [Int32] = []
    public var usedHardwareDecode: Bool = false
    public var lastDecodeError: String?

    public init(
        backend: PlaybackBackendKind = .avPlayer,
        lastLoadLatencyMs: Double? = nil,
        lastSeekLatencyMs: Double? = nil,
        lastAVSyncDeltaMs: Double? = nil,
        framesDecoded: Int = 0,
        tempDiskBytes: Int64 = 0,
        activeChildPIDs: [Int32] = [],
        usedHardwareDecode: Bool = false,
        lastDecodeError: String? = nil
    ) {
        self.backend = backend
        self.lastLoadLatencyMs = lastLoadLatencyMs
        self.lastSeekLatencyMs = lastSeekLatencyMs
        self.lastAVSyncDeltaMs = lastAVSyncDeltaMs
        self.framesDecoded = framesDecoded
        self.tempDiskBytes = tempDiskBytes
        self.activeChildPIDs = activeChildPIDs
        self.usedHardwareDecode = usedHardwareDecode
        self.lastDecodeError = lastDecodeError
    }
}

public struct LibMPVProbeResult: Equatable, Sendable {
    public let isAvailable: Bool
    public let resolvedLibraryPath: String?
    public let reason: String

    public init(isAvailable: Bool, resolvedLibraryPath: String?, reason: String) {
        self.isAvailable = isAvailable
        self.resolvedLibraryPath = resolvedLibraryPath
        self.reason = reason
    }
}

public enum LibMPVProbe {
    public static func detectInstalledLibrary() -> LibMPVProbeResult {
        let candidates = [
            "/opt/homebrew/lib/libmpv.2.dylib",
            "/opt/homebrew/lib/libmpv.dylib",
            "/usr/local/lib/libmpv.2.dylib",
            "/usr/local/lib/libmpv.dylib"
        ]
        for path in candidates where FileManager.default.fileExists(atPath: path) {
            return LibMPVProbeResult(
                isAvailable: true,
                resolvedLibraryPath: path,
                reason: "Found libmpv at \(path)"
            )
        }
        return LibMPVProbeResult(
            isAvailable: false,
            resolvedLibraryPath: nil,
            reason: "libmpv is not bundled or installed (LGPL/GPL dependency tree not present); FastCut uses AVSampleBufferRenderSynchronizer + FFmpeg continuous decode."
        )
    }
}

@MainActor
public protocol PlaybackBackend: AnyObject {
    var kind: PlaybackBackendKind { get }
    var status: PlaybackStatus { get }
    var isPlaying: Bool { get }
    var currentTime: CMTime { get }
    var duration: CMTime { get }
    var nominalFrameDuration: CMTime { get }
    var activeSubtitleText: String? { get }

    func play()
    func pause()
    func seek(to time: CMTime, exact: Bool)
    func stepFrames(_ count: Int)
    func setRate(_ rate: Float)
    func setMuted(_ muted: Bool)
    func setVolume(_ volume: Float)
    func selectAudioStream(index: Int?)
    func selectSubtitleTrack(_ option: SubtitleTrackOption)
    func shutdown()
}
