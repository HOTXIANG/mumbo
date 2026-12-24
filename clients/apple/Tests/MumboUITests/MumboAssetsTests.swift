import Foundation
import XCTest
@testable import MumboUI

final class MumboAssetsTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MumboAssetsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        try super.tearDownWithError()
    }

    func testLoadLogoImageLoadsAllVariantsUnderSwiftTest() {
        let variants: [MumboLogoVariant] = [.purpleGlass, .darkGlass, .brightGlass]
        for variant in variants {
            let image = MumboAssets.loadLogoImage(variant)
            XCTAssertNotNil(image, "Expected logo asset \(variant.rawValue).png to load under swift test")
            if let image {
                XCTAssertGreaterThan(image.size.width, 0)
                XCTAssertGreaterThan(image.size.height, 0)
            }
        }
    }

    func testResolveResourceBundleAndLoadLogoFromSimulatedMacOSAppLayout() throws {
        let sourceBundle = try XCTUnwrap(
            MumboAssets.resolveResourceBundle(),
            "Expected MumboApple_MumboUI.bundle to be resolvable in the test build output"
        )

        let fakeApp = tempRoot.appendingPathComponent("Mumbo.app", isDirectory: true)
        let fakeContents = fakeApp.appendingPathComponent("Contents", isDirectory: true)
        let fakeMacOS = fakeContents.appendingPathComponent("MacOS", isDirectory: true)
        let fakeResources = fakeContents.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeMacOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeResources, withIntermediateDirectories: true)

        let destinationBundleURL = fakeResources.appendingPathComponent(
            MumboAssets.resourceBundleName,
            isDirectory: true
        )
        try FileManager.default.copyItem(at: sourceBundle.bundleURL, to: destinationBundleURL)

        let isolatedHostBundleURL = tempRoot.appendingPathComponent("IsolatedHost.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: isolatedHostBundleURL, withIntermediateDirectories: true)
        let isolatedHostBundle = try XCTUnwrap(Bundle(url: isolatedHostBundleURL))

        let candidates = MumboAssets.candidateResourceBundleURLs(
            mainResourceURL: fakeResources,
            mainBundleURL: fakeApp,
            mainExecutableURL: fakeMacOS.appendingPathComponent("MumboApp"),
            classBundle: isolatedHostBundle
        )

        XCTAssertEqual(
            candidates.first?.standardizedFileURL.path,
            destinationBundleURL.standardizedFileURL.path
        )
        XCTAssertEqual(
            candidates.dropFirst().first?.standardizedFileURL.path,
            fakeApp.appendingPathComponent(MumboAssets.resourceBundleName).standardizedFileURL.path
        )

        let resolved = try XCTUnwrap(MumboAssets.resolveResourceBundle(candidates: candidates))
        XCTAssertEqual(
            resolved.bundleURL.standardizedFileURL.path,
            destinationBundleURL.standardizedFileURL.path
        )

        let image = MumboAssets.loadLogoImage(.darkGlass, candidates: candidates)
        XCTAssertNotNil(image, "Expected logo asset to load from Contents/Resources layout")
    }

    func testMissingAndEmptyResourceBundlesReturnNilWithoutCrashing() throws {
        let missingURL = tempRoot
            .appendingPathComponent("Missing", isDirectory: true)
            .appendingPathComponent(MumboAssets.resourceBundleName, isDirectory: true)

        XCTAssertNil(MumboAssets.resolveResourceBundle(candidates: [missingURL]))
        XCTAssertNil(MumboAssets.loadLogoImage(.purpleGlass, candidates: [missingURL]))

        let emptyBundleURL = tempRoot
            .appendingPathComponent("Empty", isDirectory: true)
            .appendingPathComponent(MumboAssets.resourceBundleName, isDirectory: true)
        try FileManager.default.createDirectory(at: emptyBundleURL, withIntermediateDirectories: true)

        XCTAssertNil(MumboAssets.loadLogoImage(.purpleGlass, candidates: [emptyBundleURL]))
    }

    func testCandidateResourceBundleURLsDeduplicatesIdenticalPaths() throws {
        let flatRoot = tempRoot.appendingPathComponent("FlatRoot", isDirectory: true)
        try FileManager.default.createDirectory(at: flatRoot, withIntermediateDirectories: true)
        let isolatedHostBundle = try XCTUnwrap(Bundle(url: flatRoot))

        let candidates = MumboAssets.candidateResourceBundleURLs(
            mainResourceURL: flatRoot,
            mainBundleURL: flatRoot,
            mainExecutableURL: flatRoot.appendingPathComponent("MumboApp"),
            classBundle: isolatedHostBundle
        )
        let paths = candidates.map { $0.standardizedFileURL.path }
        XCTAssertEqual(paths.count, Set(paths).count)
    }
}
