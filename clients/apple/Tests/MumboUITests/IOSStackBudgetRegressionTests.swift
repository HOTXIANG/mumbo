import MumboCore
import SwiftUI
import XCTest
@testable import MumboUI

@MainActor
final class IOSStackBudgetRegressionTests: XCTestCase {
    private static let maxBodySizeBytes = 8_192

    func testMumboWorkspaceViewBodySizeStaysWithinIOSStackBudget() {
        let size = MemoryLayout<MumboWorkspaceView.Body>.size
        print("MemoryLayout<MumboWorkspaceView.Body>.size = \(size) bytes")
        XCTAssertLessThan(
            size,
            Self.maxBodySizeBytes,
            "MumboWorkspaceView.Body (\(size) bytes) exceeded the iOS main-thread stack budget of \(Self.maxBodySizeBytes) bytes"
        )
    }

    func testMessagesViewBodySizeStaysWithinIOSStackBudget() {
        let size = MemoryLayout<MessagesView.Body>.size
        print("MemoryLayout<MessagesView.Body>.size = \(size) bytes")
        XCTAssertLessThan(
            size,
            Self.maxBodySizeBytes,
            "MessagesView.Body (\(size) bytes) exceeded the iOS main-thread stack budget of \(Self.maxBodySizeBytes) bytes"
        )
    }

    func testMumboWorkspaceViewAndMessagesViewCanBeInstantiatedOffline() {
        let suiteName = "com.mumbo.ios-stack-budget.\(UUID().uuidString)"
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
            rackManager: rack
        )
        let channel = MumboChannel(
            id: "chan-general",
            parentID: nil,
            name: "General",
            roomName: "room-general",
            createdAt: "2026-12-31T00:00:00Z"
        )
        let messages = MessagesView(
            channel: channel,
            messages: [],
            isJoined: false,
            localIdentity: "local-user",
            onSendMessage: { _ in true }
        )

        // Instantiate without invoking `.body` outside a SwiftUI ViewGraph.
        XCTAssertEqual(MemoryLayout.size(ofValue: workspace), MemoryLayout<MumboWorkspaceView>.size)
        XCTAssertEqual(MemoryLayout.size(ofValue: messages), MemoryLayout<MessagesView>.size)
    }
}
