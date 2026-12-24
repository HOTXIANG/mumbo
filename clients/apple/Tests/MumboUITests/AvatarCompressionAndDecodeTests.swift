import CoreGraphics
import Foundation
import ImageIO
import MumboCore
import UniformTypeIdentifiers
import XCTest
@testable import MumboUI

final class AvatarCompressionAndDecodeTests: XCTestCase {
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
            throw NSError(domain: "AvatarCompressionAndDecodeTests", code: 1)
        }
        ctx.setFillColor(red: 0.15, green: 0.55, blue: 0.85, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let cgImage = ctx.makeImage() else {
            throw NSError(domain: "AvatarCompressionAndDecodeTests", code: 2)
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "AvatarCompressionAndDecodeTests", code: 3)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "AvatarCompressionAndDecodeTests", code: 4)
        }
        return data as Data
    }

    func testOversizedAvatarIsCroppedResizedAndCompressedOffMainThread() async throws {
        let raw = try makeSyntheticPNG(width: 2400, height: 1200)
        let compressed = try await MumboAvatarCompressor.compressOffMainThread(
            data: raw,
            filename: "portrait.png",
            cropToSquare: true,
            maxDimension: 512,
            maxBytes: MumboProfileLimits.defaultMaxAvatarBytes
        )
        XCTAssertEqual(compressed.mimeType, "image/jpeg")
        XCTAssertEqual(compressed.filename, "portrait.jpg")
        XCTAssertEqual(compressed.width, compressed.height)
        XCTAssertLessThanOrEqual(compressed.width, 512)
        XCTAssertLessThanOrEqual(compressed.data.count, MumboProfileLimits.defaultMaxAvatarBytes)
        XCTAssertFalse(compressed.data.isEmpty)
    }

    func testAvatarDecodeBatcherDecodesConcurrentlyAndCachesResults() async throws {
        let batcher = MumboAvatarDecodeBatcher(maxCachedEntries: 16, maxConcurrentDecodes: 2)
        let img1 = try makeSyntheticPNG(width: 256, height: 256)
        let img2 = try makeSyntheticPNG(width: 320, height: 320)

        let decoded = await batcher.decodeBatch(
            items: [
                ("u1|etag1", img1),
                ("u2|etag2", img2),
                ("bad|etag0", Data("not-an-image".utf8))
            ],
            maxPixelSize: 128
        )
        XCTAssertEqual(decoded.count, 2)
        XCTAssertNotNil(decoded["u1|etag1"])
        XCTAssertNotNil(decoded["u2|etag2"])
        XCTAssertNil(decoded["bad|etag0"])

        let cacheCount = await batcher.cachedEntryCount()
        XCTAssertEqual(cacheCount, 2)

        // Repeat lookup hits decoded cache without failing even with empty bytes.
        let cached = await batcher.decode(data: Data(), cacheKey: "u1|etag1", maxPixelSize: 128)
        XCTAssertNotNil(cached)
    }

    func testAvatarDecodeBatcherIsolatesSameUserIDAcrossServersAndIdentities() async throws {
        let batcher = MumboAvatarDecodeBatcher(maxCachedEntries: 16, maxConcurrentDecodes: 2)
        let img1 = try makeSyntheticPNG(width: 128, height: 128)

        // Length-prefixed decode keys prevent delimiter collisions.
        XCTAssertNotEqual(
            MumboAvatarDecodeBatcher.scopedCacheKey(serverKey: "a|b", identity: "c", userID: "bob", versionKey: nil, maxPixelSize: 128),
            MumboAvatarDecodeBatcher.scopedCacheKey(serverKey: "a", identity: "b|c", userID: "bob", versionKey: nil, maxPixelSize: 128)
        )

        let decodedA = await batcher.decode(
            data: img1,
            serverKey: "srv-1",
            identity: "alice",
            userID: "bob",
            versionKey: nil,
            maxPixelSize: 128
        )
        XCTAssertNotNil(decodedA)
        let countA = await batcher.cachedEntryCount()
        XCTAssertEqual(countA, 1)

        // Same userID & nil versionKey on a DIFFERENT server must clear prior cache and NOT reuse stale CGImage.
        let crossServerMiss = await batcher.decode(
            data: Data(),
            serverKey: "srv-2",
            identity: "alice",
            userID: "bob",
            versionKey: nil,
            maxPixelSize: 128
        )
        XCTAssertNil(crossServerMiss)
        let countAfterServerSwitch = await batcher.cachedEntryCount()
        XCTAssertEqual(countAfterServerSwitch, 0)

        // Re-populate under srv-2/alice, then switch identity on SAME server.
        let decodedB = await batcher.decode(
            data: img1,
            serverKey: "srv-2",
            identity: "alice",
            userID: "bob",
            versionKey: nil,
            maxPixelSize: 128
        )
        XCTAssertNotNil(decodedB)
        let genBefore = await batcher.currentScopeGeneration()

        let sameServerDiffIdentityMiss = await batcher.decode(
            data: Data(),
            serverKey: "srv-2",
            identity: "carol",
            userID: "bob",
            versionKey: nil,
            maxPixelSize: 128
        )
        XCTAssertNil(sameServerDiffIdentityMiss)
        let genAfter = await batcher.currentScopeGeneration()
        XCTAssertGreaterThan(genAfter, genBefore)
    }

    func testBioRestrictedMarkdownRendersSafeLinksAndNeutralizesXSS() {
        let bio = "Hi **Alice**! <script>alert(1)</script> [bad](javascript:alert(1)) [ok](https://mumbo.example) mumbo://demo.local/root"
        let blocks = MumboRestrictedMarkdown.parse(bio, detectAutoLinks: true)
        let allRuns = blocks.flatMap { block -> [MumboRestrictedMarkdown.InlineRun] in
            switch block {
            case let .heading(_, runs), let .bullet(runs), let .quote(runs), let .paragraph(runs):
                return runs
            }
        }
        let attributed = RestrictedMarkdownView.attributedString(from: allRuns)
        let links = attributed.runs.compactMap(\.link)
        XCTAssertEqual(links.map(\.absoluteString), [
            "https://mumbo.example",
            "mumbo://demo.local/root"
        ])
        XCTAssertTrue(String(attributed.characters).contains("<script>alert(1)</script>"))
    }
}
