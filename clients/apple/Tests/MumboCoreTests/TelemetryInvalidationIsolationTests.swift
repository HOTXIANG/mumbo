import Combine
import Foundation
import XCTest
@testable import MumboCore

final class TelemetryInvalidationIsolationTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suiteName = "mumbo.telemetry.isolation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @MainActor
    func testThirtyHzTelemetryBurstsTriggerZeroSessionStoreInvalidations() async throws {
        let defaults = makeDefaults()
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults
        )

        let join = JoinTokenResponse(
            url: "ws://localhost:7880",
            token: "jwt-telemetry-test",
            channelID: "root",
            roomName: "mumbo-root",
            identity: "alice",
            displayName: "Alice",
            expiresAt: "2026-12-26T00:00:00Z"
        )
        try await transport.connect(using: join)
        transport.participants = [
            MumboParticipant(
                id: "alice",
                displayName: "Alice",
                channelID: "root",
                isSelf: true
            ),
            MumboParticipant(
                id: "bob",
                displayName: "Bob",
                channelID: "root",
                isSelf: false
            )
        ]

        var cancellables = Set<AnyCancellable>()
        var rootInvalidations = 0
        var telemetryEmissions = 0

        store.objectWillChange
            .sink { rootInvalidations += 1 }
            .store(in: &cancellables)
        store.audioTelemetry.objectWillChange
            .sink { telemetryEmissions += 1 }
            .store(in: &cancellables)

        // Simulate 2 seconds of ~30 Hz metering & speaking updates (60 ticks).
        for tick in 1...60 {
            let level = Float(tick % 10) * 0.09 + 0.05
            transport.localAudioLevel = level
            transport.localInputMonitorLevel = min(1.0, level + 0.04)
            transport.loopbackAudioLevel = max(0.0, level - 0.02)
            transport.participants = [
                MumboParticipant(
                    id: "alice",
                    displayName: "Alice",
                    channelID: "root",
                    talkingState: tick.isMultiple(of: 2) ? .talking : .passive,
                    isSelf: true,
                    audioLevel: level
                ),
                MumboParticipant(
                    id: "bob",
                    displayName: "Bob",
                    channelID: "root",
                    talkingState: tick.isMultiple(of: 3) ? .talking : .passive,
                    isSelf: false,
                    audioLevel: level * 0.8
                )
            ]
        }

        XCTAssertEqual(rootInvalidations, 0, "30 Hz telemetry ticks must trigger zero MumboSessionStore.objectWillChange emissions")
        XCTAssertGreaterThan(telemetryEmissions, 0, "Leaf MumboAudioTelemetryStore must emit updates for meter consumers")

        // Backward-compatible forwarding APIs on MumboSessionStore must remain live.
        let expectedLocal: Float = Float(60 % 10) * 0.09 + 0.05
        XCTAssertEqual(store.localAudioLevel, expectedLocal, accuracy: 0.0001)
        XCTAssertEqual(store.localInputMonitorLevel, min(1.0, expectedLocal + 0.04), accuracy: 0.0001)
        XCTAssertEqual(
            store.localInputMonitorDBFS,
            MumboAudioDSPHelpers.normalizedToDBFS(store.localInputMonitorLevel),
            accuracy: 0.001
        )
        XCTAssertTrue(store.audioTelemetry.isSpeaking("alice"))
        XCTAssertTrue(store.audioTelemetry.isSpeaking("bob"))
        XCTAssertEqual(store.audioTelemetry.audioLevel(for: "bob"), expectedLocal * 0.8, accuracy: 0.0001)

        // Structural participant changes MUST still emit MumboSessionStore.objectWillChange.
        transport.participants = [
            MumboParticipant(
                id: "alice",
                displayName: "Alice",
                channelID: "root",
                isMuted: true,
                isSelf: true
            ),
            MumboParticipant(
                id: "bob",
                displayName: "Bob",
                channelID: "root",
                isSelf: false
            )
        ]
        XCTAssertGreaterThan(rootInvalidations, 0, "Structural mute/roster changes must invalidate MumboSessionStore")
        XCTAssertEqual(store.liveParticipants.first(where: { $0.id == "alice" })?.isMuted, true)
    }

    @MainActor
    func testLoopbackTelemetryUpdatesIsolateFromSessionStore() {
        let defaults = makeDefaults()
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults
        )

        var cancellables = Set<AnyCancellable>()
        var rootInvalidations = 0
        var telemetryEmissions = 0

        store.objectWillChange
            .sink { rootInvalidations += 1 }
            .store(in: &cancellables)
        store.audioTelemetry.objectWillChange
            .sink { telemetryEmissions += 1 }
            .store(in: &cancellables)

        let sample = MumboLoopbackTelemetry(
            rttMs: 18.5,
            jitterMs: 1.2,
            packetLossRatio: 0.0,
            audioCodec: "audio/opus",
            audioProfile: .musicHiFi,
            bitrateKbps: 96.0,
            connectionQuality: .excellent,
            updatedAt: "2026-12-26T00:00:00Z"
        )
        store.audioTelemetry.updateLoopbackTelemetry(sample)
        store.audioTelemetry.updateLoopbackAudioLevel(0.42)

        XCTAssertEqual(rootInvalidations, 0)
        XCTAssertEqual(telemetryEmissions, 2)
        XCTAssertEqual(store.loopbackTelemetry, sample)
        XCTAssertEqual(store.loopbackAudioLevel, 0.42, accuracy: 0.0001)
    }

    @MainActor
    func testLatencyStoreIsolatesPingUpdatesFromSessionStore() {
        let defaults = makeDefaults()
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults
        )

        var cancellables = Set<AnyCancellable>()
        var rootInvalidations = 0
        var latencyEmissions = 0

        store.objectWillChange
            .sink { rootInvalidations += 1 }
            .store(in: &cancellables)
        store.latencyStore.objectWillChange
            .sink { latencyEmissions += 1 }
            .store(in: &cancellables)

        let bookmarkID = UUID()
        let gen = store.latencyStore.beginPing(for: bookmarkID, urlKey: "https://example.mumbo.local")
        XCTAssertTrue(store.latencyStore.completePing(id: bookmarkID, generation: gen, latencyMs: 24, urlKey: "https://example.mumbo.local"))
        store.latencyStore.setServerLatencyMs(24)

        XCTAssertEqual(rootInvalidations, 0)
        XCTAssertGreaterThan(latencyEmissions, 0)
        XCTAssertEqual(store.serverLatencyMs, 24)
        XCTAssertEqual(store.latencyMs(for: bookmarkID), 24)
        XCTAssertEqual(store.activeServerLatencyTier, MumboLatencyTier.classify(latencyMs: 24))
    }

    func testBoundedLRUCacheHitMissPromotionAndEvictionInvariants() {
        var cache = MumboBoundedLRUCache<String, Int>(capacity: 3)
        XCTAssertEqual(cache.count, 0)
        XCTAssertNil(cache.value(for: "missing"))
        XCTAssertEqual(cache.misses, 1)

        cache.setValue(1, for: "a")
        cache.setValue(2, for: "b")
        cache.setValue(3, for: "c")
        XCTAssertEqual(cache.count, 3)

        // Promote "a" so "b" becomes least-recently-used.
        XCTAssertEqual(cache.value(for: "a"), 1)
        XCTAssertEqual(cache.hits, 1)

        // Inserting "d" must evict "b", retaining "a", "c", "d".
        cache.setValue(4, for: "d")
        XCTAssertEqual(cache.count, 3)
        XCTAssertEqual(cache.evictions, 1)
        XCTAssertFalse(cache.contains("b"))
        XCTAssertTrue(cache.contains("a"))
        XCTAssertTrue(cache.contains("c"))
        XCTAssertTrue(cache.contains("d"))

        cache.removeAll()
        XCTAssertTrue(cache.isEmpty)
    }

    func testTimelinePolicySeparatesIOSLazyFromMacOSNonLazy() {
        XCTAssertTrue(MumboTimelinePolicy.usesLazyTimeline(isIOS: true))
        XCTAssertFalse(MumboTimelinePolicy.usesLazyTimeline(isIOS: false))
        XCTAssertTrue(MumboTimelinePolicy.dismissesKeyboardInteractively(isIOS: true))
        XCTAssertFalse(MumboTimelinePolicy.dismissesKeyboardInteractively(isIOS: false))

        #if os(iOS)
        XCTAssertTrue(MumboTimelinePolicy.currentPlatformUsesLazyTimeline)
        XCTAssertTrue(MumboTimelinePolicy.currentPlatformDismissesKeyboardInteractively)
        #else
        XCTAssertFalse(MumboTimelinePolicy.currentPlatformUsesLazyTimeline)
        XCTAssertFalse(MumboTimelinePolicy.currentPlatformDismissesKeyboardInteractively)
        #endif
    }
}
