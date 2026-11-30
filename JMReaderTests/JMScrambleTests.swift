import XCTest
import UIKit
@testable import JMReader

final class JMScrambleTests: XCTestCase {
    // 8x12 lossless WebP: top 6 rows solid red (255,0,0), bottom 6 rows solid blue (0,0,255).
    private let twoBandWebPBase64 = "UklGRigAAABXRUJQVlA4TBsAAAAvB8ACAA8Q87//8x8OFKRtwNS/6V0REf0PHQcA"

    // MARK: - Four-Stage Segmentation Thresholds

    func testSegmentationCountFourAidIntervalsAndBoundaries() {
        // Interval 1: aid < scrambleId -> 0 (no descrambling)
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(aid: 1, scrambleId: 220980, filename: "00001.webp"),
            0
        )
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(aid: 220979, scrambleId: 220980, filename: "00001.webp"),
            0
        )
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(aid: 300000, scrambleId: 350000, filename: "00001.webp"),
            0
        )

        // Interval 2: scrambleId <= aid < 268850 -> fixed 10
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(aid: 220980, scrambleId: 220980, filename: "00001.webp"),
            10
        )
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(aid: 250000, scrambleId: 220980, filename: "00012.jpg"),
            10
        )
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(aid: 268849, scrambleId: 220980, filename: "00099.webp"),
            10
        )

        // Interval 3: 268850 <= aid < 421926 -> (ord % 10) * 2 + 2 (range 2...20)
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(aid: 268850, scrambleId: 220980, filename: "00001.webp"),
            6
        )
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(aid: 350000, scrambleId: 220980, filename: "00001.webp"),
            2
        )
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(aid: 421925, scrambleId: 220980, filename: "00001.webp"),
            18
        )
        for page in 1...50 {
            let count = JMImageDescrambler.segmentationCount(
                aid: 350000,
                scrambleId: 220980,
                filename: String(format: "%05d.webp", page)
            )
            XCTAssertTrue((2...20).contains(count) && count % 2 == 0, "Unexpected interval-3 count \(count)")
        }

        // Interval 4: aid >= 421926 -> (ord % 8) * 2 + 2 (range 2...16)
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(aid: 421926, scrambleId: 220980, filename: "00001.webp"),
            14
        )
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(aid: 500000, scrambleId: 220980, filename: "00001.webp"),
            12
        )
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(aid: 500000, scrambleId: 220980, filename: "00002.webp"),
            12
        )
        for page in 1...50 {
            let count = JMImageDescrambler.segmentationCount(
                aid: 500000,
                scrambleId: 220980,
                filename: String(format: "%05d.webp", page)
            )
            XCTAssertTrue((2...16).contains(count) && count % 2 == 0, "Unexpected interval-4 count \(count)")
        }
    }

    func testSegmentationCountGIFAndQueryURLVariants() {
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(aid: 500000, scrambleId: 220980, filename: "00001.gif"),
            0
        )
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(aid: 500000, scrambleId: 220980, filename: "00001.GIF"),
            0
        )
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(
                aid: 500000,
                scrambleId: 220980,
                filename: "/media/photos/500000/00001.GIF?v=1"
            ),
            0
        )
        XCTAssertEqual(
            JMImageDescrambler.segmentationCount(
                aid: 500000,
                scrambleId: 220980,
                filename: "/media/photos/500000/00001.webp?ts=99#top"
            ),
            12
        )
    }

    // MARK: - Pixel-Exact Descrambling, Remainder Height & Formats

    func testDescrambleRestoresExactRowOrderWithNonZeroHeightRemainder() throws {
        let width = 24
        let height = 53
        let aid = 421926
        let filename = "00001.webp"
        let segments = JMImageDescrambler.segmentationCount(aid: aid, filename: filename)
        XCTAssertEqual(segments, 14)
        XCTAssertEqual(height % segments, 11)

        let originalRows: [(r: UInt8, g: UInt8, b: UInt8)] = (0..<height).map { y in
            (
                r: UInt8((y * 4) % 256),
                g: UInt8(200 - y * 3),
                b: UInt8(50 + y * 2)
            )
        }
        let originalImage = makeRowStripedImage(width: width, rows: originalRows)
        let scrambledImage = try forwardScrambleImage(originalImage, segments: segments)
        let scrambledPNG = try XCTUnwrap(scrambledImage.pngData())

        // PNG output should match every row's RGB exactly (proves reverse order + no vertical flip + rem slice).
        let restoredPNGData = try JMImageDescrambler.descramble(
            data: scrambledPNG,
            aid: aid,
            scrambleId: JMConstants.defaultScrambleId,
            filename: filename,
            outputFormat: .png
        )
        XCTAssertEqual(JMImageDescrambler.detectImageFormat(restoredPNGData), .png)

        let restoredPNGImage = try JMImageDescrambler.decodeImage(restoredPNGData)
        let restoredCG = try XCTUnwrap(restoredPNGImage.cgImage)
        XCTAssertEqual(restoredCG.width, width)
        XCTAssertEqual(restoredCG.height, height)
        XCTAssertEqual(restoredPNGImage.scale, 1.0)

        let decodedPixels = try readRGBA8Pixels(from: restoredCG)
        for y in 0..<height {
            let offset = (y * width + (width / 2)) * 4
            XCTAssertEqual(decodedPixels[offset], originalRows[y].r, "Red mismatch at row \(y)")
            XCTAssertEqual(decodedPixels[offset + 1], originalRows[y].g, "Green mismatch at row \(y)")
            XCTAssertEqual(decodedPixels[offset + 2], originalRows[y].b, "Blue mismatch at row \(y)")
        }

        // Default JPEG output (quality 0.92) preserves pixel dimensions and restores band colors.
        let restoredJPEGData = try JMImageDescrambler.descramble(
            data: scrambledPNG,
            aid: aid,
            scrambleId: JMConstants.defaultScrambleId,
            filename: filename
        )
        XCTAssertEqual(JMImageDescrambler.detectImageFormat(restoredJPEGData), .jpeg)

        let restoredJPEG = try JMImageDescrambler.decodeImage(restoredJPEGData)
        let jpegCG = try XCTUnwrap(restoredJPEG.cgImage)
        XCTAssertEqual(jpegCG.width, width)
        XCTAssertEqual(jpegCG.height, height)

        let jpegPixels = try readRGBA8Pixels(from: jpegCG)
        for y in [0, 20, 40, height - 1] {
            let offset = (y * width + (width / 2)) * 4
            XCTAssertLessThan(abs(Int(jpegPixels[offset]) - Int(originalRows[y].r)), 15, "JPEG R mismatch at row \(y)")
            XCTAssertLessThan(abs(Int(jpegPixels[offset + 1]) - Int(originalRows[y].g)), 15, "JPEG G mismatch at row \(y)")
            XCTAssertLessThan(abs(Int(jpegPixels[offset + 2]) - Int(originalRows[y].b)), 15, "JPEG B mismatch at row \(y)")
        }
    }

    func testDescrambleRealWebPImageSwapsHalves() throws {
        let webpData = try XCTUnwrap(Data(base64Encoded: twoBandWebPBase64))
        XCTAssertEqual(JMImageDescrambler.detectImageFormat(webpData), .webp)

        let segments = JMImageDescrambler.segmentationCount(aid: 350000, filename: "00001.webp")
        XCTAssertEqual(segments, 2)

        let restoredData = try JMImageDescrambler.descramble(
            data: webpData,
            aid: 350000,
            scrambleId: JMConstants.defaultScrambleId,
            filename: "00001.webp",
            outputFormat: .png
        )
        let restoredCG = try JMImageDescrambler.decodeCGImage(restoredData)
        XCTAssertEqual(restoredCG.width, 8)
        XCTAssertEqual(restoredCG.height, 12)

        let pixels = try readRGBA8Pixels(from: restoredCG)
        // After reversing the 2 horizontal halves, top rows become blue (0,0,255) and bottom rows become red (255,0,0).
        let topOffset = (2 * 8 + 4) * 4
        XCTAssertLessThan(pixels[topOffset], 10)
        XCTAssertLessThan(pixels[topOffset + 1], 10)
        XCTAssertGreaterThan(pixels[topOffset + 2], 245)

        let bottomOffset = (9 * 8 + 4) * 4
        XCTAssertGreaterThan(pixels[bottomOffset], 245)
        XCTAssertLessThan(pixels[bottomOffset + 1], 10)
        XCTAssertLessThan(pixels[bottomOffset + 2], 10)
    }

    func testDescrambleBelowScrambleThresholdReturnsUnmodifiedDimensionsAndGIFBytes() throws {
        let webpData = try XCTUnwrap(Data(base64Encoded: twoBandWebPBase64))
        let result = try JMImageDescrambler.descrambleWithImage(
            data: webpData,
            aid: 100000,
            scrambleId: JMConstants.defaultScrambleId,
            filename: "00001.webp",
            outputFormat: .png
        )
        let cg = try XCTUnwrap(result.image.cgImage)
        XCTAssertEqual(cg.width, 8)
        XCTAssertEqual(cg.height, 12)

        let pixels = try readRGBA8Pixels(from: cg)
        // Below scramble threshold: top remains red, bottom remains blue.
        let topOffset = (2 * 8 + 4) * 4
        XCTAssertGreaterThan(pixels[topOffset], 245)
        XCTAssertLessThan(pixels[topOffset + 2], 10)

        let bottomOffset = (9 * 8 + 4) * 4
        XCTAssertLessThan(pixels[bottomOffset], 10)
        XCTAssertGreaterThan(pixels[bottomOffset + 2], 245)

        // GIF input skips descrambling and preserves original GIF data.
        let gifData = try makeTinyGIFData()
        let gifResult = try JMImageDescrambler.descrambleWithImage(
            data: gifData,
            aid: 500000,
            scrambleId: JMConstants.defaultScrambleId,
            filename: "00001.gif"
        )
        XCTAssertEqual(gifResult.data, gifData)
    }

    func testMagicByteValidationRejectsHTMLJSONEmptyAndTruncatedBuffers() {
        let html = Data("<!DOCTYPE html><html><body>Cloudflare 520</body></html>".utf8)
        let json = Data(#"{"code":403}"#.utf8)
        let empty = Data()
        let truncatedPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00])

        XCTAssertNil(JMImageDescrambler.detectImageFormat(html))
        XCTAssertFalse(JMImageDescrambler.isValidImageMagic(html))
        XCTAssertFalse(JMImageDescrambler.isValidImageMagic(json))
        XCTAssertFalse(JMImageDescrambler.isValidImageMagic(empty))
        XCTAssertTrue(JMImageDescrambler.isValidImageMagic(truncatedPNG))

        for badData in [html, json, empty] {
            XCTAssertThrowsError(
                try JMImageDescrambler.descramble(data: badData, aid: 500000, filename: "00001.webp")
            ) { error in
                XCTAssertEqual(error as? JMImageError, .invalidImageMagic)
            }
        }

        XCTAssertThrowsError(
            try JMImageDescrambler.descramble(data: truncatedPNG, aid: 500000, filename: "00001.png")
        ) { error in
            XCTAssertEqual(error as? JMImageError, .decodingFailed)
        }
    }

    func testEXIFOrientationPreservedForDecodeAndUnscrambledPassthrough() throws {
        let baseImage = makeRowStripedImage(
            width: 8,
            rows: Array(repeating: (r: 200, g: 40, b: 20), count: 4)
        )
        let cgImage = try XCTUnwrap(baseImage.cgImage)

        let outData = NSMutableData()
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithData(outData, "public.jpeg" as CFString, 1, nil)
        )
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue
        ]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let orientedJPEG = outData as Data

        let decoded = try JMImageDescrambler.decodeImage(orientedJPEG)
        XCTAssertEqual(decoded.imageOrientation, .right)

        let unscrambledImage = try JMImageDescrambler.descrambleImage(
            data: orientedJPEG,
            aid: 100000,
            scrambleId: JMConstants.defaultScrambleId,
            filename: "00001.jpg"
        )
        XCTAssertEqual(unscrambledImage.imageOrientation, .right)

        let displayResult = try JMImageDescrambler.descrambleImageForDisplay(
            data: orientedJPEG,
            aid: 100000,
            scrambleId: JMConstants.defaultScrambleId,
            filename: "00001.jpg",
            outputFormat: .defaultJPEG
        )
        XCTAssertEqual(displayResult.image.imageOrientation, .right)
        XCTAssertEqual(displayResult.passthroughData, orientedJPEG)

        let withImageResult = try JMImageDescrambler.descrambleWithImage(
            data: orientedJPEG,
            aid: 100000,
            scrambleId: JMConstants.defaultScrambleId,
            filename: "00001.jpg",
            outputFormat: .defaultJPEG
        )
        XCTAssertEqual(withImageResult.image.imageOrientation, .right)
    }

    // MARK: - Helpers

    /// Mimics JMComic server-side forward scrambling on an unscrambled source image:
    /// places the top `segH + rem` rows at the bottom segment (`segments - 1`) of the scrambled image,
    /// and the remaining `segH` slices above it in reverse order.
    private func forwardScrambleImage(_ image: UIImage, segments: Int) throws -> UIImage {
        let cgImage = try XCTUnwrap(image.cgImage)
        let width = cgImage.width
        let height = cgImage.height
        let segH = height / segments
        let rem = height % segments

        var slices: [(CGImage, CGRect)] = []
        var dstY = 0
        for index in 0..<segments {
            let sliceHeight = (index == segments - 1) ? (segH + rem) : segH
            let srcY = height - (dstY + sliceHeight)
            let srcRect = CGRect(x: 0, y: srcY, width: width, height: sliceHeight)
            let cropped = try XCTUnwrap(cgImage.cropping(to: srcRect))
            let dstRect = CGRect(x: 0, y: dstY, width: width, height: sliceHeight)
            slices.append((cropped, dstRect))
            dstY += sliceHeight
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        return renderer.image { _ in
            for (slice, dstRect) in slices {
                UIImage(cgImage: slice, scale: 1.0, orientation: .up).draw(in: dstRect)
            }
        }
    }

    private func makeRowStripedImage(width: Int, rows: [(r: UInt8, g: UInt8, b: UInt8)]) -> UIImage {
        let height = rows.count
        var buffer = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let color = rows[y]
            for x in 0..<width {
                let idx = (y * width + x) * 4
                buffer[idx] = color.r
                buffer[idx + 1] = color.g
                buffer[idx + 2] = color.b
                buffer[idx + 3] = 255
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let data = Data(buffer)
        let provider = CGDataProvider(data: data as CFData)!
        let cgImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
        return UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
    }

    private func readRGBA8Pixels(from cgImage: CGImage) throws -> [UInt8] {
        let width = cgImage.width
        let height = cgImage.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let context = try XCTUnwrap(
            CGContext(
                data: &pixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        )
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixels
    }

    private func makeTinyGIFData() throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2), format: format).image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        let cgImage = try XCTUnwrap(image.cgImage)
        let outData = NSMutableData()
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithData(outData, "com.compuserve.gif" as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return outData as Data
    }
}
