import Foundation
import XCTest
@testable import MumboCore

private final class DistributedNodesMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    private static let lock = NSLock()
    private static var handler: Handler?
    private static var recordedRequests: [URLRequest] = []

    static func install(_ newHandler: @escaping Handler) {
        lock.lock()
        defer { lock.unlock() }
        handler = newHandler
        recordedRequests = []
    }

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        handler = nil
        recordedRequests = []
    }

    static func requests() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.recordedRequests.append(request)
        let current = Self.handler
        Self.lock.unlock()

        guard let current else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        do {
            let (response, data) = try current(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class DistributedNodesModelsTests: XCTestCase {
    override func tearDown() {
        DistributedNodesMockURLProtocol.reset()
        super.tearDown()
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DistributedNodesMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func jsonResponse(url: URL, status: Int = 200, body: String) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
        )!
        return (response, Data(body.utf8))
    }

    func testLegacyPayloadsDecodeWithoutNodeFields() throws {
        let channelJSON = """
        {
          "id": "lobby",
          "parent_id": "root",
          "name": "Lobby",
          "description": "General voice",
          "position": 1,
          "max_users": 0,
          "room_name": "mumbo-lobby",
          "created_at": "2026-01-01T00:00:00Z"
        }
        """
        let channel = try JSONDecoder().decode(MumboChannel.self, from: Data(channelJSON.utf8))
        XCTAssertNil(channel.voiceNodeID)
        XCTAssertNil(channel.streamNodeID)
        XCTAssertNil(channel.normalizedVoiceNodeID)
        XCTAssertNil(channel.normalizedStreamNodeID)

        let joinJSON = """
        {
          "url": "wss://node-a.example.invalid",
          "token": "eyJhbGciOi.payload.sig",
          "channel_id": "lobby",
          "room_name": "mumbo-lobby",
          "identity": "alice",
          "display_name": "Alice",
          "expires_at": "2030-01-01T00:00:00Z"
        }
        """
        let join = try JSONDecoder().decode(JoinTokenResponse.self, from: Data(joinJSON.utf8))
        XCTAssertFalse(join.isStreamSplit)
        XCTAssertNil(join.voiceNodeID)
        XCTAssertNil(join.streamNodeID)
        XCTAssertNil(join.effectiveLiveRoomName)

        let liveJSON = """
        {
          "channel_id": "lobby",
          "room_name": "mumbo-lobby",
          "e2ee_enabled": false,
          "whip_available": true,
          "max_concurrent_streams": 2,
          "active_count": 0,
          "streams": []
        }
        """
        let live = try JSONDecoder().decode(ChannelLiveStateResponse.self, from: Data(liveJSON.utf8))
        XCTAssertFalse(live.meta.isStreamSplit)
        XCTAssertNil(live.meta.splitBadgeLabel)
    }

    func testSplitNodePayloadsDecodeAndFormatBadge() throws {
        let joinJSON = """
        {
          "url": "wss://voice-eu.example.invalid",
          "token": "eyJhbGciOi.voice.sig",
          "channel_id": "stage",
          "room_name": "mumbo-stage",
          "identity": "alice",
          "display_name": "Alice",
          "voice_node_id": "voice-eu",
          "voice_node_region": "eu-west",
          "stream_node_id": "egress-eu",
          "stream_node_region": "eu-central",
          "stream_split": true,
          "live_room_name": "mumbo-live-stage",
          "expires_at": "2030-01-01T00:00:00Z"
        }
        """
        let join = try JSONDecoder().decode(JoinTokenResponse.self, from: Data(joinJSON.utf8))
        XCTAssertTrue(join.isStreamSplit)
        XCTAssertEqual(join.voiceNodeID, "voice-eu")
        XCTAssertEqual(join.voiceNodeRegion, "eu-west")
        XCTAssertEqual(join.streamNodeID, "egress-eu")
        XCTAssertEqual(join.streamNodeRegion, "eu-central")
        XCTAssertEqual(join.effectiveLiveRoomName, "mumbo-live-stage")

        let liveJSON = """
        {
          "channel_id": "stage",
          "room_name": "mumbo-stage",
          "voice_node_id": "voice-eu",
          "stream_node_id": "egress-eu",
          "stream_node_region": "eu-central",
          "stream_split": true,
          "e2ee_enabled": false,
          "whip_available": true,
          "max_concurrent_streams": 2,
          "active_count": 1,
          "streams": []
        }
        """
        let live = try JSONDecoder().decode(ChannelLiveStateResponse.self, from: Data(liveJSON.utf8))
        XCTAssertTrue(live.meta.isStreamSplit)
        XCTAssertEqual(live.meta.splitBadgeLabel, "Stream · eu-central")
    }

    func testUpdateChannelRequestDiffEmitsNodeChangesAndClears() throws {
        let original = MumboChannel(
            id: "stage",
            parentID: "root",
            name: "Stage",
            description: "Main stage",
            position: 0,
            maxUsers: 0,
            roomName: "mumbo-stage",
            createdAt: "2026-01-01T00:00:00Z",
            voiceNodeID: "voice-a",
            streamNodeID: "stream-b"
        )

        let unchanged = try UpdateChannelRequest.diff(
            original: original,
            allChannels: [original],
            name: "Stage",
            description: "Main stage",
            position: 0,
            maxUsers: 0,
            parentID: "root",
            temporary: false,
            passwordAction: .keep,
            voiceNodeID: .some("voice-a"),
            streamNodeID: .some("stream-b")
        )
        XCTAssertTrue(unchanged.isEmpty)

        let ignored = try UpdateChannelRequest.diff(
            original: original,
            allChannels: [original],
            name: "Stage",
            description: "Main stage",
            position: 0,
            maxUsers: 0,
            parentID: "root",
            temporary: false,
            passwordAction: .keep
        )
        XCTAssertTrue(ignored.isEmpty)

        let cleared = try UpdateChannelRequest.diff(
            original: original,
            allChannels: [original],
            name: "Stage",
            description: "Main stage",
            position: 0,
            maxUsers: 0,
            parentID: "root",
            temporary: false,
            passwordAction: .keep,
            voiceNodeID: .some(""),
            streamNodeID: .some("stream-c")
        )
        XCTAssertFalse(cleared.isEmpty)
        XCTAssertEqual(cleared.voiceNodeID, "")
        XCTAssertEqual(cleared.streamNodeID, "stream-c")

        let encoded = try JSONEncoder().encode(cleared)
        let dict = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        XCTAssertEqual(dict?["voice_node_id"] as? String, "")
        XCTAssertEqual(dict?["stream_node_id"] as? String, "stream-c")
    }

    func testSecretRedactionOnNodeAndLiveTokenDTOs() {
        let create = CreateMediaNodeRequest(
            id: "eu-1",
            name: "EU West",
            region: "eu-west",
            wsURL: "wss://eu.example.invalid/livekit?token=super-secret-query",
            apiKey: "LK_API_KEY_RAW",
            apiSecret: "SUPER_SECRET_VALUE",
            capabilities: [.voice, .stream]
        )
        XCTAssertFalse(create.description.contains("SUPER_SECRET_VALUE"))
        XCTAssertFalse(create.description.contains("LK_API_KEY_RAW"))
        XCTAssertFalse(create.description.contains("super-secret-query"))
        XCTAssertTrue(create.debugDescription.contains("[REDACTED]"))

        let update = UpdateMediaNodeRequest(name: "EU West 2", apiKey: "NEW_KEY", apiSecret: "NEW_SECRET")
        XCTAssertFalse(update.description.contains("NEW_SECRET"))
        XCTAssertFalse(update.description.contains("NEW_KEY"))

        let token = LiveStreamTokenResponse(
            url: "wss://stream.example.invalid?access_token=raw-jwt",
            token: "eyJhbGciOi.secret.signature",
            channelID: "stage",
            roomName: "mumbo-live-stage",
            streamNodeID: "egress-eu",
            streamNodeRegion: "eu-central",
            role: .broadcaster,
            identity: "alice",
            displayName: "Alice",
            expiresAt: "2030-01-01T00:00:00Z"
        )
        XCTAssertFalse(token.description.contains("eyJhbGciOi.secret.signature"))
        XCTAssertFalse(token.description.contains("raw-jwt"))
        XCTAssertTrue(token.debugDescription.contains("[REDACTED]"))
    }

    func testAPIClientLiveTokenAndAdminNodesEndpoints() async throws {
        let baseURL = URL(string: "https://control.example.invalid")!
        let client = MumboAPIClient(baseURL: baseURL, session: makeSession())

        DistributedNodesMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "POST", path == "/api/v1/channels/stage/live/token" {
                XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer voice-jwt")
                return self.jsonResponse(
                    url: request.url!,
                    body: """
                    {
                      "url": "wss://egress.example.invalid",
                      "token": "live-jwt",
                      "channel_id": "stage",
                      "room_name": "mumbo-live-stage",
                      "stream_node_id": "egress-1",
                      "stream_node_region": "us-east",
                      "role": "viewer",
                      "identity": "alice",
                      "display_name": "Alice",
                      "expires_at": "2030-01-01T00:00:00Z",
                      "token_ttl_seconds": 3600,
                      "server_time": "2026-12-27T00:00:00Z"
                    }
                    """
                )
            }
            if request.httpMethod == "GET", path == "/api/v1/admin/nodes" {
                XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
                return self.jsonResponse(
                    url: request.url!,
                    body: """
                    {
                      "items": [
                        {
                          "id": "default",
                          "name": "Default Node",
                          "region": "local",
                          "ws_url": "wss://voice.example.invalid",
                          "has_api_key": true,
                          "api_key_hint": "dev...key",
                          "has_api_secret": true,
                          "capabilities": ["voice", "stream"],
                          "enabled": true,
                          "is_default": true,
                          "priority": 100,
                          "max_rooms": 0,
                          "health_status": "healthy",
                          "health_latency_ms": 12,
                          "created_at": "2026-01-01T00:00:00Z",
                          "updated_at": "2026-01-01T00:00:00Z"
                        }
                      ]
                    }
                    """
                )
            }
            if request.httpMethod == "POST", path == "/api/v1/admin/nodes/default/probe" {
                return self.jsonResponse(
                    url: request.url!,
                    body: """
                    {
                      "node_id": "default",
                      "status": "healthy",
                      "latency_ms": 9,
                      "room_count": 3,
                      "probed_at": "2026-12-27T00:00:00Z"
                    }
                    """
                )
            }
            return self.jsonResponse(
                url: request.url!,
                status: 409,
                body: #"{"error":{"code":"stream_not_split","message":"Channel live stream is not split"}}"#
            )
        }

        let liveToken = try await client.requestLiveJoinToken(channelID: "stage", role: .viewer, bearerToken: "voice-jwt")
        XCTAssertEqual(liveToken.streamNodeID, "egress-1")
        XCTAssertEqual(liveToken.roomName, "mumbo-live-stage")

        let nodes = try await client.adminListMediaNodes(bearerToken: "admin-token")
        XCTAssertEqual(nodes.count, 1)
        XCTAssertEqual(nodes[0].id, "default")
        XCTAssertEqual(nodes[0].apiKeyHint, "dev...key")

        let probe = try await client.adminProbeMediaNode(id: "default", bearerToken: "admin-token")
        XCTAssertEqual(probe.status, .healthy)
        XCTAssertEqual(probe.roomCount, 3)

        do {
            _ = try await client.requestLiveJoinToken(channelID: "unsplit", role: .viewer, bearerToken: "voice-jwt")
            XCTFail("Expected 409 stream_not_split")
        } catch let error as MumboAPIError {
            XCTAssertTrue(error.isStreamNotSplit)
        }
    }

    @MainActor
    func testSessionStoreCrossNodeSwitchForcesColdAndIsolatesSplitStreamFailure() async throws {
        let baseURL = URL(string: "https://control.example.invalid")!
        let channelA = MumboChannel(id: "ch-a", parentID: "root", name: "Alpha", roomName: "mumbo-ch-a", allowScreenShare: true, createdAt: "2026-01-01T00:00:00Z", voiceNodeID: "node-a", streamNodeID: "egress-b")
        let channelB = MumboChannel(id: "ch-b", parentID: "root", name: "Beta", roomName: "mumbo-ch-b", allowScreenShare: true, createdAt: "2026-01-01T00:00:00Z", voiceNodeID: "node-b")
        let channelC = MumboChannel(id: "ch-c", parentID: "root", name: "Gamma", roomName: "mumbo-ch-c", allowScreenShare: true, createdAt: "2026-01-01T00:00:00Z", voiceNodeID: "node-a", streamNodeID: "egress-c")

        let encoder = JSONEncoder()
        DistributedNodesMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" {
                let info = MumboServerInfo(
                    name: "Synth",
                    version: "1.0.0",
                    protocolVersion: "1",
                    livekitURL: "wss://node-a.example.invalid",
                    rootChannelID: "root",
                    channelCount: 3,
                    serverID: "srv-synth"
                )
                let data = try encoder.encode(info)
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, data)
            }
            if path == "/api/v1/channels" {
                let data = try encoder.encode(ChannelsResponse(channels: [channelA, channelB, channelC]))
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, data)
            }
            if path == "/api/v1/presence" {
                return self.jsonResponse(url: request.url!, body: #"{"participants":[]}"#)
            }
            if path == "/api/v1/channels/ch-a/token" {
                return self.jsonResponse(url: request.url!, body: """
                {"url":"wss://node-a.example.invalid","token":"tok-a","channel_id":"ch-a","room_name":"mumbo-ch-a","identity":"alice","display_name":"Alice","voice_node_id":"node-a","voice_node_region":"us-west","stream_node_id":"egress-b","stream_node_region":"us-east","stream_split":true,"live_room_name":"mumbo-live-ch-a","expires_at":"2030-01-01T00:00:00Z"}
                """)
            }
            if path == "/api/v1/channels/ch-c/token" {
                return self.jsonResponse(url: request.url!, body: """
                {"url":"wss://node-a.example.invalid","token":"tok-c","channel_id":"ch-c","room_name":"mumbo-ch-c","identity":"alice","display_name":"Alice","voice_node_id":"node-a","voice_node_region":"us-west","stream_node_id":"egress-c","stream_node_region":"eu-west","stream_split":true,"live_room_name":"mumbo-live-ch-c","expires_at":"2030-01-01T00:00:00Z"}
                """)
            }
            if path == "/api/v1/channels/ch-b/token" {
                return self.jsonResponse(url: request.url!, body: """
                {"url":"wss://node-b.example.invalid","token":"tok-b","channel_id":"ch-b","room_name":"mumbo-ch-b","identity":"alice","display_name":"Alice","voice_node_id":"node-b","voice_node_region":"ap-east","stream_node_id":"node-b","stream_node_region":"ap-east","stream_split":false,"expires_at":"2030-01-01T00:00:00Z"}
                """)
            }
            if path == "/api/v1/channels/ch-a/live/token" {
                let rawBody: Data = {
                    if let body = request.httpBody { return body }
                    guard let stream = request.httpBodyStream else { return Data() }
                    stream.open()
                    defer { stream.close() }
                    var collected = Data()
                    var buffer = [UInt8](repeating: 0, count: 1024)
                    while stream.hasBytesAvailable {
                        let read = stream.read(&buffer, maxLength: buffer.count)
                        if read <= 0 { break }
                        collected.append(buffer, count: read)
                    }
                    return collected
                }()
                let bodyText = String(data: rawBody, encoding: .utf8) ?? ""
                let role = bodyText.contains("broadcaster") ? "broadcaster" : "viewer"
                return self.jsonResponse(url: request.url!, body: """
                {"url":"wss://egress-b.example.invalid","token":"live-tok-b-\(role)","channel_id":"ch-a","room_name":"mumbo-live-ch-a","stream_node_id":"egress-b","stream_node_region":"us-east","role":"\(role)","identity":"alice","display_name":"Alice","expires_at":"2030-01-01T00:00:00Z","token_ttl_seconds":3600,"server_time":"2026-12-27T00:00:00Z"}
                """)
            }
            if path == "/api/v1/channels/ch-c/live/token" {
                return self.jsonResponse(url: request.url!, body: """
                {"url":"wss://egress-c.example.invalid","token":"live-tok-c","channel_id":"ch-c","room_name":"mumbo-live-ch-c","stream_node_id":"egress-c","stream_node_region":"eu-west","role":"viewer","identity":"alice","display_name":"Alice","expires_at":"2030-01-01T00:00:00Z","token_ttl_seconds":3600,"server_time":"2026-12-27T00:00:00Z"}
                """)
            }
            if path.hasSuffix("/live") {
                return self.jsonResponse(url: request.url!, body: #"{"channel_id":"ch-a","room_name":"mumbo-ch-a","e2ee_enabled":false,"whip_available":true,"max_concurrent_streams":2,"active_count":0,"streams":[]}"#)
            }
            return self.jsonResponse(url: request.url!, body: #"{}"#)
        }

        let transport = MockVoiceTransport()
        let defaults = UserDefaults(suiteName: "DistributedNodesModelsTests.\(UUID().uuidString)")!
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let session = makeSession()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            preferences: prefs,
            presencePollInterval: .seconds(3600),
            eventStreamFactory: { _, _ in AsyncThrowingStream { $0.finish() } },
            apiClientFactory: { _ in MumboAPIClient(baseURL: baseURL, session: session) }
        )

        let bookmark = MumboServerBookmark(
            name: "Synth",
            baseURLString: baseURL.absoluteString,
            identity: "alice",
            displayName: "Alice"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)

        // 1. Join split channel A with simulated Node B failure -> Voice stays connected!
        transport.nextSplitStreamConnectError = URLError(.cannotConnectToHost)
        await store.joinChannel(channelA, isUserInitiated: true)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(store.connectionState, .connected(roomName: "mumbo-ch-a"))
        XCTAssertEqual(store.splitStreamState.status, .failed)
        XCTAssertNotNil(store.splitStreamError)

        // 2. Retry succeeds without dropping Voice.
        await store.retrySplitStreamConnection()
        XCTAssertEqual(store.splitStreamState.status, .connected)
        XCTAssertNil(store.splitStreamError)
        XCTAssertEqual(transport.lastSplitStreamToken?.role, .viewer)

        // 3. Starting screen share upgrades split token to broadcaster.
        let shared = await store.setScreenShareEnabled(true)
        XCTAssertTrue(shared)
        XCTAssertEqual(transport.lastSplitStreamToken?.role, .broadcaster)

        // 4. Same-origin voice switch A -> C with different stream node stays warm and reconnects secondary room.
        await store.joinChannel(channelC, isUserInitiated: true)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(transport.lastPreserveAudioSession, true)
        XCTAssertEqual(transport.lastSplitStreamToken?.streamNodeID, "egress-c")

        // 5. Cross-origin switch C (node-a) -> B (node-b) forces cold switch & tears down secondary room.
        await store.joinChannel(channelB, isUserInitiated: true)
        XCTAssertEqual(store.connectionState, .connected(roomName: "mumbo-ch-b"))
        XCTAssertEqual(transport.lastPreserveAudioSession, false)
        XCTAssertEqual(store.splitStreamState.status, .disconnected)
        XCTAssertFalse(store.isActiveChannelStreamSplit)

        // 6. Leave disconnects cleanly.
        let disconnectsBefore = transport.splitStreamDisconnectCallCount
        await store.leaveChannel()
        XCTAssertGreaterThan(transport.splitStreamDisconnectCallCount, disconnectsBefore)
    }

    @MainActor
    func testMidSessionSplitStreamDisconnectPropagatesErrorAndRetryClears() async throws {
        let baseURL = URL(string: "https://control.example.invalid")!
        let channelA = MumboChannel(
            id: "ch-a",
            parentID: "root",
            name: "Alpha",
            roomName: "mumbo-ch-a",
            allowScreenShare: true,
            createdAt: "2026-01-01T00:00:00Z",
            voiceNodeID: "node-a",
            streamNodeID: "egress-b"
        )
        let encoder = JSONEncoder()
        DistributedNodesMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" {
                let info = MumboServerInfo(
                    name: "Synth",
                    version: "1.0.0",
                    protocolVersion: "1",
                    livekitURL: "wss://node-a.example.invalid",
                    rootChannelID: "root",
                    channelCount: 1,
                    serverID: "srv-synth"
                )
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, try encoder.encode(info))
            }
            if path == "/api/v1/channels" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, try encoder.encode(ChannelsResponse(channels: [channelA])))
            }
            if path == "/api/v1/presence" {
                return self.jsonResponse(url: request.url!, body: #"{"participants":[]}"#)
            }
            if path == "/api/v1/channels/ch-a/token" {
                return self.jsonResponse(url: request.url!, body: """
                {"url":"wss://node-a.example.invalid","token":"tok-a","channel_id":"ch-a","room_name":"mumbo-ch-a","identity":"alice","display_name":"Alice","voice_node_id":"node-a","voice_node_region":"us-west","stream_node_id":"egress-b","stream_node_region":"eu-central","stream_split":true,"live_room_name":"mumbo-live-ch-a","expires_at":"2030-01-01T00:00:00Z"}
                """)
            }
            if path == "/api/v1/channels/ch-a/live/token" {
                return self.jsonResponse(url: request.url!, body: """
                {"url":"wss://egress-b.example.invalid","token":"live-tok-b","channel_id":"ch-a","room_name":"mumbo-live-ch-a","stream_node_id":"egress-b","stream_node_region":"eu-central","role":"viewer","identity":"alice","display_name":"Alice","expires_at":"2030-01-01T00:00:00Z","token_ttl_seconds":3600,"server_time":"2026-12-27T00:00:00Z"}
                """)
            }
            if path.hasSuffix("/live") {
                return self.jsonResponse(url: request.url!, body: #"{"channel_id":"ch-a","room_name":"mumbo-ch-a","e2ee_enabled":false,"whip_available":true,"max_concurrent_streams":2,"active_count":0,"streams":[]}"#)
            }
            return self.jsonResponse(url: request.url!, body: #"{}"#)
        }

        let transport = MockVoiceTransport()
        let defaults = UserDefaults(suiteName: "DistributedNodesModelsTests.mid.\(UUID().uuidString)")!
        let session = makeSession()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            preferences: MumboPreferencesStore(userDefaults: defaults),
            presencePollInterval: .seconds(3600),
            eventStreamFactory: { _, _ in AsyncThrowingStream { $0.finish() } },
            apiClientFactory: { _ in MumboAPIClient(baseURL: baseURL, session: session) }
        )

        await store.connect(
            to: MumboServerBookmark(name: "Synth", baseURLString: baseURL.absoluteString, identity: "alice", displayName: "Alice"),
            autoJoinRoot: false
        )
        await store.joinChannel(channelA, isUserInitiated: true)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(store.splitStreamState.status, .connected)
        XCTAssertNil(store.splitStreamError)

        // Mid-session disconnect with sensitive query string & JWT -> propagated & redacted!
        transport.simulateSplitStreamDisconnect(
            errorMessage: "Lost wss://egress-b.example.invalid/rtc?access_token=secret123 eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.sig"
        )
        XCTAssertEqual(store.connectionState, .connected(roomName: "mumbo-ch-a"))
        XCTAssertEqual(store.splitStreamState.status, .failed)
        XCTAssertNotNil(store.splitStreamError)
        XCTAssertFalse(store.splitStreamError?.contains("secret123") ?? true)
        XCTAssertFalse(store.splitStreamError?.contains("eyJhbGciOiJIUzI1NiJ9") ?? true)
        XCTAssertTrue(store.splitStreamError?.contains("[REDACTED_JWT]") ?? false)

        // Nil error message falls back to non-empty message so banner still shows.
        transport.simulateSplitStreamDisconnect(errorMessage: nil)
        XCTAssertEqual(store.splitStreamError, "Live-Stream node disconnected.")

        // Retry recovers and clears splitStreamError.
        await store.retrySplitStreamConnection()
        XCTAssertEqual(store.splitStreamState.status, .connected)
        XCTAssertNil(store.splitStreamError)
    }

    @MainActor
    func testBroadcasterUpgradePreemptedByLeaveDoesNotResurrectSplitState() async throws {
        let baseURL = URL(string: "https://control.example.invalid")!
        let channelA = MumboChannel(
            id: "ch-a",
            parentID: "root",
            name: "Alpha",
            roomName: "mumbo-ch-a",
            allowScreenShare: true,
            createdAt: "2026-01-01T00:00:00Z",
            voiceNodeID: "node-a",
            streamNodeID: "egress-b"
        )
        let encoder = JSONEncoder()
        DistributedNodesMockURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" {
                let info = MumboServerInfo(
                    name: "Synth",
                    version: "1.0.0",
                    protocolVersion: "1",
                    livekitURL: "wss://node-a.example.invalid",
                    rootChannelID: "root",
                    channelCount: 1,
                    serverID: "srv-synth"
                )
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, try encoder.encode(info))
            }
            if path == "/api/v1/channels" {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, try encoder.encode(ChannelsResponse(channels: [channelA])))
            }
            if path == "/api/v1/presence" {
                return self.jsonResponse(url: request.url!, body: #"{"participants":[]}"#)
            }
            if path == "/api/v1/channels/ch-a/token" {
                return self.jsonResponse(url: request.url!, body: """
                {"url":"wss://node-a.example.invalid","token":"tok-a","channel_id":"ch-a","room_name":"mumbo-ch-a","identity":"alice","display_name":"Alice","voice_node_id":"node-a","voice_node_region":"us-west","stream_node_id":"egress-b","stream_node_region":"eu-central","stream_split":true,"live_room_name":"mumbo-live-ch-a","expires_at":"2030-01-01T00:00:00Z"}
                """)
            }
            if path == "/api/v1/channels/ch-a/live/token" {
                let rawBody: Data = {
                    if let body = request.httpBody { return body }
                    guard let stream = request.httpBodyStream else { return Data() }
                    stream.open()
                    defer { stream.close() }
                    var collected = Data()
                    var buffer = [UInt8](repeating: 0, count: 1024)
                    while stream.hasBytesAvailable {
                        let read = stream.read(&buffer, maxLength: buffer.count)
                        if read <= 0 { break }
                        collected.append(buffer, count: read)
                    }
                    return collected
                }()
                let bodyText = String(data: rawBody, encoding: .utf8) ?? ""
                let role = bodyText.contains("broadcaster") ? "broadcaster" : "viewer"
                return self.jsonResponse(url: request.url!, body: """
                {"url":"wss://egress-b.example.invalid","token":"live-tok-b-\(role)","channel_id":"ch-a","room_name":"mumbo-live-ch-a","stream_node_id":"egress-b","stream_node_region":"eu-central","role":"\(role)","identity":"alice","display_name":"Alice","expires_at":"2030-01-01T00:00:00Z","token_ttl_seconds":3600,"server_time":"2026-12-27T00:00:00Z"}
                """)
            }
            if path.hasSuffix("/live") {
                return self.jsonResponse(url: request.url!, body: #"{"channel_id":"ch-a","room_name":"mumbo-ch-a","e2ee_enabled":false,"whip_available":true,"max_concurrent_streams":2,"active_count":0,"streams":[]}"#)
            }
            return self.jsonResponse(url: request.url!, body: #"{}"#)
        }

        let transport = MockVoiceTransport()
        let defaults = UserDefaults(suiteName: "DistributedNodesModelsTests.preempt.\(UUID().uuidString)")!
        let session = makeSession()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            preferences: MumboPreferencesStore(userDefaults: defaults),
            presencePollInterval: .seconds(3600),
            eventStreamFactory: { _, _ in AsyncThrowingStream { $0.finish() } },
            apiClientFactory: { _ in MumboAPIClient(baseURL: baseURL, session: session) }
        )

        await store.connect(
            to: MumboServerBookmark(name: "Synth", baseURLString: baseURL.absoluteString, identity: "alice", displayName: "Alice"),
            autoJoinRoot: false
        )
        await store.joinChannel(channelA, isUserInitiated: true)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(store.splitStreamState.status, .connected)

        // Start a delayed broadcaster upgrade and leave while in-flight.
        transport.simulatedSplitStreamConnectDelayNs = 200_000_000
        let shareTask = Task { @MainActor in
            await store.setScreenShareEnabled(true)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        await store.leaveChannel()
        let started = await shareTask.value
        XCTAssertFalse(started)
        XCTAssertEqual(store.splitStreamState.status, .disconnected)
        XCTAssertFalse(store.isActiveChannelStreamSplit)
        XCTAssertFalse(store.isScreenShareEnabled)
        XCTAssertEqual(store.connectionState, .disconnected)
    }
}
