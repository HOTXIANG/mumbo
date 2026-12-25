import MumboCore
import SwiftUI

/// Compatibility wrapper forwarding to the unified Audio tab in `PreferencesView`.
/// All audio and VAD settings live strictly inside `PreferencesView`.
public struct AudioSettingsView: View {
    @ObservedObject var store: MumboSessionStore
    @ObservedObject var preferences: MumboPreferencesStore
    @ObservedObject var rackManager: AudioPluginRackManager
    @State private var selectedTab: MumboPreferencesTab = .audio

    public init(
        store: MumboSessionStore,
        preferences: MumboPreferencesStore? = nil,
        rackManager: AudioPluginRackManager? = nil
    ) {
        self.store = store
        self.preferences = preferences ?? store.preferences
        self.rackManager = rackManager ?? .shared
    }

    public var body: some View {
        PreferencesView(
            store: store,
            preferences: preferences,
            rackManager: rackManager,
            initialTab: .audio,
            selectedTab: $selectedTab
        )
    }
}
