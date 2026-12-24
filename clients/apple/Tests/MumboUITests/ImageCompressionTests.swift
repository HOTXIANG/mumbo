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
}
