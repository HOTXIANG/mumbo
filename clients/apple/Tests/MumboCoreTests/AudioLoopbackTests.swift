import Foundation
import XCTest
@testable import MumboCore

private final class LoopbackStubURLProtocol: URLProtocol, @unchecked Sendable {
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

private final class LoopbackRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    var requests: [(method: String, path: String, body: Data?)] = []
    var deletedSessionIDs: [String] = []

    func record(_ request: URLRequest) {
        let method = request.httpMethod ?? ""
        let path = request.url?.path ?? ""
        let body = Self.readBody(from: request)
        lock.lock()
        requests.append((method: method, path: path, body: body))
        if method == "DELETE", path.hasPrefix("/api/v1/loopback/session/") {
            deletedSessionIDs.append(String(path.dropFirst("/api/v1/loopback/session/".count)))
        }
        lock.unlock()
    }

    func snapshotDeleted() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return deletedSessionIDs
    }

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read > 0 {
                data.append(buffer, count: read)
            } else {
                break
            }
        }
        return data
    }
}

final class AudioLoopbackTests: XCTestCase {
    private static let secretPubToken = "eyJhbGciOiJIUzI1NiJ9.PUB_SECRET_TOKEN_12345.sig"
    private static let secretSubToken = "eyJhbGciOiJIUzI1NiJ9.SUB_SECRET_TOKEN_67890.sig"
    private static let secretRoomName = "mumbo-loopback-deadbeefcafe"

    private func makeStubClient(
        serverLoopbackEnabled: Bool? = true,
        recorder: LoopbackRequestRecorder = LoopbackRequestRecorder(),
        onCreateDelay: (@Sendable () -> Void)? = nil
    ) -> (MumboAPIClient, LoopbackRequestRecorder) {
        LoopbackStubURLProtocol.handler = { request in
            recorder.record(request)
            let url = request.url!
            let path = url.path
            let method = request.httpMethod ?? "GET"

            func json(_ status: Int, _ object: Any) -> (HTTPURLResponse, Data) {
                let data = try! JSONSerialization.data(withJSONObject: object)
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (response, data)
            }

            if method == "GET" && path == "/api/v1/server" {
                var payload: [String: Any] = [
                    "server_id": "srv-test-261",
                    "name": "Test Mumbo",
                    "version": "0.1.0",
                    "protocol_version": "1",
                    "livekit_url": "ws://127.0.0.1:7880",
                    "root_channel_id": "root",
                    "channel_count": 2
                ]
                if let serverLoopbackEnabled {
                    payload["server_loopback_enabled"] = serverLoopbackEnabled
                }
                return json(200, payload)
            }
            if method == "GET" && path == "/api/v1/channels" {
                return json(200, [
                    "channels": [
                        [
                            "id": "root",
                            "name": "Root",
                            "description": "Default",
                            "position": 0,
                            "max_users": 0,
                            "audio_profile": "voice",
                            "room_name": "mumbo-root",
                            "created_at": "2026-12-24T00:00:00Z"
                        ],
                        [
                            "id": "music",
                            "parent_id": "root",
                            "name": "Studio",
                            "description": "Hi-Fi",
                            "position": 1,
                            "max_users": 0,
                            "audio_profile": "music_hifi",
                            "room_name": "mumbo-music",
                            "created_at": "2026-12-24T00:00:00Z"
                        ]
                    ]
                ])
            }
            if method == "GET" && path == "/api/v1/presence" {
                return json(200, ["participants": []])
            }
            if method == "POST" && path == "/api/v1/channels/root/token" {
                return json(200, [
                    "url": "ws://127.0.0.1:7880",
                    "token": "channel-join-jwt-test",
                    "channel_id": "root",
                    "room_name": "mumbo-root",
                    "identity": "alice",
                    "display_name": "Alice",
                    "audio_profile": "voice",
                    "expires_at": "2026-12-25T00:00:00Z"
                ])
            }
            if method == "POST" && path == "/api/v1/loopback/session" {
                onCreateDelay?()
                if serverLoopbackEnabled == false {
                    return json(403, [
                        "error": [
                            "code": "loopback_disabled",
                            "message": "server loopback audio monitoring is disabled"
                        ]
                    ])
                }
                return json(201, [
                    "session_id": "lb-0123456789abcdef",
                    "room_name": Self.secretRoomName,
                    "url": "ws://127.0.0.1:7880",
                    "audio_profile": "music_hifi",
                    "publisher_identity": "alice-lb-pub",
                    "subscriber_identity": "alice-lb-sub",
                    "publisher_token": Self.secretPubToken,
                    "subscriber_token": Self.secretSubToken,
                    "token_ttl_seconds": 300,
                    "expires_at": "2026-12-25T00:05:00Z"
                ])
            }
            if method == "DELETE" && path.hasPrefix("/api/v1/loopback/session/") {
                let response = HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!
                return (response, Data())
            }
            if method == "GET" && path == "/api/v1/events" {
                return json(404, ["error": ["code": "not_found", "message": "disabled in test"]])
            }
            return json(404, ["error": ["code": "not_found", "message": "unexpected \(method) \(path)"]])
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LoopbackStubURLProtocol.self]
        let client = MumboAPIClient(
            baseURL: URL(string: "http://127.0.0.1:8080")!,
            session: URLSession(configuration: config)
        )
        return (client, recorder)
    }

    @MainActor
    private func makeIsolatedStore(
        serverLoopbackEnabled: Bool? = true,
        transport: MockVoiceTransport? = nil,
        recorder: LoopbackRequestRecorder = LoopbackRequestRecorder()
    ) -> (MumboSessionStore, MockVoiceTransport, LoopbackRequestRecorder) {
        let resolvedTransport = transport ?? MockVoiceTransport()
        let suiteName = "mumbo.loopback.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let (client, rec) = makeStubClient(serverLoopbackEnabled: serverLoopbackEnabled, recorder: recorder)
        let store = MumboSessionStore(
            voiceTransport: resolvedTransport,
            userDefaults: defaults,
            presencePollInterval: .seconds(3600),
            apiClientFactory: { _ in client }
        )
        return (store, resolvedTransport, rec)
    }

    private func makeBookmark() -> MumboServerBookmark {
        MumboServerBookmark(
            name: "Loopback Lab",
            baseURLString: "http://127.0.0.1:8080",
            identity: "alice",
            displayName: "Alice"
        )
    }

    // MARK: - DTO & Defaults Tests

    func testLoopbackModeGlobalUplinkPausePolicy() {
        XCTAssertFalse(MumboLoopbackMode.off.pausesGlobalCaptureUplink)
        XCTAssertTrue(MumboLoopbackMode.local.pausesGlobalCaptureUplink)
        XCTAssertFalse(MumboLoopbackMode.server.pausesGlobalCaptureUplink)
    }

    @MainActor
    func testJoinChannelStopsLoopbackEvenWhenNotPreviouslyInRoom() async {
        // 1) Local loopback active before joining any channel
        let (localStore, localTransport, _) = makeIsolatedStore(serverLoopbackEnabled: true)
        await localStore.connect(to: makeBookmark(), autoJoinRoot: false)
        XCTAssertNil(localStore.activeChannelID)
        await localStore.setLoopbackMode(.local)
        XCTAssertEqual(localStore.loopbackMode, .local)
        XCTAssertTrue(localStore.isLoopbackActive)

        let rootChannel = localStore.channels.first(where: { $0.id == "root" })!
        await localStore.joinChannel(rootChannel)
        XCTAssertEqual(localStore.loopbackMode, .off)
        XCTAssertFalse(localStore.isLoopbackActive)
        XCTAssertFalse(localStore.isChannelUplinkPausedForLoopback)
        XCTAssertFalse(localTransport.isChannelUplinkPaused)
        XCTAssertEqual(localStore.activeChannelID, "root")

        // 2) Server loopback active before joining any channel
        let (srvStore, srvTransport, srvRec) = makeIsolatedStore(serverLoopbackEnabled: true)
        await srvStore.connect(to: makeBookmark(), autoJoinRoot: false)
        XCTAssertNil(srvStore.activeChannelID)
        await srvStore.setLoopbackMode(.server)
        XCTAssertEqual(srvStore.loopbackMode, .server)
        XCTAssertEqual(srvStore.activeLoopbackSessionID, "lb-0123456789abcdef")

        let srvRoot = srvStore.channels.first(where: { $0.id == "root" })!
        await srvStore.joinChannel(srvRoot)
        XCTAssertEqual(srvStore.loopbackMode, .off)
        XCTAssertNil(srvStore.activeLoopbackSessionID)
        XCTAssertFalse(srvTransport.isChannelUplinkPaused)
        XCTAssertEqual(srvRec.snapshotDeleted(), ["lb-0123456789abcdef"])
        XCTAssertEqual(srvStore.activeChannelID, "root")
    }

    func testLoopbackGainDefaultsAndClamping() {
        XCTAssertEqual(MumboLoopbackDefaults.defaultGain, 0.8, accuracy: 0.0001)
        XCTAssertEqual(MumboLoopbackDefaults.clampGain(-0.5), 0.0, accuracy: 0.0001)
        XCTAssertEqual(MumboLoopbackDefaults.clampGain(0.0), 0.0, accuracy: 0.0001)
        XCTAssertEqual(MumboLoopbackDefaults.clampGain(0.42), 0.42, accuracy: 0.0001)
        XCTAssertEqual(MumboLoopbackDefaults.clampGain(1.0), 1.0, accuracy: 0.0001)
        XCTAssertEqual(MumboLoopbackDefaults.clampGain(2.5), 1.0, accuracy: 0.0001)
        XCTAssertEqual(MumboLoopbackDefaults.clampGain(.nan), 0.8, accuracy: 0.0001)
        XCTAssertEqual(MumboLoopbackDefaults.clampGain(-.infinity), 0.0, accuracy: 0.0001)
        XCTAssertEqual(MumboLoopbackDefaults.clampGain(.infinity), 1.0, accuracy: 0.0001)
    }

    func testServerMetadataLoopbackFlagDecoding() throws {
        let withTrue = """
        {"name":"M","version":"1","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1,"server_loopback_enabled":true}
        """.data(using: .utf8)!
        let infoTrue = try JSONDecoder().decode(MumboServerInfo.self, from: withTrue)
        XCTAssertEqual(infoTrue.serverLoopbackEnabled, true)
        XCTAssertTrue(infoTrue.isServerLoopbackEnabled)

        let withFalse = """
        {"name":"M","version":"1","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1,"server_loopback_enabled":false}
        """.data(using: .utf8)!
        let infoFalse = try JSONDecoder().decode(MumboServerInfo.self, from: withFalse)
        XCTAssertEqual(infoFalse.serverLoopbackEnabled, false)
        XCTAssertFalse(infoFalse.isServerLoopbackEnabled)

        let omitted = """
        {"name":"M","version":"1","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}
        """.data(using: .utf8)!
        let infoOmitted = try JSONDecoder().decode(MumboServerInfo.self, from: omitted)
        XCTAssertNil(infoOmitted.serverLoopbackEnabled)
        XCTAssertFalse(infoOmitted.isServerLoopbackEnabled)

        let statusJSON = """
        {"status":"ok","version":"1","channel_count":1,"max_users":0,"allow_anonymous":true,"server_loopback_enabled":true,"server_time":"2026-12-24T00:00:00Z"}
        """.data(using: .utf8)!
        let status = try JSONDecoder().decode(MumboPublicStatus.self, from: statusJSON)
        XCTAssertEqual(status.serverLoopbackEnabled, true)
        XCTAssertTrue(status.isServerLoopbackEnabled)
    }

    func testLoopbackSessionResponseRedaction() throws {
        let session = LoopbackSessionResponse(
            sessionID: "lb-redact-1",
            roomName: Self.secretRoomName,
            url: "ws://127.0.0.1:7880",
            audioProfile: .musicHiFi,
            publisherIdentity: "alice-pub",
            subscriberIdentity: "alice-sub",
            publisherToken: Self.secretPubToken,
            subscriberToken: Self.secretSubToken,
            tokenTTLSeconds: 300,
            expiresAt: "2026-12-25T00:05:00Z"
        )

        let desc = String(describing: session)
        let debugDesc = String(reflecting: session)
        let mirrorDump = Mirror(reflecting: session).children.map { "\($0.label ?? ""):\($0.value)" }.joined(separator: ",")

        for text in [desc, debugDesc, mirrorDump] {
            XCTAssertFalse(text.contains(Self.secretPubToken), "publisherToken leaked: \(text)")
            XCTAssertFalse(text.contains(Self.secretSubToken), "subscriberToken leaked: \(text)")
            XCTAssertFalse(text.contains(Self.secretRoomName), "roomName leaked: \(text)")
            XCTAssertTrue(text.contains("lb-redact-1"))
        }
    }

    func testAPIClientLoopbackEndpoints() async throws {
        let (client, recorder) = makeStubClient(serverLoopbackEnabled: true)
        let created = try await client.createLoopbackSession(
            LoopbackSessionRequest(identity: "alice", displayName: "Alice", channelID: "music")
        )
        XCTAssertEqual(created.sessionID, "lb-0123456789abcdef")
        XCTAssertEqual(created.audioProfile, .musicHiFi)
        XCTAssertEqual(created.tokenTTLSeconds, 300)

        try await client.deleteLoopbackSession(sessionID: created.sessionID)
        XCTAssertEqual(recorder.snapshotDeleted(), ["lb-0123456789abcdef"])

        do {
            try await client.deleteLoopbackSession(sessionID: "   ")
            XCTFail("Expected empty session_id to throw")
        } catch is MumboAPIError {
            // Expected
        }
    }

    // MARK: - Lock-Free Monitor Ring Buffer Tests

    func testLockFreeMonitorRingBufferWrapOverflowGainMuteAndSanitize() {
        let ring = MumboLockFreeMonitorRingBuffer(capacityFrames: 256, maxChannels: 2)
        XCTAssertEqual(ring.capacityFrames, 256)

        var inLeft = [Float](repeating: 0.5, count: 160)
        var inRight = [Float](repeating: -0.5, count: 160)
        inLeft[0] = .nan
        inRight[1] = .infinity
        inLeft[2] = -.infinity

        inLeft.withUnsafeMutableBufferPointer { lBuf in
            inRight.withUnsafeMutableBufferPointer { rBuf in
                let ptrs: [UnsafeMutablePointer<Float>] = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeBufferPointer { arr in
                    let written = ring.write(channels: arr.baseAddress!, channelCount: 2, frameCount: 160, sampleScale: 1.0)
                    XCTAssertEqual(written, 160)
                    // Second write overflows capacity (only 96 free frames left).
                    let writtenOverflow = ring.write(channels: arr.baseAddress!, channelCount: 2, frameCount: 160, sampleScale: 1.0)
                    XCTAssertEqual(writtenOverflow, 96)
                }
            }
        }
        XCTAssertEqual(ring.availableFramesToRead, 256)
        XCTAssertEqual(ring.totalDroppedFrames, 64)

        var outLeft = [Float](repeating: 9.0, count: 128)
        var outRight = [Float](repeating: 9.0, count: 128)
        outLeft.withUnsafeMutableBufferPointer { lBuf in
            outRight.withUnsafeMutableBufferPointer { rBuf in
                let ptrs: [UnsafeMutablePointer<Float>] = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeBufferPointer { arr in
                    let read1 = ring.read(into: arr.baseAddress!, channelCount: 2, frameCount: 128, gain: 0.5, muted: false)
                    XCTAssertEqual(read1, 128)
                }
            }
        }
        // NaN / ±Inf sanitized to 0.0; valid 0.5 scaled by 0.5 -> 0.25.
        XCTAssertEqual(outLeft[0], 0.0, accuracy: 0.0001)
        XCTAssertEqual(outRight[1], 0.0, accuracy: 0.0001)
        XCTAssertEqual(outLeft[2], 0.0, accuracy: 0.0001)
        XCTAssertEqual(outLeft[10], 0.25, accuracy: 0.0001)
        XCTAssertEqual(outRight[10], -0.25, accuracy: 0.0001)

        // Muted read drains remaining frames cleanly while outputting zeros.
        outLeft.withUnsafeMutableBufferPointer { lBuf in
            outRight.withUnsafeMutableBufferPointer { rBuf in
                let ptrs: [UnsafeMutablePointer<Float>] = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeBufferPointer { arr in
                    let readMuted = ring.read(into: arr.baseAddress!, channelCount: 2, frameCount: 128, gain: 0.8, muted: true)
                    XCTAssertEqual(readMuted, 128)
                }
            }
        }
        XCTAssertTrue(outLeft.allSatisfy { $0 == 0.0 })
        XCTAssertTrue(outRight.allSatisfy { $0 == 0.0 })
        XCTAssertEqual(ring.availableFramesToRead, 0)

        ring.reset()
        XCTAssertEqual(ring.totalDroppedFrames, 0)
        XCTAssertEqual(ring.meterLevels().rms, 0.0)
    }

    // MARK: - SessionStore Orchestration Tests

    @MainActor
    func testOfflineLocalLoopbackWorksAndServerIsDisabledWithReason() async {
        let (store, transport, _) = makeIsolatedStore(serverLoopbackEnabled: true)
        XCTAssertEqual(store.loopbackMode, .off)
        XCTAssertEqual(store.loopbackGain, 0.8, accuracy: 0.0001)
        XCTAssertFalse(store.isServerLoopbackAvailable)
        XCTAssertNotNil(store.serverLoopbackDisabledReason)

        await store.setLoopbackMode(.server)
        XCTAssertEqual(store.loopbackMode, .off)
        XCTAssertFalse(store.isLoopbackActive)
        XCTAssertEqual(transport.startServerLoopbackCallCount, 0)
        XCTAssertNotNil(store.loopbackError)

        await store.setLoopbackMode(.local)
        XCTAssertEqual(store.loopbackMode, .local)
        XCTAssertTrue(store.isLoopbackActive)
        XCTAssertTrue(store.isChannelUplinkPausedForLoopback)
        XCTAssertTrue(transport.isChannelUplinkPaused)
        XCTAssertEqual(transport.startLocalLoopbackCallCount, 1)

        await store.stopLoopback()
        XCTAssertEqual(store.loopbackMode, .off)
        XCTAssertFalse(store.isLoopbackActive)
        XCTAssertFalse(store.isChannelUplinkPausedForLoopback)
        XCTAssertFalse(transport.isChannelUplinkPaused)
    }

    @MainActor
    func testServerLoopbackDisabledByServerConfig() async {
        let (store, transport, _) = makeIsolatedStore(serverLoopbackEnabled: false)
        await store.connect(to: makeBookmark(), autoJoinRoot: false)

        XCTAssertFalse(store.isServerLoopbackAvailable)
        XCTAssertTrue(store.serverLoopbackDisabledReason?.contains("disabled") == true)

        await store.setLoopbackMode(.server)
        XCTAssertEqual(store.loopbackMode, .off)
        XCTAssertFalse(store.isLoopbackActive)
        XCTAssertEqual(transport.startServerLoopbackCallCount, 0)
    }

    @MainActor
    func testMutualExclusivityUplinkPauseDeafenAndTeardown() async {
        let (store, transport, recorder) = makeIsolatedStore(serverLoopbackEnabled: true)
        await store.connect(to: makeBookmark(), autoJoinRoot: true)
        XCTAssertTrue(store.isServerLoopbackAvailable)

        // Start Local loopback while connected to root channel -> uplink immediately paused.
        await store.setLoopbackMode(.local)
        XCTAssertEqual(store.loopbackMode, .local)
        XCTAssertTrue(store.isLoopbackActive)
        XCTAssertTrue(transport.isChannelUplinkPaused)
        XCTAssertTrue(store.isChannelUplinkPausedForLoopback)

        // Switch directly to Server loopback -> mutually exclusive, keeps uplink paused, attaches audio_profile.
        await store.setLoopbackMode(.server)
        XCTAssertEqual(store.loopbackMode, .server)
        XCTAssertTrue(store.isLoopbackActive)
        XCTAssertTrue(transport.isChannelUplinkPaused)
        XCTAssertEqual(store.activeLoopbackSessionID, "lb-0123456789abcdef")
        XCTAssertEqual(store.loopbackAudioProfile, .musicHiFi)
        XCTAssertEqual(transport.lastLoopbackAudioProfile, .musicHiFi)
        XCTAssertNotNil(store.loopbackTelemetry)

        // Deafen immediately silences loopback playback & zeros loopback level.
        transport.loopbackAudioLevel = 0.65
        await store.toggleDeafen()
        XCTAssertTrue(store.isDeafened)
        XCTAssertTrue(store.isLoopbackOutputMuted)
        XCTAssertTrue(transport.isLoopbackOutputMuted)
        XCTAssertEqual(store.loopbackAudioLevel, 0.0)

        // Undeafen unmutes loopback output.
        await store.toggleDeafen()
        XCTAssertFalse(store.isDeafened)
        XCTAssertFalse(transport.isLoopbackOutputMuted)

        // Switching back to Local automatically deletes the server session.
        await store.setLoopbackMode(.local)
        XCTAssertEqual(store.loopbackMode, .local)
        XCTAssertNil(store.activeLoopbackSessionID)
        XCTAssertEqual(recorder.snapshotDeleted(), ["lb-0123456789abcdef"])

        // Stop resumes normal channel uplink.
        await store.stopLoopback()
        XCTAssertEqual(store.loopbackMode, .off)
        XCTAssertFalse(store.isChannelUplinkPausedForLoopback)
        XCTAssertFalse(transport.isChannelUplinkPaused)
    }

    @MainActor
    func testAutomaticTeardownOnDisconnectAppCloseAndTransportError() async {
        // 1) Disconnect teardown
        let (store1, _, rec1) = makeIsolatedStore(serverLoopbackEnabled: true)
        await store1.connect(to: makeBookmark(), autoJoinRoot: false)
        await store1.setLoopbackMode(.server)
        XCTAssertEqual(store1.activeLoopbackSessionID, "lb-0123456789abcdef")
        await store1.disconnectFromServer()
        XCTAssertEqual(store1.loopbackMode, .off)
        XCTAssertEqual(rec1.snapshotDeleted(), ["lb-0123456789abcdef"])

        // 2) App terminate teardown
        let (store2, _, rec2) = makeIsolatedStore(serverLoopbackEnabled: true)
        await store2.connect(to: makeBookmark(), autoJoinRoot: false)
        await store2.setLoopbackMode(.server)
        await store2.handleApplicationWillTerminate()
        XCTAssertEqual(store2.loopbackMode, .off)
        XCTAssertEqual(rec2.snapshotDeleted(), ["lb-0123456789abcdef"])

        // 3) Transport failure deletes session and redacts leaked tokens from error string
        let (store3, transport3, rec3) = makeIsolatedStore(serverLoopbackEnabled: true)
        await store3.connect(to: makeBookmark(), autoJoinRoot: false)
        transport3.nextLoopbackError = NSError(
            domain: "TestLoopback",
            code: -42,
            userInfo: [NSLocalizedDescriptionKey: "failed with \(Self.secretPubToken) and \(Self.secretSubToken) in \(Self.secretRoomName)"]
        )
        await store3.setLoopbackMode(.server)
        XCTAssertEqual(store3.loopbackMode, .off)
        XCTAssertFalse(store3.isLoopbackActive)
        XCTAssertFalse(store3.isChannelUplinkPausedForLoopback)
        XCTAssertEqual(rec3.snapshotDeleted(), ["lb-0123456789abcdef"])
        XCTAssertFalse(store3.loopbackError?.contains(Self.secretPubToken) ?? false)
        XCTAssertFalse(store3.loopbackError?.contains(Self.secretSubToken) ?? false)
        XCTAssertFalse(store3.loopbackError?.contains(Self.secretRoomName) ?? false)
    }

    @MainActor
    func testMCPExposesReadOnlyLoopbackStatusWithoutLeakingTokens() async throws {
        let (store, transport, _) = makeIsolatedStore(serverLoopbackEnabled: true)
        let controller = MumboSessionController(platform: "apple", transport: transport)
        controller.bind(to: store)
        let mcp = MumboClientMCPServer(session: controller)

        await store.connect(to: makeBookmark(), autoJoinRoot: true)
        await store.setLoopbackMode(.server)

        // Allow Combine binding to deliver the latest snapshot.
        await Task.yield()

        let stateCall = """
        {"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"client_get_state","arguments":{}}}
        """.data(using: .utf8)!
        let stateRespData = await mcp.handleJSON(stateCall)!
        let stateRespText = String(data: stateRespData, encoding: .utf8)!

        XCTAssertTrue(stateRespText.contains("server"))
        XCTAssertTrue(stateRespText.contains("lb-0123456789abcdef"))
        XCTAssertFalse(stateRespText.contains(Self.secretPubToken))
        XCTAssertFalse(stateRespText.contains(Self.secretSubToken))
        XCTAssertFalse(stateRespText.contains(Self.secretRoomName))

        let eventsText = controller.eventLog.map { "\($0.type):\($0.summary):\($0.data.debugDescription)" }.joined(separator: "\n")
        XCTAssertTrue(eventsText.contains("loopback_state_changed"))
        XCTAssertFalse(eventsText.contains(Self.secretPubToken))
        XCTAssertFalse(eventsText.contains(Self.secretSubToken))
        XCTAssertFalse(eventsText.contains(Self.secretRoomName))

        let audioStateText = controller.audioStateJSON().prettyJSONString()
        XCTAssertTrue(audioStateText.contains("\"loopback\""))
        XCTAssertFalse(audioStateText.contains(Self.secretPubToken))
        XCTAssertFalse(audioStateText.contains(Self.secretSubToken))
        XCTAssertFalse(audioStateText.contains(Self.secretRoomName))

        await store.stopLoopback()
    }
}
