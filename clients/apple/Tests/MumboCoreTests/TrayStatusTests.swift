import XCTest
@testable import MumboCore

final class TrayStatusTests: XCTestCase {

    // MARK: - 5-State Person Silhouette Descriptors (#999)

    func testTrayIconStatesUseCanonicalPersonSilhouetteDescriptors() {
        for state in MumboTrayIconState.allCases {
            XCTAssertEqual(state.symbolName, "person.fill")
        }

        XCTAssertEqual(MumboTrayIconState.deafened.color, .red)
        XCTAssertEqual(MumboTrayIconState.deafened.color.hexRGB, "#FF3B30")
        XCTAssertFalse(MumboTrayIconState.deafened.usesTemplateRendering)
        XCTAssertFalse(MumboTrayIconState.deafened.hasSpeakingGlow)
        XCTAssertEqual(MumboTrayIconState.deafened.baseAlpha, 1.0, accuracy: 0.0001)
        XCTAssertFalse(MumboTrayIconState.deafened.isTranslucent)
        XCTAssertEqual(MumboTrayIconState.deafened.badge, .deafened)
        XCTAssertEqual(MumboTrayIconState.deafened.badgeSymbolName, "speaker.slash.fill")

        XCTAssertEqual(MumboTrayIconState.muted.color, .orange)
        XCTAssertEqual(MumboTrayIconState.muted.color.hexRGB, "#FF9500")
        XCTAssertFalse(MumboTrayIconState.muted.usesTemplateRendering)
        XCTAssertFalse(MumboTrayIconState.muted.hasSpeakingGlow)
        XCTAssertEqual(MumboTrayIconState.muted.baseAlpha, 1.0, accuracy: 0.0001)
        XCTAssertFalse(MumboTrayIconState.muted.isTranslucent)
        XCTAssertEqual(MumboTrayIconState.muted.badge, .muted)
        XCTAssertEqual(MumboTrayIconState.muted.badgeSymbolName, "mic.slash.fill")

        XCTAssertEqual(MumboTrayIconState.talking.color, .green)
        XCTAssertEqual(MumboTrayIconState.talking.color.hexRGB, "#34C759")
        XCTAssertFalse(MumboTrayIconState.talking.usesTemplateRendering)
        XCTAssertTrue(MumboTrayIconState.talking.hasSpeakingGlow)
        XCTAssertEqual(MumboTrayIconState.talking.baseAlpha, 1.0, accuracy: 0.0001)
        XCTAssertFalse(MumboTrayIconState.talking.isTranslucent)
        XCTAssertEqual(MumboTrayIconState.talking.badge, .none)
        XCTAssertNil(MumboTrayIconState.talking.badgeSymbolName)

        XCTAssertEqual(MumboTrayIconState.idle.color, .gray)
        XCTAssertNil(MumboTrayIconState.idle.color.hexRGB)
        XCTAssertTrue(MumboTrayIconState.idle.usesTemplateRendering)
        XCTAssertFalse(MumboTrayIconState.idle.hasSpeakingGlow)
        XCTAssertEqual(MumboTrayIconState.idle.baseAlpha, 1.0, accuracy: 0.0001)
        XCTAssertFalse(MumboTrayIconState.idle.isTranslucent)
        XCTAssertEqual(MumboTrayIconState.idle.badge, .none)
        XCTAssertNil(MumboTrayIconState.idle.badgeSymbolName)

        XCTAssertEqual(MumboTrayIconState.disconnected.color, .translucent)
        XCTAssertNil(MumboTrayIconState.disconnected.color.hexRGB)
        XCTAssertTrue(MumboTrayIconState.disconnected.usesTemplateRendering)
        XCTAssertFalse(MumboTrayIconState.disconnected.hasSpeakingGlow)
        XCTAssertEqual(MumboTrayIconState.disconnected.baseAlpha, 0.45, accuracy: 0.0001)
        XCTAssertTrue(MumboTrayIconState.disconnected.isTranslucent)
        XCTAssertEqual(MumboTrayIconState.disconnected.badge, .none)
        XCTAssertNil(MumboTrayIconState.disconnected.badgeSymbolName)
    }

    func testIdleToTalkingPreservesMenuItemsWhileUpdatingIconAndStatusLine() {
        let idleInput = MumboTrayInput(
            isConnectedToServer: true,
            isVoiceConnected: true,
            isTalking: false,
            serverName: "Studio",
            activeChannelName: "Lobby"
        )
        let talkingInput = MumboTrayInput(
            isConnectedToServer: true,
            isVoiceConnected: true,
            isTalking: true,
            serverName: "Studio",
            activeChannelName: "Lobby"
        )

        let idleSnapshot = MumboTrayStatusReducer.buildMenu(from: idleInput)
        let talkingSnapshot = MumboTrayStatusReducer.buildMenu(from: talkingInput)

        XCTAssertEqual(idleSnapshot.iconState, .idle)
        XCTAssertEqual(talkingSnapshot.iconState, .talking)
        XCTAssertEqual(idleSnapshot.statusLine, "Studio · #Lobby — Connected")
        XCTAssertEqual(talkingSnapshot.statusLine, "Studio · #Lobby — Talking")
        XCTAssertEqual(idleSnapshot.items, talkingSnapshot.items)
    }

    // MARK: - Live Telemetry Tray Input Regression Tests (#999)

    private final class TrayStubProtocol: URLProtocol {
        private let lock = NSLock()
        private var finished = false

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            lock.unlock()

            let path = request.url?.path ?? ""
            let body: String
            switch path {
            case "/api/v1/server":
                body = #"{"name":"Studio","version":"1.0.0","protocol_version":"1","root_channel_id":"root","channel_count":1,"server_id":"srv-tray"}"#
            case "/api/v1/channels":
                body = #"{"channels":[{"id":"root","name":"Lobby","description":"","position":0,"max_users":0,"temporary":false,"room_name":"mumbo-root","created_at":"2026-12-30T00:00:00Z"}]}"#
            case "/api/v1/presence":
                body = #"{"participants":[]}"#
            case "/api/v1/auth/logout":
                body = #"{"status":"ok"}"#
            case "/healthz":
                body = #"{"status":"ok"}"#
            default:
                body = "{}"
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {
            lock.lock()
            finished = true
            lock.unlock()
        }
    }

    private func makeDefaults() -> UserDefaults {
        let suiteName = "mumbo.tray.status.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TrayStubProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeJoinToken(identity: String = "alice") -> JoinTokenResponse {
        JoinTokenResponse(
            url: "ws://localhost:7880",
            token: "jwt-tray-test",
            channelID: "root",
            roomName: "mumbo-root",
            identity: identity,
            displayName: "Alice",
            expiresAt: "2026-12-30T00:00:00Z"
        )
    }

    @MainActor
    private func makeStore(transport: MockVoiceTransport) -> MumboSessionStore {
        let defaults = makeDefaults()
        let session = makeStubSession()
        return MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            preferences: MumboPreferencesStore(userDefaults: defaults),
            presencePollInterval: .seconds(3600),
            serverLatencyPollInterval: .seconds(3600),
            eventStreamFactory: { _, _ in
                AsyncThrowingStream { continuation in
                    continuation.onTermination = { _ in }
                }
            },
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: session) }
        )
    }

    @MainActor
    func testTrayInputUsesAudioTelemetryWhenLiveParticipantsAreStripped() async throws {
        let transport = MockVoiceTransport()
        let store = makeStore(transport: transport)
        try await transport.connect(using: makeJoinToken(identity: "alice"))
        transport.participants = [
            MumboParticipant(
                id: "alice",
                displayName: "Alice",
                channelID: "root",
                talkingState: .talking,
                isSelf: true,
                audioLevel: 0.65
            )
        ]

        // Confirm production isolation stripped liveParticipants while leaf telemetry kept speaking ID.
        XCTAssertEqual(store.liveParticipants.first(where: { $0.isSelf })?.talkingState, .passive)
        XCTAssertTrue(store.audioTelemetry.isSpeaking("alice"))

        let talkingInput = store.trayInput
        XCTAssertTrue(talkingInput.isTalking)
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: talkingInput), .talking)

        // When only a remote participant speaks, local tray must stay .idle.
        transport.participants = [
            MumboParticipant(
                id: "alice",
                displayName: "Alice",
                channelID: "root",
                talkingState: .passive,
                isSelf: true
            ),
            MumboParticipant(
                id: "bob",
                displayName: "Bob",
                channelID: "root",
                talkingState: .talking,
                isSelf: false,
                audioLevel: 0.7
            )
        ]
        XCTAssertFalse(store.audioTelemetry.isSpeaking("alice"))
        XCTAssertTrue(store.audioTelemetry.isSpeaking("bob"))
        XCTAssertFalse(store.trayInput.isTalking)
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: store.trayInput), .idle)
    }

    @MainActor
    func testTrayInputFallsBackToEffectiveLocalIdentityWhenNoIsSelfParticipantExists() async throws {
        let transport = MockVoiceTransport()
        let store = makeStore(transport: transport)
        let bookmark = MumboServerBookmark(
            name: "Studio",
            baseURLString: "https://studio.example.org",
            identity: "alice-fallback",
            displayName: "Alice"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        try await transport.connect(using: makeJoinToken(identity: "alice-fallback"))
        transport.participants = [
            MumboParticipant(
                id: "alice-fallback",
                displayName: "Alice",
                channelID: "root",
                talkingState: .talking,
                isSelf: false,
                audioLevel: 0.55
            )
        ]

        XCTAssertNil(store.liveParticipants.first(where: { $0.isSelf }))
        XCTAssertEqual(store.effectiveLocalIdentity, "alice-fallback")
        XCTAssertEqual(store.localTrayParticipantID, "alice-fallback")
        XCTAssertTrue(store.trayInput.isTalking)
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: store.trayInput), .talking)

        // Disconnect clears activeBookmark & liveParticipants; even with stale speaking ID, fail closed.
        await store.disconnectFromServer()
        XCTAssertNil(store.localTrayParticipantID)
        store.audioTelemetry.updateParticipantLevels(["alice-fallback": 0.55], speakingIDs: ["alice-fallback"])
        XCTAssertFalse(store.trayInput.isTalking)
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: store.trayInput), .disconnected)

        // Empty local ID while connected to voice (no bookmark, no isSelf) also fails closed to .idle.
        let orphanStore = makeStore(transport: MockVoiceTransport())
        try await orphanStore.voiceTransport.connect(using: makeJoinToken(identity: "orphan"))
        orphanStore.audioTelemetry.updateParticipantLevels(["orphan": 0.5], speakingIDs: ["orphan"])
        XCTAssertNil(orphanStore.localTrayParticipantID)
        XCTAssertFalse(orphanStore.trayInput.isTalking)
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: orphanStore.trayInput), .idle)
    }

    @MainActor
    func testTrayInputSuppressesTalkingWhenMutedDeafenedServerModeratedOrNotInVoice() async throws {
        let transport = MockVoiceTransport()
        let store = makeStore(transport: transport)
        let bookmark = MumboServerBookmark(
            name: "Studio",
            baseURLString: "https://studio.example.org",
            identity: "alice",
            displayName: "Alice"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        try await transport.connect(using: makeJoinToken(identity: "alice"))
        transport.participants = [
            MumboParticipant(
                id: "alice",
                displayName: "Alice",
                channelID: "root",
                talkingState: .talking,
                isSelf: true,
                audioLevel: 0.8
            )
        ]
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: store.trayInput), .talking)

        // Local mute
        await store.toggleMute()
        XCTAssertTrue(store.isMuted)
        store.audioTelemetry.updateParticipantLevels(["alice": 0.8], speakingIDs: ["alice"])
        XCTAssertFalse(store.trayInput.isTalking)
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: store.trayInput), .muted)
        await store.toggleMute()
        XCTAssertFalse(store.isMuted)
        store.audioTelemetry.updateParticipantLevels(["alice": 0.8], speakingIDs: ["alice"])
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: store.trayInput), .talking)

        // Local deafen
        await store.toggleDeafen()
        XCTAssertTrue(store.isDeafened)
        store.audioTelemetry.updateParticipantLevels(["alice": 0.8], speakingIDs: ["alice"])
        XCTAssertFalse(store.trayInput.isTalking)
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: store.trayInput), .deafened)
        await store.toggleDeafen()
        XCTAssertFalse(store.isDeafened)
        if store.isMuted {
            await store.toggleMute()
        }
        XCTAssertFalse(store.isMuted)
        store.audioTelemetry.updateParticipantLevels(["alice": 0.8], speakingIDs: ["alice"])
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: store.trayInput), .talking)

        // Server mute
        transport.setServerModerationState(muted: true, deafened: false)
        XCTAssertTrue(store.isServerMuted)
        store.audioTelemetry.updateParticipantLevels(["alice": 0.8], speakingIDs: ["alice"])
        XCTAssertFalse(store.trayInput.isTalking)
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: store.trayInput), .muted)

        // Server deafen
        transport.setServerModerationState(muted: false, deafened: true)
        XCTAssertTrue(store.isServerDeafened)
        store.audioTelemetry.updateParticipantLevels(["alice": 0.8], speakingIDs: ["alice"])
        XCTAssertFalse(store.trayInput.isTalking)
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: store.trayInput), .deafened)

        // Clear server moderation and unlock local deafen/mute.
        transport.setServerModerationState(muted: false, deafened: false)
        if store.isDeafened { await store.toggleDeafen() }
        if store.isMuted { await store.toggleMute() }
        store.audioTelemetry.updateParticipantLevels(["alice": 0.8], speakingIDs: ["alice"])
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: store.trayInput), .talking)

        // Connected to server but not in voice (even if speakingParticipantIDs still contains local ID).
        await transport.disconnect()
        store.audioTelemetry.updateParticipantLevels(["alice": 0.8], speakingIDs: ["alice"])
        XCTAssertTrue(store.isConnectedToServer)
        XCTAssertFalse(store.isVoiceActive)
        XCTAssertFalse(store.trayInput.isTalking)
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: store.trayInput), .idle)

        // Fully disconnected.
        await store.disconnectFromServer()
        store.audioTelemetry.updateParticipantLevels(["alice": 0.8], speakingIDs: ["alice"])
        XCTAssertFalse(store.isConnectedToServer)
        XCTAssertFalse(store.isVoiceActive)
        XCTAssertFalse(store.trayInput.isTalking)
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: store.trayInput), .disconnected)
    }

    // MARK: - 5-State Priority Reducer Tests

    func testTrayIconStatePrecedenceDeafenedBeatsAll() {
        let input = MumboTrayInput(
            isConnectedToServer: true,
            isVoiceConnected: true,
            isDeafened: true,
            isMuted: true,
            isTalking: true
        )
        let state = MumboTrayStatusReducer.resolveState(from: input)
        XCTAssertEqual(state, .deafened)
        XCTAssertEqual(state.color, .red)
        XCTAssertFalse(state.isTranslucent)
    }

    func testTrayIconStatePrecedenceServerDeafenedBeatsMutedAndTalking() {
        let input = MumboTrayInput(
            isConnectedToServer: true,
            isVoiceConnected: true,
            isDeafened: false,
            isServerDeafened: true,
            isMuted: true,
            isTalking: true
        )
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: input), .deafened)
    }

    func testTrayIconStatePrecedenceMutedBeatsTalking() {
        let input = MumboTrayInput(
            isConnectedToServer: true,
            isVoiceConnected: true,
            isDeafened: false,
            isMuted: true,
            isTalking: true
        )
        let state = MumboTrayStatusReducer.resolveState(from: input)
        XCTAssertEqual(state, .muted)
        XCTAssertEqual(state.color, .orange)
    }

    func testTrayIconStatePrecedenceServerMutedBeatsTalking() {
        let input = MumboTrayInput(
            isConnectedToServer: true,
            isVoiceConnected: true,
            isServerMuted: true,
            isTalking: true
        )
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: input), .muted)
    }

    func testTrayIconStateTalkingBeatsIdle() {
        let input = MumboTrayInput(
            isConnectedToServer: true,
            isVoiceConnected: true,
            isTalking: true
        )
        let state = MumboTrayStatusReducer.resolveState(from: input)
        XCTAssertEqual(state, .talking)
        XCTAssertEqual(state.color, .green)
    }

    func testTrayIconStateIdleWhenOnlineNotTalkingMutedOrDeafened() {
        let input = MumboTrayInput(
            isConnectedToServer: true,
            isVoiceConnected: false
        )
        let state = MumboTrayStatusReducer.resolveState(from: input)
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(state.color, .gray)
    }

    func testTrayIconStateDisconnectedWhenOfflineEvenIfFlagsSet() {
        let input = MumboTrayInput(
            isConnectedToServer: false,
            isVoiceConnected: false,
            isDeafened: true,
            isMuted: true,
            isTalking: true
        )
        let state = MumboTrayStatusReducer.resolveState(from: input)
        XCTAssertEqual(state, .disconnected)
        XCTAssertEqual(state.color, .translucent)
        XCTAssertTrue(state.isTranslucent)
    }

    // MARK: - Context-Aware Menu Tests

    func testOfflineMenuHidesAllConnectedOnlyItems() {
        let snapshot = MumboTrayStatusReducer.buildMenu(from: MumboTrayInput())
        XCTAssertEqual(snapshot.iconState, .disconnected)
        XCTAssertEqual(snapshot.statusLine, "Disconnected")
        XCTAssertFalse(snapshot.items.contains(where: { $0.isConnectedOnly }))
        XCTAssertEqual(
            snapshot.items.map(\.action),
            [.openMainWindow, .openPreferences, .quit]
        )
    }

    func testConnectedVoiceMenuIncludesConnectedControlsAndStatusLine() {
        let input = MumboTrayInput(
            isConnectedToServer: true,
            isVoiceConnected: true,
            isMuted: false,
            isTalking: true,
            serverName: "Studio",
            activeChannelName: "Lobby"
        )
        let snapshot = MumboTrayStatusReducer.buildMenu(from: input)
        XCTAssertEqual(snapshot.iconState, .talking)
        XCTAssertEqual(snapshot.statusLine, "Studio · #Lobby — Talking")
        XCTAssertEqual(
            snapshot.items.map(\.action),
            [
                .openMainWindow,
                .toggleMute,
                .toggleDeafen,
                .leaveChannel,
                .disconnectFromServer,
                .openPreferences,
                .quit
            ]
        )
        let leaveItem = snapshot.items.first(where: { $0.action == .leaveChannel })
        XCTAssertEqual(leaveItem?.title, "Leave #Lobby")
    }

    func testServerModeratedMenuDisablesLocalUnmuteAndUndeafen() {
        let input = MumboTrayInput(
            isConnectedToServer: true,
            isVoiceConnected: true,
            isServerDeafened: true,
            isServerMuted: true
        )
        let snapshot = MumboTrayStatusReducer.buildMenu(from: input)
        let muteItem = snapshot.items.first(where: { $0.action == .toggleMute })
        let deafenItem = snapshot.items.first(where: { $0.action == .toggleDeafen })
        XCTAssertEqual(muteItem?.isEnabled, false)
        XCTAssertEqual(muteItem?.isChecked, true)
        XCTAssertEqual(deafenItem?.isEnabled, false)
        XCTAssertEqual(deafenItem?.isChecked, true)
    }

    // MARK: - Quit-on-Main-Window-Close Policy Tests (#472)

    func testWindowClosePolicyClosesNormallyAndTerminatesApp() {
        XCTAssertFalse(MumboWindowClosePolicy.allowsAutomaticWindowTabbing)
        XCTAssertTrue(MumboWindowClosePolicy.shouldTerminateAfterLastWindowClosed)
        XCTAssertEqual(MumboWindowClosePolicy.mainWindowFrameAutosaveName, "MumboMainWindow")

        XCTAssertEqual(
            MumboWindowClosePolicy.actionForMainWindowClose(
                isConnectedToServer: true,
                isVoiceConnected: true,
                isTerminating: false
            ),
            .closeNormally
        )
        XCTAssertEqual(
            MumboWindowClosePolicy.actionForMainWindowClose(
                isConnectedToServer: false,
                isVoiceConnected: false,
                isTerminating: false
            ),
            .closeNormally
        )
        XCTAssertEqual(
            MumboWindowClosePolicy.actionForMainWindowClose(
                isConnectedToServer: true,
                isVoiceConnected: true,
                isTerminating: true
            ),
            .closeNormally
        )
    }

    func testMacMenuBarLayoutCoversAllMovedSecondaryActionsAndGating() {
        let allMenuCommands = MumboMacMenuBarLayout.Menu.allCases.flatMap {
            MumboMacMenuBarLayout.commands(in: $0)
        }
        XCTAssertEqual(
            Set(allMenuCommands),
            Set(MumboMacMenuBarLayout.Command.allCases)
        )
        XCTAssertEqual(allMenuCommands.count, MumboMacMenuBarLayout.Command.allCases.count)

        XCTAssertEqual(MumboMacMenuBarLayout.commands(in: .appSettings), [.settings])
        XCTAssertEqual(
            MumboMacMenuBarLayout.commands(in: .server),
            [
                .connectionStats,
                .refresh,
                .moderationOperatorSignIn,
                .moderationBanList,
                .moderationRegisteredUsers,
                .disconnectFromServer
            ]
        )
        XCTAssertEqual(
            MumboMacMenuBarLayout.commands(in: .channel),
            [.createChannel, .toggleHiddenChannels]
        )
        XCTAssertEqual(
            MumboMacMenuBarLayout.commands(in: .voice),
            [.mute, .deafen, .leaveVoiceChannel]
        )
        XCTAssertEqual(
            MumboMacMenuBarLayout.commands(in: .window),
            [.audioPluginMixer]
        )

        // Disconnected gating
        XCTAssertTrue(MumboMacMenuBarLayout.isCommandEnabled(.settings, isConnectedToServer: false, isVoiceActive: false, isAdminAuthenticated: false))
        XCTAssertTrue(MumboMacMenuBarLayout.isCommandEnabled(.audioPluginMixer, isConnectedToServer: false, isVoiceActive: false, isAdminAuthenticated: false))
        XCTAssertFalse(MumboMacMenuBarLayout.isCommandEnabled(.connectionStats, isConnectedToServer: false, isVoiceActive: false, isAdminAuthenticated: false))
        XCTAssertFalse(MumboMacMenuBarLayout.isCommandEnabled(.createChannel, isConnectedToServer: false, isVoiceActive: false, isAdminAuthenticated: false))
        XCTAssertFalse(MumboMacMenuBarLayout.isCommandEnabled(.toggleHiddenChannels, isConnectedToServer: false, isVoiceActive: false, isAdminAuthenticated: false))
        XCTAssertFalse(MumboMacMenuBarLayout.isCommandEnabled(.refresh, isConnectedToServer: false, isVoiceActive: false, isAdminAuthenticated: false))
        XCTAssertFalse(MumboMacMenuBarLayout.isCommandEnabled(.disconnectFromServer, isConnectedToServer: false, isVoiceActive: false, isAdminAuthenticated: false))
        XCTAssertFalse(MumboMacMenuBarLayout.isCommandEnabled(.leaveVoiceChannel, isConnectedToServer: true, isVoiceActive: false, isAdminAuthenticated: false))

        // Connected non-admin gating
        XCTAssertTrue(MumboMacMenuBarLayout.isCommandEnabled(.moderationOperatorSignIn, isConnectedToServer: true, isVoiceActive: false, isAdminAuthenticated: false))
        XCTAssertFalse(MumboMacMenuBarLayout.isCommandEnabled(.moderationBanList, isConnectedToServer: true, isVoiceActive: false, isAdminAuthenticated: false))
        XCTAssertFalse(MumboMacMenuBarLayout.isCommandEnabled(.moderationRegisteredUsers, isConnectedToServer: true, isVoiceActive: false, isAdminAuthenticated: false))

        // Connected admin + voice + server moderation gating
        XCTAssertTrue(MumboMacMenuBarLayout.isCommandEnabled(.moderationBanList, isConnectedToServer: true, isVoiceActive: true, isAdminAuthenticated: true))
        XCTAssertTrue(MumboMacMenuBarLayout.isCommandEnabled(.moderationRegisteredUsers, isConnectedToServer: true, isVoiceActive: true, isAdminAuthenticated: true))
        XCTAssertTrue(MumboMacMenuBarLayout.isCommandEnabled(.leaveVoiceChannel, isConnectedToServer: true, isVoiceActive: true, isAdminAuthenticated: false))
        XCTAssertFalse(MumboMacMenuBarLayout.isCommandEnabled(.mute, isConnectedToServer: true, isVoiceActive: true, isAdminAuthenticated: false, isServerMuted: true))
        XCTAssertFalse(MumboMacMenuBarLayout.isCommandEnabled(.deafen, isConnectedToServer: true, isVoiceActive: true, isAdminAuthenticated: false, isServerDeafened: true))
        XCTAssertFalse(MumboMacMenuBarLayout.isCommandEnabled(.mute, isConnectedToServer: true, isVoiceActive: true, isAdminAuthenticated: false, isServerDeafened: true))
    }

    func testMenuBarNotificationsAreUnique() {
        let names: [Notification.Name] = [
            .mumboFocusMainWindow,
            .mumboOpenPreferences,
            .mumboOpenAudioSettings,
            .mumboOpenAudioMixer,
            .mumboOpenConnectionStats,
            .mumboOpenAdminAuth,
            .mumboOpenBanList,
            .mumboOpenRegisteredUsers,
            .mumboCreateChannel
        ]
        XCTAssertEqual(Set(names).count, names.count)
    }

    // MARK: - iOS Hardware Mute Sync State Machine Tests

    func testHardwareMuteSyncDegradesCleanlyWhenUnsupportedOnMacOS() {
        var sync = MumboHardwareMuteSyncStateMachine(isSupported: false)
        sync.setCallActive(true, effectiveMuted: false)

        XCTAssertEqual(sync.syncAppToHardware(effectiveMuted: true), .none)
        XCTAssertEqual(
            sync.handleHardwareMuteNotification(
                hardwareMuted: true,
                isServerMuted: false,
                isServerDeafened: false,
                isDeafened: false,
                bluetoothLockAccepted: true
            ),
            .ignore(reason: .inactiveOrUnsupported)
        )
    }

    func testHardwareMuteSyncBidirectionalAndSuppressesAppEcho() {
        var sync = MumboHardwareMuteSyncStateMachine(isSupported: true)
        sync.setCallActive(true, effectiveMuted: false)

        // App -> Hardware mute
        XCTAssertEqual(sync.syncAppToHardware(effectiveMuted: true), .setHardwareInputMuted(true))
        sync.recordHardwareSyncResult(targetMuted: true, succeeded: true)

        // Immediate notification echoing the app-initiated mute is ignored
        XCTAssertEqual(
            sync.handleHardwareMuteNotification(
                hardwareMuted: true,
                isServerMuted: false,
                isServerDeafened: false,
                isDeafened: false,
                bluetoothLockAccepted: true
            ),
            .ignore(reason: .echoFromAppSync)
        )

        // Hardware -> App unmute (e.g. AirPods stem press)
        XCTAssertEqual(
            sync.handleHardwareMuteNotification(
                hardwareMuted: false,
                isServerMuted: false,
                isServerDeafened: false,
                isDeafened: false,
                bluetoothLockAccepted: true
            ),
            .applyAppMute(muted: false, shouldUndeafen: false)
        )

        // Subsequent app sync for the same state is a no-op (prevents feedback loop)
        XCTAssertEqual(sync.syncAppToHardware(effectiveMuted: false), .none)
    }

    func testHardwareMuteSyncEnforcesBluetoothLockAndServerModeration() {
        var sync = MumboHardwareMuteSyncStateMachine(isSupported: true)
        sync.setCallActive(true, effectiveMuted: true)
        _ = sync.syncAppToHardware(effectiveMuted: true)
        sync.recordHardwareSyncResult(targetMuted: true, succeeded: true)
        // Consume echo
        _ = sync.handleHardwareMuteNotification(
            hardwareMuted: true,
            isServerMuted: false,
            isServerDeafened: false,
            isDeafened: false,
            bluetoothLockAccepted: true
        )

        // Bluetooth route-change 1.5s lock rejects spurious hardware unmute and reasserts muted=true
        XCTAssertEqual(
            sync.handleHardwareMuteNotification(
                hardwareMuted: false,
                isServerMuted: false,
                isServerDeafened: false,
                isDeafened: false,
                bluetoothLockAccepted: false
            ),
            .reassertHardwareMuted(true)
        )
        sync.recordHardwareSyncResult(targetMuted: true, succeeded: true)
        // Consume reassert echo
        _ = sync.handleHardwareMuteNotification(
            hardwareMuted: true,
            isServerMuted: false,
            isServerDeafened: false,
            isDeafened: false,
            bluetoothLockAccepted: true
        )

        // Server-muted user pressing hardware unmute must reassert hardware muted=true
        XCTAssertEqual(
            sync.handleHardwareMuteNotification(
                hardwareMuted: false,
                isServerMuted: true,
                isServerDeafened: false,
                isDeafened: false,
                bluetoothLockAccepted: true
            ),
            .reassertHardwareMuted(true)
        )
    }

    func testHardwareUnmuteWhileLocallyDeafenedRequestsUndeafen() {
        var sync = MumboHardwareMuteSyncStateMachine(isSupported: true)
        sync.setCallActive(true, effectiveMuted: true)

        XCTAssertEqual(
            sync.handleHardwareMuteNotification(
                hardwareMuted: false,
                isServerMuted: false,
                isServerDeafened: false,
                isDeafened: true,
                bluetoothLockAccepted: true
            ),
            .applyAppMute(muted: false, shouldUndeafen: true)
        )
    }

    func testHardwareSyncFailureClearsPendingTargetForRetry() {
        var sync = MumboHardwareMuteSyncStateMachine(isSupported: true)
        sync.setCallActive(true, effectiveMuted: false)

        XCTAssertEqual(sync.syncAppToHardware(effectiveMuted: true), .setHardwareInputMuted(true))
        sync.recordHardwareSyncResult(targetMuted: true, succeeded: false)

        // Because the previous call failed, retrying the same target is allowed
        XCTAssertEqual(sync.syncAppToHardware(effectiveMuted: true), .setHardwareInputMuted(true))
    }
}
