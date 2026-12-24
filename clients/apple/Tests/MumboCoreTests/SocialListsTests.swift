import Foundation
import XCTest
@testable import MumboCore

private final class SocialListsTestURLProtocol: URLProtocol, @unchecked Sendable {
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

final class SocialListsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.mumbo.social.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        SocialListsTestURLProtocol.handler = nil
    }

    override func tearDown() {
        SocialListsTestURLProtocol.handler = nil
        if let name = suiteName {
            defaults.removePersistentDomain(forName: name)
        }
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SocialListsTestURLProtocol.self]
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

    // MARK: - Persistence, Canonical Keying & Pruning

    @MainActor
    func testCanonicalServerKeyAndIdentityIsolationAndPruning() {
        let audioKey = "mumbo.test.social.audio"
        let socialKey = "mumbo.test.social.prefs"
        let prefs1 = MumboPreferencesStore(
            userDefaults: defaults,
            participantAudioStorageKey: audioKey,
            participantSocialStorageKey: socialKey
        )

        let serverA = ParticipantAudioPreference.canonicalServerKey(
            serverID: "srv-alpha",
            baseURLString: "https://alpha.example.com"
        )
        let serverB = ParticipantAudioPreference.canonicalServerKey(
            serverID: nil,
            baseURLString: "http://127.0.0.1:8081/"
        )
        let serverC = ParticipantAudioPreference.canonicalServerKey(
            serverID: nil,
            baseURLString: "http://127.0.0.1:8082/"
        )

        prefs1.setParticipantFriend(serverKey: serverA, identity: "bob", isFriend: true)
        XCTAssertEqual(prefs1.setParticipantNote(serverKey: serverA, identity: "bob", note: "  Raid Leader  "), "Raid Leader")
        prefs1.setParticipantIgnored(serverKey: serverB, identity: "bob", isIgnored: true)
        prefs1.setParticipantIgnoreVoiceUnmuteOverride(serverKey: serverB, identity: "bob", unmutedOverride: true)
        prefs1.setParticipantFriend(serverKey: serverC, identity: "charlie", isFriend: true)

        XCTAssertEqual(prefs1.storedParticipantSocialEntryCount, 3)

        // Reload from UserDefaults and verify strict (canonicalServerKey, userIdentity) isolation.
        let prefs2 = MumboPreferencesStore(
            userDefaults: defaults,
            participantAudioStorageKey: audioKey,
            participantSocialStorageKey: socialKey
        )
        let bobA = prefs2.participantSocialPreference(serverKey: serverA, identity: "bob")
        XCTAssertTrue(bobA.isFriend)
        XCTAssertFalse(bobA.isIgnored)
        XCTAssertEqual(bobA.note, "Raid Leader")

        let bobB = prefs2.participantSocialPreference(serverKey: serverB, identity: "bob")
        XCTAssertFalse(bobB.isFriend)
        XCTAssertTrue(bobB.isIgnored)
        XCTAssertTrue(bobB.ignoreVoiceUnmuteOverride)
        XCTAssertNil(bobB.note)

        let bobC = prefs2.participantSocialPreference(serverKey: serverC, identity: "bob")
        XCTAssertEqual(bobC, .default)
        XCTAssertTrue(prefs2.isParticipantFriend(serverKey: serverC, identity: "charlie"))

        // Pruning: removing all fields prunes entries, empty server buckets, and UserDefaults key.
        prefs2.setParticipantFriend(serverKey: serverA, identity: "bob", isFriend: false)
        prefs2.setParticipantNote(serverKey: serverA, identity: "bob", note: "   ")
        XCTAssertNil(prefs2.participantSocialPreferencesByServer[serverA])
        XCTAssertEqual(prefs2.storedParticipantSocialEntryCount, 2)

        prefs2.setParticipantIgnored(serverKey: serverB, identity: "bob", isIgnored: false)
        prefs2.resetParticipantSocialPreference(serverKey: serverC, identity: "charlie")
        XCTAssertEqual(prefs2.storedParticipantSocialEntryCount, 0)
        XCTAssertNil(defaults.object(forKey: socialKey))
    }

    @MainActor
    func testCorruptAndLegacySocialPreferencesFallbackSafely() {
        let socialKey = "mumbo.test.social.corrupt"

        // Case 1: malformed JSON bytes
        defaults.set(Data("{invalid-json".utf8), forKey: socialKey)
        XCTAssertEqual(
            MumboPreferencesStore(userDefaults: defaults, participantSocialStorageKey: socialKey).storedParticipantSocialEntryCount,
            0
        )

        // Case 2: non-Data value
        defaults.set(42, forKey: socialKey)
        XCTAssertEqual(
            MumboPreferencesStore(userDefaults: defaults, participantSocialStorageKey: socialKey).storedParticipantSocialEntryCount,
            0
        )

        // Case 3: legacy flat dictionary without serverKey (must never leak across servers)
        let legacyFlat: [String: Any] = [
            "bob": ["is_friend": true, "note": "Leaked?"]
        ]
        defaults.set(try! JSONSerialization.data(withJSONObject: legacyFlat), forKey: socialKey)
        XCTAssertEqual(
            MumboPreferencesStore(userDefaults: defaults, participantSocialStorageKey: socialKey).storedParticipantSocialEntryCount,
            0
        )

        // Case 4: partially corrupted v1 dictionary
        let mixed: [String: Any] = [
            "server-id:srv-1": [
                "friend1": ["is_friend": true, "note": "  Squad  "],
                "ignored1": ["is_ignored": true, "ignore_voice_unmute_override": true],
                "defaultEntry": ["is_friend": false, "is_ignored": false, "note": "   "],
                "orphanOverride": ["is_ignored": false, "ignore_voice_unmute_override": true],
                "badType": "not-a-dict"
            ],
            "badServer": 123
        ]
        defaults.set(try! JSONSerialization.data(withJSONObject: mixed), forKey: socialKey)
        let recovered = MumboPreferencesStore(userDefaults: defaults, participantSocialStorageKey: socialKey)
        XCTAssertEqual(recovered.storedParticipantSocialEntryCount, 2)
        XCTAssertTrue(recovered.isParticipantFriend(serverKey: "server-id:srv-1", identity: "friend1"))
        XCTAssertEqual(recovered.participantNote(serverKey: "server-id:srv-1", identity: "friend1"), "Squad")
        XCTAssertTrue(recovered.isParticipantIgnored(serverKey: "server-id:srv-1", identity: "ignored1"))
        XCTAssertTrue(recovered.participantSocialPreference(serverKey: "server-id:srv-1", identity: "ignored1").ignoreVoiceUnmuteOverride)
    }

    // MARK: - Custom Note Normalization & Display Label Fallback

    func testNoteNormalizationAndClearingRevertsDisplayLabelToServerDisplayName() {
        let serverName = "Bob"

        // Default (no note) displays server display name.
        XCTAssertEqual(ParticipantSocialPreference.default.resolvedDisplayLabel(serverDisplayName: serverName), "Bob")

        // Non-empty trimmed note appends to display label.
        let withNote = ParticipantSocialPreference(note: "  Tank / Shotcaller  ")
        XCTAssertEqual(withNote.note, "Tank / Shotcaller")
        XCTAssertEqual(withNote.resolvedDisplayLabel(serverDisplayName: serverName), "Bob (Tank / Shotcaller)")

        // Clearing note (nil or whitespace-only) reverts displayed label back to server display name.
        let clearedNil = ParticipantSocialPreference(note: nil)
        XCTAssertNil(clearedNil.note)
        XCTAssertEqual(clearedNil.resolvedDisplayLabel(serverDisplayName: serverName), "Bob")

        let clearedWhitespace = ParticipantSocialPreference(note: "  \n\t ")
        XCTAssertNil(clearedWhitespace.note)
        XCTAssertEqual(clearedWhitespace.resolvedDisplayLabel(serverDisplayName: serverName), "Bob")

        // Long notes are clamped to maxNoteLength.
        let longNote = String(repeating: "a", count: ParticipantSocialPreference.maxNoteLength + 50)
        XCTAssertEqual(ParticipantSocialPreference.normalizeNote(longNote)?.count, ParticipantSocialPreference.maxNoteLength)
    }

    // MARK: - Session Store Ignore-with-Mute Linkage, Unmute Override & Chat/PM Filtering

    @MainActor
    func testIgnoreDefaultsToLocalVoiceMuteSuppressesChatAndPreservesManualUnmuteOverrideAcrossReconnect() async {
        let session = makeStubSession()
        let transport = MockVoiceTransport()
        let prefs = MumboPreferencesStore(
            userDefaults: defaults,
            participantAudioStorageKey: "mumbo.social.session.audio",
            participantSocialStorageKey: "mumbo.social.session.social"
        )
        let rootChannel = MumboChannel(
            id: "root",
            parentID: nil,
            name: "Root",
            position: 0,
            roomName: "mumbo-root",
            createdAt: "2026-01-01T00:00:00Z"
        )
        let presence = [
            PresenceParticipant(
                identity: "bob",
                displayName: "Bob",
                channelID: "root",
                roomName: "mumbo-root",
                isMuted: false,
                joinedAt: "2026-01-01T00:00:00Z"
            ),
            PresenceParticipant(
                identity: "charlie",
                displayName: "Charlie",
                channelID: "root",
                roomName: "mumbo-root",
                isMuted: false,
                joinedAt: "2026-01-01T00:00:00Z"
            )
        ]

        let encoder = JSONEncoder()
        SocialListsTestURLProtocol.handler = { request in
            switch request.url?.path ?? "" {
            case "/api/v1/server":
                let body = """
                {"server_id":"srv-alpha","name":"Alpha","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            case "/api/v1/channels":
                return (self.httpResponse(for: request, status: 200), try encoder.encode(ChannelsResponse(channels: [rootChannel])))
            case "/api/v1/presence":
                return (self.httpResponse(for: request, status: 200), try encoder.encode(PresenceResponse(participants: presence)))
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
            bookmarksStorageKey: "mumbo.social.bookmarks",
            recentServersStorageKey: "mumbo.social.recents",
            presencePollInterval: .seconds(60),
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: session) }
        )

        let bookmark = MumboServerBookmark(
            name: "Alpha",
            baseURLString: "http://127.0.0.1:8080",
            identity: "alice",
            displayName: "Alice"
        )
        await store.connect(to: bookmark)

        // Emit channel chat messages and text streams from bob, charlie, and alice (self).
        transport.onChatMessageReceived?(MumboChatMessage(senderID: "bob", senderName: "Bob", channelID: "root", body: "spam"))
        transport.onChatMessageReceived?(MumboChatMessage(senderID: "charlie", senderName: "Charlie", channelID: "root", body: "hello"))
        transport.onChatMessageReceived?(MumboChatMessage(senderID: "alice", senderName: "Alice", channelID: "root", body: "my msg"))
        XCTAssertEqual(store.chatMessages(for: "root").count, 3)

        // Control-plane channel + PM messages.
        let controlMessages = [
            MumboMessage(id: "m1", seq: 1, clientMsgID: "c1", scope: .channel, channelID: "root", senderIdentity: "bob", body: "channel spam", createdAt: "2026-01-01T00:00:00Z"),
            MumboMessage(id: "m2", seq: 2, clientMsgID: "c2", scope: .direct, senderIdentity: "bob", recipientIdentity: "alice", body: "pm spam", createdAt: "2026-01-01T00:00:01Z"),
            MumboMessage(id: "m3", seq: 3, clientMsgID: "c3", scope: .direct, senderIdentity: "charlie", recipientIdentity: "alice", body: "pm hi", createdAt: "2026-01-01T00:00:02Z")
        ]

        // 1. Ignore bob -> suppresses channel & PM chat AND defaults to local voice mute.
        await store.setParticipantIgnored(id: "bob", isIgnored: true)
        XCTAssertTrue(store.isParticipantIgnored("bob"))
        XCTAssertTrue(store.locallyMutedParticipantIDs.contains("bob"))
        XCTAssertEqual(store.chatMessages(for: "root").map(\.senderID), ["charlie", "alice"])
        XCTAssertEqual(store.filterVisibleMessages(controlMessages).map(\.id), ["m3"])

        // 2. Independent manual per-user voice unmute override while bob remains ignored in chat.
        await store.setParticipantLocalMuted(id: "bob", muted: false)
        XCTAssertTrue(store.isParticipantIgnored("bob"))
        XCTAssertFalse(store.locallyMutedParticipantIDs.contains("bob"))
        XCTAssertTrue(store.socialPreference(for: "bob").ignoreVoiceUnmuteOverride)
        // Chat & PM remain suppressed even when voice is manually unmuted.
        XCTAssertEqual(store.chatMessages(for: "root").map(\.senderID), ["charlie", "alice"])
        XCTAssertEqual(store.filterVisibleMessages(controlMessages).map(\.id), ["m3"])

        // 3. Friend + custom note on charlie, then clearing note reverts display label.
        store.setParticipantFriend(id: "charlie", isFriend: true)
        XCTAssertEqual(store.setParticipantNote(id: "charlie", note: "Healer"), "Healer")
        XCTAssertTrue(store.isParticipantFriend("charlie"))
        XCTAssertEqual(store.displayLabel(for: "charlie", serverDisplayName: "Charlie"), "Charlie (Healer)")

        store.setParticipantNote(id: "charlie", note: "   ")
        XCTAssertNil(store.participantNote(for: "charlie"))
        XCTAssertEqual(store.displayLabel(for: "charlie", serverDisplayName: "Charlie"), "Charlie")

        // 4. Disconnect and reconnect via mirror URL sharing server_id -> state & unmute override persist.
        await store.disconnectFromServer()
        XCTAssertTrue(store.participantSocialPreferences.isEmpty)

        let mirrorBookmark = MumboServerBookmark(
            name: "Alpha Mirror",
            baseURLString: "http://127.0.0.1:9090",
            identity: "alice",
            displayName: "Alice"
        )
        await store.connect(to: mirrorBookmark)
        XCTAssertTrue(store.isParticipantIgnored("bob"))
        XCTAssertTrue(store.socialPreference(for: "bob").ignoreVoiceUnmuteOverride)
        XCTAssertFalse(store.locallyMutedParticipantIDs.contains("bob"))
        XCTAssertFalse(transport.locallyMutedParticipantIDsAtLastConnect.contains("bob"))
        XCTAssertTrue(store.isParticipantFriend("charlie"))

        // 5. Re-mute bob locally -> clears unmute override, mute replays on next join.
        await store.setParticipantLocalMuted(id: "bob", muted: true)
        XCTAssertFalse(store.socialPreference(for: "bob").ignoreVoiceUnmuteOverride)
        XCTAssertTrue(store.locallyMutedParticipantIDs.contains("bob"))

        // 6. Un-ignore bob -> restores unmuted voice and chat visibility.
        await store.setParticipantIgnored(id: "bob", isIgnored: false)
        XCTAssertFalse(store.isParticipantIgnored("bob"))
        XCTAssertFalse(store.locallyMutedParticipantIDs.contains("bob"))
        XCTAssertEqual(store.filterVisibleMessages(controlMessages).count, 3)

        // 7. Self cannot be ignored or suppressed.
        await store.setParticipantIgnored(id: "alice", isIgnored: true)
        XCTAssertFalse(store.isParticipantIgnored("alice"))
        XCTAssertFalse(store.shouldSuppressMessage(from: "alice"))
    }

    @MainActor
    func testUnignoringPreservesPreExistingManualLocalMuteAndServerSwitchIsolatesSocialState() async {
        let session = makeStubSession()
        let transport = MockVoiceTransport()
        let prefs = MumboPreferencesStore(
            userDefaults: defaults,
            participantAudioStorageKey: "mumbo.social.switch.audio",
            participantSocialStorageKey: "mumbo.social.switch.social"
        )
        let rootChannel = MumboChannel(
            id: "root",
            parentID: nil,
            name: "Root",
            position: 0,
            roomName: "mumbo-root",
            createdAt: "2026-01-01T00:00:00Z"
        )
        let encoder = JSONEncoder()
        SocialListsTestURLProtocol.handler = { request in
            let host = request.url?.host ?? ""
            let port = request.url?.port ?? 8080
            switch request.url?.path ?? "" {
            case "/api/v1/server":
                let serverID = (port == 8080) ? "srv-one" : "srv-two"
                let body = """
                {"server_id":"\(serverID)","name":"Server \(host):\(port)","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1}
                """.data(using: .utf8)!
                return (self.httpResponse(for: request, status: 200), body)
            case "/api/v1/channels":
                return (self.httpResponse(for: request, status: 200), try encoder.encode(ChannelsResponse(channels: [rootChannel])))
            case "/api/v1/presence":
                return (self.httpResponse(for: request, status: 200), try encoder.encode(PresenceResponse(participants: [])))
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
            bookmarksStorageKey: "mumbo.social.switch.bookmarks",
            recentServersStorageKey: "mumbo.social.switch.recents",
            presencePollInterval: .seconds(60),
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: session) }
        )

        let serverOne = MumboServerBookmark(name: "One", baseURLString: "http://127.0.0.1:8080", identity: "alice", displayName: "Alice")
        let serverTwo = MumboServerBookmark(name: "Two", baseURLString: "http://127.0.0.1:8081", identity: "alice", displayName: "Alice")

        await store.connect(to: serverOne)

        // Manually mute charlie first, then ignore, then un-ignore -> manual local mute is preserved.
        await store.setParticipantLocalMuted(id: "charlie", muted: true)
        await store.setParticipantIgnored(id: "charlie", isIgnored: true)
        XCTAssertTrue(store.locallyMutedParticipantIDs.contains("charlie"))
        await store.setParticipantIgnored(id: "charlie", isIgnored: false)
        XCTAssertFalse(store.isParticipantIgnored("charlie"))
        XCTAssertTrue(store.locallyMutedParticipantIDs.contains("charlie"))

        // Add friend & note on serverOne, then switch to serverTwo -> serverOne state must not leak.
        store.setParticipantFriend(id: "bob", isFriend: true)
        store.setParticipantNote(id: "bob", note: "Server One Friend")
        await store.connect(to: serverTwo)
        XCTAssertFalse(store.isParticipantFriend("bob"))
        XCTAssertNil(store.participantNote(for: "bob"))
        XCTAssertFalse(store.locallyMutedParticipantIDs.contains("charlie"))
    }
}
