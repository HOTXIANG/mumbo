import Foundation
@testable import MumboCore
import XCTest

final class LiveStageAndWhipTests: XCTestCase {
    override func tearDown() {
        StubLiveStageURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - DTO Decoding & Redaction

    func testCreateWhipIngressResponseRedactsStreamKeyInDescriptions() throws {
        let secretKey = "whip_sk_super_secret_one_time_key_99999"
        let json = """
        {
          "ingress_id": "IN_abc123",
          "channel_id": "studio-a",
          "room_name": "mumbo-studio-a",
          "participant_identity": "whip-in-abc123",
          "owner_identity": "alice",
          "title": "Friday Synth Jam",
          "preset": "bypass",
          "enable_transcoding": false,
          "whip_url": "https://whip.demo.local/w",
          "stream_key": "\(secretKey)",
          "has_stream_key": true,
          "status": "pending",
          "created_at": "2026-12-25T12:00:00Z",
          "idle_expires_at": "2026-12-25T12:15:00Z"
        }
        """
        let decoded = try JSONDecoder().decode(CreateWhipIngressResponse.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.ingressID, "IN_abc123")
        XCTAssertEqual(decoded.preset, .bypass)
        XCTAssertFalse(decoded.enableTranscoding)
        XCTAssertEqual(decoded.streamKey, secretKey)
        XCTAssertFalse(decoded.description.contains(secretKey))
        XCTAssertFalse(decoded.debugDescription.contains(secretKey))
        XCTAssertTrue(decoded.description.contains("[REDACTED]"))
    }

    func testActiveWhipSessionWipeSecretZeroizesKeyAndRedactsDescription() {
        let secret = "whip_live_secret_token_xyz"
        let response = CreateWhipIngressResponse(
            ingressID: "IN_1",
            channelID: "ch-1",
            roomName: "room-1",
            participantIdentity: "whip-1",
            ownerIdentity: "alice",
            title: "Demo Stream",
            preset: .bypass,
            enableTranscoding: false,
            whipURL: "https://whip.demo.local/w",
            streamKey: secret,
            hasStreamKey: true,
            status: "pending",
            createdAt: "2026-12-25T12:00:00Z"
        )
        var session = ActiveWhipSession(response: response)
        XCTAssertTrue(session.hasLiveSecret)
        XCTAssertEqual(session.streamKey, secret)
        XCTAssertFalse(session.description.contains(secret))
        XCTAssertFalse(session.debugDescription.contains(secret))

        session.wipeSecret()
        XCTAssertTrue(session.isSecretWiped)
        XCTAssertFalse(session.hasLiveSecret)
        XCTAssertEqual(session.streamKey, "")
    }

    func testChannelLiveStateResponseDecodesAndSSELiveStreamParses() throws {
        let sse = """
        event: live_stream_started
        id: 42
        data: {"id":42,"type":"live_stream_started","channel_id":"studio-a","live_stream":{"stream_id":"st-1","channel_id":"studio-a","room_name":"mumbo-studio-a","source":"whip","ingress_id":"IN_1","participant_identity":"whip-1","owner_identity":"alice","title":"Demo Live","preset":"bypass","enable_transcoding":false,"status":"live","has_stream_key":true,"track_sid":"TR_v1","has_audio":true,"has_video":true}}

        """
        var parser = MumboSSEEventParser()
        var event: MumboServerEvent?
        for line in sse.components(separatedBy: "\n") {
            if let parsed = parser.feedLine(line) {
                event = parsed
            }
        }
        let decodedEvent = try XCTUnwrap(event)
        XCTAssertEqual(decodedEvent.type, "live_stream_started")
        XCTAssertEqual(decodedEvent.liveStream?.streamID, "st-1")
        XCTAssertEqual(decodedEvent.liveStream?.source, .whip)
        XCTAssertEqual(decodedEvent.liveStream?.status, .live)
        XCTAssertEqual(decodedEvent.liveStream?.trackSID, "TR_v1")
    }

    // MARK: - VideoQoSSnapshot Sanitization

    func testVideoQoSSnapshotSanitizesNegativeValuesAndStripsIPOrURLs() {
        let snapshot = VideoQoSSnapshot(
            width: -10,
            height: 720,
            fps: -5,
            bitrateKbps: Double.nan,
            packetLossRatio: 1.8,
            jitterMs: -2,
            rttMs: 18.5,
            codec: "turn:192.168.1.50:3478?transport=udp",
            simulcastLayer: "eyJhbGciOiJIUzI1NiJ9"
        )
        XCTAssertNil(snapshot.width)
        XCTAssertEqual(snapshot.height, 720)
        XCTAssertNil(snapshot.fps)
        XCTAssertNil(snapshot.bitrateKbps)
        XCTAssertEqual(snapshot.packetLossRatio, 1.0)
        XCTAssertNil(snapshot.jitterMs)
        XCTAssertEqual(snapshot.rttMs, 18.5)
        XCTAssertNil(snapshot.codec)
        XCTAssertNil(snapshot.simulcastLayer)

        let clean = VideoQoSSnapshot(
            width: 1920,
            height: 1080,
            fps: 60,
            bitrateKbps: 4200,
            packetLossRatio: 0.012,
            jitterMs: 3.1,
            rttMs: 14.0,
            codec: "video/H264",
            simulcastLayer: "h"
        )
        XCTAssertEqual(clean.resolutionText, "1920×1080")
        XCTAssertEqual(clean.formattedBitrate, "4.2 Mbps")
        XCTAssertEqual(clean.codec, "video/H264")
        XCTAssertEqual(clean.simulcastLayer, "h")
    }

    // MARK: - APIClient Cache Policy & Auth

    func testAPIClientUsesReloadIgnoringLocalCacheAndBearerJWT() async throws {
        var capturedRequests: [URLRequest] = []
        StubLiveStageURLProtocol.handler = { request in
            capturedRequests.append(request)
            let path = request.url?.path ?? ""
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: request.httpMethod == "POST" ? 201 : 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
            )!
            if path.hasSuffix("/live") && request.httpMethod == "GET" {
                let body = """
                {"channel_id":"studio-a","room_name":"mumbo-studio-a","e2ee_enabled":false,"whip_available":true,"max_concurrent_streams":2,"active_count":0,"streams":[]}
                """
                return (response, Data(body.utf8))
            } else if path.hasSuffix("/live/whip") && request.httpMethod == "POST" {
                let body = """
                {"ingress_id":"IN_99","channel_id":"studio-a","room_name":"mumbo-studio-a","participant_identity":"whip-99","owner_identity":"alice","title":"Demo","preset":"bypass","enable_transcoding":false,"whip_url":"https://whip.demo.local/w","stream_key":"secret_once","has_stream_key":true,"status":"pending","created_at":"2026-12-25T12:00:00Z"}
                """
                return (response, Data(body.utf8))
            } else {
                let body = """
                {"ingress_id":"IN_99","channel_id":"studio-a","room_name":"mumbo-studio-a","deleted":true}
                """
                return (response, Data(body.utf8))
            }
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubLiveStageURLProtocol.self]
        let client = MumboAPIClient(baseURL: URL(string: "http://demo.local:8080")!, session: URLSession(configuration: config))

        let state = try await client.fetchChannelLiveStreams(channelID: "studio-a", bearerToken: "jwt-123")
        XCTAssertEqual(state.maxConcurrentStreams, 2)
        XCTAssertTrue(state.whipAvailable)

        let created = try await client.createWhipIngress(
            channelID: "studio-a",
            request: CreateWhipIngressRequest(title: "Demo", preset: .bypass),
            bearerToken: "jwt-123"
        )
        XCTAssertEqual(created.ingressID, "IN_99")

        let deleted = try await client.deleteWhipIngress(channelID: "studio-a", ingressID: "IN_99", bearerToken: "jwt-123")
        XCTAssertTrue(deleted.deleted)

        XCTAssertEqual(capturedRequests.count, 3)
        for req in capturedRequests {
            XCTAssertEqual(req.cachePolicy, .reloadIgnoringLocalCacheData)
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer jwt-123")
        }
    }

    // MARK: - Error Mapping

    func testLiveStageErrorMapperHandlesAllServerCodes() {
        let e2eeMsg = LiveStageErrorMapper.message(
            for: MumboAPIError.httpError(statusCode: 409, code: "e2ee_ingress_forbidden", message: "blocked")
        )
        XCTAssertTrue(e2eeMsg.lowercased().contains("end-to-end encrypted"))

        let limitMsg = LiveStageErrorMapper.message(
            for: MumboAPIError.httpError(statusCode: 409, code: "live_stream_limit_reached", message: "full")
        )
        XCTAssertTrue(limitMsg.lowercased().contains("maximum"))

        let pwdMsg = LiveStageErrorMapper.message(
            for: MumboAPIError.httpError(statusCode: 403, code: "channel_password_required", message: "pwd")
        )
        XCTAssertTrue(pwdMsg.lowercased().contains("password"))
    }

    // MARK: - Session Store Lifecycle & Secret Wipe

    @MainActor
    func testSessionStoreWipesWhipSecretOnDismissLeaveDisconnectAndTerminate() async throws {
        StubLiveStageURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let statusCode = request.httpMethod == "POST" ? 201 : 200
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            if path.hasSuffix("/api/v1/channels/studio-a/live/whip") && request.httpMethod == "POST" {
                let body = """
                {"ingress_id":"IN_live","channel_id":"studio-a","room_name":"mumbo-studio-a","participant_identity":"whip-live","owner_identity":"alice","title":"Demo","preset":"bypass","enable_transcoding":false,"whip_url":"https://whip.demo.local/w","stream_key":"one_time_secret_abc","has_stream_key":true,"status":"pending","created_at":"2026-12-25T12:00:00Z"}
                """
                return (response, Data(body.utf8))
            }
            if path.hasSuffix("/api/v1/channels/studio-a/live") {
                let body = """
                {"channel_id":"studio-a","room_name":"mumbo-studio-a","e2ee_enabled":false,"whip_available":true,"max_concurrent_streams":2,"active_count":1,"streams":[]}
                """
                return (response, Data(body.utf8))
            }
            if path.hasSuffix("/token") {
                let body = """
                {"url":"ws://demo.local:7880","token":"mock-jwt","room_name":"mumbo-studio-a","channel_id":"studio-a","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T13:00:00Z"}
                """
                return (response, Data(body.utf8))
            }
            if path.hasSuffix("/api/v1/channels") {
                let body = """
                {"channels":[{"id":"studio-a","parent_id":"","name":"Studio A","description":"","position":0,"max_users":0,"temporary":false,"has_password":false,"room_name":"mumbo-studio-a","allow_screen_share":true,"allow_video":false,"e2ee_enabled":false,"created_at":"2026-12-25T00:00:00Z"}]}
                """
                return (response, Data(body.utf8))
            }
            if path.hasSuffix("/api/v1/presence") {
                return (response, Data("{\"participants\":[]}".utf8))
            }
            if path.hasSuffix("/api/v1/server") {
                let body = """
                {"server_id":"srv-1","name":"Demo Server","version":"1.0","protocol_version":"1","livekit_url":"ws://demo.local:7880","root_channel_id":"studio-a","channel_count":1}
                """
                return (response, Data(body.utf8))
            }
            return (response, Data("{\"ingress_id\":\"IN_live\",\"channel_id\":\"studio-a\",\"room_name\":\"mumbo-studio-a\",\"deleted\":true}".utf8))
        }

        let defaults = UserDefaults(suiteName: "mumbo.livestage.tests.\(UUID().uuidString)")!
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertFalse(prefs.autoWatchLiveStreams)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubLiveStageURLProtocol.self]
        let stubSession = URLSession(configuration: config)
        let mockTransport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: mockTransport,
            userDefaults: defaults,
            preferences: prefs,
            eventStreamFactory: { _, _ in AsyncThrowingStream { $0.finish() } },
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: stubSession) }
        )

        let bookmark = MumboServerBookmark(name: "Demo Server", baseURLString: "http://demo.local:8080", identity: "alice", displayName: "Alice")
        await store.connect(to: bookmark, autoJoinRoot: false)
        XCTAssertTrue(store.isConnectedToServer)
        let channel = try XCTUnwrap(store.channels.first)
        await store.joinChannel(channel, isUserInitiated: true)
        XCTAssertEqual(store.activeChannelID, "studio-a")

        // Create WHIP session
        let started = await store.startWhipIngress(title: "Demo", preset: .bypass)
        XCTAssertTrue(started)
        XCTAssertTrue(store.activeWhipSession?.hasLiveSecret == true)

        // Sheet dismiss wipes secret in-memory immediately
        store.dismissGoLiveSheet()
        XCTAssertTrue(store.activeWhipSession?.isSecretWiped == true)
        XCTAssertEqual(store.activeWhipSession?.streamKey, "")

        // Recreate & verify leaveChannel wipes secret and clears session
        let started2 = await store.startWhipIngress(title: "Demo 2", preset: .p720_30)
        XCTAssertTrue(started2)
        await store.leaveChannel()
        XCTAssertNil(store.activeWhipSession)

        // Recreate & verify unexpected disconnect wipes secret and clears session
        await store.joinChannel(channel, isUserInitiated: true)
        let started4 = await store.startWhipIngress(title: "Demo 4", preset: .bypass)
        XCTAssertTrue(started4)
        XCTAssertTrue(store.activeWhipSession?.hasLiveSecret == true)
        await mockTransport.disconnect()
        XCTAssertNil(store.activeWhipSession)

        // Recreate & verify handleApplicationWillTerminate wipes secret and terminates session
        await store.joinChannel(channel, isUserInitiated: true)
        XCTAssertEqual(store.activeChannelID, "studio-a")
        let started3 = await store.startWhipIngress(title: "Demo 3", preset: .bypass)
        XCTAssertTrue(started3)
        await store.handleApplicationWillTerminate()
        XCTAssertNil(store.activeWhipSession)
        XCTAssertFalse(store.isConnectedToServer)
    }

    @MainActor
    func testChannelSwitchWipesWhipSecretAndReconnectClearsSession() async throws {
        StubLiveStageURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let statusCode = (path.hasSuffix("/live/whip") && request.httpMethod == "POST") ? 201 : 200
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            if path.hasSuffix("/live/whip") && request.httpMethod == "POST" {
                let body = """
                {"ingress_id":"IN_sw","channel_id":"studio-a","room_name":"mumbo-studio-a","participant_identity":"whip-sw","owner_identity":"alice","title":"Switch Test","preset":"bypass","enable_transcoding":false,"whip_url":"https://whip.demo.local/w","stream_key":"secret_before_switch","has_stream_key":true,"status":"pending","created_at":"2026-12-25T12:00:00Z"}
                """
                return (response, Data(body.utf8))
            }
            if path.contains("/live") {
                let body = """
                {"channel_id":"studio-a","room_name":"mumbo-studio-a","e2ee_enabled":false,"whip_available":true,"max_concurrent_streams":2,"active_count":0,"streams":[]}
                """
                return (response, Data(body.utf8))
            }
            if path.hasSuffix("/token") {
                let ch = path.contains("studio-b") ? "studio-b" : "studio-a"
                let body = """
                {"url":"ws://demo.local:7880","token":"jwt-\(ch)","room_name":"mumbo-\(ch)","channel_id":"\(ch)","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T13:00:00Z"}
                """
                return (response, Data(body.utf8))
            }
            if path.hasSuffix("/channels") {
                let body = """
                {"channels":[{"id":"studio-a","parent_id":"","name":"Studio A","description":"","position":0,"max_users":0,"temporary":false,"has_password":false,"room_name":"mumbo-studio-a","allow_screen_share":true,"allow_video":false,"e2ee_enabled":false,"created_at":"2026-12-25T00:00:00Z"},{"id":"studio-b","parent_id":"","name":"Studio B","description":"","position":1,"max_users":0,"temporary":false,"has_password":false,"room_name":"mumbo-studio-b","allow_screen_share":true,"allow_video":false,"e2ee_enabled":false,"created_at":"2026-12-25T00:00:00Z"}]}
                """
                return (response, Data(body.utf8))
            }
            if path.hasSuffix("/presence") {
                return (response, Data("{\"participants\":[]}".utf8))
            }
            if path.hasSuffix("/server") {
                let body = """
                {"server_id":"srv-1","name":"Demo Server","version":"1.0","protocol_version":"1","livekit_url":"ws://demo.local:7880","root_channel_id":"studio-a","channel_count":2}
                """
                return (response, Data(body.utf8))
            }
            return (response, Data("{}".utf8))
        }

        let defaults = UserDefaults(suiteName: "mumbo.livestage.switch.\(UUID().uuidString)")!
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubLiveStageURLProtocol.self]
        let stubSession = URLSession(configuration: config)
        let mockTransport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: mockTransport,
            userDefaults: defaults,
            preferences: prefs,
            eventStreamFactory: { _, _ in AsyncThrowingStream { $0.finish() } },
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: stubSession) }
        )
        let bookmark = MumboServerBookmark(name: "Demo Server", baseURLString: "http://demo.local:8080", identity: "alice", displayName: "Alice")
        await store.connect(to: bookmark, autoJoinRoot: false)
        let chA = store.channels[0]
        let chB = store.channels[1]

        // Channel switch wipes active WHIP session & secret
        await store.joinChannel(chA, isUserInitiated: true)
        let started = await store.startWhipIngress(title: "Switch Test", preset: .bypass)
        XCTAssertTrue(started)
        XCTAssertTrue(store.activeWhipSession?.hasLiveSecret == true)
        await store.joinChannel(chB, isUserInitiated: true)
        XCTAssertEqual(store.activeChannelID, "studio-b")
        XCTAssertNil(store.activeWhipSession)

        // Same-server reconnect wipes active WHIP session & secret
        let started2 = await store.startWhipIngress(title: "Reconnect Test", preset: .bypass)
        XCTAssertTrue(started2)
        await store.connect(to: bookmark, autoJoinRoot: false)
        XCTAssertNil(store.activeWhipSession)
    }

    @MainActor
    func testSyncMediaDoesNotAutoWatchTransportSubscribedVideoTracks() async throws {
        let defaults = UserDefaults(suiteName: "mumbo.livestage.sync.\(UUID().uuidString)")!
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertFalse(prefs.autoWatchLiveStreams)
        let mockTransport = MockVoiceTransport()
        let store = MumboSessionStore(voiceTransport: mockTransport, userDefaults: defaults, preferences: prefs)
        let token = JoinTokenResponse(
            url: "ws://demo.local:7880",
            token: "jwt",
            channelID: "studio-a",
            roomName: "mumbo-studio-a",
            identity: "alice",
            displayName: "Alice",
            expiresAt: "2026-12-25T13:00:00Z"
        )
        try await mockTransport.connect(using: token)
        store.applyJoinedChannel(channelID: "studio-a")
        mockTransport.simulateRemoteVideoTrack(
            RemoteVideoTrackInfo(id: "TR_auto", participantID: "bob", source: .screenShare, isSubscribed: true)
        )
        XCTAssertTrue(store.activeWatchedTrackIDs.isEmpty)
    }

    @MainActor
    func testOnDemandDefaultAndAutoWatchCapPlusSSEUpdates() async throws {
        StubLiveStageURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            if path.hasSuffix("/api/v1/channels/studio-a/live") {
                let body = """
                {"channel_id":"studio-a","room_name":"mumbo-studio-a","e2ee_enabled":false,"whip_available":true,"max_concurrent_streams":2,"active_count":3,"streams":[{"stream_id":"st-1","channel_id":"studio-a","room_name":"mumbo-studio-a","source":"screen_share","participant_identity":"bob","status":"live","track_sid":"TR_1","has_audio":true,"has_video":true},{"stream_id":"st-2","channel_id":"studio-a","room_name":"mumbo-studio-a","source":"whip","participant_identity":"whip-1","status":"live","track_sid":"TR_2","has_audio":true,"has_video":true},{"stream_id":"st-3","channel_id":"studio-a","room_name":"mumbo-studio-a","source":"screen_share","participant_identity":"carol","status":"live","track_sid":"TR_3","has_audio":false,"has_video":true}]}
                """
                return (response, Data(body.utf8))
            }
            if path.hasSuffix("/token") {
                let body = """
                {"url":"ws://demo.local:7880","token":"mock-jwt","room_name":"mumbo-studio-a","channel_id":"studio-a","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T13:00:00Z"}
                """
                return (response, Data(body.utf8))
            }
            if path.hasSuffix("/api/v1/channels") {
                let body = """
                {"channels":[{"id":"studio-a","parent_id":"","name":"Studio A","description":"","position":0,"max_users":0,"temporary":false,"has_password":false,"room_name":"mumbo-studio-a","allow_screen_share":true,"allow_video":false,"e2ee_enabled":false,"created_at":"2026-12-25T00:00:00Z"}]}
                """
                return (response, Data(body.utf8))
            }
            if path.hasSuffix("/api/v1/presence") {
                return (response, Data("{\"participants\":[]}".utf8))
            }
            if path.hasSuffix("/api/v1/server") {
                let body = """
                {"server_id":"srv-1","name":"Demo Server","version":"1.0","protocol_version":"1","livekit_url":"ws://demo.local:7880","root_channel_id":"studio-a","channel_count":1}
                """
                return (response, Data(body.utf8))
            }
            return (response, Data("{}".utf8))
        }

        let defaults = UserDefaults(suiteName: "mumbo.livestage.autowatch.\(UUID().uuidString)")!
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let (stream, continuation) = AsyncThrowingStream<MumboServerEvent, Error>.makeStream()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubLiveStageURLProtocol.self]
        let stubSession = URLSession(configuration: config)
        let mockTransport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: mockTransport,
            userDefaults: defaults,
            preferences: prefs,
            eventStreamFactory: { _, _ in stream },
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: stubSession) }
        )
        let bookmark = MumboServerBookmark(name: "Demo Server", baseURLString: "http://demo.local:8080", identity: "alice", displayName: "Alice")
        await store.connect(to: bookmark, autoJoinRoot: false)
        let channel = try XCTUnwrap(store.channels.first)
        await store.joinChannel(channel, isUserInitiated: true)

        mockTransport.simulateRemoteVideoTrack(
            RemoteVideoTrackInfo(id: "TR_1", participantID: "bob", source: .screenShare, isSubscribed: false)
        )
        mockTransport.simulateRemoteVideoTrack(
            RemoteVideoTrackInfo(id: "TR_2", participantID: "whip-1", source: .screenShare, isSubscribed: false, streamKind: .whipIngress)
        )
        mockTransport.simulateRemoteVideoTrack(
            RemoteVideoTrackInfo(id: "TR_3", participantID: "carol", source: .screenShare, isSubscribed: false)
        )

        // Default autoWatchLiveStreams == false -> zero auto-subscribes
        await store.refreshChannelLiveStreams(channelID: "studio-a")
        XCTAssertTrue(store.activeWatchedTrackIDs.isEmpty)
        XCTAssertEqual(store.liveStreamCountByChannel["studio-a"], 3)

        // Opt-in autoWatchLiveStreams == true -> subscribes at most maxConcurrentStreams (2)
        prefs.autoWatchLiveStreams = true
        await store.refreshChannelLiveStreams(channelID: "studio-a")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(store.activeWatchedTrackIDs.count, 2)

        // SSE live_stream_ended removes stream from channel count
        let ended = LiveStream(
            streamID: "st-3",
            channelID: "studio-a",
            roomName: "mumbo-studio-a",
            source: .screenShare,
            participantIdentity: "carol",
            status: .ending,
            trackSID: "TR_3",
            hasAudio: false,
            hasVideo: true
        )
        continuation.yield(MumboServerEvent(id: 100, type: "live_stream_ended", channelID: "studio-a", liveStream: ended))
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(store.liveStreamCountByChannel["studio-a"], 2)
        continuation.finish()
    }

    @MainActor
    func testDirectScreenShareEnforcesExcludeCurrentProcessAudioAndAudioPreferences() async throws {
        let mockTransport = MockVoiceTransport()
        let token = JoinTokenResponse(
            url: "ws://demo.local:7880",
            token: "jwt",
            channelID: "studio-a",
            roomName: "mumbo-studio-a",
            identity: "alice",
            displayName: "Alice",
            expiresAt: "2026-12-25T13:00:00Z"
        )
        try await mockTransport.connect(using: token)
        mockTransport.setChannelMediaACL(ChannelMediaACL(allowScreenShare: true, allowVideo: false))

        let store = MumboSessionStore(voiceTransport: mockTransport)
        store.applyJoinedChannel(channelID: "studio-a")
        mockTransport.onStateChange?()

        var unsafeConfig = ScreenShareCaptureOptionsConfig(
            preset: .p720_30,
            showCursor: true,
            includeSystemAudio: true,
            excludeCurrentProcessAudio: false
        )
        unsafeConfig.excludeCurrentProcessAudio = false

        let ok = await store.startDirectScreenShare(config: unsafeConfig)
        XCTAssertTrue(ok)
        XCTAssertEqual(mockTransport.lastScreenShareConfig?.excludeCurrentProcessAudio, true)
        XCTAssertEqual(mockTransport.lastScreenShareConfig?.preset, .p720_30)
        XCTAssertTrue(mockTransport.lastScreenShareIncludeAppAudio)

        await store.setStreamAudioVolume(trackID: "TR_1", volume: 1.5)
        await store.toggleStreamAudioMute(trackID: "TR_1")
        XCTAssertEqual(mockTransport.remoteStreamAudioVolumes["TR_1"], 1.5)
        XCTAssertTrue(mockTransport.remoteStreamAudioMutedIDs.contains("TR_1"))
    }
}

private final class StubLiveStageURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    static func reset() {
        handler = nil
    }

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
