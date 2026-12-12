import Foundation

enum StreamCopyHDR {
    static func muxerArguments(container: String, video: VideoStreamInfo?) -> [String] {
        guard let video, video.hdrFormat == .dolbyVision else { return [] }

        var arguments: [String]
        switch container {
        case "mp4", "m4v":
            // FFmpeg writes the Dolby Vision record in MP4 with unofficial compliance.
            arguments = ["-f", "mp4", "-strict", "unofficial"]
        case "mov":
            arguments = []
        default:
            return []
        }
        if video.codecTag == "hvc1" {
            arguments += ["-tag:v", "hvc1"]
        }
        return arguments
    }

    static func restoreMOVMetadata(in url: URL, video: VideoStreamInfo?) throws {
        guard url.pathExtension.lowercased() == "mov", let video,
              let configuration = video.dolbyVisionConfiguration else { return }

        var metadata = [try dolbyVisionAtom(for: configuration)]
        if let ambient = video.ambientViewingEnvironment {
            metadata.append(try ambientAtom(for: ambient))
        }

        // FFmpeg's MOV muxer omits the Dolby Vision atom. Its non-fragmented output
        // puts moov after the samples, so adding metadata there keeps chunk offsets valid.
        let file = try Data(contentsOf: url, options: .alwaysMapped)
        guard let moov = try Atom.read(in: file, range: 0..<file.count).last, moov.type == "moov" else {
            throw invalidMOV
        }
        var movie = file.subdata(in: moov.range)
        let root = Atom(type: moov.type, range: 0..<movie.count, headerSize: moov.headerSize)
        let tracks = try root.children(in: movie).filter { $0.type == "trak" }

        for track in tracks {
            guard let media = try track.child("mdia", in: movie),
                  let mediaInfo = try media.child("minf", in: movie),
                  let sampleTable = try mediaInfo.child("stbl", in: movie),
                  let descriptions = try sampleTable.child("stsd", in: movie),
                  let videoEntry = try descriptions.children(in: movie, skipping: 8).first(where: {
                      ["hvc1", "hev1", "dvh1", "dvhe"].contains($0.type)
                  }) else { continue }

            let existing = try videoEntry.children(in: movie, skipping: 78).map(\.type)
            let missing = metadata.filter { !existing.contains($0.type) }
            guard !missing.isEmpty else { return }

            let additions = missing.reduce(into: Data()) { data, atom in
                data.append(integerBytes(UInt32(atom.payload.count + 8)))
                data.append(Data(atom.type.utf8))
                data.append(atom.payload)
            }
            for atom in [root, track, media, mediaInfo, sampleTable, descriptions, videoEntry] {
                try atom.extend(by: additions.count, in: &movie)
            }
            movie.insert(contentsOf: additions, at: videoEntry.range.upperBound)

            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(moov.range.lowerBound))
            try handle.write(contentsOf: movie)
            return
        }
        throw invalidMOV
    }

    private static let invalidMOV = StreamCopyExportError.verificationFailed(
        "Could not preserve Dolby Vision in the QuickTime movie header."
    )

    private static func dolbyVisionAtom(for config: DolbyVisionConfiguration) throws -> (type: String, payload: Data) {
        let compression: UInt8
        switch config.metadataCompression {
        case nil, "none": compression = 0
        case "limited": compression = 1
        case "reserved": compression = 2
        case "extended": compression = 3
        default: throw invalidMOV
        }
        guard config.profile < 128, config.level < 64, config.compatibilityID < 16,
              config.rpuPresent <= 1, config.enhancementLayerPresent <= 1, config.baseLayerPresent <= 1 else {
            throw invalidMOV
        }

        let profileAndLevel = (UInt16(config.profile) << 9) | (UInt16(config.level) << 3)
        let layerFlags = (config.rpuPresent << 2) | (config.enhancementLayerPresent << 1) | config.baseLayerPresent
        var payload = Data([config.versionMajor, config.versionMinor])
        payload.append(integerBytes(profileAndLevel | UInt16(layerFlags)))
        payload.append((config.compatibilityID << 4) | (compression << 2))
        payload.append(Data(count: 19))
        let type = config.profile <= 7 ? "dvcC" : (config.profile <= 10 ? "dvvC" : "dvwC")
        return (type, payload)
    }

    private static func ambientAtom(for ambient: AmbientViewingEnvironment) throws -> (type: String, payload: Data) {
        func scaled(_ value: String, by scale: Double) -> Double? {
            Rational(parsing: value).map { ($0.doubleValue * scale).rounded() }
        }
        guard let lux = scaled(ambient.illuminance, by: 10_000).flatMap(UInt32.init(exactly:)),
              let x = scaled(ambient.lightX, by: 50_000).flatMap(UInt16.init(exactly:)),
              let y = scaled(ambient.lightY, by: 50_000).flatMap(UInt16.init(exactly:)) else {
            throw invalidMOV
        }
        return ("amve", integerBytes(lux) + integerBytes(x) + integerBytes(y))
    }

    private static func integerBytes<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private struct Atom {
        let type: String
        let range: Range<Int>
        let headerSize: Int

        static func read(in data: Data, range: Range<Int>) throws -> [Atom] {
            var offset = range.lowerBound
            var atoms: [Atom] = []
            while offset < range.upperBound {
                let remaining = range.upperBound - offset
                guard remaining >= 8 else { throw invalidMOV }
                let size = data.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
                let headerSize = size == 1 ? 16 : 8
                let length: UInt64
                switch size {
                case 0:
                    length = UInt64(remaining)
                case 1:
                    guard remaining >= headerSize else { throw invalidMOV }
                    length = data.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self)) }
                default:
                    length = UInt64(size)
                }
                guard length >= headerSize, length <= remaining else { throw invalidMOV }
                let type = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
                let end = offset + Int(length)
                atoms.append(Atom(type: type, range: offset..<end, headerSize: headerSize))
                offset = end
            }
            return atoms
        }

        func children(in data: Data, skipping: Int = 0) throws -> [Atom] {
            let start = range.lowerBound + headerSize + skipping
            guard start <= range.upperBound else { throw invalidMOV }
            return try Self.read(in: data, range: start..<range.upperBound)
        }

        func child(_ type: String, in data: Data) throws -> Atom? {
            try children(in: data).first { $0.type == type }
        }

        func extend(by count: Int, in data: inout Data) throws {
            let size = UInt64(range.count) + UInt64(count)
            if headerSize == 16 {
                let offset = range.lowerBound + 8
                data.replaceSubrange(offset..<(offset + 8), with: integerBytes(size))
            } else {
                guard let size32 = UInt32(exactly: size) else { throw invalidMOV }
                let offset = range.lowerBound
                data.replaceSubrange(offset..<(offset + 4), with: integerBytes(size32))
            }
        }
    }
}
