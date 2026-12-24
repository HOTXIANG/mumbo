import MumboCore
import MumboLiveKit
import MumboUI
import SwiftUI
#if os(macOS)
import AppKit
#endif

@main
struct MumboApp: App {
    @StateObject private var store = MumboSessionStore(voiceTransport: LiveKitVoiceTransport())

    init() {
        #if os(macOS)
        NSApplication.shared.setActivationPolicy(.regular)
        #endif
    }

    var body: some Scene {
        WindowGroup("Mumbo") {
            MumboWorkspaceView(store: store)
                #if os(macOS)
                .frame(minWidth: 480, minHeight: 400)
                .onAppear {
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1_100, height: 820)
        #endif
    }
}
