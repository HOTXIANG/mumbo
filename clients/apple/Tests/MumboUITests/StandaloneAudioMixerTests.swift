import MumboCore
import SwiftUI
import XCTest
@testable import MumboUI

@MainActor
final class StandaloneAudioMixerTests: XCTestCase {
    func testWorkspacePageIncludesChannelsAndStandaloneAudioMixer() {
        let pages = MumboWorkspacePage.allCases
        XCTAssertEqual(pages, [.channels, .audioMixer])
        XCTAssertEqual(Notification.Name.mumboOpenAudioMixer.rawValue, "com.mumbo.apple.openAudioMixer")
        XCTAssertNotEqual(Notification.Name.mumboOpenAudioMixer, Notification.Name.mumboOpenAudioSettings)
        XCTAssertNotEqual(Notification.Name.mumboOpenAudioMixer, Notification.Name.mumboOpenPreferences)
    }

    func testAudioPluginMixerViewStandaloneBackCallbackAndTitle() {
        let suiteName = "com.mumbo.ui-standalone-mixer.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults
        )
        let rack = AudioPluginRackManager(userDefaults: defaults)

        var didGoBack = false
        let mixer = AudioPluginMixerView(
            rackManager: rack,
            store: store,
            backTitle: "Channels",
            onBack: { didGoBack = true }
        )
        XCTAssertEqual(mixer.backTitle, "Channels")
        mixer.onBack?()
        XCTAssertTrue(didGoBack)
    }

    func testWorkspaceViewAcceptsStandaloneInitialPage() {
        let suiteName = "com.mumbo.ui-workspace-mixer.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            preferences: prefs
        )
        let rack = AudioPluginRackManager(userDefaults: defaults)

        let workspace = MumboWorkspaceView(
            store: store,
            preferences: prefs,
            rackManager: rack,
            initialPage: .audioMixer
        )
        XCTAssertNotNil(workspace.body)
    }

    func testAudioMixerWindowIDAndBackButtonVisibility() {
        XCTAssertEqual(MumboWindowID.audioMixer, "audio-mixer")

        let suiteName = "com.mumbo.ui-window-mixer.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults
        )
        let rack = AudioPluginRackManager(userDefaults: defaults)

        let windowMixer = AudioPluginMixerView(
            rackManager: rack,
            store: store,
            showsBackButton: false
        )
        XCTAssertFalse(windowMixer.showsBackButton)
        XCTAssertNotNil(windowMixer.body)

        let pageMixer = AudioPluginMixerView(
            rackManager: rack,
            store: store
        )
        XCTAssertTrue(pageMixer.showsBackButton)
    }

    func testMacToolbarLayoutIsSimplifiedAndSecondaryItemsLiveInCompactMoreMenu() {
        XCTAssertEqual(
            MumboMacToolbarLayout.primaryItems,
            [.deafen, .mute, .leave]
        )
        XCTAssertEqual(
            MumboMacToolbarLayout.compactPrimaryItems,
            [.deafen, .mute, .leave, .more]
        )
        XCTAssertEqual(
            MumboMacToolbarLayout.moreMenuItems,
            [
                .goLive,
                .audioMixer,
                .preferences,
                .connectionStats,
                .moderationConsole,
                .toggleHiddenChannels,
                .createChannel,
                .refresh,
                .disconnectFromServer
            ]
        )

        XCTAssertEqual(
            MumboMacToolbarLayout.visiblePrimaryItems(isVoiceActive: false),
            [.deafen, .mute]
        )
        XCTAssertEqual(
            MumboMacToolbarLayout.visiblePrimaryItems(isVoiceActive: true),
            [.deafen, .mute, .leave]
        )
        XCTAssertEqual(
            MumboMacToolbarLayout.visibleCompactPrimaryItems(isVoiceActive: false),
            [.deafen, .mute, .more]
        )
        XCTAssertEqual(
            MumboMacToolbarLayout.visibleCompactPrimaryItems(isVoiceActive: true),
            [.deafen, .mute, .leave, .more]
        )
    }

    func testAudioPluginMixerViewSupportsRemoteUserInitialTrackAndTrackSelectionNotification() throws {
        let suiteName = "com.mumbo.ui-remote-mixer.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults
        )
        let rack = AudioPluginRackManager(userDefaults: defaults)
        let mixer = AudioPluginMixerView(
            rackManager: rack,
            store: store,
            showsBackButton: false,
            initialTrack: .remoteUser(identity: "bob")
        )
        XCTAssertNotNil(mixer.body)
        XCTAssertEqual(Notification.Name.mumboSelectAudioMixerTrack.rawValue, "com.mumbo.apple.selectAudioMixerTrack")
    }
}
