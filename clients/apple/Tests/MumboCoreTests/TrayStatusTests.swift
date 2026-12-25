import XCTest
@testable import MumboCore

final class TrayStatusTests: XCTestCase {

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
