import Foundation
@testable import MumboCore
import XCTest

final class MumboReferenceCaptureScenarioTests: XCTestCase {
    func testAllFifteenCanonicalScenariosAreUnique() {
        let scenarios = MumboUIReferenceScenario.allCases
        XCTAssertEqual(scenarios.count, 15)

        let rawValues = scenarios.map(\.rawValue)
        XCTAssertEqual(Set(rawValues).count, 15)

        let expected: Set<String> = [
            "welcome",
            "connected-chat",
            "sidebar-search-revealed",
            "quicklook",
            "message-actions",
            "message-actions-states",
            "live-stage",
            "live-stage-ondemand",
            "live-stage-active-stats",
            "go-live-direct",
            "go-live-whip",
            "go-live-whip-e2ee",
            "preferences-audio",
            "audio-mixer",
            "sidebar-categories"
        ]
        XCTAssertEqual(Set(rawValues), expected)
        XCTAssertTrue(scenarios.allSatisfy { !$0.sceneName.isEmpty })
    }

    func testOptInGateReturnsNilWhenUnsetOrNotOne() throws {
        XCTAssertNil(try MumboUIReferenceCaptureParser.parse(
            arguments: ["--ui-reference-scenario", "welcome", "--ui-reference-out", "/tmp/out.png"],
            environment: [:]
        ))
        XCTAssertNil(try MumboUIReferenceCaptureParser.parse(
            arguments: ["--ui-reference-scenario", "welcome", "--ui-reference-out", "/tmp/out.png"],
            environment: [MumboUIReferenceCaptureParser.enableEnvKey: "0"]
        ))
        XCTAssertNil(try MumboUIReferenceCaptureParser.parse(
            arguments: ["--ui-reference-scenario", "welcome", "--ui-reference-out", "/tmp/out.png"],
            environment: [MumboUIReferenceCaptureParser.enableEnvKey: "true"]
        ))
    }

    func testCLIFlagsParseAndOverrideEnvironmentFallbacks() throws {
        let config = try MumboUIReferenceCaptureParser.parse(
            arguments: [
                "--ui-reference-scenario", "sidebar-categories",
                "--ui-reference-scheme", "dark",
                "--ui-reference-out", "/tmp/mumbo-ref-out.png",
                "--ui-reference-backdrop", "gradient"
            ],
            environment: [
                MumboUIReferenceCaptureParser.enableEnvKey: "1",
                MumboUIReferenceCaptureParser.scenarioEnvKey: "welcome",
                MumboUIReferenceCaptureParser.schemeEnvKey: "light",
                MumboUIReferenceCaptureParser.outputEnvKey: "/tmp/fallback.png",
                MumboUIReferenceCaptureParser.backdropEnvKey: "none"
            ]
        )

        XCTAssertEqual(config?.scenario, .sidebarCategories)
        XCTAssertEqual(config?.scheme, .dark)
        XCTAssertEqual(config?.outputURL.path, "/tmp/mumbo-ref-out.png")
        XCTAssertEqual(config?.backdrop, .gradient)
    }

    func testEqualsFlagSyntaxAndEnvironmentFallback() throws {
        let config = try MumboUIReferenceCaptureParser.parse(
            arguments: [
                "--ui-reference-scenario=go-live-whip-e2ee",
                "--ui-reference-backdrop=solid"
            ],
            environment: [
                MumboUIReferenceCaptureParser.enableEnvKey: "1",
                MumboUIReferenceCaptureParser.schemeEnvKey: "dark",
                MumboUIReferenceCaptureParser.outputEnvKey: "/tmp/e2ee.png"
            ]
        )

        XCTAssertEqual(config?.scenario, .goLiveWhipE2EE)
        XCTAssertEqual(config?.scheme, .dark)
        XCTAssertEqual(config?.backdrop, .solid)
        XCTAssertEqual(config?.outputURL.path, "/tmp/e2ee.png")
    }

    func testFailClosedValidationErrors() {
        let enabled = [MumboUIReferenceCaptureParser.enableEnvKey: "1"]

        XCTAssertThrowsError(
            try MumboUIReferenceCaptureParser.parse(
                arguments: ["--ui-reference-out", "/tmp/out.png"],
                environment: enabled
            )
        ) { error in
            XCTAssertEqual(error as? MumboUIReferenceCaptureConfigError, .missingScenario)
        }

        XCTAssertThrowsError(
            try MumboUIReferenceCaptureParser.parse(
                arguments: ["--ui-reference-scenario", "not-a-scene", "--ui-reference-out", "/tmp/out.png"],
                environment: enabled
            )
        ) { error in
            XCTAssertEqual(error as? MumboUIReferenceCaptureConfigError, .unknownScenario("not-a-scene"))
        }

        XCTAssertThrowsError(
            try MumboUIReferenceCaptureParser.parse(
                arguments: [
                    "--ui-reference-scenario", "welcome",
                    "--ui-reference-scheme", "sepia",
                    "--ui-reference-out", "/tmp/out.png"
                ],
                environment: enabled
            )
        ) { error in
            XCTAssertEqual(error as? MumboUIReferenceCaptureConfigError, .invalidScheme("sepia"))
        }

        XCTAssertThrowsError(
            try MumboUIReferenceCaptureParser.parse(
                arguments: [
                    "--ui-reference-scenario", "welcome",
                    "--ui-reference-backdrop", "blurry-wallpaper",
                    "--ui-reference-out", "/tmp/out.png"
                ],
                environment: enabled
            )
        ) { error in
            XCTAssertEqual(error as? MumboUIReferenceCaptureConfigError, .invalidBackdrop("blurry-wallpaper"))
        }

        XCTAssertThrowsError(
            try MumboUIReferenceCaptureParser.parse(
                arguments: ["--ui-reference-scenario", "welcome"],
                environment: enabled
            )
        ) { error in
            XCTAssertEqual(error as? MumboUIReferenceCaptureConfigError, .missingOutputPath)
        }

        XCTAssertThrowsError(
            try MumboUIReferenceCaptureParser.parse(
                arguments: ["--ui-reference-scenario", "--ui-reference-out", "/tmp/out.png"],
                environment: enabled
            )
        ) { error in
            XCTAssertEqual(error as? MumboUIReferenceCaptureConfigError, .missingFlagValue("--ui-reference-scenario"))
        }
    }

    func testSyntheticFixtureHygieneUsesReservedDomainsOnly() {
        for hostname in MumboUIReferenceFixtures.allReservedHostnames {
            XCTAssertTrue(
                MumboUIReferenceFixtures.isReservedSyntheticHostname(hostname),
                "Fixture hostname '\(hostname)' must use RFC 2606 or .demo.local reserved domain."
            )
            XCTAssertNil(
                hostname.range(of: #"^\d{1,3}(\.\d{1,3}){3}$"#, options: .regularExpression),
                "Fixture hostname '\(hostname)' must not be a raw IP address."
            )
        }

        let urls = [
            MumboUIReferenceFixtures.demoServerURLString,
            MumboUIReferenceFixtures.labServerURLString,
            MumboUIReferenceFixtures.liveKitURLString,
            MumboUIReferenceFixtures.whipURLString
        ]
        for rawURL in urls {
            guard let host = URL(string: rawURL)?.host else {
                XCTFail("Invalid fixture URL: \(rawURL)")
                continue
            }
            XCTAssertTrue(
                MumboUIReferenceFixtures.isReservedSyntheticHostname(host),
                "Fixture URL host '\(host)' must be a reserved synthetic domain."
            )
        }

        XCTAssertTrue(MumboUIReferenceFixtures.syntheticTokenPlaceholder.contains("not-real"))
        XCTAssertTrue(MumboUIReferenceFixtures.syntheticStreamKeyPlaceholder.contains("not_real"))
    }
}
