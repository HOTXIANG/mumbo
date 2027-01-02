import Foundation
import XCTest
@testable import MumboCore

private final class AudioMixStubURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let path: String
        let authorization: String?
        let mumboIdentity: String?
        let body: Data?
    }

    private static let lock = NSLock()
    private static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    private static var recorded: [RecordedRequest] = []

    static func install(_ handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)) {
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

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let activeHandler = Self.handler
        let record = RecordedRequest(
            method: request.httpMethod ?? "GET",
            path: request.url?.path ?? "",
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            mumboIdentity: request.value(forHTTPHeaderField: "X-Mumbo-Identity"),
            body: Self.readBody(from: request)
        )
        Self.recorded.append(record)
        Self.lock.unlock()

        guard let activeHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try activeHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class AudioMixModelsTests: XCTestCase {
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    override func setUp() {
        super.setUp()
        AudioMixStubURLProtocol.reset()
    }

    override func tearDown() {
        AudioMixStubURLProtocol.reset()
        super.tearDown()
    }

    private func makeClient() -> MumboAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AudioMixStubURLProtocol.self]
        return MumboAPIClient(
            baseURL: URL(string: "https://voice.example.org")!,
            session: URLSession(configuration: config)
        )
    }

    private func httpResponse(for request: URLRequest, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    // MARK: - MumboServerInfo Capabilities

    func testServerInfoDecodesCapabilitiesPresentAbsentAndUnknownEnum() throws {
        // Present + mixed
        let mixedJSON = """
        {
          "server_id": "srv-1",
          "name": "Demo",
          "version": "1.0.0",
          "protocol_version": "1",
          "root_channel_id": "root",
          "channel_count": 3,
          "capabilities": {
            "server_audio_mix": true,
            "default_downlink_audio_mode": "mixed"
          }
        }
        """
        let mixedInfo = try decoder.decode(MumboServerInfo.self, from: Data(mixedJSON.utf8))
        XCTAssertTrue(mixedInfo.supportsServerAudioMix)
        XCTAssertEqual(mixedInfo.defaultDownlinkAudioMode, .mixed)
        XCTAssertEqual(mixedInfo.capabilities?.serverAudioMix, true)
        XCTAssertEqual(mixedInfo.capabilities?.defaultDownlinkAudioMode, .mixed)

        // Absent capabilities -> older server falls back to direct
        let legacyJSON = """
        {
          "name": "Legacy",
          "version": "0.9.0",
          "protocol_version": "1",
          "root_channel_id": "root",
          "channel_count": 1
        }
        """
        let legacyInfo = try decoder.decode(MumboServerInfo.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacyInfo.capabilities)
        XCTAssertFalse(legacyInfo.supportsServerAudioMix)
        XCTAssertEqual(legacyInfo.defaultDownlinkAudioMode, .direct)

        // Unknown enum value in default_downlink_audio_mode -> forward-compatible direct fallback
        let unknownEnumJSON = """
        {
          "name": "Future",
          "version": "2.0.0",
          "protocol_version": "1",
          "root_channel_id": "root",
          "channel_count": 2,
          "capabilities": {
            "server_audio_mix": true,
            "default_downlink_audio_mode": "spatial_v3"
          }
        }
        """
        let unknownInfo = try decoder.decode(MumboServerInfo.self, from: Data(unknownEnumJSON.utf8))
        XCTAssertTrue(unknownInfo.supportsServerAudioMix)
        XCTAssertEqual(unknownInfo.defaultDownlinkAudioMode, .direct)
    }

    // MARK: - JoinTokenResponse audio_mix Decoding

    func testJoinTokenResponseDecodesAllAudioMixModesReasonsAndUnknownFallback() throws {
        let cases: [(mode: String, reason: String, expectedMode: MumboDownlinkAudioMode, expectedReason: MumboAudioMixReason)] = [
            ("mixed", "default", .mixed, .default),
            ("direct", "e2ee", .direct, .e2ee),
            ("direct", "mixer_unavailable", .direct, .mixerUnavailable),
            ("direct", "client_override", .direct, .clientOverride),
            ("spatial_future", "default", .direct, .default),
            ("mixed", "future_policy", .direct, .unknown("future_policy"))
        ]

        for entry in cases {
            let json = """
            {
              "url": "wss://lk.example.org",
              "token": "synthetic-jwt",
              "channel_id": "studio-a",
              "room_name": "mumbo-studio-a",
              "identity": "alice",
              "display_name": "Alice",
              "expires_at": "2027-01-02T12:00:00Z",
              "audio_mix": {
                "mode": "\(entry.mode)",
                "reason": "\(entry.reason)",
                "mixer_identity": "mumbo-mixer",
                "mix_track_name": "mumbo-mix:alice",
                "sample_rate_hz": 48000,
                "channels": 2
              }
            }
            """
            let decoded = try decoder.decode(JoinTokenResponse.self, from: Data(json.utf8))
            let mix = try XCTUnwrap(decoded.audioMix)
            XCTAssertEqual(mix.mode, entry.expectedMode)
            XCTAssertEqual(mix.effectiveMode, entry.expectedMode)
            XCTAssertEqual(mix.reason, entry.expectedReason)
            XCTAssertEqual(mix.mixerIdentity, "mumbo-mixer")
            XCTAssertEqual(mix.mixTrackName, "mumbo-mix:alice")
            XCTAssertEqual(mix.sampleRateHz, 48_000)
            XCTAssertEqual(mix.channels, 2)
        }

        // Absent audio_mix
        let legacyTokenJSON = """
        {
          "url": "wss://lk.example.org",
          "token": "synthetic-jwt",
          "channel_id": "studio-a",
          "room_name": "mumbo-studio-a",
          "identity": "alice",
          "display_name": "Alice",
          "expires_at": "2027-01-02T12:00:00Z"
        }
        """
        let legacyDecoded = try decoder.decode(JoinTokenResponse.self, from: Data(legacyTokenJSON.utf8))
        XCTAssertNil(legacyDecoded.audioMix)
    }

    // MARK: - JoinTokenRequest Encoding

    func testJoinTokenRequestEncodesPreferredAudioMixModeOnlyWhenSet() throws {
        let omitted = JoinTokenRequest(identity: "alice", displayName: "Alice")
        let omittedObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try encoder.encode(omitted)) as? [String: Any]
        )
        XCTAssertNil(omittedObj["preferred_audio_mix_mode"])

        let mixed = JoinTokenRequest(identity: "alice", displayName: "Alice", preferredAudioMixMode: .mixed)
        let mixedObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try encoder.encode(mixed)) as? [String: Any]
        )
        XCTAssertEqual(mixedObj["preferred_audio_mix_mode"] as? String, "mixed")

        let direct = JoinTokenRequest(identity: "alice", displayName: "Alice", preferredAudioMixMode: .direct)
        let directObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try encoder.encode(direct)) as? [String: Any]
        )
        XCTAssertEqual(directObj["preferred_audio_mix_mode"] as? String, "direct")
    }

    // MARK: - Speaker Map Sanitization

    func testSpeakerPreferenceSanitizesKeysBoundsAndClampsVolume() {
        var raw: [String: MumboAudioMixSpeakerPreference] = [
            "mumbo-mixer": MumboAudioMixSpeakerPreference(volume: 1.0, muted: false, split: true),
            "MUMBO-MIXER": MumboAudioMixSpeakerPreference(volume: 1.0, muted: false, split: true),
            " alice": MumboAudioMixSpeakerPreference(volume: 1.0, muted: false, split: true),
            "bob\n": MumboAudioMixSpeakerPreference(volume: 1.0, muted: false, split: true),
            "": MumboAudioMixSpeakerPreference(volume: 1.0, muted: false, split: true),
            String(repeating: "x", count: 129): MumboAudioMixSpeakerPreference(volume: 1.0, muted: false, split: true),
            "valid-bob": MumboAudioMixSpeakerPreference(volume: 9.5, muted: true, split: true),
            "valid-nan": MumboAudioMixSpeakerPreference(volume: .nan, muted: false, split: false)
        ]
        for i in 0..<140 {
            raw["user-\(i)"] = MumboAudioMixSpeakerPreference(volume: 1.2, muted: false, split: false)
        }

        let sanitized = MumboAudioMixSpeakerPreference.sanitizedSpeakerMap(raw)
        XCTAssertEqual(sanitized.count, MumboAudioMixSpeakerPreference.maxSpeakerMapEntries)
        XCTAssertNil(sanitized["mumbo-mixer"])
        XCTAssertNil(sanitized["MUMBO-MIXER"])
        XCTAssertNil(sanitized[" alice"])
        XCTAssertNil(sanitized["bob\n"])
        XCTAssertNil(sanitized[""])
        XCTAssertEqual(sanitized["valid-bob"]?.volume, 3.0)
        XCTAssertEqual(sanitized["valid-bob"]?.split, true)
    }

    // MARK: - MumboAPIClient Audio-Mix Preferences GET / PUT / DELETE

    func testAPIClientAudioMixPreferencesGetPutDeleteAndSilentFallback() async throws {
        let client = makeClient()
        let fakeToken = "synthetic-join-jwt-secret-999"

        AudioMixStubURLProtocol.install { request in
            let path = request.url?.path ?? ""
            let method = request.httpMethod ?? "GET"
            XCTAssertEqual(path, "/api/v1/channels/studio-a/audio-mix/preferences")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(fakeToken)")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Mumbo-Identity"), "alice")
            let revision = method == "GET" ? 5 : (method == "PUT" ? 12 : 15)
            let body = """
            {
              "channel_id": "studio-a",
              "room_name": "mumbo-studio-a",
              "listener_identity": "alice",
              "mode": "mixed",
              "reason": "default",
              "preferred_mode": "mixed",
              "mixer_identity": "mumbo-mixer",
              "mix_track_name": "mumbo-mix:alice",
              "sample_rate_hz": 48000,
              "channels": 2,
              "speakers": {
                "bob": { "volume": 1.5, "muted": false, "split": true }
              },
              "revision": \(revision),
              "applied_revision": \(revision),
              "sync_state": "applied"
            }
            """
            return (self.httpResponse(for: request, status: 200), Data(body.utf8))
        }

        let fetched = try await client.fetchAudioMixPreferences(
            channelID: "studio-a",
            bearerToken: fakeToken,
            identity: "alice"
        )
        XCTAssertEqual(fetched?.revision, 5)
        XCTAssertEqual(fetched?.syncState, .applied)
        XCTAssertEqual(fetched?.speakers["bob"]?.volume, 1.5)
        XCTAssertEqual(fetched?.speakers["bob"]?.split, true)

        let updated = try await client.putAudioMixPreferences(
            channelID: "studio-a",
            request: MumboAudioMixPreferencesUpdate(
                mode: .mixed,
                speakers: ["bob": MumboAudioMixSpeakerPreference(volume: 1.5, muted: false, split: true)]
            ),
            bearerToken: fakeToken,
            identity: "alice"
        )
        XCTAssertEqual(updated?.revision, 12)

        let deleted = try await client.deleteAudioMixPreferences(
            channelID: "studio-a",
            bearerToken: fakeToken,
            identity: "alice"
        )
        XCTAssertEqual(deleted?.revision, 15)

        let recorded = AudioMixStubURLProtocol.requests()
        XCTAssertEqual(recorded.map(\.method), ["GET", "PUT", "DELETE"])
        let putBody = try XCTUnwrap(recorded[1].body)
        let putJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: putBody) as? [String: Any])
        XCTAssertEqual(putJSON["mode"] as? String, "mixed")
        let speakers = try XCTUnwrap(putJSON["speakers"] as? [String: [String: Any]])
        XCTAssertEqual(speakers["bob"]?["split"] as? Bool, true)

        // 404 / 501 / 503 mixer_disabled degrade silently to nil (no user-visible error).
        for (status, code) in [(404, "not_found"), (501, "not_implemented"), (503, "mixer_disabled")] {
            AudioMixStubURLProtocol.install { request in
                let err = #"{"error":{"code":"\#(code)","message":"disabled"}}"#
                return (self.httpResponse(for: request, status: status), Data(err.utf8))
            }
            let degradedGet = try await client.fetchAudioMixPreferences(channelID: "studio-a", bearerToken: fakeToken)
            XCTAssertNil(degradedGet)
            let degradedPut = try await client.putAudioMixPreferences(
                channelID: "studio-a",
                request: MumboAudioMixPreferencesUpdate(mode: .mixed),
                bearerToken: fakeToken
            )
            XCTAssertNil(degradedPut)
            let degradedDel = try await client.deleteAudioMixPreferences(channelID: "studio-a", bearerToken: fakeToken)
            XCTAssertNil(degradedDel)
        }
    }

    func testAPIClientAudioMixErrorsClassifyCodesAndRedactRawBearerToken() async {
        let client = makeClient()
        let secretToken = "eyJhbGciOiJIUzI1NiJ9.synthetic-secret-payload.sig"

        // 409 e2ee_mix_forbidden
        AudioMixStubURLProtocol.install { request in
            let body = #"{"error":{"code":"e2ee_mix_forbidden","message":"e2ee active; echoed \#(secretToken)"}}"#
            return (self.httpResponse(for: request, status: 409), Data(body.utf8))
        }
        do {
            _ = try await client.putAudioMixPreferences(
                channelID: "e2ee-chan",
                request: MumboAudioMixPreferencesUpdate(mode: .mixed),
                bearerToken: secretToken
            )
            XCTFail("Expected 409 e2ee_mix_forbidden")
        } catch let error as MumboAPIError {
            XCTAssertTrue(error.isAudioMixE2EEForbidden)
            XCTAssertFalse((error.errorDescription ?? "").contains(secretToken))
            XCTAssertTrue((error.errorDescription ?? "").contains("[redacted]"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 429 rate_limited
        AudioMixStubURLProtocol.install { request in
            let body = #"{"error":{"code":"rate_limited","message":"too many requests"}}"#
            return (self.httpResponse(for: request, status: 429), Data(body.utf8))
        }
        do {
            _ = try await client.putAudioMixPreferences(
                channelID: "studio-a",
                request: MumboAudioMixPreferencesUpdate(mode: .mixed),
                bearerToken: secretToken
            )
            XCTFail("Expected 429 rate_limited")
        } catch let error as MumboAPIError {
            XCTAssertTrue(error.isAudioMixRateLimited)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 503 audio_mix_store_full
        AudioMixStubURLProtocol.install { request in
            let body = #"{"error":{"code":"audio_mix_store_full","message":"store full"}}"#
            return (self.httpResponse(for: request, status: 503), Data(body.utf8))
        }
        do {
            _ = try await client.putAudioMixPreferences(
                channelID: "studio-a",
                request: MumboAudioMixPreferencesUpdate(mode: .mixed),
                bearerToken: secretToken
            )
            XCTFail("Expected 503 audio_mix_store_full")
        } catch let error as MumboAPIError {
            XCTAssertTrue(error.isAudioMixStoreFull)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Explicit preferred_audio_mix_mode on Token Create & Refresh (Amendment #1)

    @MainActor
    func testSessionStoreAndControllerAlwaysSendExplicitPreferredAudioMixModeOnCreateAndRefresh() async throws {
        let suite = "com.mumbo.audiomix-token-req.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        final class ModeBox: @unchecked Sendable {
            private let lock = NSLock()
            private var modes: [String] = []
            private var refreshed: [JoinTokenRequest] = []
            func appendMode(_ value: String) {
                lock.withLock { modes.append(value) }
            }
            func appendRefreshed(_ req: JoinTokenRequest) {
                lock.withLock { refreshed.append(req) }
            }
            func snapshot() -> ([String], [JoinTokenRequest]) {
                lock.withLock { (modes, refreshed) }
            }
        }
        let box = ModeBox()

        AudioMixStubURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/api/v1/server") {
                let body = """
                {"server_id":"srv-mix","name":"MixSrv","version":"1.0.0","protocol_version":"1","root_channel_id":"root","channel_count":1,"capabilities":{"server_audio_mix":true,"default_downlink_audio_mode":"mixed"}}
                """
                return (self.httpResponse(for: request, status: 200), Data(body.utf8))
            }
            if path.hasSuffix("/api/v1/channels") {
                let body = """
                {"channels":[{"id":"root","parent_id":"","name":"Root","description":"","position":0,"max_users":0,"temporary":false,"has_password":false,"room_name":"mumbo-root","created_at":"2027-01-01T00:00:00Z"}]}
                """
                return (self.httpResponse(for: request, status: 200), Data(body.utf8))
            }
            if path.hasSuffix("/api/v1/presence") {
                return (self.httpResponse(for: request, status: 200), Data(#"{"participants":[]}"#.utf8))
            }
            if path.hasSuffix("/token") || path.hasSuffix("/token/refresh") {
                if let body = request.httpBody ?? AudioMixStubURLProtocol.requests().last?.body,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let mode = obj["preferred_audio_mix_mode"] as? String {
                    box.appendMode("\(path):\(mode)")
                }
                let tok = """
                {"url":"wss://lk.example.org","token":"synthetic-jwt","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2027-01-02T12:00:00Z","audio_mix":{"mode":"mixed","reason":"default","mixer_identity":"mumbo-mixer","mix_track_name":"mumbo-mix:alice","sample_rate_hz":48000,"channels":2}}
                """
                return (self.httpResponse(for: request, status: 200), Data(tok.utf8))
            }
            return (self.httpResponse(for: request, status: 200), Data("{}".utf8))
        }

        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let transport = MockVoiceTransport()
        let stubClient = makeClient()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            preferences: prefs,
            eventStreamFactory: { _, _ in AsyncThrowingStream { $0.finish() } },
            apiClientFactory: { _ in stubClient }
        )

        let bookmark = MumboServerBookmark(
            name: "MixSrv",
            baseURLString: "https://voice.example.org",
            identity: "alice",
            displayName: "Alice"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        let rootChannel = try XCTUnwrap(store.channels.first)

        // Default `.mixed` MUST still be sent explicitly on token create.
        prefs.downlinkAudioMode = .mixed
        await store.joinChannel(rootChannel, isUserInitiated: true)

        // Explicit `.direct` MUST be sent explicitly on token create.
        prefs.downlinkAudioMode = .direct
        await store.leaveChannel()
        await store.joinChannel(rootChannel, isUserInitiated: true)

        // SessionController token create & proactive token refresh MUST send explicit preferred_audio_mix_mode too.
        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let iso = ISO8601DateFormatter()
        let expiresSoon = iso.string(from: fixedNow.addingTimeInterval(30))
        let expiresLater = iso.string(from: fixedNow.addingTimeInterval(7_200))
        let serverNow = iso.string(from: fixedNow)

        let controller = MumboSessionController(
            apiClient: stubClient,
            transport: MockVoiceTransport(),
            nowProvider: { fixedNow },
            sleepProvider: { _ in },
            tokenRefreshProvider: { _, _, req in
                box.appendRefreshed(req)
                return JoinTokenResponse(
                    url: "wss://lk.example.org",
                    token: "synthetic-jwt-refreshed",
                    channelID: "root",
                    roomName: "mumbo-root",
                    identity: "alice",
                    displayName: "Alice",
                    expiresAt: expiresLater,
                    serverTime: serverNow
                )
            }
        )
        controller.preferredAudioMixMode = .mixed
        _ = try await controller.joinChannel(id: "root", identity: "alice", displayName: "Alice")
        try await controller.connect(
            using: JoinTokenResponse(
                url: "wss://lk.example.org",
                token: "synthetic-jwt-short",
                channelID: "root",
                roomName: "mumbo-root",
                identity: "alice",
                displayName: "Alice",
                expiresAt: expiresSoon,
                serverTime: serverNow
            )
        )
        for _ in 0..<12 {
            await Task.yield()
        }
        controller.preferredAudioMixMode = .direct
        try await controller.connect(
            using: JoinTokenResponse(
                url: "wss://lk.example.org",
                token: "synthetic-jwt-short-2",
                channelID: "root",
                roomName: "mumbo-root",
                identity: "alice",
                displayName: "Alice",
                expiresAt: expiresSoon,
                serverTime: serverNow
            )
        )
        for _ in 0..<12 {
            await Task.yield()
        }

        let (modesSnapshot, refreshedRequests) = box.snapshot()

        XCTAssertTrue(modesSnapshot.contains("/api/v1/channels/root/token:mixed"))
        XCTAssertTrue(modesSnapshot.contains("/api/v1/channels/root/token:direct"))
        XCTAssertGreaterThanOrEqual(modesSnapshot.filter { $0.hasSuffix(":mixed") }.count, 2)
        XCTAssertTrue(refreshedRequests.contains(where: { $0.preferredAudioMixMode == .mixed }))
        XCTAssertTrue(refreshedRequests.contains(where: { $0.preferredAudioMixMode == .direct }))
    }

    @MainActor
    func testProactiveTokenRefreshReadsLatestPreferredAudioMixModeAfterInRoomHotSwitch() async throws {
        final class RefreshRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [JoinTokenRequest] = []
            func append(_ req: JoinTokenRequest) { lock.withLock { items.append(req) } }
            func snapshot() -> [JoinTokenRequest] { lock.withLock { items } }
        }

        let recorder = RefreshRecorder()
        let sleepEntered = AsyncStream<Void>.makeStream()
        let releaseSleep = AsyncStream<Void>.makeStream()
        let refreshDone = AsyncStream<Void>.makeStream()
        defer {
            sleepEntered.continuation.finish()
            releaseSleep.continuation.finish()
            refreshDone.continuation.finish()
        }

        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let iso = ISO8601DateFormatter()
        // Expires in 3600s -> refreshAfterSeconds = 3300s > 0 so scheduleProactiveTokenRefresh enters sleepProvider.
        let expiresInOneHour = iso.string(from: fixedNow.addingTimeInterval(3_600))
        let serverNow = iso.string(from: fixedNow)

        let controller = MumboSessionController(
            apiClient: makeClient(),
            transport: MockVoiceTransport(),
            nowProvider: { fixedNow },
            sleepProvider: { _ in
                sleepEntered.continuation.yield()
                for await _ in releaseSleep.stream {
                    break
                }
                if Task.isCancelled {
                    throw CancellationError()
                }
            },
            tokenRefreshProvider: { _, _, req in
                recorder.append(req)
                refreshDone.continuation.yield()
                return JoinTokenResponse(
                    url: "wss://lk.example.org",
                    token: "synthetic-jwt-refreshed",
                    channelID: "root",
                    roomName: "mumbo-root",
                    identity: "alice",
                    displayName: "Alice",
                    expiresAt: expiresInOneHour,
                    serverTime: serverNow
                )
            }
        )

        var sleepIter = sleepEntered.stream.makeAsyncIterator()
        var refreshIter = refreshDone.stream.makeAsyncIterator()

        // 1. Join & schedule proactive refresh while in `.mixed`.
        controller.preferredAudioMixMode = .mixed
        try await controller.connect(
            using: JoinTokenResponse(
                url: "wss://lk.example.org",
                token: "synthetic-jwt-initial",
                channelID: "root",
                roomName: "mumbo-root",
                identity: "alice",
                displayName: "Alice",
                expiresAt: expiresInOneHour,
                serverTime: serverNow
            )
        )
        _ = await sleepIter.next()

        // 2. Simulate live in-room hot-switch to `.direct` BEFORE the refresh timer fires.
        controller.preferredAudioMixMode = .direct
        releaseSleep.continuation.yield()
        _ = await refreshIter.next()
        _ = await sleepIter.next()

        // 3. Simulate live in-room hot-switch back to `.mixed` BEFORE the next refresh fires.
        controller.preferredAudioMixMode = .mixed
        releaseSleep.continuation.yield()
        _ = await refreshIter.next()

        let captured = recorder.snapshot()
        XCTAssertGreaterThanOrEqual(captured.count, 2)
        XCTAssertEqual(captured[0].preferredAudioMixMode, .direct)
        XCTAssertEqual(captured[1].preferredAudioMixMode, .mixed)

        releaseSleep.continuation.finish()
        await controller.disconnect()
    }
}
