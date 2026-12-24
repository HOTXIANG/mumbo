import Foundation
@testable import MumboCore
import XCTest

final class PresetV2Tests: XCTestCase {
    private func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MumboCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // apple
            .deletingLastPathComponent() // clients
            .deletingLastPathComponent() // repo root
    }

    func testSharedFixtureRoundTripsAndValidates() throws {
        let fixtureURL = repoRootURL()
            .appendingPathComponent("protocol/fixtures/preset-v2/voice-chain-v2.json")
        let data = try Data(contentsOf: fixtureURL)
        let decoded = try JSONDecoder().decode(MumboPresetV2.self, from: data)
        try decoded.validate()

        XCTAssertEqual(decoded.schemaVersion, 2)
        XCTAssertEqual(decoded.sourceTrackKey, "masterBus1")
        XCTAssertEqual(decoded.nodes.count, 6)
        XCTAssertEqual(decoded.routes.count, 2)

        let builtinIDs: [String] = decoded.nodes.compactMap { node in
            guard case let .builtin(spec, _, _, _, _, _) = node else { return nil }
            return spec.typeID
        }
        XCTAssertEqual(builtinIDs, [
            "builtin.eq",
            "builtin.gate",
            "builtin.compressor",
            "builtin.ducker",
            "builtin.limiter"
        ])

        // Graceful degradation checks per ADR 0005.
        XCTAssertEqual(
            decoded.nodes[0].pipelineStatus(sourceTrackKey: "masterBus1", currentPlatform: .linux),
            .active
        )
        XCTAssertEqual(
            decoded.nodes[5].pipelineStatus(sourceTrackKey: "masterBus1", currentPlatform: .windows),
            .inactiveUnsupportedPipeline
        )
        XCTAssertEqual(
            decoded.nodes[5].pipelineStatus(sourceTrackKey: "masterBus1", currentPlatform: .apple),
            .active
        )
        XCTAssertEqual(decoded.routes[0].pipelineStatus(supportsRemoteTracks: false), .active)
        XCTAssertEqual(
            decoded.routes[1].pipelineStatus(supportsRemoteTracks: false),
            .inactiveUnsupportedPipeline
        )

        // Round-trip encode/decode preserves equality.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let reencoded = try encoder.encode(decoded)
        let redecoded = try JSONDecoder().decode(MumboPresetV2.self, from: reencoded)
        try redecoded.validate()
        XCTAssertEqual(decoded, redecoded)
    }

    func testLegacyV1FixtureImportsReadOnlyWithoutDataLoss() throws {
        let fixtureURL = repoRootURL()
            .appendingPathComponent("protocol/fixtures/preset-v2/legacy-master-v1.mumbletrackpreset")
        let originalData = try Data(contentsOf: fixtureURL)
        let imported = try MumboPresetV2.importReadOnlyFromV1JSON(originalData)

        XCTAssertEqual(imported.schemaVersion, 2)
        XCTAssertEqual(imported.migratedFromVersion, 1)
        XCTAssertEqual(imported.name, "Legacy Master Chain")
        XCTAssertEqual(imported.sourceTrackKey, "masterBus1")
        XCTAssertEqual(imported.sourceTrackTitle, "Master Bus 1")
        XCTAssertEqual(imported.legacySourceTrackKey, "masterBus")
        XCTAssertEqual(imported.legacySourceTrackTitle, "Master Bus (Output)")
        XCTAssertEqual(imported.slotCount, 4)
        XCTAssertEqual(imported.nodes.count, 2)

        guard case let .platformNative(p0, s0, id0, name0, sub0, bypassed0, gain0, mix0, auto0, params0) = imported.nodes[0] else {
            return XCTFail("Expected platformNative node at index 0")
        }
        XCTAssertEqual(p0, .apple)
        XCTAssertEqual(s0, .audioUnit)
        XCTAssertEqual(id0, "au:1635083896:1684237680:1634758764")
        XCTAssertEqual(name0, "AUDynamicsProcessor")
        XCTAssertEqual(sub0, "Apple · Effect")
        XCTAssertFalse(bypassed0)
        XCTAssertEqual(gain0, 1.25, accuracy: 0.0001)
        XCTAssertEqual(mix0, 1.0, accuracy: 0.0001)
        XCTAssertTrue(auto0)
        XCTAssertEqual(params0["0"], -20.0)
        XCTAssertEqual(params0["1"], 40.0)

        guard case let .platformNative(_, _, _, _, _, bypassed1, _, mix1, auto1, params1) = imported.nodes[1] else {
            return XCTFail("Expected platformNative node at index 1")
        }
        XCTAssertTrue(bypassed1)
        XCTAssertEqual(mix1, 0.5, accuracy: 0.0001)
        XCTAssertFalse(auto1)
        XCTAssertEqual(params1["0"], 0.02)

        // Confirm re-encoding preserves imported v2 cleanly.
        let encoded = try JSONEncoder().encode(imported)
        let reparsed = try JSONDecoder().decode(MumboPresetV2.self, from: encoded)
        try reparsed.validate()
        XCTAssertEqual(imported, reparsed)
    }

    func testValidationRejectsOutOfRangeNonFiniteAndCycles() throws {
        var preset = MumboPresetV2(
            name: "Invalid Check",
            exportedAt: "2026-12-25T00:00:00Z",
            sourceTrackKey: "masterBus1",
            sourceTrackTitle: "Master Bus 1",
            slotCount: 4,
            nodes: [
                .builtin(
                    spec: .eq(MumboBuiltinEqParams(highShelfHz: 22_000)),
                    name: "Bad EQ",
                    bypassed: false,
                    stageGain: 1.0,
                    mix: 1.0,
                    autoLoad: true
                )
            ]
        )
        XCTAssertThrowsError(try preset.validate())

        preset.nodes = [
            .builtin(
                spec: .limiter(MumboBuiltinLimiterParams(ceilingDb: .nan)),
                name: "NaN Limiter",
                bypassed: false,
                stageGain: 1.0,
                mix: 1.0,
                autoLoad: true
            )
        ]
        XCTAssertThrowsError(try preset.validate())

        preset.nodes = []
        preset.routes = [
            MumboPresetV2Route(sourceKey: "remote:a", destinationKey: "remote:b", mode: .audio),
            MumboPresetV2Route(sourceKey: "remote:b", destinationKey: "remote:a", mode: .sidechain)
        ]
        XCTAssertThrowsError(try preset.validate())
    }
}
