import CoreGraphics
import CoreMedia
import CryptoKit
import Foundation
import ImageIO
import OSLog
import UniformTypeIdentifiers

public struct CacheFileIdentity: Codable, Equatable, Hashable, Sendable {
    public let standardizedPath: String
    public let fileSize: Int64
    public let modificationTimeNanoseconds: Int64
    public let systemFileNumber: UInt64?
    public let headTailHash: String

    public init(
        standardizedPath: String,
        fileSize: Int64,
        modificationTimeNanoseconds: Int64,
        systemFileNumber: UInt64?,
        headTailHash: String
    ) {
        self.standardizedPath = standardizedPath
        self.fileSize = fileSize
        self.modificationTimeNanoseconds = modificationTimeNanoseconds
        self.systemFileNumber = systemFileNumber
        self.headTailHash = headTailHash
    }

    public static func compute(for url: URL) -> CacheFileIdentity? {
        let standardized = url.standardizedFileURL
        let resolved = standardized.resolvingSymlinksInPath()
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.int64Value, size >= 0,
              let modDate = attrs[.modificationDate] as? Date else {
            return nil
        }
        let nanoseconds = (modDate.timeIntervalSince1970 * 1_000_000_000.0).rounded()
        guard nanoseconds.isFinite, nanoseconds >= Double(Int64.min), nanoseconds < Double(Int64.max) else { return nil }
        let modNs = Int64(nanoseconds)
        let fileNumber = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value

        guard let handle = try? FileHandle(forReadingFrom: resolved) else {
            return nil
        }
        defer { try? handle.close() }

        let chunkSize = 4096
        var hasher = SHA256()
        do {
            if size <= Int64(chunkSize * 2) {
                let data = size == 0 ? Data() : (try handle.read(upToCount: Int(size)) ?? Data())
                guard data.count == size else { return nil }
                hasher.update(data: data)
            } else {
                guard let head = try handle.read(upToCount: chunkSize), head.count == chunkSize else { return nil }
                hasher.update(data: head)
                try handle.seek(toOffset: UInt64(size - Int64(chunkSize)))
                guard let tail = try handle.read(upToCount: chunkSize), tail.count == chunkSize else { return nil }
                hasher.update(data: tail)
            }
        } catch {
            return nil
        }
        // Never cache a partial read or combine attributes from different versions of the file.
        guard standardized.resolvingSymlinksInPath() == resolved,
              let after = try? FileManager.default.attributesOfItem(atPath: resolved.path),
              (after[.size] as? NSNumber)?.int64Value == size,
              after[.modificationDate] as? Date == modDate,
              (after[.systemFileNumber] as? NSNumber)?.uint64Value == fileNumber else { return nil }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return CacheFileIdentity(
            standardizedPath: standardized.path,
            fileSize: size,
            modificationTimeNanoseconds: modNs,
            systemFileNumber: fileNumber,
            headTailHash: digest
        )
    }
}

public struct DiskCacheStats: Equatable, Sendable {
    public let totalBytes: Int64
    public let entryCount: Int

    public init(totalBytes: Int64, entryCount: Int) {
        self.totalBytes = totalBytes
        self.entryCount = entryCount
    }
}

public actor MediaDiskCache {
    public static let formatVersion = 1
    public static let shared = MediaDiskCache()
    private static let logger = Logger(subsystem: "FastCut", category: "MediaDiskCache")

    private enum EntryKind: String, Codable {
        case keyframeIndex
        case waveformPyramid
        case thumbnail
    }

    private struct CacheEnvelope: Codable {
        let formatVersion: Int
        let kind: EntryKind
        let fileIdentity: CacheFileIdentity
        let streamIndex: Int
        let parameterSignature: String
        let payloadSHA256: String
        let createdAt: Date
        let payloadData: Data
    }

    private struct CachedKeyframePoint: Codable {
        let ptsValue: Int64
        let ptsTimescale: Int32
        let dtsValue: Int64?
        let dtsTimescale: Int32?
        let flags: String
        let safety: String
        let openGOPEndValue: Int64?
        let openGOPEndTimescale: Int32?
    }

    private struct CachedKeyframePayload: Codable {
        let streamIndex: Int
        let codecName: String
        let timeBaseNum: Int64
        let timeBaseDen: Int64
        let mediaStartSeconds: Double
        let mediaDurationSeconds: Double
        let isComplete: Bool
        let points: [CachedKeyframePoint]
    }

    private struct CachedThumbnailPayload: Codable {
        let jpegData: Data
    }

    public let directoryURL: URL
    private var maxBytes: Int64
    private var lruOrder: [String: Date] = [:]

    public init(
        directory: URL? = nil,
        maxBytes: Int64 = 256 * 1024 * 1024
    ) {
        if let directory {
            self.directoryURL = directory
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.directoryURL = base
                .appendingPathComponent("FastCut", isDirectory: true)
                .appendingPathComponent("MediaCache", isDirectory: true)
        }
        self.maxBytes = max(4 * 1024 * 1024, maxBytes)
        try? FileManager.default.createDirectory(at: self.directoryURL, withIntermediateDirectories: true)
    }

    public func setMaxBytes(_ newLimit: Int64) {
        maxBytes = max(4 * 1024 * 1024, newLimit)
        evictIfNeeded()
    }

    public func usageStats() -> DiskCacheStats {
        let entries = enumerateCacheFiles()
        let total = entries.reduce(Int64(0)) { $0 + $1.size }
        return DiskCacheStats(totalBytes: total, entryCount: entries.count)
    }

    public func clearAll() {
        lruOrder.removeAll()
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil) {
            for file in files {
                try? fm.removeItem(at: file)
            }
        }
    }

    // MARK: - Keyframe Index

    public func loadKeyframeIndex(for url: URL, mediaInfo: MediaInfo) -> KeyframeIndex? {
        guard let video = mediaInfo.primaryVideo,
              let identity = CacheFileIdentity.compute(for: url) else {
            return nil
        }
        let sig = "kf_v\(Self.formatVersion)_s\(video.index)_\(video.codecName.lowercased())_\(video.timeBase.numerator)_\(video.timeBase.denominator)"
        let fileURL = entryFileURL(kind: .keyframeIndex, identity: identity, streamIndex: video.index, signature: sig)

        guard let payload: CachedKeyframePayload = loadVerifiedPayload(
            from: fileURL,
            expectedKind: .keyframeIndex,
            expectedIdentity: identity,
            expectedStreamIndex: video.index,
            expectedSignature: sig
        ) else {
            return nil
        }
        guard payload.isComplete,
              !payload.points.isEmpty,
              payload.streamIndex == video.index,
              payload.codecName.caseInsensitiveCompare(video.codecName) == .orderedSame,
              payload.timeBaseNum == video.timeBase.numerator,
              payload.timeBaseDen == video.timeBase.denominator,
              abs(payload.mediaStartSeconds - mediaInfo.startTime.seconds) < 0.02,
              abs(payload.mediaDurationSeconds - mediaInfo.duration.seconds) < 0.05 else {
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }

        let points: [AccessPoint] = payload.points.compactMap { p in
            let pts = CMTime(value: p.ptsValue, timescale: max(1, p.ptsTimescale))
            guard pts.isValidNumeric else { return nil }
            let dts = p.dtsValue.map { CMTime(value: $0, timescale: max(1, p.dtsTimescale ?? p.ptsTimescale)) }
            let safety = AccessPointSafety(rawValue: p.safety) ?? .verifiedClosedGOP
            let openEnd = p.openGOPEndValue.map { CMTime(value: $0, timescale: max(1, p.openGOPEndTimescale ?? p.ptsTimescale)) }
            return AccessPoint(pts: pts, dts: dts, flags: p.flags, safety: safety, openGOPEndBoundary: openEnd)
        }
        guard points.count == payload.points.count else {
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }

        return KeyframeIndex(
            points: points,
            timeBase: Rational(numerator: payload.timeBaseNum, denominator: payload.timeBaseDen),
            isComplete: true,
            isVerifiedForExport: true,
            sourceFileIdentity: identity
        )
    }

    public func storeKeyframeIndex(_ index: KeyframeIndex, for url: URL, mediaInfo: MediaInfo) {
        guard index.isComplete,
              !index.isEmpty,
              let video = mediaInfo.primaryVideo,
              let identity = CacheFileIdentity.compute(for: url) else {
            return
        }
        let sig = "kf_v\(Self.formatVersion)_s\(video.index)_\(video.codecName.lowercased())_\(video.timeBase.numerator)_\(video.timeBase.denominator)"
        let fileURL = entryFileURL(kind: .keyframeIndex, identity: identity, streamIndex: video.index, signature: sig)

        let cachedPoints = index.points.map { point in
            CachedKeyframePoint(
                ptsValue: point.pts.value,
                ptsTimescale: point.pts.timescale,
                dtsValue: point.dts?.value,
                dtsTimescale: point.dts?.timescale,
                flags: point.flags,
                safety: point.safety.rawValue,
                openGOPEndValue: point.openGOPEndBoundary?.value,
                openGOPEndTimescale: point.openGOPEndBoundary?.timescale
            )
        }
        let payload = CachedKeyframePayload(
            streamIndex: video.index,
            codecName: video.codecName,
            timeBaseNum: index.timeBase.numerator,
            timeBaseDen: index.timeBase.denominator,
            mediaStartSeconds: mediaInfo.startTime.seconds,
            mediaDurationSeconds: mediaInfo.duration.seconds,
            isComplete: index.isComplete,
            points: cachedPoints
        )
        storeVerifiedEnvelope(
            payload: payload,
            to: fileURL,
            kind: .keyframeIndex,
            identity: identity,
            streamIndex: video.index,
            signature: sig
        )
    }

    // MARK: - Waveform Pyramid

    public func loadWaveformPyramid(
        for url: URL,
        audioStreamIndex: Int,
        signature: String
    ) -> WaveformPyramid? {
        guard let identity = CacheFileIdentity.compute(for: url) else { return nil }
        return loadWaveformPyramid(identity: identity, audioStreamIndex: audioStreamIndex, signature: signature)
    }

    func loadWaveformPyramid(
        identity: CacheFileIdentity,
        audioStreamIndex: Int,
        signature: String
    ) -> WaveformPyramid? {
        let fileURL = entryFileURL(kind: .waveformPyramid, identity: identity, streamIndex: audioStreamIndex, signature: signature)
        guard let pyramid: WaveformPyramid = loadVerifiedPayload(
            from: fileURL,
            expectedKind: .waveformPyramid,
            expectedIdentity: identity,
            expectedStreamIndex: audioStreamIndex,
            expectedSignature: signature
        ) else {
            return nil
        }
        guard !pyramid.levels.isEmpty else {
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
        return pyramid
    }

    public func storeWaveformPyramid(
        _ pyramid: WaveformPyramid,
        for url: URL,
        audioStreamIndex: Int,
        signature: String
    ) {
        guard let identity = CacheFileIdentity.compute(for: url) else { return }
        storeWaveformPyramid(pyramid, identity: identity, audioStreamIndex: audioStreamIndex, signature: signature)
    }

    func storeWaveformPyramid(
        _ pyramid: WaveformPyramid,
        identity: CacheFileIdentity,
        audioStreamIndex: Int,
        signature: String
    ) {
        guard !pyramid.levels.isEmpty else { return }
        let fileURL = entryFileURL(kind: .waveformPyramid, identity: identity, streamIndex: audioStreamIndex, signature: signature)
        storeVerifiedEnvelope(
            payload: pyramid,
            to: fileURL,
            kind: .waveformPyramid,
            identity: identity,
            streamIndex: audioStreamIndex,
            signature: signature
        )
    }

    // MARK: - Thumbnails

    public func loadThumbnail(
        for url: URL,
        streamIndex: Int = 0,
        timeBucketMs: Int64,
        maxDimension: Int
    ) -> CGImage? {
        guard let identity = CacheFileIdentity.compute(for: url) else { return nil }
        return loadThumbnail(identity: identity, streamIndex: streamIndex, signature: "thumb_\(timeBucketMs)_\(maxDimension)")
    }

    func loadThumbnail(identity: CacheFileIdentity, streamIndex: Int = 0, signature: String) -> CGImage? {
        let fileURL = entryFileURL(kind: .thumbnail, identity: identity, streamIndex: streamIndex, signature: signature)
        guard let thumbPayload: CachedThumbnailPayload = loadVerifiedPayload(
            from: fileURL,
            expectedKind: .thumbnail,
            expectedIdentity: identity,
            expectedStreamIndex: streamIndex,
            expectedSignature: signature
        ) else {
            return nil
        }
        guard let source = CGImageSourceCreateWithData(thumbPayload.jpegData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
        return cgImage
    }

    public func storeThumbnail(
        _ image: CGImage,
        for url: URL,
        streamIndex: Int = 0,
        timeBucketMs: Int64,
        maxDimension: Int
    ) {
        guard let identity = CacheFileIdentity.compute(for: url) else { return }
        storeThumbnail(image, identity: identity, streamIndex: streamIndex, signature: "thumb_\(timeBucketMs)_\(maxDimension)")
    }

    func storeThumbnail(_ image: CGImage, identity: CacheFileIdentity, streamIndex: Int = 0, signature: String) {
        guard let jpegData = encodeJPEG(image) else { return }
        let fileURL = entryFileURL(kind: .thumbnail, identity: identity, streamIndex: streamIndex, signature: signature)
        storeVerifiedEnvelope(
            payload: CachedThumbnailPayload(jpegData: jpegData),
            to: fileURL,
            kind: .thumbnail,
            identity: identity,
            streamIndex: streamIndex,
            signature: signature
        )
    }

    // MARK: - Envelope & LRU Helpers

    private func loadVerifiedPayload<Payload: Decodable>(
        from fileURL: URL,
        expectedKind: EntryKind,
        expectedIdentity: CacheFileIdentity,
        expectedStreamIndex: Int,
        expectedSignature: String
    ) -> Payload? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return nil }
        guard let data = try? Data(contentsOf: fileURL),
              let envelope = try? JSONDecoder().decode(CacheEnvelope.self, from: data) else {
            try? fm.removeItem(at: fileURL)
            return nil
        }

        guard envelope.formatVersion == Self.formatVersion,
              envelope.kind == expectedKind,
              envelope.fileIdentity == expectedIdentity,
              envelope.streamIndex == expectedStreamIndex,
              envelope.parameterSignature == expectedSignature,
              sha256Hex(envelope.payloadData) == envelope.payloadSHA256,
              let payload = try? JSONDecoder().decode(Payload.self, from: envelope.payloadData) else {
            try? fm.removeItem(at: fileURL)
            return nil
        }

        touchEntry(at: fileURL)
        return payload
    }

    private func storeVerifiedEnvelope<Payload: Encodable>(
        payload: Payload,
        to fileURL: URL,
        kind: EntryKind,
        identity: CacheFileIdentity,
        streamIndex: Int,
        signature: String
    ) {
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        guard let payloadBytes = try? JSONEncoder().encode(payload) else { return }
        let envelope = CacheEnvelope(
            formatVersion: Self.formatVersion,
            kind: kind,
            fileIdentity: identity,
            streamIndex: streamIndex,
            parameterSignature: signature,
            payloadSHA256: sha256Hex(payloadBytes),
            createdAt: Date(),
            payloadData: payloadBytes
        )
        guard let data = try? JSONEncoder().encode(envelope) else { return }
        do {
            try data.write(to: fileURL, options: .atomic)
            touchEntry(at: fileURL)
            evictIfNeeded()
        } catch {
            Self.logger.error("Could not save media cache entry: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func entryFileURL(
        kind: EntryKind,
        identity: CacheFileIdentity,
        streamIndex: Int,
        signature: String
    ) -> URL {
        let rawKey = "\(Self.formatVersion)|\(kind.rawValue)|\(identity.standardizedPath)|\(identity.fileSize)|\(identity.modificationTimeNanoseconds)|\(identity.headTailHash)|\(streamIndex)|\(signature)"
        let hashed = sha256Hex(Data(rawKey.utf8))
        return directoryURL.appendingPathComponent("\(kind.rawValue)-\(hashed).fastcutcache")
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func encodeJPEG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.78]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private func touchEntry(at fileURL: URL) {
        let now = Date()
        lruOrder[fileURL.lastPathComponent] = now
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: fileURL.path)
    }

    private func enumerateCacheFiles() -> [(url: URL, size: Int64, accessDate: Date)] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return urls.compactMap { url in
            guard url.pathExtension == "fastcutcache" else { return nil }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            let mtime = values?.contentModificationDate ?? Date.distantPast
            let tracked = lruOrder[url.lastPathComponent] ?? mtime
            return (url, size, max(mtime, tracked))
        }
    }

    private func evictIfNeeded() {
        var entries = enumerateCacheFiles()
        var total = entries.reduce(Int64(0)) { $0 + $1.size }
        guard total > maxBytes else { return }

        let targetBytes = Int64(Double(maxBytes) * 0.85)
        entries.sort { $0.accessDate < $1.accessDate }
        let fm = FileManager.default
        for entry in entries {
            guard total > targetBytes else { break }
            try? fm.removeItem(at: entry.url)
            lruOrder.removeValue(forKey: entry.url.lastPathComponent)
            total -= entry.size
        }
    }
}
