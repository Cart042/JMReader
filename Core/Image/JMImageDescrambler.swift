import Foundation
import ImageIO
import UIKit

public enum JMImageFormat: String, Sendable, Equatable {
    case jpeg
    case png
    case gif
    case webp
}

public enum JMImageOutputFormat: Sendable, Equatable {
    case jpeg(quality: CGFloat)
    case png

    public static let defaultJPEG = JMImageOutputFormat.jpeg(quality: 0.92)
}

public struct JMDescrambledImageResult: Sendable {
    public let image: UIImage
    public let sourceFormat: JMImageFormat
    public let wasDescrambled: Bool
    /// Non-nil when original bytes already match the output format without requiring descrambling.
    public let passthroughData: Data?

    public init(
        image: UIImage,
        sourceFormat: JMImageFormat,
        wasDescrambled: Bool,
        passthroughData: Data?
    ) {
        self.image = image
        self.sourceFormat = sourceFormat
        self.wasDescrambled = wasDescrambled
        self.passthroughData = passthroughData
    }
}

public enum JMImageError: Error, LocalizedError, Sendable, Equatable {
    case invalidImageMagic
    case decodingFailed
    case croppingFailed(segment: Int)
    case encodingFailed
    case invalidURL(String)
    case httpStatus(Int, domain: String)
    case allDomainsFailed(lastError: String)

    public var errorDescription: String? {
        switch self {
        case .invalidImageMagic:
            return "Response bytes do not match a valid image header."
        case .decodingFailed:
            return "Failed to decode image data into a valid CGImage."
        case let .croppingFailed(segment):
            return "Failed to crop horizontal image segment \(segment)."
        case .encodingFailed:
            return "Failed to encode descrambled image data."
        case let .invalidURL(urlString):
            return "Invalid image URL: \(urlString)"
        case let .httpStatus(code, domain):
            return "Image HTTP \(code) from \(domain)."
        case let .allDomainsFailed(lastError):
            return "All image CDN domains failed. Last error: \(lastError)"
        }
    }
}

public enum JMImageDescrambler {
    /// Checks the leading magic bytes against JPEG, PNG, GIF, and WebP signatures.
    public static func detectImageFormat(_ data: Data) -> JMImageFormat? {
        let bytes = Array(data.prefix(12))
        // JPEG: FF D8 FF
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return .jpeg
        }
        // PNG: 89 50 4E 47
        if bytes.count >= 4, bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 {
            return .png
        }
        // GIF: 47 49 46 38
        if bytes.count >= 4, bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x38 {
            return .gif
        }
        // WebP: RIFF....WEBP
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 {
            return .webp
        }
        return nil
    }

    public static func isValidImageMagic(_ data: Data) -> Bool {
        detectImageFormat(data) != nil
    }

    /// Computes the horizontal slice count for a JMComic image across the 4 protocol thresholds.
    public static func segmentationCount(
        aid: Int,
        scrambleId: Int = JMConstants.defaultScrambleId,
        filename: String
    ) -> Int {
        let baseString = filename
            .split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? filename
        let withoutFragment = baseString
            .split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? baseString
        let lastComponent = (withoutFragment as NSString).lastPathComponent
        let fileExtension = (lastComponent as NSString).pathExtension.lowercased()
        let pageName = (lastComponent as NSString).deletingPathExtension

        if fileExtension == "gif" || aid < scrambleId {
            return 0
        }
        if aid < JMConstants.scramble268850 {
            return 10
        }

        let digest = JMCrypto.md5Hex("\(aid)\(pageName)")
        guard let lastByte = digest.utf8.last else {
            return 0
        }
        let ord = Int(lastByte)

        if aid < JMConstants.scramble421926 {
            return (ord % 10) * 2 + 2
        }
        return (ord % 8) * 2 + 2
    }

    /// Decodes raw WebP/JPEG/PNG/GIF bytes after validating image magic bytes.
    public static func decodeCGImage(_ data: Data) throws -> CGImage {
        try decodeCGImageAndOrientation(data).cgImage
    }

    private static func decodeCGImageAndOrientation(
        _ data: Data
    ) throws -> (cgImage: CGImage, orientation: UIImage.Orientation) {
        guard isValidImageMagic(data) else {
            throw JMImageError.invalidImageMagic
        }

        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let cgImage = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary),
           cgImage.width > 0,
           cgImage.height > 0 {
            let orientation = extractUIImageOrientation(from: source)
            return (cgImage, orientation)
        }

        if let uiImage = UIImage(data: data),
           let cgImage = uiImage.cgImage,
           cgImage.width > 0,
           cgImage.height > 0 {
            return (cgImage, uiImage.imageOrientation)
        }

        throw JMImageError.decodingFailed
    }

    private static func extractUIImageOrientation(from source: CGImageSource) -> UIImage.Orientation {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return .up
        }

        let rawOrientation: UInt32?
        if let num = properties[kCGImagePropertyOrientation] as? NSNumber {
            rawOrientation = num.uint32Value
        } else if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
                  let num = tiff[kCGImagePropertyTIFFOrientation] as? NSNumber {
            rawOrientation = num.uint32Value
        } else {
            rawOrientation = nil
        }

        guard let rawOrientation,
              let cgOrientation = CGImagePropertyOrientation(rawValue: rawOrientation) else {
            return .up
        }
        return uiImageOrientation(from: cgOrientation)
    }

    private static func uiImageOrientation(from orientation: CGImagePropertyOrientation) -> UIImage.Orientation {
        switch orientation {
        case .up:
            return .up
        case .upMirrored:
            return .upMirrored
        case .down:
            return .down
        case .downMirrored:
            return .downMirrored
        case .leftMirrored:
            return .leftMirrored
        case .right:
            return .right
        case .rightMirrored:
            return .rightMirrored
        case .left:
            return .left
        }
    }

    public static func decodeImage(_ data: Data) throws -> UIImage {
        let (cgImage, orientation) = try decodeCGImageAndOrientation(data)
        return UIImage(cgImage: cgImage, scale: 1.0, orientation: orientation)
    }

    /// Decodes a bounded-pixel thumbnail off the main thread without allocating full-resolution bitmaps.
    public static func decodeThumbnailImage(_ data: Data, maxPixelSize: Int) throws -> UIImage {
        guard isValidImageMagic(data) else {
            throw JMImageError.invalidImageMagic
        }

        let targetPixelSize = max(64, maxPixelSize)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: targetPixelSize
        ]
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
           thumbnail.width > 0,
           thumbnail.height > 0 {
            return UIImage(cgImage: thumbnail, scale: 1.0, orientation: .up)
        }

        return try decodeImage(data)
    }

    /// Crops `cgImage` into `segments` horizontal strips (bottom slice absorbing `H % segments`)
    /// and redraws them in reverse order top-to-bottom using UIKit's upper-left origin at `scale = 1.0`.
    public static func descrambleCGImage(_ cgImage: CGImage, segments: Int) throws -> UIImage {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else {
            throw JMImageError.decodingFailed
        }

        if segments <= 1 || height < segments {
            return UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
        }

        let segH = height / segments
        let rem = height % segments
        guard segH > 0 else {
            return UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
        }

        var slices: [(image: CGImage, dstRect: CGRect)] = []
        slices.reserveCapacity(segments)

        var dstY = 0
        for index in stride(from: segments - 1, through: 0, by: -1) {
            let sliceHeight = (index == segments - 1) ? (segH + rem) : segH
            let srcY = index * segH
            let srcRect = CGRect(x: 0, y: srcY, width: width, height: sliceHeight)

            guard let cropped = cgImage.cropping(to: srcRect) else {
                throw JMImageError.croppingFailed(segment: index)
            }

            let dstRect = CGRect(x: 0, y: dstY, width: width, height: sliceHeight)
            slices.append((cropped, dstRect))
            dstY += sliceHeight
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.preferredRange = .standard
        let alphaInfo = cgImage.alphaInfo
        let hasAlpha = !(alphaInfo == .none || alphaInfo == .noneSkipLast || alphaInfo == .noneSkipFirst)
        format.opaque = !hasAlpha

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        return renderer.image { _ in
            for slice in slices {
                UIImage(cgImage: slice.image, scale: 1.0, orientation: .up).draw(in: slice.dstRect)
            }
        }
    }

    public static func encodeImage(_ image: UIImage, format: JMImageOutputFormat = .defaultJPEG) throws -> Data {
        switch format {
        case let .jpeg(quality):
            let clamped = min(max(quality, 0.0), 1.0)
            guard let data = image.jpegData(compressionQuality: clamped) else {
                throw JMImageError.encodingFailed
            }
            return data
        case .png:
            guard let data = image.pngData() else {
                throw JMImageError.encodingFailed
            }
            return data
        }
    }

    public static func descrambleImage(
        data: Data,
        aid: Int,
        scrambleId: Int = JMConstants.defaultScrambleId,
        filename: String
    ) throws -> UIImage {
        guard let sourceFormat = detectImageFormat(data) else {
            throw JMImageError.invalidImageMagic
        }
        let (cgImage, orientation) = try decodeCGImageAndOrientation(data)
        let segments = (sourceFormat == .gif)
            ? 0
            : segmentationCount(aid: aid, scrambleId: scrambleId, filename: filename)
        if segments <= 1 || cgImage.height < segments {
            return UIImage(cgImage: cgImage, scale: 1.0, orientation: orientation)
        }
        return try descrambleCGImage(cgImage, segments: segments)
    }

    /// Decodes and descrambles image bytes into a display-ready `UIImage` without synchronous
    /// JPEG/PNG re-encoding, so callers can render immediately and persist on a background task.
    public static func descrambleImageForDisplay(
        data: Data,
        aid: Int,
        scrambleId: Int = JMConstants.defaultScrambleId,
        filename: String,
        outputFormat: JMImageOutputFormat = .defaultJPEG
    ) throws -> JMDescrambledImageResult {
        guard let sourceFormat = detectImageFormat(data) else {
            throw JMImageError.invalidImageMagic
        }
        let (cgImage, orientation) = try decodeCGImageAndOrientation(data)
        let segments = (sourceFormat == .gif)
            ? 0
            : segmentationCount(aid: aid, scrambleId: scrambleId, filename: filename)

        if segments <= 1 || cgImage.height < segments {
            let image = UIImage(cgImage: cgImage, scale: 1.0, orientation: orientation)
            let passthrough: Data?
            switch (sourceFormat, outputFormat) {
            case (.gif, _), (.jpeg, .jpeg), (.png, .png):
                passthrough = data
            default:
                passthrough = nil
            }
            return JMDescrambledImageResult(
                image: image,
                sourceFormat: sourceFormat,
                wasDescrambled: false,
                passthroughData: passthrough
            )
        }

        let restored = try descrambleCGImage(cgImage, segments: segments)
        return JMDescrambledImageResult(
            image: restored,
            sourceFormat: sourceFormat,
            wasDescrambled: true,
            passthroughData: nil
        )
    }

    public static func descrambleWithImage(
        data: Data,
        aid: Int,
        scrambleId: Int = JMConstants.defaultScrambleId,
        filename: String,
        outputFormat: JMImageOutputFormat = .defaultJPEG
    ) throws -> (image: UIImage, data: Data) {
        guard let sourceFormat = detectImageFormat(data) else {
            throw JMImageError.invalidImageMagic
        }
        let (cgImage, orientation) = try decodeCGImageAndOrientation(data)
        let segments = (sourceFormat == .gif)
            ? 0
            : segmentationCount(aid: aid, scrambleId: scrambleId, filename: filename)

        if segments <= 1 || cgImage.height < segments {
            let image = UIImage(cgImage: cgImage, scale: 1.0, orientation: orientation)
            switch (sourceFormat, outputFormat) {
            case (.gif, _), (.jpeg, .jpeg), (.png, .png):
                return (image, data)
            default:
                let encoded = try encodeImage(image, format: outputFormat)
                return (image, encoded)
            }
        }

        let restored = try descrambleCGImage(cgImage, segments: segments)
        let encoded = try encodeImage(restored, format: outputFormat)
        return (restored, encoded)
    }

    public static func descramble(
        data: Data,
        aid: Int,
        scrambleId: Int = JMConstants.defaultScrambleId,
        filename: String,
        outputFormat: JMImageOutputFormat = .defaultJPEG
    ) throws -> Data {
        try descrambleWithImage(
            data: data,
            aid: aid,
            scrambleId: scrambleId,
            filename: filename,
            outputFormat: outputFormat
        ).data
    }
}
