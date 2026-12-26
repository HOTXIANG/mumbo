import Foundation
import Testing
@testable import MumboCore

private final class TypingMockURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let path: String
        let authorization: String?
        let cacheControl: String?
        let body: Data?
    }

    private static let lock = NSLock()
    private static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?
    private static var recorded: [RecordedRequest] = []

    static func install(handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)) {
        lock.lock()
        self.handler = handler
        self.recorded = []
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        self.handler = nil
        self.recorded = []
        lock.unlock()
    }

    static func requests() -> [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    private static func readBody(from request: URLRequest) -> Data? {
        if let httpBody = request.httpBody {
            return httpBody
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data.isEmpty ? nil : data
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let req = request
        let rec = RecordedRequest(
            method: req.httpMethod ?? "GET",
            path: req.url?.path ?? "",
            authorization: req.value(forHTTPHeaderField: "Authorization"),
            cacheControl: req.value(forHTTPHeaderField: "Cache-Control"),
            body: Self.readBody(from: req)
        )
        Self.lock.lock()
        Self.recorded.append(rec)
        let activeHandler = Self.handler
        Self.lock.unlock()

        guard let activeHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                let (response, data) = try activeHandler(req)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {}
}

private func makeTypingMockAPIClient(
    baseURL: URL = URL(string: "https://mumbo.example.test")!
) -> MumboAPIClient {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [TypingMockURLProtocol.self]
    let session = URLSession(configuration: config)
    return MumboAPIClient(baseURL: baseURL, session: session)
}

private func waitForTypingCondition(
    timeout: Duration = .seconds(3),
    interval: Duration = .milliseconds(5),
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(for: interval)
    }
    return await condition()
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ initial: Date) {
        self.current = initial
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock {
            current = current.addingTimeInterval(seconds)
        }
    }
}

private final class TypingEventStreamBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [AsyncThrowingStream<MumboServerEvent, Error>.Continuation] = []
    private var tokens: [String?] = []

    func append(token: String?, continuation: AsyncThrowingStream<MumboServerEvent, Error>.Continuation) {
        lock.withLock {
            tokens.append(token)
            continuations.append(continuation)
        }
    }

    func containsToken(_ token: String) -> Bool {
        lock.withLock { tokens.contains(token) }
    }

    func yield(_ event: MumboServerEvent) {
        let latest = lock.withLock { continuations.last }
        latest?.yield(event)
    }
}

@Suite("Typing indicator DTOs, SSE cursor stability, API client, and session store", .serialized)
struct TypingIndicatorTests {
    @Test("Codable round-trip and DM debug redaction")
    func dtoRoundTripAndDebugRedaction() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let request = SetTypingRequest(isTyping: true)
        let reqData = try encoder.encode(request)
        let reqJSON = try #require(String(data: reqData, encoding: .utf8))
        #expect(reqJSON.contains(#""is_typing":true"#))
        #expect(try decoder.decode(SetTypingRequest.self, from: reqData) == request)

        let status = TypingStatusResponse(
            scope: "direct",
            peerIdentity: "secret-peer",
            identity: "secret-sender",
            isTyping: true,
            expiresAt: "2026-12-26T00:00:06Z"
        )
        let statusDecoded = try decoder.decode(TypingStatusResponse.self, from: try encoder.encode(status))
        #expect(statusDecoded == status)
        let statusDebug = String(reflecting: status)
        #expect(!statusDebug.contains("secret-peer"))
        #expect(!statusDebug.contains("secret-sender"))
        #expect(statusDebug.contains("<redacted>"))

        let directPayload = TypingUpdatedPayload(
            scope: "direct",
            identity: "alice-id",
            peerIdentity: "bob-id",
            isTyping: true,
            expiresAt: "2026-12-26T00:00:06Z",
            updatedAt: "2026-12-26T00:00:00Z",
            displayName: "Alice Secret",
            hasAvatar: true,
            avatarETag: "etag-secret"
        )
        let payloadData = try encoder.encode(directPayload)
        let payloadDecoded = try decoder.decode(TypingUpdatedPayload.self, from: payloadData)
        #expect(payloadDecoded == directPayload)
        let directDebug = String(reflecting: directPayload)
        #expect(!directDebug.contains("alice-id"))
        #expect(!directDebug.contains("bob-id"))
        #expect(!directDebug.contains("Alice Secret"))
        #expect(!directDebug.contains("etag-secret"))
        #expect(directDebug.contains("<redacted>"))

        let channelPayload = TypingUpdatedPayload(
            scope: "channel",
            identity: "carol",
            channelID: "root",
            isTyping: true,
            expiresAt: "2026-12-26T00:00:06Z",
            updatedAt: "2026-12-26T00:00:00Z",
            displayName: "Carol"
        )
        let channelDebug = String(reflecting: channelPayload)
        #expect(channelDebug.contains("carol"))
        #expect(channelDebug.contains("Carol"))
    }

    @Test("SSE parser forwards typing payload and never advances public event ID")
    func sseParserForwardsTypingAndPreservesCursor() {
        var parser = MumboSSEEventParser()
        #expect(parser.feedLine("event: typing_updated") == nil)
        #expect(
            parser.feedLine(
                #"data: {"id":0,"timestamp":"2026-12-26T00:00:00Z","type":"typing_updated","channel_id":"root","identity":"alice","typing":{"scope":"channel","identity":"alice","channel_id":"root","is_typing":true,"expires_at":"2026-12-26T00:00:06Z","updated_at":"2026-12-26T00:00:00Z","display_name":"Alice","has_avatar":true,"avatar_etag":"abc123"}}"#
            ) == nil
        )
        let event = parser.feedLine("")
        #expect(event != nil)
        #expect(event?.type == "typing_updated")
        #expect(event?.typing?.scope == "channel")
        #expect(event?.typing?.identity == "alice")
        #expect(event?.typing?.channelID == "root")
        #expect(event?.typing?.isTyping == true)
        #expect(event?.typing?.displayName == "Alice")
        #expect(event?.typing?.hasAvatar == true)
        #expect(event?.typing?.avatarETag == "abc123")
        if let event {
            #expect(MumboDirectMessagePolicy.shouldAdvancePublicEventID(event) == false)
        }

        // Even a non-zero id on typing_updated must never advance Last-Event-ID.
        let syntheticWithID = MumboServerEvent(
            id: 999,
            type: "typing_updated",
            typing: event?.typing
        )
        #expect(MumboDirectMessagePolicy.shouldAdvancePublicEventID(syntheticWithID) == false)

        // EOF finishFrame() also forwards typing payload when SSE id: line is omitted.
        var eofParser = MumboSSEEventParser()
        #expect(
            eofParser.feedLine(
                #"data: {"timestamp":"2026-12-26T00:00:01Z","type":"typing_updated","typing":{"scope":"direct","identity":"bob","peer_identity":"me","is_typing":false,"updated_at":"2026-12-26T00:00:01Z"}}"#
            ) == nil
        )
        let eofEvent = eofParser.finishFrame()
        #expect(eofEvent?.id == nil)
        #expect(eofEvent?.typing?.scope == "direct")
        #expect(eofEvent?.typing?.peerIdentity == "me")
        #expect(eofEvent?.typing?.isTyping == false)
        if let eofEvent {
            #expect(MumboDirectMessagePolicy.shouldAdvancePublicEventID(eofEvent) == false)
        }
    }

    @Test("APIClient sends channel and direct typing POST requests with proper headers")
    func apiClientTypingRequests() async throws {
        defer { TypingMockURLProtocol.reset() }
        TypingMockURLProtocol.install { req in
            let url = req.url!
            let json: String
            if url.path.contains("/direct-messages/") {
                json = #"{"scope":"direct","peer_identity":"alice","identity":"me","is_typing":false}"#
            } else {
                json = #"{"scope":"channel","channel_id":"root","identity":"me","is_typing":true,"expires_at":"2026-12-26T00:00:06Z"}"#
            }
            let resp = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (resp, Data(json.utf8))
        }

        let client = makeTypingMockAPIClient()
        let chStatus = try await client.sendChannelTyping(channelID: "root", isTyping: true, bearerToken: "jwt-123")
        #expect(chStatus.scope == "channel")
        #expect(chStatus.isTyping == true)

        let dmStatus = try await client.sendDirectTyping(peerIdentity: "alice", isTyping: false, bearerToken: "jwt-123")
        #expect(dmStatus.scope == "direct")
        #expect(dmStatus.isTyping == false)

        let recorded = TypingMockURLProtocol.requests()
        #expect(recorded.count == 2)

        #expect(recorded[0].method == "POST")
        #expect(recorded[0].path == "/api/v1/channels/root/typing")
        #expect(recorded[0].authorization == "Bearer jwt-123")
        let chBody = try #require(recorded[0].body)
        #expect(try JSONDecoder().decode(SetTypingRequest.self, from: chBody).isTyping == true)

        #expect(recorded[1].method == "POST")
        #expect(recorded[1].path == "/api/v1/direct-messages/alice/typing")
        #expect(recorded[1].authorization == "Bearer jwt-123")
        #expect(recorded[1].cacheControl == "no-store")
        let dmBody = try #require(recorded[1].body)
        #expect(try JSONDecoder().decode(SetTypingRequest.self, from: dmBody).isTyping == false)
    }

    @Test("MumboTypingPolicy enforces fail-closed DM guard, TTL clamping, sort, and display-name chain")
    func typingPolicyRules() {
        let now = Date(timeIntervalSince1970: 1_798_243_200) // 2026-12-26T00:00:00Z
        let directFromAliceToMe = TypingUpdatedPayload(
            scope: "direct",
            identity: "alice",
            peerIdentity: "me",
            isTyping: true,
            updatedAt: "2026-12-26T00:00:00Z"
        )
        #expect(MumboTypingPolicy.isAuthorizedDirectTypingEvent(directFromAliceToMe, localIdentity: "me") == true)
        #expect(MumboTypingPolicy.isAuthorizedDirectTypingEvent(directFromAliceToMe, localIdentity: "alice") == true)
        #expect(MumboTypingPolicy.isAuthorizedDirectTypingEvent(directFromAliceToMe, localIdentity: "mallory") == false)
        #expect(MumboTypingPolicy.isAuthorizedDirectTypingEvent(directFromAliceToMe, localIdentity: nil) == false)
        #expect(MumboTypingPolicy.isAuthorizedDirectTypingEvent(directFromAliceToMe, localIdentity: "  ") == false)

        let missingPeer = TypingUpdatedPayload(
            scope: "direct",
            identity: "alice",
            peerIdentity: nil,
            isTyping: true,
            updatedAt: "2026-12-26T00:00:00Z"
        )
        #expect(MumboTypingPolicy.isAuthorizedDirectTypingEvent(missingPeer, localIdentity: "me") == false)

        let channelScope = TypingUpdatedPayload(
            scope: "channel",
            identity: "alice",
            channelID: "root",
            peerIdentity: "me",
            isTyping: true,
            updatedAt: "2026-12-26T00:00:00Z"
        )
        #expect(MumboTypingPolicy.isAuthorizedDirectTypingEvent(channelScope, localIdentity: "me") == false)

        // TTL clamping strictly to [2s, 10s], missing/invalid -> 6s.
        #expect(MumboTypingPolicy.clampedTTL(expiresAt: nil, now: now) == 6.0)
        #expect(MumboTypingPolicy.clampedTTL(expiresAt: "not-a-date", now: now) == 6.0)
        let tooShort = ISO8601DateFormatter().string(from: now.addingTimeInterval(0.2))
        let tooLong = ISO8601DateFormatter().string(from: now.addingTimeInterval(60.0))
        let valid = ISO8601DateFormatter().string(from: now.addingTimeInterval(5.0))
        #expect(MumboTypingPolicy.clampedTTL(expiresAt: tooShort, now: now) == 2.0)
        #expect(MumboTypingPolicy.clampedTTL(expiresAt: tooLong, now: now) == 10.0)
        #expect(abs(MumboTypingPolicy.clampedTTL(expiresAt: valid, now: now) - 5.0) < 0.001)

        // Deterministic sort: updatedAt DESC, displayName ASC (case-insensitive), identity ASC.
        let sorted = MumboTypingPolicy.sortParticipants([
            TypingParticipant(identity: "id-b", displayName: "bob", expiresAt: now.addingTimeInterval(6), updatedAt: now),
            TypingParticipant(identity: "id-a", displayName: "Alice", expiresAt: now.addingTimeInterval(6), updatedAt: now),
            TypingParticipant(identity: "id-c", displayName: "Charlie", expiresAt: now.addingTimeInterval(6), updatedAt: now.addingTimeInterval(2)),
        ])
        #expect(sorted.map(\.identity) == ["id-c", "id-a", "id-b"])

        // 5-step fallback chain: social alias -> payload -> profile/presence -> history -> identity.
        let presence = [
            PresenceParticipant(
                identity: "u1",
                displayName: "PresenceName",
                channelID: "root",
                roomName: "mumbo-root",
                joinedAt: "2026-12-26T00:00:00Z"
            )
        ]
        let profiles = [
            "u1": MumboUserProfile(userID: "u1", displayName: "ProfileName")
        ]
        let history = ["u1": "HistoryName"]
        #expect(
            MumboTypingPolicy.resolveDisplayName(
                identity: "u1",
                payloadDisplayName: "PayloadName",
                socialPreferences: ["u1": ParticipantSocialPreference(note: "AliasName")],
                userProfilesByID: profiles,
                presenceParticipants: presence,
                historySenderNames: history
            ) == "PayloadName (AliasName)"
        )
        #expect(
            MumboTypingPolicy.resolveDisplayName(
                identity: "u1",
                payloadDisplayName: "PayloadName",
                userProfilesByID: profiles,
                presenceParticipants: presence,
                historySenderNames: history
            ) == "PayloadName"
        )
        #expect(
            MumboTypingPolicy.resolveDisplayName(
                identity: "u1",
                payloadDisplayName: nil,
                userProfilesByID: profiles,
                presenceParticipants: presence,
                historySenderNames: history
            ) == "ProfileName"
        )
        #expect(
            MumboTypingPolicy.resolveDisplayName(
                identity: "u1",
                payloadDisplayName: nil,
                presenceParticipants: presence,
                historySenderNames: history
            ) == "PresenceName"
        )
        #expect(
            MumboTypingPolicy.resolveDisplayName(
                identity: "u1",
                payloadDisplayName: nil,
                historySenderNames: history
            ) == "HistoryName"
        )
        #expect(MumboTypingPolicy.resolveDisplayName(identity: "u1") == "u1")
    }

    @Test("Session store handles typing isolation, suppression, auto-clear, TTL expiry, and disconnect wipe")
    @MainActor
    func sessionStoreReactiveTypingLifecycle() async throws {
        defer { TypingMockURLProtocol.reset() }
        TypingMockURLProtocol.install { req in
            let url = req.url!
            let json: String
            switch (req.httpMethod, url.path) {
            case ("GET", "/api/v1/server"):
                json = #"{"server_id":"srv-typing","name":"Demo","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}"#
            case ("GET", "/api/v1/channels"):
                json = #"{"channels":[{"id":"root","parent_id":null,"name":"Lobby","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-26T00:00:00Z"}]}"#
            case ("GET", "/api/v1/presence"):
                json = #"{"participants":[{"identity":"alice","display_name":"Alice Live","channel_id":"root","room_name":"mumbo-root","is_muted":false,"joined_at":"2026-12-26T00:00:00Z"}]}"#
            default:
                json = #"{}"#
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(json.utf8))
        }

        let start = Date(timeIntervalSince1970: 1_798_243_200) // 2026-12-26T00:00:00Z
        let clock = MutableClock(start)
        let streamBox = TypingEventStreamBox()
        let suite = "TypingIndicatorTests.reactive.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MumboSessionStore(
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            presencePollInterval: .seconds(60),
            authenticatedEventStreamFactory: { _, _, bearerToken in
                AsyncThrowingStream { continuation in
                    streamBox.append(token: bearerToken, continuation: continuation)
                }
            },
            apiClientFactory: { makeTypingMockAPIClient(baseURL: $0) },
            typingClock: { clock.now() }
        )

        let bookmark = MumboServerBookmark(
            name: "Demo",
            baseURLString: "https://mumbo.example.test",
            identity: "me",
            displayName: "Me"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        store.setActiveJoinToken("jwt-typing")
        #expect(await waitForTypingCondition { streamBox.containsToken("jwt-typing") })

        // Self-echo is ignored.
        streamBox.yield(
            MumboServerEvent(
                id: 0,
                type: "typing_updated",
                channelID: "root",
                identity: "me",
                typing: TypingUpdatedPayload(
                    scope: "channel",
                    identity: "me",
                    channelID: "root",
                    isTyping: true,
                    updatedAt: "2026-12-26T00:00:00Z",
                    displayName: "Me"
                )
            )
        )

        // Channel typer resolved via presence when payload display_name is absent.
        streamBox.yield(
            MumboServerEvent(
                id: 0,
                type: "typing_updated",
                channelID: "root",
                identity: "alice",
                typing: TypingUpdatedPayload(
                    scope: "channel",
                    identity: "alice",
                    channelID: "root",
                    isTyping: true,
                    expiresAt: "2026-12-26T00:00:05Z",
                    updatedAt: "2026-12-26T00:00:00Z"
                )
            )
        )

        // Unauthorized third-party DM typing event is rejected fail-closed.
        streamBox.yield(
            MumboServerEvent(
                id: 0,
                type: "typing_updated",
                typing: TypingUpdatedPayload(
                    scope: "direct",
                    identity: "eve",
                    peerIdentity: "bob",
                    isTyping: true,
                    updatedAt: "2026-12-26T00:00:00Z",
                    displayName: "Eve"
                )
            )
        )

        // Authorized DM typing event from alice -> me is stored under peer "alice".
        streamBox.yield(
            MumboServerEvent(
                id: 0,
                type: "typing_updated",
                typing: TypingUpdatedPayload(
                    scope: "direct",
                    identity: "alice",
                    peerIdentity: "me",
                    isTyping: true,
                    expiresAt: "2026-12-26T00:00:05Z",
                    updatedAt: "2026-12-26T00:00:00Z",
                    displayName: "Alice DM"
                )
            )
        )

        #expect(await waitForTypingCondition {
            store.typingParticipants(forChannel: "root").count == 1
                && store.typingParticipants(forDirectPeer: "alice").count == 1
        })
        #expect(store.typingParticipants(forChannel: "root").first?.displayName == "Alice Live")
        #expect(store.typingParticipants(forDirectPeer: "alice").first?.displayName == "Alice DM")
        #expect(store.typingParticipants(forDirectPeer: "eve").isEmpty)
        #expect(store.typingParticipants(forDirectPeer: "bob").isEmpty)
        #expect(store.typingParticipants(forChannel: "other").isEmpty)

        // Incoming channel message from alice auto-clears channel typing (without touching DM).
        streamBox.yield(
            MumboServerEvent(
                id: 1,
                type: "message_created",
                channelID: "root",
                message: MumboMessage(
                    id: "m1",
                    seq: 1,
                    clientMsgID: "11111111-1111-4111-8111-111111111111",
                    scope: .channel,
                    channelID: "root",
                    senderIdentity: "alice",
                    senderDisplayName: "Alice Live",
                    body: "hello",
                    createdAt: "2026-12-26T00:00:01Z"
                )
            )
        )
        #expect(await waitForTypingCondition {
            store.typingParticipants(forChannel: "root").isEmpty
        })
        #expect(store.typingParticipants(forDirectPeer: "alice").count == 1)

        // Local ignore immediately prunes active typing entry.
        store.setParticipantIgnored(id: "alice", ignored: true)
        #expect(store.typingParticipants(forDirectPeer: "alice").isEmpty)
        store.setParticipantIgnored(id: "alice", ignored: false)

        // Re-add DM typer and verify clock-based TTL expiry.
        streamBox.yield(
            MumboServerEvent(
                id: 0,
                type: "typing_updated",
                typing: TypingUpdatedPayload(
                    scope: "direct",
                    identity: "alice",
                    peerIdentity: "me",
                    isTyping: true,
                    expiresAt: "2026-12-26T00:00:05Z",
                    updatedAt: "2026-12-26T00:00:00Z",
                    displayName: "Alice DM"
                )
            )
        )
        #expect(await waitForTypingCondition {
            store.typingParticipants(forDirectPeer: "alice").count == 1
        })
        clock.advance(by: 6.0)
        #expect(store.typingParticipants(forDirectPeer: "alice").isEmpty)

        // Already-expired payload (expires_at <= now) is rejected/removed, matching #627.
        streamBox.yield(
            MumboServerEvent(
                id: 0,
                type: "typing_updated",
                typing: TypingUpdatedPayload(
                    scope: "direct",
                    identity: "alice",
                    peerIdentity: "me",
                    isTyping: true,
                    expiresAt: "2026-12-26T00:00:05Z",
                    updatedAt: "2026-12-26T00:00:00Z",
                    displayName: "Alice DM"
                )
            )
        )
        #expect(store.typingParticipants(forDirectPeer: "alice").isEmpty)

        // Re-add channel typer, then verify disconnect wipes all typing state.
        streamBox.yield(
            MumboServerEvent(
                id: 0,
                type: "typing_updated",
                channelID: "root",
                identity: "alice",
                typing: TypingUpdatedPayload(
                    scope: "channel",
                    identity: "alice",
                    channelID: "root",
                    isTyping: true,
                    updatedAt: "2026-12-26T00:00:06Z",
                    displayName: "Alice Live"
                )
            )
        )
        #expect(await waitForTypingCondition {
            !store.typingParticipantsByChannel.isEmpty
        })
        await store.disconnectFromServer()
        #expect(store.typingParticipantsByChannel.isEmpty)
        #expect(store.directTypingParticipantsByPeer.isEmpty)
    }

    @Test("Composer typing emitter sends immediate true, heartbeats, and stops on switch/idle/explicit stop")
    @MainActor
    func composerTypingEmitterCadence() async throws {
        defer { TypingMockURLProtocol.reset() }
        TypingMockURLProtocol.install { req in
            let url = req.url!
            let json: String
            switch (req.httpMethod, url.path) {
            case ("GET", "/api/v1/server"):
                json = #"{"server_id":"srv-emit","name":"Demo","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":2}"#
            case ("GET", "/api/v1/channels"):
                json = #"{"channels":[{"id":"root","parent_id":null,"name":"Lobby","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-26T00:00:00Z"},{"id":"dev","parent_id":null,"name":"Dev","description":"","position":1,"max_users":0,"room_name":"mumbo-dev","created_at":"2026-12-26T00:00:00Z"}]}"#
            case ("GET", "/api/v1/presence"):
                json = #"{"participants":[]}"#
            case ("POST", "/api/v1/channels/root/typing"):
                json = #"{"scope":"channel","channel_id":"root","identity":"me","is_typing":true}"#
            case ("POST", "/api/v1/direct-messages/alice/typing"):
                json = #"{"scope":"direct","peer_identity":"alice","identity":"me","is_typing":true}"#
            default:
                json = #"{}"#
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (resp, Data(json.utf8))
        }

        let suite = "TypingIndicatorTests.emitter.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MumboSessionStore(
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            presencePollInterval: .seconds(60),
            authenticatedEventStreamFactory: { _, _, _ in AsyncThrowingStream { _ in } },
            apiClientFactory: { makeTypingMockAPIClient(baseURL: $0) },
            typingHeartbeatInterval: .milliseconds(60),
            typingIdleTimeout: .milliseconds(250)
        )

        let bookmark = MumboServerBookmark(
            name: "Demo",
            baseURLString: "https://mumbo.example.test",
            identity: "me",
            displayName: "Me"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        store.setActiveJoinToken("jwt-emitter")

        // Immediate true -> heartbeat refresh -> idle false.
        store.reportChannelComposerTyping(channelID: "root", isTyping: true)
        #expect(await waitForTypingCondition {
            let posts = TypingMockURLProtocol.requests().filter { $0.path == "/api/v1/channels/root/typing" }
            let trueCount = posts.filter {
                guard let body = $0.body,
                      let req = try? JSONDecoder().decode(SetTypingRequest.self, from: body) else { return false }
                return req.isTyping
            }.count
            let falseCount = posts.filter {
                guard let body = $0.body,
                      let req = try? JSONDecoder().decode(SetTypingRequest.self, from: body) else { return false }
                return !req.isTyping
            }.count
            return trueCount >= 2 && falseCount >= 1
        })

        // DM start -> immediate stop on switch to channel.
        store.reportDirectComposerTyping(peerIdentity: "alice", isTyping: true)
        #expect(await waitForTypingCondition {
            TypingMockURLProtocol.requests().contains {
                $0.path == "/api/v1/direct-messages/alice/typing" && $0.cacheControl == "no-store"
            }
        })
        store.stopOutboundTyping()
        #expect(await waitForTypingCondition {
            let dmPosts = TypingMockURLProtocol.requests().filter {
                $0.path == "/api/v1/direct-messages/alice/typing"
            }
            return dmPosts.contains {
                guard let body = $0.body,
                      let req = try? JSONDecoder().decode(SetTypingRequest.self, from: body) else { return false }
                return !req.isTyping
            }
        })

        // Repeated stop when inactive must not spam redundant POSTs.
        let countAfterStop = TypingMockURLProtocol.requests().filter {
            $0.path.hasSuffix("/typing")
        }.count
        store.stopOutboundTyping()
        try? await Task.sleep(for: .milliseconds(50))
        let countAfterRedundantStop = TypingMockURLProtocol.requests().filter {
            $0.path.hasSuffix("/typing")
        }.count
        #expect(countAfterRedundantStop == countAfterStop)
    }
}
