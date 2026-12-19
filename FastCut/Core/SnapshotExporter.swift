import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum SnapshotFormat: String, CaseIterable, Identifiable, Sendable {
    case png
    case jpeg
    case heic

    public var id: String { rawValue }
    public var fileExtension: String { rawValue == "jpeg" ? "jpg" : rawValue }

    public var displayName: String {
        switch self {
        case .png: return "PNG (Lossless)"
        case .jpeg: return "JPEG"
        case .heic: return "HEIC"
        }
    }

    public var utType: UTType {
        switch self {
        case .png: return .png
        case .jpeg: return .jpeg
        case .heic: return .heic
        }
    }
}

public enum SnapshotExportError: Error, LocalizedError, Sendable {
    case frameUnavailable
    case encodingFailed

    public var errorDescription: String? {
        switch self {
        case .frameUnavailable:
            return "Could not extract video frame at the current playhead."
        case .encodingFailed:
            return "Failed to encode frame snapshot."
        }
    }
}

public final class SnapshotExporter: Sendable {
    private let runner: ProcessRunner
    private let ffmpegURL: URL?

    public init(runner: ProcessRunner = ProcessRunner(), ffmpegURL: URL? = nil) {
        self.runner = runner
        self.ffmpegURL = ffmpegURL
    }

    public func exportSnapshot(
        from sourceURL: URL,
        at time: CMTime,
        to destinationURL: URL,
        format: SnapshotFormat,
        isAVPlayerPlayable: Bool,
        rotationDeltaDegrees: Int = 0
    ) async throws {
        let clampedTime = time.isValidNumeric && time > .zero ? time : .zero
        var cgImage: CGImage?

        if isAVPlayerPlayable {
            let asset = AVURLAsset(url: sourceURL)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            if let (image, _) = try? await generator.image(at: clampedTime) {
                cgImage = image
            }
        }

        if cgImage == nil {
            guard let ffmpeg = ffmpegURL ?? ToolLocator.locate("ffmpeg") else {
                throw StreamCopyExportError.ffmpegNotFound
            }
            let args = [
                "-nostdin", "-hide_banner", "-v", "error",
                "-ss", TimeFormatting.formatFFmpegSeconds(clampedTime),
                "-i", sourceURL.path,
                "-frames:v", "1",
                "-f", "image2pipe",
                "-vcodec", "png",
                "pipe:1"
            ]
            let output = try await runner.run(
                executableURL: ffmpeg, arguments: args, maxStdoutBytes: 256 * 1024 * 1024, timeout: 60
            )
            if !output.stdout.isEmpty,
               let src = CGImageSourceCreateWithData(output.stdout as CFData, nil) {
                cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil)
            }
        }

        guard var image = cgImage else {
            throw SnapshotExportError.frameUnavailable
        }

        if rotationDeltaDegrees != 0, let rotated = Self.rotateCGImage(image, byFFmpegDelta: rotationDeltaDegrees) {
            image = rotated
        }

        guard let destination = CGImageDestinationCreateWithURL(
            destinationURL as CFURL,
            format.utType.identifier as CFString,
            1,
            nil
        ) else {
            throw SnapshotExportError.encodingFailed
        }

        let props: CFDictionary? = format == .png
            ? nil
            : [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary
        CGImageDestinationAddImage(destination, image, props)
        guard CGImageDestinationFinalize(destination) else {
            throw SnapshotExportError.encodingFailed
        }
    }

    private static func rotateCGImage(_ image: CGImage, byFFmpegDelta delta: Int) -> CGImage? {
        let normalized = EditSession.normalizeRotation(delta)
        guard normalized != 0 else { return image }

        let width = image.width
        let height = image.height
        let swapAxes = abs(normalized) == 90
        let outWidth = swapAxes ? height : width
        let outHeight = swapAxes ? width : height

        guard let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: outWidth,
                height: outHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        ctx.translateBy(x: CGFloat(outWidth) / 2.0, y: CGFloat(outHeight) / 2.0)
        // FFmpeg display_rotation +90 is 90° CCW, matching CGContext positive radians (+pi/2).
        ctx.rotate(by: CGFloat(normalized) * .pi / 180.0)
        ctx.draw(
            image,
            in: CGRect(
                x: -CGFloat(width) / 2.0,
                y: -CGFloat(height) / 2.0,
                width: CGFloat(width),
                height: CGFloat(height)
            )
        )
        return ctx.makeImage()
    }
}
