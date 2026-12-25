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
}
