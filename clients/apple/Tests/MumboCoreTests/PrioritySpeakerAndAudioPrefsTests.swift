import Foundation
import XCTest
@testable import MumboCore

private final class PriorityTestURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class PrioritySpeakerAndAudioPrefsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.mumbo.priority.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        PriorityTestURLProtocol.handler = nil
    }

    override func tearDown() {
        PriorityTestURLProtocol.handler = nil
        if let name = suiteName {
            defaults.removePersistentDomain(forName: name)
        }
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PriorityTestURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func httpResponse(for request: URLRequest, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    // MARK: - Canonical Server Key, Clamp & Unity Snap

    func testCanonicalServerKeyPrefersServerIDAndNormalizesURL() {
        XCTAssertEqual(
            ParticipantAudioPreference.canonicalServerKey(
                serverID: "  guild-eu-01  ",
                baseURLString: "https://a.example.com:8443/v1"
            ),
            "server-id:guild-eu-01"
        )
        XCTAssertEqual(
            ParticipantAudioPreference.canonicalServerKey(
                serverID: "guild-eu-01",
                baseURLString: "https://mirror.example.com/"
            ),
            "server-id:guild-eu-01"
        )
        XCTAssertEqual(
            ParticipantAudioPreference.canonicalServerKey(
                serverID: nil,
                baseURLString: "HTTPS://Voice.Example.COM:443/mumbo/?foo=bar#frag"
            ),
            "https://voice.example.com/mumbo"
        )
        XCTAssertEqual(
            ParticipantAudioPreference.canonicalServerKey(
                serverID: "   ",
                baseURLString: "http://127.0.0.1:8081/"
            ),
            "http://127.0.0.1:8081"
        )
        XCTAssertNotEqual(
            ParticipantAudioPreference.canonicalServerKey(serverID: nil, baseURLString: "http://127.0.0.1:8081"),
            ParticipantAudioPreference.canonicalServerKey(serverID: nil, baseURLString: "http://127.0.0.1:8082")
        )
        // Embedded userinfo / malformed URLs fail closed without leaking credentials.
        XCTAssertEqual(
            ParticipantAudioPreference.canonicalServerKey(serverID: nil, baseURLString: "https://user:pass@example.com"),
            ""
        )
        XCTAssertEqual(
            ParticipantAudioPreference.canonicalServerKey(serverID: nil, baseURLString: "ftp://example.com"),
            ""
        )
    }

    func testVolumeClampAndUnitySnapBoundaries() {
        XCTAssertEqual(ParticipantAudioPreference.clampVolume(-0.5), 0.0)
        XCTAssertEqual(ParticipantAudioPreference.clampVolume(4.5), 3.0)
        XCTAssertEqual(ParticipantAudioPreference.clampVolume(.infinity), 3.0)
        XCTAssertEqual(ParticipantAudioPreference.clampVolume(-.infinity), 0.0)
        XCTAssertEqual(ParticipantAudioPreference.clampVolume(.nan), 1.0)
        XCTAssertEqual(ParticipantAudioPreference.clampVolume(2.75), 2.75)

        // Snap zone: 1.0 ± 0.025 => [0.975, 1.025]
        XCTAssertEqual(ParticipantAudioPreference.snapVolume(0.974), 0.974, accuracy: 1e-9)
        XCTAssertFalse(ParticipantAudioPreference.isSnappedToUnity(0.974))
        XCTAssertEqual(ParticipantAudioPreference.snapVolume(0.975), 1.0)
        XCTAssertTrue(ParticipantAudioPreference.isSnappedToUnity(0.975))
        XCTAssertEqual(ParticipantAudioPreference.snapVolume(1.019), 1.0)
        XCTAssertEqual(ParticipantAudioPreference.snapVolume(1.025), 1.0)
        XCTAssertTrue(ParticipantAudioPreference.isSnappedToUnity(1.025))
        XCTAssertEqual(ParticipantAudioPreference.snapVolume(1.026), 1.026, accuracy: 1e-9)
        XCTAssertFalse(ParticipantAudioPreference.isSnappedToUnity(1.026))
        XCTAssertEqual(ParticipantAudioPreference.snapVolume(3.2), 3.0)
    }

    // MARK: - Persistence, Pruning & Corrupt/Legacy Recovery

    @MainActor
    func testPreferencesStoreCanonicalIsolationAndPruning() {
        let storageKey = "mumbo.test.participantAudio"
        let prefs1 = MumboPreferencesStore(userDefaults: defaults, participantAudioStorageKey: storageKey)
        let server8081 = "http://127.0.0.1:8081"
        let server8082 = "http://127.0.0.1:8082"

        XCTAssertEqual(prefs1.setParticipantVolume(serverKey: server8081, identity: "bob", volume: 2.6), 2.6)
        prefs1.setParticipantLocalMuted(serverKey: server8081, identity: "charlie", muted: true)
        XCTAssertEqual(prefs1.setParticipantVolume(serverKey: server8082, identity: "bob", volume: 0.4), 0.4)

        // Setting near 100% snaps to unity and prunes if unmuted.
        XCTAssertEqual(prefs1.setParticipantVolume(serverKey: server8081, identity: "dana", volume: 1.02), 1.0)
        XCTAssertEqual(prefs1.storedParticipantAudioEntryCount, 3)

        // Reload and verify isolation between ports on the same host.
        let prefs2 = MumboPreferencesStore(userDefaults: defaults, participantAudioStorageKey: storageKey)
        XCTAssertEqual(prefs2.participantAudioPreference(serverKey: server8081, identity: "bob").volume, 2.6, accuracy: 1e-9)
        XCTAssertEqual(prefs2.participantAudioPreference(serverKey: server8082, identity: "bob").volume, 0.4, accuracy: 1e-9)
        XCTAssertTrue(prefs2.participantAudioPreference(serverKey: server8081, identity: "charlie").isLocallyMuted)
        XCTAssertFalse(prefs2.participantAudioPreference(serverKey: server8082, identity: "charlie").isLocallyMuted)

        // Reset removes entries and prunes empty server dicts and storage key.
        prefs2.resetParticipantAudioPreference(serverKey: server8081, identity: "bob")
        prefs2.resetParticipantAudioPreference(serverKey: server8081, identity: "charlie")
        XCTAssertNil(prefs2.participantAudioPreferencesByServer[server8081])
        XCTAssertEqual(prefs2.storedParticipantAudioEntryCount, 1)

        prefs2.setParticipantVolume(serverKey: server8082, identity: "bob", volume: 1.01)
        XCTAssertEqual(prefs2.storedParticipantAudioEntryCount, 0)
        XCTAssertNil(defaults.object(forKey: storageKey))
    }

    @MainActor
    func testPreferencesStoreSafeFallbackForCorruptAndLegacyData() {
        let storageKey = "mumbo.test.corruptAudio"

        // Case 1: invalid UTF-8 / malformed JSON bytes
        defaults.set(Data("{not-json!!!".utf8), forKey: storageKey)
        XCTAssertEqual(
            MumboPreferencesStore(userDefaults: defaults, participantAudioStorageKey: storageKey).storedParticipantAudioEntryCount,
            0
        )

        // Case 2: non-Data value stored under key
        defaults.set(12345, forKey: storageKey)
        XCTAssertEqual(
            MumboPreferencesStore(userDefaults: defaults, participantAudioStorageKey: storageKey).storedParticipantAudioEntryCount,
            0
        )

        // Case 3: legacy flat dictionary without serverKey (must not crash or leak across servers)
        let legacyFlat: [String: Any] = ["bob": 1.8, "alice": ["volume": 0.5, "is_locally_muted": true]]
        defaults.set(try! JSONSerialization.data(withJSONObject: legacyFlat), forKey: storageKey)
        XCTAssertEqual(
            MumboPreferencesStore(userDefaults: defaults, participantAudioStorageKey: storageKey).storedParticipantAudioEntryCount,
            0
        )

        // Case 4: partially corrupted v2 dictionary (keeps valid entries, clamps out-of-range, drops garbage & defaults)
        let mixed: [String: Any] = [
            "http://127.0.0.1:8080": [
                "good": ["volume": 1.75, "is_locally_muted": false],
                "over": ["volume": 9.9, "is_locally_muted": false],
                "defaultEntry": ["volume": 1.0, "is_locally_muted": false],
                "badType": "oops",
                "boolAsVolume": ["volume": true, "is_locally_muted": true]
            ],
            "legacyScalar": 2.0
        ]
        defaults.set(try! JSONSerialization.data(withJSONObject: mixed), forKey: storageKey)
        let recovered = MumboPreferencesStore(userDefaults: defaults, participantAudioStorageKey: storageKey)
        XCTAssertEqual(recovered.participantAudioPreference(serverKey: "http://127.0.0.1:8080", identity: "good").volume, 1.75, accuracy: 1e-9)
        XCTAssertEqual(recovered.participantAudioPreference(serverKey: "http://127.0.0.1:8080", identity: "over").volume, 3.0, accuracy: 1e-9)
        XCTAssertEqual(recovered.participantAudioPreference(serverKey: "http://127.0.0.1:8080", identity: "boolAsVolume").volume, 1.0, accuracy: 1e-9)
        XCTAssertTrue(recovered.participantAudioPreference(serverKey: "http://127.0.0.1:8080", identity: "boolAsVolume").isLocallyMuted)
        XCTAssertEqual(recovered.storedParticipantAudioEntryCount, 3)

        // Ducking preference NaN / clamping
        recovered.prioritySpeakerDuckFactor = 1.5
        XCTAssertEqual(recovered.prioritySpeakerDuckFactor, 1.0)
        recovered.prioritySpeakerDuckFactor = -0.3
        XCTAssertEqual(recovered.prioritySpeakerDuckFactor, 0.0)
        recovered.prioritySpeakerDuckFactor = .nan
        XCTAssertEqual(recovered.prioritySpeakerDuckFactor, 0.25)
    }

    // MARK: - Priority Speaker Ducking Engine (Deterministic Injectable Clock)

    func testPrioritySpeakerAttackAndReleaseEnvelope() {
        var controller = PrioritySpeakerDuckingController(
            config: PrioritySpeakerDuckingConfig(
                isEnabled: true,
                duckFactor: 0.25,
                attackDuration: 0.040,
                releaseDuration: 0.350
            )
        )

        let priority = PrioritySpeakerDuckingParticipant(
            id: "leader",
            isPrioritySpeaker: true,
            isSpeaking: true,
            isLocallyMuted: false,
            isSelf: false,
            localVolume: 1.0
        )
        let regular = PrioritySpeakerDuckingParticipant(
            id: "guest",
            isPrioritySpeaker: false,
            isSpeaking: true,
            isLocallyMuted: false,
            isSelf: false,
            localVolume: 2.0
        )
        let me = PrioritySpeakerDuckingParticipant(
            id: "me",
            isPrioritySpeaker: false,
            isSpeaking: true,
            isLocallyMuted: false,
            isSelf: true,
            localVolume: 1.0
        )

        // t=0: attack begins
        XCTAssertEqual(controller.step(participants: [me, priority, regular], now: 0.0), 1.0, accuracy: 1e-9)
        XCTAssertFalse(controller.isSettled)

        // t=20ms: halfway through 40ms attack => duckAmount = 0.5, multiplier = 0.625
        XCTAssertEqual(controller.step(participants: [me, priority, regular], now: 0.020), 0.625, accuracy: 1e-9)
        XCTAssertEqual(controller.effectiveVolume(for: regular), 1.25, accuracy: 1e-9)
        XCTAssertEqual(controller.effectiveVolume(for: priority), 1.0, accuracy: 1e-9)
        XCTAssertEqual(controller.effectiveVolume(for: me), 1.0, accuracy: 1e-9)

        // t=40ms: full duck reached => 0.25
        XCTAssertEqual(controller.step(participants: [me, priority, regular], now: 0.040), 0.25, accuracy: 1e-9)
        XCTAssertTrue(controller.isSettled)
        XCTAssertEqual(controller.effectiveVolume(for: regular), 0.5, accuracy: 1e-9)

        // Hold speaking state through t=0.100, then priority speaker stops talking at t=0.100.
        XCTAssertEqual(controller.step(participants: [me, priority, regular], now: 0.100), 0.25, accuracy: 1e-9)
        let silentPriority = PrioritySpeakerDuckingParticipant(
            id: "leader",
            isPrioritySpeaker: true,
            isSpeaking: false,
            isLocallyMuted: false,
            isSelf: false,
            localVolume: 1.0
        )
        XCTAssertEqual(controller.step(participants: [me, silentPriority, regular], now: 0.100), 0.25, accuracy: 1e-9)
        XCTAssertFalse(controller.isSettled)

        // +175ms into release => duckAmount = 0.5, multiplier = 0.625
        XCTAssertEqual(controller.step(participants: [me, silentPriority, regular], now: 0.275), 0.625, accuracy: 1e-9)

        // Re-attack mid-release resumes cleanly from duckAmount=0.5 (takes 20ms to reach 1.0)
        XCTAssertEqual(controller.step(participants: [me, priority, regular], now: 0.275), 0.625, accuracy: 1e-9)
        XCTAssertEqual(controller.step(participants: [me, priority, regular], now: 0.295), 0.25, accuracy: 1e-9)
        XCTAssertTrue(controller.isSettled)

        // Full release to 1.0
        _ = controller.step(participants: [me, priority, regular], now: 0.300)
        _ = controller.step(participants: [me, silentPriority, regular], now: 0.300)
        XCTAssertEqual(controller.step(participants: [me, silentPriority, regular], now: 0.650), 1.0, accuracy: 1e-9)
        XCTAssertTrue(controller.isSettled)
        XCTAssertEqual(controller.effectiveVolume(for: regular), 2.0, accuracy: 1e-9)
    }

    func testOverlappingPrioritySpeakersMuteDeafenAndLeaveRecovery() {
        var controller = PrioritySpeakerDuckingController(
            config: PrioritySpeakerDuckingConfig(
                isEnabled: true,
                duckFactor: 0.25,
                attackDuration: 0.040,
                releaseDuration: 0.350
            )
        )

        let p1 = PrioritySpeakerDuckingParticipant(id: "p1", isPrioritySpeaker: true, isSpeaking: true, isLocallyMuted: false, isSelf: false)
        let p2 = PrioritySpeakerDuckingParticipant(id: "p2", isPrioritySpeaker: true, isSpeaking: true, isLocallyMuted: false, isSelf: false)
        let regular = PrioritySpeakerDuckingParticipant(id: "bob", isPrioritySpeaker: false, isSpeaking: true, isLocallyMuted: false, isSelf: false, localVolume: 1.0)

        // Both priority speakers speaking: never duck each other; regular user ducks to 0.25.
        _ = controller.step(participants: [p1, p2, regular], now: 0.0)
        _ = controller.step(participants: [p1, p2, regular], now: 0.040)
        let vols = controller.effectiveVolumes(for: [p1, p2, regular])
        XCTAssertEqual(vols["p1"], 1.0)
        XCTAssertEqual(vols["p2"], 1.0)
        XCTAssertEqual(vols["bob"] ?? -1, 0.25, accuracy: 1e-9)

        // p1 leaves while p2 keeps talking: regular remains fully ducked without pumping.
        XCTAssertEqual(controller.step(participants: [p2, regular], now: 0.100), 0.25, accuracy: 1e-9)

        // p2 gets locally muted: ducking releases smoothly, p2 outputs 0.0.
        let p2Muted = PrioritySpeakerDuckingParticipant(id: "p2", isPrioritySpeaker: true, isSpeaking: true, isLocallyMuted: true, isSelf: false)
        _ = controller.step(participants: [p2Muted, regular], now: 0.200)
        XCTAssertEqual(controller.effectiveVolume(for: p2Muted), 0.0)
        XCTAssertEqual(controller.step(participants: [p2Muted, regular], now: 0.550), 1.0, accuracy: 1e-9)

        // Locally muted priority speaker alone never triggers ducking.
        XCTAssertEqual(controller.step(participants: [p2Muted, regular], now: 0.700), 1.0, accuracy: 1e-9)

        // Remote-muted priority speaker never triggers ducking.
        let p1RemoteMuted = PrioritySpeakerDuckingParticipant(id: "p1", isPrioritySpeaker: true, isSpeaking: true, isLocallyMuted: false, isRemoteMuted: true, isSelf: false)
        XCTAssertEqual(controller.step(participants: [p1RemoteMuted, regular], now: 0.800), 1.0, accuracy: 1e-9)

        // Local deafen zeros all outputs and releases ducking so undeafen stays clean.
        _ = controller.step(participants: [p1, regular], now: 1.000)
        _ = controller.step(participants: [p1, regular], now: 1.040)
        XCTAssertEqual(controller.effectiveVolume(for: regular, isLocalDeafened: true), 0.0)
        _ = controller.step(participants: [p1, regular], isLocalDeafened: true, now: 1.100)
        XCTAssertEqual(controller.step(participants: [p1, regular], isLocalDeafened: true, now: 1.450), 1.0, accuracy: 1e-9)
    }

    // MARK: - DTO Backward Compatibility

    func testPrioritySpeakerAndServerIDBackwardCompatibleDecoding() throws {
        let legacyInfo = """
        {"name":"S","version":"1","protocol_version":"1","livekit_url":"ws://x","root_channel_id":"root","channel_count":1}
        """.data(using: .utf8)!
        XCTAssertNil(try JSONDecoder().decode(MumboServerInfo.self, from: legacyInfo).serverID)

        let infoWithID = """
        {"server_id":"srv-42","name":"S","version":"1","protocol_version":"1","livekit_url":"ws://x","root_channel_id":"root","channel_count":1}
        """.data(using: .utf8)!
        XCTAssertEqual(try JSONDecoder().decode(MumboServerInfo.self, from: infoWithID).serverID, "srv-42")

        let presenceAttr = """
        {"identity":"mod","display_name":"Mod","channel_id":"root","room_name":"r","is_muted":false,"attributes":{"priority_speaker":"true"},"joined_at":"2026-01-01T00:00:00Z"}
        """.data(using: .utf8)!
        XCTAssertTrue(try JSONDecoder().decode(PresenceParticipant.self, from: presenceAttr).isPrioritySpeaker)

        let presenceExplicit = """
        {"identity":"lead","display_name":"Lead","channel_id":"root","room_name":"r","is_muted":false,"priority_speaker":true,"joined_at":"2026-01-01T00:00:00Z"}
        """.data(using: .utf8)!
        XCTAssertTrue(try JSONDecoder().decode(PresenceParticipant.self, from: presenceExplicit).isPrioritySpeaker)

        let participantPriority = MumboParticipant(id: "lead", displayName: "Lead", channelID: "root", isPrioritySpeaker: true)
        let encoded = try JSONEncoder().encode(participantPriority)
        let decoded = try JSONDecoder().decode(MumboParticipant.self, from: encoded)
        XCTAssertTrue(decoded.isPrioritySpeaker)
    }

    // MARK: - Session Store Persistence, Replay & Priority Speaker Sync

    @MainActor
    func testSessionStorePersistsAudioAcrossReconnectAndSyncsPrioritySpeakers() async {
        let session = makeStubSession()
        let transport = MockVoiceTransport()
        let prefs = MumboPreferencesStore(
            userDefaults: defaults,
            participantAudioStorageKey: "mumbo.session.audio"
        )
        let rootChannel = MumboChannel(id: "root", parentID: nil, name: "Root", position: 0, roomName: "mumbo-root", createdAt: "2026-01-01T00:00:00Z")
        let loungeChannel = MumboChannel(id: "lounge", parentID: "root", name: "Lounge", position: 1, roomName: "mumbo-lounge", createdAt: "2026-01-01T00:00:00Z")
        let presence = [
            PresenceParticipant(
                identity: "leader",
                displayName: "Leader",
                channelID: "root",
                roomName: "mumbo-root",
                isMuted: false,
                prioritySpeaker: true,
                joinedAt: "2026-01-01T00:00:00Z"
            ),
            PresenceParticipant(
                identity: "bob",
                displayName: "Bob",
                channelID: "root",
                roomName: "mumbo-root",
                isMuted: false,
                joinedAt: "2026-01-01T00:00:00Z"
            )
        ]
        let encoder = JSONEncoder()
        PriorityTestURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            switch path {
            case "/api/v1/server":
                let body = """
                {"server_id":"srv-alpha","name":"Alpha","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":2}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            case "/api/v1/channels":
                return (self.httpResponse(for: request, status: 200), try encoder.encode(ChannelsResponse(channels: [rootChannel, loungeChannel])))
            case "/api/v1/presence":
                return (self.httpResponse(for: request, status: 200), try encoder.encode(PresenceResponse(participants: presence)))
            case "/api/v1/channels/root/token":
                let body = """
                {"url":"ws://127.0.0.1:7880","token":"tok-root","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            case "/api/v1/channels/lounge/token":
                let body = """
                {"url":"ws://127.0.0.1:7880","token":"tok-lounge","channel_id":"lounge","room_name":"mumbo-lounge","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            default:
                return (self.httpResponse(for: request, status: 404), Data())
            }
        }

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            preferences: prefs,
            bookmarksStorageKey: "mumbo.session.bookmarks",
            recentServersStorageKey: "mumbo.session.recents",
            presencePollInterval: .seconds(60),
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: session) }
        )

        let bookmark = MumboServerBookmark(name: "Alpha", baseURLString: "http://127.0.0.1:8080", identity: "alice", displayName: "Alice")
        await store.connect(to: bookmark)

        // Priority speaker flag propagates from presence to transport overrides and merged participants.
        XCTAssertEqual(transport.prioritySpeakerOverrides, ["leader"])
        transport.participants = [
            MumboParticipant(id: "alice", displayName: "Alice", channelID: "root", isSelf: true),
            MumboParticipant(id: "leader", displayName: "Leader", channelID: "root"),
            MumboParticipant(id: "bob", displayName: "Bob", channelID: "root")
        ]
        XCTAssertEqual(store.participantsByChannel["root"]?.first(where: { $0.id == "leader" })?.isPrioritySpeaker, true)

        // Adjust ducking preference live and confirm transport config updates.
        prefs.prioritySpeakerDuckingEnabled = false
        prefs.prioritySpeakerDuckFactor = 0.4
        XCTAssertFalse(transport.prioritySpeakerDuckingConfig.isEnabled)
        XCTAssertEqual(transport.prioritySpeakerDuckingConfig.duckFactor, 0.4, accuracy: 1e-9)

        // Persist bob's volume (2.5x) & mute, disconnect, reconnect, verify automatic replay.
        await store.setParticipantVolume(id: "bob", volume: 2.5)
        await store.setParticipantLocalMuted(id: "bob", muted: true)
        XCTAssertEqual(prefs.storedParticipantAudioEntryCount, 1)

        await store.disconnectFromServer()
        XCTAssertTrue(store.participantVolumes.isEmpty)

        // Reconnect from a brand-new bookmark URL pointing to the same server_id.
        let aliasBookmark = MumboServerBookmark(name: "Alpha Mirror", baseURLString: "http://127.0.0.1:9090", identity: "alice", displayName: "Alice")
        await store.connect(to: aliasBookmark)
        XCTAssertEqual(store.participantVolumes["bob"], 2.5)
        XCTAssertTrue(store.locallyMutedParticipantIDs.contains("bob"))
        XCTAssertEqual(transport.participantVolumesAtLastConnect["bob"], 2.5)
        XCTAssertTrue(transport.locallyMutedParticipantIDsAtLastConnect.contains("bob"))

        // Switch channel to lounge (no priority speakers in lounge -> overrides cleared).
        await store.joinChannel(loungeChannel)
        XCTAssertTrue(transport.prioritySpeakerOverrides.isEmpty)
        XCTAssertEqual(transport.participantVolumesAtLastConnect["bob"], 2.5)

        // Reset prunes persisted storage completely.
        await store.resetParticipantAudio(id: "bob")
        XCTAssertNil(store.participantVolumes["bob"])
        XCTAssertFalse(store.locallyMutedParticipantIDs.contains("bob"))
        XCTAssertEqual(prefs.storedParticipantAudioEntryCount, 0)
    }

    @MainActor
    func testParticipantsByChannelHandlesDuplicateIdentitiesWithoutCrashingOrLeakingPriority() async {
        let session = makeStubSession()
        let transport = MockVoiceTransport()
        let prefs = MumboPreferencesStore(
            userDefaults: defaults,
            participantAudioStorageKey: "mumbo.dup.audio"
        )
        let rootChannel = MumboChannel(id: "root", parentID: nil, name: "Root", position: 0, roomName: "mumbo-root", createdAt: "2026-01-01T00:00:00Z")
        let loungeChannel = MumboChannel(id: "lounge", parentID: "root", name: "Lounge", position: 1, roomName: "mumbo-lounge", createdAt: "2026-01-01T00:00:00Z")

        // Simulate duplicate identity across rooms (bob priority in lounge, non-priority in root)
        // and duplicate identity within the same active room (dup flagged once as false, once as true).
        let duplicatePresence = [
            PresenceParticipant(
                identity: "bob",
                displayName: "Bob",
                channelID: "root",
                roomName: "mumbo-root",
                isMuted: false,
                prioritySpeaker: false,
                joinedAt: "2026-01-01T00:00:00Z"
            ),
            PresenceParticipant(
                identity: "bob",
                displayName: "Bob",
                channelID: "lounge",
                roomName: "mumbo-lounge",
                isMuted: false,
                prioritySpeaker: true,
                joinedAt: "2026-01-01T00:00:01Z"
            ),
            PresenceParticipant(
                identity: "dup",
                displayName: "Dup",
                channelID: "root",
                roomName: "mumbo-root",
                isMuted: false,
                prioritySpeaker: false,
                joinedAt: "2026-01-01T00:00:02Z"
            ),
            PresenceParticipant(
                identity: "dup",
                displayName: "Dup",
                channelID: "root",
                roomName: "mumbo-root",
                isMuted: false,
                prioritySpeaker: true,
                joinedAt: "2026-01-01T00:00:03Z"
            )
        ]

        let encoder = JSONEncoder()
        PriorityTestURLProtocol.handler = { request in
            switch request.url?.path ?? "" {
            case "/api/v1/server":
                let body = """
                {"server_id":"srv-dup","name":"Dup","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":2}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            case "/api/v1/channels":
                return (self.httpResponse(for: request, status: 200), try encoder.encode(ChannelsResponse(channels: [rootChannel, loungeChannel])))
            case "/api/v1/presence":
                return (self.httpResponse(for: request, status: 200), try encoder.encode(PresenceResponse(participants: duplicatePresence)))
            case "/api/v1/channels/root/token":
                let body = """
                {"url":"ws://127.0.0.1:7880","token":"tok-root","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            default:
                return (self.httpResponse(for: request, status: 404), Data())
            }
        }

        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            preferences: prefs,
            bookmarksStorageKey: "mumbo.dup.bookmarks",
            recentServersStorageKey: "mumbo.dup.recents",
            presencePollInterval: .seconds(60),
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: session) }
        )

        await store.connect(to: MumboServerBookmark(name: "Dup", baseURLString: "http://127.0.0.1:8080", identity: "alice", displayName: "Alice"))
        transport.participants = [
            MumboParticipant(id: "alice", displayName: "Alice", channelID: "root", isSelf: true),
            MumboParticipant(id: "bob", displayName: "Bob", channelID: "root"),
            MumboParticipant(id: "dup", displayName: "Dup", channelID: "root")
        ]

        let rootParticipants = store.participantsByChannel["root"] ?? []
        XCTAssertEqual(rootParticipants.first(where: { $0.id == "bob" })?.isPrioritySpeaker, false)
        XCTAssertEqual(rootParticipants.first(where: { $0.id == "dup" })?.isPrioritySpeaker, true)

        let loungeParticipants = store.participantsByChannel["lounge"] ?? []
        XCTAssertEqual(loungeParticipants.first(where: { $0.id == "bob" })?.isPrioritySpeaker, true)
    }

    @MainActor
    func testPreferencesStoreRejectsBooleanStoredAsDuckFactor() {
        defaults.set(true, forKey: "mumbo.prefs.prioritySpeakerDuckFactor")
        let prefs = MumboPreferencesStore(userDefaults: defaults, participantAudioStorageKey: "mumbo.bool.duck")
        XCTAssertEqual(prefs.prioritySpeakerDuckFactor, 0.25, accuracy: 1e-9)
    }

    // MARK: - Unified 48 kHz Buffer Tiers, Global Output Volume Detent & Speakerphone

    func testUnified48kHzBufferTiersAndLabels() {
        XCTAssertEqual(MumboPreferencesStore.lockedSampleRateHz, 48_000)
        XCTAssertEqual(MumboPreferencesStore.supportedBufferFrameTiers, [64, 128, 256, 480, 512, 1024, 2048])

        XCTAssertEqual(MumboPreferencesStore.nearestBufferFrameTier(to: 16), 64)
        XCTAssertEqual(MumboPreferencesStore.nearestBufferFrameTier(to: 64), 64)
        XCTAssertEqual(MumboPreferencesStore.nearestBufferFrameTier(to: 100), 128)
        XCTAssertEqual(MumboPreferencesStore.nearestBufferFrameTier(to: 256), 256)
        XCTAssertEqual(MumboPreferencesStore.nearestBufferFrameTier(to: 480), 480)
        XCTAssertEqual(MumboPreferencesStore.nearestBufferFrameTier(to: 512), 512)
        XCTAssertEqual(MumboPreferencesStore.nearestBufferFrameTier(to: 960), 1024)
        XCTAssertEqual(MumboPreferencesStore.nearestBufferFrameTier(to: 4096), 2048)

        XCTAssertEqual(MumboPreferencesStore.bufferTierLabel(for: 480), "480 frames (10 ms)")
        XCTAssertEqual(MumboPreferencesStore.bufferTierLabel(for: 64), "64 frames (1.3 ms)")
        XCTAssertEqual(MumboPreferencesStore.bufferTierLabel(for: 2048), "2048 frames (42.7 ms)")
    }

    func testGlobalOutputVolumeClampAndUnityDetentBoundaries() {
        XCTAssertEqual(MumboPreferencesStore.globalOutputVolumeRange, 0.0...2.0)
        XCTAssertEqual(MumboPreferencesStore.globalOutputVolumeDetentTolerance, 0.025, accuracy: 1e-12)

        XCTAssertEqual(MumboPreferencesStore.snapGlobalOutputVolume(-0.2), 0.0)
        XCTAssertEqual(MumboPreferencesStore.snapGlobalOutputVolume(3.5), 2.0)
        XCTAssertEqual(MumboPreferencesStore.snapGlobalOutputVolume(.infinity), 2.0)
        XCTAssertEqual(MumboPreferencesStore.snapGlobalOutputVolume(-.infinity), 0.0)
        XCTAssertEqual(MumboPreferencesStore.snapGlobalOutputVolume(.nan), 1.0)

        // Detent zone: 1.0 ± 0.025 => [0.975, 1.025]
        XCTAssertEqual(MumboPreferencesStore.snapGlobalOutputVolume(0.974), 0.974, accuracy: 1e-9)
        XCTAssertFalse(MumboPreferencesStore.isGlobalOutputVolumeAtUnityDetent(0.974))
        XCTAssertEqual(MumboPreferencesStore.snapGlobalOutputVolume(0.975), 1.0)
        XCTAssertTrue(MumboPreferencesStore.isGlobalOutputVolumeAtUnityDetent(0.975))
        XCTAssertEqual(MumboPreferencesStore.snapGlobalOutputVolume(1.025), 1.0)
        XCTAssertTrue(MumboPreferencesStore.isGlobalOutputVolumeAtUnityDetent(1.025))
        XCTAssertEqual(MumboPreferencesStore.snapGlobalOutputVolume(1.026), 1.026, accuracy: 1e-9)
        XCTAssertFalse(MumboPreferencesStore.isGlobalOutputVolumeAtUnityDetent(1.026))
    }

    @MainActor
    func testPreferencesAndSessionStoreSyncGlobalOutputSpeakerphoneAndFallbackToast() {
        defaults.set(true, forKey: "mumbo.prefs.globalOutputVolume")
        let prefs = MumboPreferencesStore(userDefaults: defaults, participantAudioStorageKey: "mumbo.output.audio")
        XCTAssertEqual(prefs.globalOutputVolume, 1.0)
        XCTAssertTrue(prefs.speakerOutputPreferred)

        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            preferences: prefs,
            bookmarksStorageKey: "mumbo.output.bookmarks",
            recentServersStorageKey: "mumbo.output.recents"
        )

        // Setting near 100% snaps to 1.0 and syncs to transport.
        prefs.globalOutputVolume = 1.02
        XCTAssertEqual(prefs.globalOutputVolume, 1.0)
        XCTAssertEqual(transport.globalOutputVolume, 1.0)

        prefs.globalOutputVolume = 1.5
        XCTAssertEqual(transport.globalOutputVolume, 1.5, accuracy: 1e-9)

        prefs.speakerOutputPreferred = false
        XCTAssertFalse(transport.isSpeakerOutputPreferred)

        prefs.pluginHostBufferFrames = 960
        XCTAssertEqual(prefs.pluginHostBufferFrames, 1024)

        // Hot-plug fallback callback emits non-blocking toast.
        transport.onAudioRouteFallback?("Microphone \"USB Mic\" disconnected. Switched to System Default.")
        XCTAssertEqual(store.toast?.message, "Microphone \"USB Mic\" disconnected. Switched to System Default.")
        XCTAssertEqual(store.toast?.type, .info)

        // Reload confirms persistence.
        let reloaded = MumboPreferencesStore(userDefaults: defaults, participantAudioStorageKey: "mumbo.output.audio")
        XCTAssertEqual(reloaded.globalOutputVolume, 1.5, accuracy: 1e-9)
        XCTAssertFalse(reloaded.speakerOutputPreferred)
        XCTAssertEqual(reloaded.pluginHostBufferFrames, 1024)
    }

    @MainActor
    func testDownlinkAudioModeAndPerServerManualSplitPersistenceAndTolerantDecoding() {
        let splitKey = "mumbo.test.manualSplits.\(UUID().uuidString)"
        let prefs = MumboPreferencesStore(
            userDefaults: defaults,
            manualSplitParticipantsStorageKey: splitKey
        )
        XCTAssertEqual(prefs.downlinkAudioMode, .mixed)
        XCTAssertEqual(prefs.manualSplitParticipants(forServerKey: "server-id:s1"), [])

        prefs.downlinkAudioMode = .direct
        prefs.setParticipantManuallySplit(serverKey: "server-id:s1", identity: "bob", split: true)
        prefs.setParticipantManuallySplit(serverKey: "server-id:s1", identity: "mumbo-mixer", split: true) // rejected!
        prefs.setParticipantManuallySplit(serverKey: "server-id:s2", identity: "carol", split: true)

        XCTAssertEqual(prefs.manualSplitParticipants(forServerKey: "server-id:s1"), ["bob"])
        XCTAssertEqual(prefs.manualSplitParticipants(forServerKey: "server-id:s2"), ["carol"])

        let reloaded = MumboPreferencesStore(
            userDefaults: defaults,
            manualSplitParticipantsStorageKey: splitKey
        )
        XCTAssertEqual(reloaded.downlinkAudioMode, .direct)
        XCTAssertTrue(reloaded.isParticipantManuallySplit(serverKey: "server-id:s1", identity: "bob"))
        XCTAssertFalse(reloaded.isParticipantManuallySplit(serverKey: "server-id:s1", identity: "carol"))
        XCTAssertTrue(reloaded.isParticipantManuallySplit(serverKey: "server-id:s2", identity: "carol"))

        // Tolerant decoding: corrupted bytes & unknown downlinkAudioMode string never crash and fall back cleanly.
        defaults.set("corrupt_future_mode", forKey: "mumbo.prefs.downlinkAudioMode.v1")
        defaults.set(Data("not-json".utf8), forKey: splitKey)
        let tolerant = MumboPreferencesStore(
            userDefaults: defaults,
            manualSplitParticipantsStorageKey: splitKey
        )
        XCTAssertEqual(tolerant.downlinkAudioMode, .mixed)
        XCTAssertEqual(tolerant.manualSplitParticipants(forServerKey: "server-id:s1"), [])

        // Mixed-type / reserved entries inside JSON array are tolerated and sanitized.
        let mixedPayload = #"{"server-id:s1":["bob", 123, "mumbo-mixer", "  ", "dave"],"bad":"not-an-array"}"#
        defaults.set(Data(mixedPayload.utf8), forKey: splitKey)
        let sanitized = MumboPreferencesStore(
            userDefaults: defaults,
            manualSplitParticipantsStorageKey: splitKey
        )
        XCTAssertEqual(sanitized.manualSplitParticipants(forServerKey: "server-id:s1"), ["bob", "dave"])
    }
}
