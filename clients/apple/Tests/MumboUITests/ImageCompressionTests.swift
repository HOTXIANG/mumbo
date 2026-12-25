import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import MumboUI

final class ImageCompressionTests: XCTestCase {
    private func makeSyntheticPNG(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "ImageCompressionTests", code: 1)
        }
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let cgImage = ctx.makeImage() else {
            throw NSError(domain: "ImageCompressionTests", code: 2)
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "ImageCompressionTests", code: 3)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "ImageCompressionTests", code: 4)
        }
        return data as Data
    }

    func testCompressesAndDownscalesOversizedImageOffMainThread() async throws {
        let raw = try makeSyntheticPNG(width: 2400, height: 1200)
        let compressed = try await MumboImageCompressor.compressOffMainThread(
            data: raw,
            filename: "wide screenshot.png",
            maxDimension: 1024
        )
        XCTAssertEqual(compressed.mimeType, "image/jpeg")
        XCTAssertEqual(compressed.filename, "wide screenshot.jpg")
        XCTAssertLessThanOrEqual(max(compressed.width, compressed.height), 1024)
        XCTAssertFalse(compressed.data.isEmpty)
        XCTAssertNotNil(MumboImageCompressor.decodePlatformImage(from: compressed.data))
    }

    func testRejectsCorruptImageData() async {
        do {
            _ = try await MumboImageCompressor.compressOffMainThread(data: Data("not-an-image".utf8))
            XCTFail("Expected invalidImageData error")
        } catch let error as MumboImageCompressionError {
            XCTAssertEqual(error, .invalidImageData)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private func makeSyntheticJPEGWithOrientation(width: Int, height: Int, orientation: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "ImageCompressionTests", code: 10)
        }
        ctx.setFillColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let cgImage = ctx.makeImage() else {
            throw NSError(domain: "ImageCompressionTests", code: 11)
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw NSError(domain: "ImageCompressionTests", code: 12)
        }
        let props: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation
        ]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "ImageCompressionTests", code: 13)
        }
        return data as Data
    }

    private func makeNoisyPNG(width: Int, height: Int) throws -> Data {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            pixels[i] = UInt8((state >> 56) & 0xFF)
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            pixels[i + 1] = UInt8((state >> 56) & 0xFF)
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            pixels[i + 2] = UInt8((state >> 56) & 0xFF)
            pixels[i + 3] = 255
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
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
              ) else {
            throw NSError(domain: "ImageCompressionTests", code: 20)
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            out as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw NSError(domain: "ImageCompressionTests", code: 21)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "ImageCompressionTests", code: 22)
        }
        return out as Data
    }

    private func makeAnimatedGIF(frameCount: Int, width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            out as CFMutableData,
            UTType.gif.identifier as CFString,
            frameCount,
            nil
        ) else {
            throw NSError(domain: "ImageCompressionTests", code: 30)
        }
        let fileProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0
            ]
        ]
        CGImageDestinationSetProperties(dest, fileProps as CFDictionary)

        for idx in 0..<frameCount {
            guard let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                throw NSError(domain: "ImageCompressionTests", code: 31)
            }
            ctx.setFillColor(
                red: CGFloat(idx % 2),
                green: CGFloat((idx + 1) % 2),
                blue: 0.4,
                alpha: 1.0
            )
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            guard let frame = ctx.makeImage() else {
                throw NSError(domain: "ImageCompressionTests", code: 32)
            }
            let frameProps: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: 0.1
                ]
            ]
            CGImageDestinationAddImage(dest, frame, frameProps as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "ImageCompressionTests", code: 33)
        }
        return out as Data
    }

    func testNormalizesEXIFOrientationSixSwappingDimensions() throws {
        // Orientation 6 = rotated 90° CW; stored 400x200 should decode as 200x400.
        let raw = try makeSyntheticJPEGWithOrientation(width: 400, height: 200, orientation: 6)
        let compressed = try MumboImageCompressor.compressSync(
            data: raw,
            filename: "rotated.jpg",
            maxDimension: 1024
        )
        XCTAssertEqual(compressed.width, 200)
        XCTAssertEqual(compressed.height, 400)
        XCTAssertEqual(compressed.mimeType, "image/jpeg")
    }

    func testPreservesAnimatedGIFWithinSizeLimit() throws {
        let gif = try makeAnimatedGIF(frameCount: 3, width: 64, height: 64)
        let compressed = try MumboImageCompressor.compressSync(
            data: gif,
            filename: "party parrot.gif",
            maxBytes: gif.count + 1024
        )
        XCTAssertEqual(compressed.mimeType, "image/gif")
        XCTAssertEqual(compressed.filename, "party parrot.gif")
        XCTAssertEqual(compressed.data, gif)
        XCTAssertEqual(compressed.width, 64)
        XCTAssertEqual(compressed.height, 64)
    }

    func testRejectsOversizedAnimatedGIFWithExceedsSizeLimit() throws {
        let gif = try makeAnimatedGIF(frameCount: 3, width: 64, height: 64)
        let tightLimit = max(1, gif.count - 1)
        XCTAssertThrowsError(
            try MumboImageCompressor.compressSync(
                data: gif,
                filename: "huge.gif",
                maxBytes: tightLimit
            )
        ) { error in
            guard case let MumboImageCompressionError.exceedsSizeLimit(maxBytes, actualBytes) = error else {
                return XCTFail("Expected exceedsSizeLimit, got \(error)")
            }
            XCTAssertEqual(maxBytes, tightLimit)
            XCTAssertEqual(actualBytes, gif.count)
            XCTAssertTrue(error.localizedDescription.contains("too large"))
        }
    }

    func testJPEGQualityStepDownMeetsIntermediateBudgetAndRejectsImpossibleLimit() throws {
        let noisy = try makeNoisyPNG(width: 512, height: 512)
        let highQuality = try MumboImageCompressor.compressSync(
            data: noisy,
            filename: "noise.png",
            maxDimension: 512,
            maxBytes: 10 * 1024 * 1024,
            quality: 0.95
        )
        let minQuality = try MumboImageCompressor.compressSync(
            data: noisy,
            filename: "noise.png",
            maxDimension: 512,
            maxBytes: 10 * 1024 * 1024,
            quality: 0.35
        )
        XCTAssertLessThan(minQuality.data.count, highQuality.data.count)

        let targetBudget = (highQuality.data.count + minQuality.data.count) / 2
        let stepped = try MumboImageCompressor.compressSync(
            data: noisy,
            filename: "noise.png",
            maxDimension: 512,
            maxBytes: targetBudget,
            quality: 0.95
        )
        XCTAssertLessThanOrEqual(stepped.data.count, targetBudget)
        XCTAssertEqual(stepped.mimeType, "image/jpeg")

        let impossibleBudget = max(1, minQuality.data.count - 100)
        XCTAssertThrowsError(
            try MumboImageCompressor.compressSync(
                data: noisy,
                filename: "noise.png",
                maxDimension: 512,
                maxBytes: impossibleBudget,
                quality: 0.95
            )
        ) { error in
            guard case let MumboImageCompressionError.exceedsSizeLimit(maxBytes, actualBytes) = error else {
                return XCTFail("Expected exceedsSizeLimit, got \(error)")
            }
            XCTAssertEqual(maxBytes, impossibleBudget)
            XCTAssertGreaterThan(actualBytes, impossibleBudget)
        }
    }

    func testSanitizesFilenamesAgainstSlashesQuotesTraversalAndEmptyStems() {
        XCTAssertEqual(
            MumboImageCompressor.normalizedFilename("dir/sub/my\"pic.png", ext: "jpg"),
            "my_pic.jpg"
        )
        XCTAssertEqual(
            MumboImageCompressor.normalizedFilename("../../secret/photo..v1.heic", ext: "jpg"),
            "photo_v1.jpg"
        )
        XCTAssertEqual(
            MumboImageCompressor.normalizedFilename("..\\..\\win:file.png", ext: "jpg"),
            "win_file.jpg"
        )
        XCTAssertEqual(
            MumboImageCompressor.normalizedFilename("   ..   ", ext: "jpg"),
            "image.jpg"
        )
        XCTAssertEqual(
            MumboImageCompressor.normalizedFilename("", ext: "png"),
            "image.png"
        )
        XCTAssertEqual(
            MumboImageCompressor.sanitizedSaveFilename(preferredName: "mumbo-a/b..c\"d", mimeType: "image/gif"),
            "b_c_d.gif"
        )
        XCTAssertEqual(
            MumboImageCompressor.sanitizedSaveFilename(preferredName: "mumbo-att_42", mimeType: "image/png"),
            "mumbo-att_42.png"
        )
    }
}
