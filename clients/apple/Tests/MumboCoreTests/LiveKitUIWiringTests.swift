import Foundation
import XCTest
@testable import MumboCore

@MainActor
final class LiveKitUIWiringTests: XCTestCase {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "io.github.mumboorg.mumbo.tests.wiring.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    private func makeJoinToken(
        url: String = "ws://127.0.0.1:7880",
        channelID: String = "ch-1",
        roomName: String = "mumbo-ch-1",
        identity: String = "alice",
        e2eeEnabled: Bool? = false,
        e2eeMode: E2EEMode? = E2EEMode.none
    ) -> JoinTokenResponse {
        JoinTokenResponse(
            url: url,
            token: "fake-jwt",
            channelID: channelID,
            roomName: roomName,
            identity: identity,
            displayName: "Alice",
            e2eeEnabled: e2eeEnabled,
            e2eeMode: e2eeMode,
            expiresAt: "2026-12-31T00:00:00Z"
        )
    }

    private func makeMockURLSession(handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)) -> URLSession {
        StubWiringURLProtocol.handler = handler
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubWiringURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeStore(
        transport: MockVoiceTransport? = nil,
        session: URLSession? = nil
    ) -> (MumboSessionStore, String) {
        let (defaults, suite) = makeIsolatedDefaults()
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let store = MumboSessionStore(
            voiceTransport: transport ?? MockVoiceTransport(),
            userDefaults: defaults,
            preferences: prefs,
            apiClientFactory: { url in
                if let session {
                    return MumboAPIClient(baseURL: url, session: session)
                }
                return MumboAPIClient(baseURL: url)
            }
        )
        return (store, suite)
    }

    // MARK: - Cold Start Zero Mic / Camera

    func testColdStartDoesNotActivateMicCameraOrScreenShare() async {
        let transport = MockVoiceTransport()
        let (store, suite) = makeStore(transport: transport)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        XCTAssertEqual(transport.microphoneCaptureActivatedCount, 0)
        XCTAssertEqual(transport.screenShareActivationCount, 0)
        XCTAssertEqual(transport.cameraActivationCount, 0)
        XCTAssertFalse(store.isRecording)
        XCTAssertFalse(store.isScreenShareEnabled)
        XCTAssertFalse(store.isCameraEnabled)
        XCTAssertEqual(store.e2eeStatus, .disabled)
        XCTAssertEqual(store.channelMediaACL, .audioOnly)
    }

    // MARK: - E2EE State Flow, Redaction & 409 Policy Conflicts

    func testE2EEConfigureRotateRatchetClearAndRedaction() async throws {
        let transport = MockVoiceTransport()
        let (store, suite) = makeStore(transport: transport)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let secretPassphrase = "super-secret-passphrase-for-e2ee-test!"
        let passphraseData = Data(secretPassphrase.utf8)

        let configured = await store.configureE2EE(
            mode: .sframeSharedKey,
            passphraseOrKeyData: passphraseData,
            keyIndex: 2
        )
        XCTAssertTrue(configured)
        XCTAssertTrue(store.e2eeStatus.enabled)
        XCTAssertEqual(store.e2eeStatus.mode, .sframeSharedKey)
        XCTAssertEqual(store.e2eeStatus.kdf, .pbkdf2)
        XCTAssertEqual(store.e2eeStatus.keyIndex, 2)

        try await transport.connect(using: makeJoinToken(e2eeEnabled: true, e2eeMode: .sframeSharedKey))
        XCTAssertEqual(store.e2eeStatus.state, .active)

        let newKey = Data(repeating: 0xAB, count: 32)
        let rotated = await store.rotateE2EEKey(keyData: newKey, keyIndex: 5)
        XCTAssertTrue(rotated)
        XCTAssertEqual(store.e2eeStatus.keyIndex, 5)
        XCTAssertEqual(store.e2eeStatus.epoch, 1)
        XCTAssertEqual(store.e2eeStatus.state, .active)

        let ratcheted = await store.ratchetE2EEKey(keyIndex: 5)
        XCTAssertTrue(ratcheted)
        XCTAssertEqual(store.e2eeStatus.epoch, 2)

        // Ensure raw secrets never appear in redacted status descriptions or mirror.
        XCTAssertFalse(store.e2eeStatus.description.contains(secretPassphrase))
        XCTAssertFalse(store.e2eeStatus.debugDescription.contains(secretPassphrase))
        let mirrorDump = String(reflecting: store.e2eeStatus)
        XCTAssertFalse(mirrorDump.contains(secretPassphrase))

        // Simulate decryption failure -> keyMismatch with non-secret error message.
        XCTAssertTrue(transport.simulateE2EEDecryptionFailure(source: .media, reason: "decryption_failed"))
        XCTAssertEqual(store.e2eeStatus.state, .keyMismatch)
        XCTAssertEqual(store.e2eeStatus.errorCode, "decryption_failed")
        XCTAssertNotNil(store.e2eeStatus.error)

        await store.clearE2EEKeys()
        XCTAssertEqual(store.e2eeStatus, .disabled)
        XCTAssertFalse(transport.hasRetainedE2EEKeyMaterial)
    }

    func testE2EEPBKDF2Accepts16To31BytePassphraseWhileHKDFRequires32Bytes() async throws {
        let transport = MockVoiceTransport()
        let (store, suite) = makeStore(transport: transport)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let passphrase20 = "1234567890abcdefghij" // 20 bytes (16..31)
        XCTAssertEqual(passphrase20.utf8.count, 20)
        let okConfigure = await store.configureE2EE(
            mode: .sframeSharedKey,
            passphraseOrKeyData: Data(passphrase20.utf8),
            keyIndex: 1
        )
        XCTAssertTrue(okConfigure)
        try await transport.connect(using: makeJoinToken(e2eeEnabled: true, e2eeMode: .sframeSharedKey))
        XCTAssertEqual(store.e2eeStatus.state, .active)

        let rotatedPassphrase24 = "rotate-passphrase-24byte" // 24 bytes (16..31)
        XCTAssertEqual(rotatedPassphrase24.utf8.count, 24)
        let okRotate = await store.rotateE2EEKey(keyData: Data(rotatedPassphrase24.utf8), keyIndex: 3)
        XCTAssertTrue(okRotate)
        XCTAssertEqual(store.e2eeStatus.keyIndex, 3)
        XCTAssertEqual(store.e2eeStatus.epoch, 1)

        // HKDF (sframe_ratchet, 256-bit) must still reject 20-byte keys.
        let hkdfShort = await store.configureE2EE(
            mode: .sframeRatchet,
            passphraseOrKeyData: Data(repeating: 0x11, count: 20),
            keyIndex: 0
        )
        XCTAssertFalse(hkdfShort)
        XCTAssertEqual(store.e2eeStatus.errorCode, "invalid_key_length")

        // Verify secureZero zeroes Data bytes in place.
        var sensitive = Data("0123456789abcdef".utf8)
        MumboE2EEKeyMaterial.secureZero(&sensitive)
        XCTAssertTrue(sensitive.allSatisfy { $0 == 0 })
    }

    func testE2EEShortPassphraseAnd409ConflictCodes() async {
        let transport = MockVoiceTransport()
        let (store, suite) = makeStore(transport: transport)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let tooShort = "short-key"
        let ok = await store.configureE2EE(
            mode: .sframeSharedKey,
            passphraseOrKeyData: Data(tooShort.utf8),
            keyIndex: 0
        )
        XCTAssertFalse(ok)
        XCTAssertEqual(store.e2eeStatus.errorCode, "invalid_key_length")
        XCTAssertFalse(store.e2eeStatus.error?.contains(tooShort) ?? false)

        for code in [
            MumboE2EEPolicyError.incompatibleGrantCode,
            MumboE2EEPolicyError.agentForbiddenCode,
            MumboE2EEPolicyError.recordingForbiddenCode
        ] {
            let message = store.recordE2EEPolicyConflict(code: code, message: "conflict")
            XCTAssertTrue(message.contains(code))
            XCTAssertTrue(message.contains("409"))
            XCTAssertEqual(store.e2eeStatus.errorCode, code)
        }
    }

    func testJoinChannelSurfaces409E2EEConflict() async throws {
        let serverURL = "http://127.0.0.1:18080"
        let session = makeMockURLSession { req in
            let url = req.url!
            if url.path == "/api/v1/server" {
                let body = """
                {"server_id":"srv-1","name":"Test","version":"1","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            if url.path == "/api/v1/channels" {
                let body = """
                {"channels":[{"id":"root","parent_id":null,"name":"Lobby","description":"","position":0,"max_users":0,"room_name":"mumbo-root","allow_screen_share":true,"allow_video":true,"e2ee_enabled":true,"e2ee_mode":"sframe_shared_key","created_at":"2026-01-01T00:00:00Z"}]}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            if url.path == "/api/v1/presence" {
                let body = #"{"participants":[]}"#.data(using: .utf8)!
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            if url.path.hasSuffix("/token") {
                let body = #"{"error":{"code":"e2ee_incompatible_grant","message":"agent forbidden"}}"#.data(using: .utf8)!
                return (HTTPURLResponse(url: url, statusCode: 409, httpVersion: nil, headerFields: nil)!, body)
            }
            let body = #"{"status":"ok"}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let transport = MockVoiceTransport()
        let (store, suite) = makeStore(transport: transport, session: session)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let bookmark = MumboServerBookmark(name: "Test", baseURLString: serverURL, identity: "alice", displayName: "Alice")
        await store.connect(to: bookmark, autoJoinRoot: true)

        XCTAssertEqual(store.channels.first?.isScreenShareAllowed, true)
        XCTAssertEqual(store.channels.first?.isVideoAllowed, true)
        XCTAssertEqual(store.e2eeStatus.errorCode, "e2ee_incompatible_grant")
        XCTAssertNil(store.activeChannelID)
    }

    // MARK: - Channel ACL Decoding, Screen Share & Camera Failure Rollback

    func testChannelACLDefaultsAudioOnlyAndDecodesExplicitFlags() throws {
        let minimalJSON = """
        {"id":"c1","parent_id":null,"name":"Voice","description":"","position":0,"max_users":0,"room_name":"r1","created_at":"2026-01-01T00:00:00Z"}
        """.data(using: .utf8)!
        let minimal = try JSONDecoder().decode(MumboChannel.self, from: minimalJSON)
        XCTAssertFalse(minimal.isScreenShareAllowed)
        XCTAssertFalse(minimal.isVideoAllowed)
        XCTAssertEqual(minimal.mediaACL, .audioOnly)

        let mediaJSON = """
        {"id":"c2","parent_id":null,"name":"Stage","description":"","position":1,"max_users":0,"room_name":"r2","allow_screen_share":true,"allow_video":true,"created_at":"2026-01-01T00:00:00Z"}
        """.data(using: .utf8)!
        let media = try JSONDecoder().decode(MumboChannel.self, from: mediaJSON)
        XCTAssertTrue(media.isScreenShareAllowed)
        XCTAssertTrue(media.isVideoAllowed)
        XCTAssertEqual(media.mediaACL, ChannelMediaACL(allowScreenShare: true, allowVideo: true))
    }

    func testScreenShareAndCameraACLGatingAndFailureRollback() async throws {
        let transport = MockVoiceTransport()
        let (store, suite) = makeStore(transport: transport)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        try await transport.connect(using: makeJoinToken())
        store.applyJoinedChannel(channelID: "ch-1")

        // Audio-only ACL rejects screen share and camera.
        let deniedShare = await store.setScreenShareEnabled(true)
        XCTAssertFalse(deniedShare)
        XCTAssertFalse(store.isScreenShareEnabled)

        let deniedCam = await store.setCameraEnabled(true)
        XCTAssertFalse(deniedCam)
        XCTAssertFalse(store.isCameraEnabled)

        // Grant ACL, then simulate user cancel / permission error -> UI rolls back.
        transport.setChannelMediaACL(ChannelMediaACL(allowScreenShare: true, allowVideo: true))
        transport.mockSetScreenShareError = MediaPublishError.unsupportedPlatform("User canceled picker")
        let failedShare = await store.setScreenShareEnabled(true)
        XCTAssertFalse(failedShare)
        XCTAssertFalse(store.isScreenShareEnabled)
        XCTAssertNil(store.screenShareCaptureBackend)
        XCTAssertNotNil(store.mediaError)

        transport.mockSetScreenShareError = nil
        let okShare = await store.setScreenShareEnabled(true)
        XCTAssertTrue(okShare)
        XCTAssertTrue(store.isScreenShareEnabled)

        transport.mockSetCameraError = MediaPublishError.sfuPermissionDenied(source: .camera)
        let failedCam = await store.setCameraEnabled(true)
        XCTAssertFalse(failedCam)
        XCTAssertFalse(store.isCameraEnabled)

        transport.mockSetCameraError = nil
        let okCam = await store.setCameraEnabled(true)
        XCTAssertTrue(okCam)
        XCTAssertTrue(store.isCameraEnabled)

        // Live SFU permission revocation tears down active screen share & camera.
        transport.simulateSFUMediaACL(.audioOnly)
        XCTAssertFalse(store.isScreenShareEnabled)
        XCTAssertFalse(store.isCameraEnabled)
    }

    // MARK: - Text & Byte Streams + Dedup Key

    func testTextAndByteStreamsTransferProgressAndDeduplication() async throws {
        let transport = MockVoiceTransport()
        let (store, suite) = makeStore(transport: transport)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        try await transport.connect(using: makeJoinToken())
        store.applyJoinedChannel(channelID: "ch-1")

        let sentText = await store.sendTextStream("Hello stream", topic: MumboRealtimeTopics.textChat)
        XCTAssertTrue(sentText)
        XCTAssertEqual(store.textStreamEvents(for: "ch-1").count, 1)
        // Duplicate chat message emitted by both onTextStreamReceived & onChatMessageReceived is deduplicated.
        XCTAssertEqual(store.chatMessages(for: "ch-1").count, 1)
        let sentMsg = try XCTUnwrap(store.chatMessages(for: "ch-1").first)
        XCTAssertTrue(store.hasSeenMessage(id: sentMsg.id, in: "ch-1"))

        // Injecting same message ID again (e.g. from #216 persistent history merge) is ignored.
        transport.emitChatMessage(sentMsg)
        XCTAssertEqual(store.chatMessages(for: "ch-1").count, 1)

        var progressValues: [Double] = []
        let payload = Data("{\"gain\":1.25}".utf8)
        let sentBytes = await store.sendByteStream(
            payload,
            topic: MumboRealtimeTopics.bytesPreset,
            name: "rack.json",
            mimeType: "application/json",
            onProgress: { progressValues.append($0) }
        )
        XCTAssertTrue(sentBytes)
        XCTAssertEqual(progressValues, [0.0, 1.0])
        XCTAssertEqual(store.byteStreams(for: "ch-1").count, 1)
        XCTAssertEqual(store.byteTransferProgress.first?.state, .completed)
        XCTAssertEqual(store.byteTransferProgress.first?.fraction, 1.0)

        // Invalid topic fails gracefully and marks transfer failed.
        let badBytes = await store.sendByteStream(
            payload,
            topic: "lk.rpc.forbidden",
            name: "bad.bin"
        )
        XCTAssertFalse(badBytes)
        if case .failed = store.byteTransferProgress.first?.state {
            // expected
        } else {
            XCTFail("Expected failed transfer progress state")
        }
    }

    // MARK: - Ping Tracker Integration

    func testServerPingTrackerRecordsLatencyAndTier() async {
        let session = makeMockURLSession { req in
            let body = #"{"status":"ok"}"#.data(using: .utf8)!
            return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let (store, suite) = makeStore(session: session)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let bookmark = MumboServerBookmark(
            name: "Local",
            baseURLString: "http://127.0.0.1:18080",
            identity: "alice",
            displayName: "Alice"
        )
        let rtt = await store.pingBookmark(bookmark)
        XCTAssertNotNil(rtt)
        XCTAssertEqual(store.latencyMs(for: bookmark.id), rtt)
        XCTAssertEqual(store.latencyTier(for: bookmark.id), .good)
        XCTAssertFalse(store.isPingFailed(for: bookmark.id))

        store.cancelPing(for: bookmark.id)
        XCTAssertNil(store.latencyMs(for: bookmark.id))
        XCTAssertEqual(store.latencyTier(for: bookmark.id), .unreachable)
    }

    // MARK: - Deep Link Routing & Secret Rejection

    func testDeepLinkSwitchConfirmCancelAndForbiddenParams() async {
        let serverURL = "http://127.0.0.1:18080"
        let session = makeMockURLSession { req in
            let url = req.url!
            if url.path == "/api/v1/server" {
                let body = """
                {"server_id":"srv-a","name":"Alpha","version":"1","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":2}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            if url.path == "/api/v1/channels" {
                let body = """
                {"channels":[
                  {"id":"root","parent_id":null,"name":"Lobby","description":"","position":0,"max_users":0,"room_name":"r-root","created_at":"2026-01-01T00:00:00Z"},
                  {"id":"ch-music","parent_id":"root","name":"Music","description":"","position":1,"max_users":0,"room_name":"r-music","created_at":"2026-01-01T00:00:00Z"}
                ]}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            if url.path == "/api/v1/presence" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, #"{"participants":[]}"#.data(using: .utf8)!)
            }
            if url.path.hasSuffix("/token") {
                let body = """
                {"url":"ws://127.0.0.1:7880","token":"tok","channel_id":"ch-music","room_name":"r-music","identity":"alice","display_name":"Alice","expires_at":"2026-12-31T00:00:00Z"}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, #"{"status":"ok"}"#.data(using: .utf8)!)
        }

        let transport = MockVoiceTransport()
        let (store, suite) = makeStore(transport: transport, session: session)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        // Reject forbidden credential params without echoing raw secret values.
        let secretValue = "ultra-sensitive-jwt-value"
        let rejected = store.handleDeepLink(
            "mumbo://connect?server=https://voice.example.com&token=\(secretValue)",
            performActions: true
        )
        XCTAssertNil(rejected)
        XCTAssertNil(store.pendingServerSwitch)
        XCTAssertFalse(store.toast?.message.contains(secretValue) ?? false)

        // Connect to active server.
        await store.connect(
            to: MumboServerBookmark(name: "Alpha", baseURLString: serverURL, identity: "alice", displayName: "Alice"),
            autoJoinRoot: false
        )

        // Same-server deep link resolves to switchChannel.
        let sameServer = store.handleDeepLink(
            "mumbo://connect?server=\(serverURL)&channel_path=Lobby/Music",
            performActions: false
        )
        XCTAssertEqual(sameServer, .switchChannel(channelID: nil, channelPath: "Lobby/Music"))
        XCTAssertEqual(store.resolveChannel(channelID: nil, channelPath: "Lobby/Music")?.id, "ch-music")

        // Cross-server deep link opens confirmation state instead of silently switching.
        let crossServer = store.handleDeepLink(
            "mumbo://connect?server=https://other.example.com:8443&channel_id=stage",
            performActions: true
        )
        guard case .confirmServerSwitch = crossServer else {
            return XCTFail("Expected confirmServerSwitch, got \(String(describing: crossServer))")
        }
        XCTAssertEqual(store.pendingServerSwitch?.currentServerURL, serverURL)
        XCTAssertEqual(store.pendingServerSwitch?.target.canonicalServerURL, "https://other.example.com:8443")
        XCTAssertEqual(store.pendingServerSwitch?.target.channelID, "stage")

        store.cancelPendingDeepLinkSwitch()
        XCTAssertNil(store.pendingServerSwitch)
    }

    // MARK: - Recording State Banner Mapping

    func testRecordingStateTransitionsAndDisconnectReset() async throws {
        let transport = MockVoiceTransport()
        let (store, suite) = makeStore(transport: transport)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        XCTAssertFalse(store.isRecording)
        try await transport.connect(using: makeJoinToken())
        store.applyJoinedChannel(channelID: "ch-1")

        transport.simulateRecordingState(true)
        XCTAssertTrue(store.isRecording)

        transport.simulateRecordingState(false)
        XCTAssertFalse(store.isRecording)

        transport.simulateRecordingState(true)
        XCTAssertTrue(store.isRecording)

        await transport.disconnect()
        XCTAssertFalse(store.isRecording)
    }
}

private final class StubWiringURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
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
