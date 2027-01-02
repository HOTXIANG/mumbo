import MumboCore
import SwiftUI
import XCTest
@testable import MumboUI

@MainActor
final class PreferencesViewUnifiedAudioTests: XCTestCase {
    func testPreferencesTabsAreUniqueAndIncludeAudio() {
        let tabs = MumboPreferencesTab.allCases
        XCTAssertTrue(tabs.contains(.audio))
        XCTAssertTrue(tabs.contains(.profile))
        XCTAssertTrue(tabs.contains(.rack))
        XCTAssertTrue(tabs.contains(.advanced))
        XCTAssertEqual(tabs.count, Set(tabs.map(\.id)).count)
        XCTAssertEqual(tabs.count, 9)
    }

    func testPreferencesViewAndAudioSettingsWrapperShareSinglePreferencesStore() {
        let suiteName = "com.mumbo.ui-unified-audio.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            preferences: prefs
        )
        let rack = AudioPluginRackManager(userDefaults: defaults)

        var selectedTab: MumboPreferencesTab = .audio
        let binding = Binding(
            get: { selectedTab },
            set: { selectedTab = $0 }
        )

        let prefsView = PreferencesView(
            store: store,
            preferences: prefs,
            rackManager: rack,
            initialTab: .audio,
            selectedTab: binding
        )
        XCTAssertTrue(prefsView.preferences === store.preferences)

        let wrapper = AudioSettingsView(store: store, preferences: prefs, rackManager: rack)
        XCTAssertTrue(wrapper.preferences === prefs)
        XCTAssertTrue(wrapper.store.preferences === prefs)
    }

    func testMicrophoneMeterStatusLabelStates() {
        XCTAssertEqual(
            PreferencesView.microphoneMeterStatusLabel(
                isLocalMonitorMode: true,
                isSuppressed: false,
                isInputCaptureActive: true
            ),
            "Local monitor (no uplink)"
        )
        XCTAssertEqual(
            PreferencesView.microphoneMeterStatusLabel(
                isLocalMonitorMode: true,
                isSuppressed: true,
                isInputCaptureActive: false
            ),
            "Local monitor (no uplink)"
        )
        XCTAssertEqual(
            PreferencesView.microphoneMeterStatusLabel(
                isLocalMonitorMode: false,
                isSuppressed: true,
                isInputCaptureActive: true
            ),
            "Muted · Local monitor (not sent)"
        )
        XCTAssertEqual(
            PreferencesView.microphoneMeterStatusLabel(
                isLocalMonitorMode: false,
                isSuppressed: true,
                isInputCaptureActive: false
            ),
            "Muted · Hardware mic stopped"
        )
        XCTAssertEqual(
            PreferencesView.microphoneMeterStatusLabel(
                isLocalMonitorMode: false,
                isSuppressed: false,
                isInputCaptureActive: true
            ),
            "Live input"
        )
    }

    func testAudioProcessingBackendStatusLabelsAreTruthful() {
        XCTAssertEqual(
            PreferencesView.audioProcessingBackendStatusLabel(
                status: nil,
                isHiResOrMusicHiFi: true,
                preferNonDuckingVoiceMode: true
            ),
            "Bypassed (Hi-Res / Music Hi-Fi)"
        )
        XCTAssertEqual(
            PreferencesView.audioProcessingBackendStatusLabel(
                status: nil,
                isHiResOrMusicHiFi: false,
                preferNonDuckingVoiceMode: true
            ),
            "Configured: WebRTC software AEC3 (non-ducking when connected)"
        )
        XCTAssertEqual(
            PreferencesView.audioProcessingBackendStatusLabel(
                status: nil,
                isHiResOrMusicHiFi: false,
                preferNonDuckingVoiceMode: false
            ),
            "Configured: Apple system VPIO (may duck other apps when connected)"
        )

        let software = AudioProcessingBackendStatus(
            isPlatformVoiceProcessingAllowed: false,
            echoCancellation: .software,
            noiseSuppression: .software
        )
        XCTAssertEqual(
            PreferencesView.audioProcessingBackendStatusLabel(
                status: software,
                isHiResOrMusicHiFi: false,
                preferNonDuckingVoiceMode: true
            ),
            "Active backend: WebRTC software AEC3 (non-ducking)"
        )

        // Truthfulness check: even if user prefers non-ducking, active VPIO is reported as VPIO.
        let vpioActive = AudioProcessingBackendStatus(
            isPlatformVoiceProcessingAllowed: false,
            echoCancellation: .software,
            noiseSuppression: .software,
            isPlatformVPIOActive: true,
            isPlatformVPIOBypassed: false
        )
        XCTAssertEqual(
            PreferencesView.audioProcessingBackendStatusLabel(
                status: vpioActive,
                isHiResOrMusicHiFi: false,
                preferNonDuckingVoiceMode: true
            ),
            "Active backend: Apple system VPIO (may duck other apps)"
        )

        let hybrid = AudioProcessingBackendStatus(
            isPlatformVoiceProcessingAllowed: true,
            echoCancellation: .softwareAndPlatform,
            noiseSuppression: .platform,
            isPlatformVPIOActive: true
        )
        XCTAssertEqual(
            PreferencesView.audioProcessingBackendStatusLabel(
                status: hybrid,
                isHiResOrMusicHiFi: false,
                preferNonDuckingVoiceMode: false
            ),
            "Active backend: Hybrid (Software + Apple VPIO — may duck other apps)"
        )
    }

    func testDownlinkAudioModeSectionRendersAndSyncsModeSelection() throws {
        let suiteName = "com.mumbo.ui-downlink-prefs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            preferences: prefs
        )
        let section = DownlinkAudioModeSection(store: store, preferences: prefs)
        XCTAssertNotNil(section.body)

        store.setDownlinkAudioMode(.direct)
        XCTAssertEqual(prefs.downlinkAudioMode, .direct)
        store.setDownlinkAudioMode(.mixed)
        XCTAssertEqual(prefs.downlinkAudioMode, .mixed)
    }
}
