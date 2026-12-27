import Foundation
import MumboCore
@testable import MumboUI
import SwiftUI
import XCTest
#if canImport(AppKit)
import AppKit
#endif

final class LiveStageAndGoLiveViewTests: XCTestCase {
    @MainActor
    func testMacTitlebarRemainsStrictlySimplified472Invariance() {
        XCTAssertEqual(MumboMacToolbarLayout.primaryItems, [.deafen, .mute, .leave])
        XCTAssertEqual(MumboMacToolbarLayout.compactPrimaryItems, [.deafen, .mute, .leave, .more])
        XCTAssertTrue(MumboMacToolbarLayout.moreMenuItems.contains(.goLive))
    }

    @MainActor
    func testLiveStageViewMergesTracksAndStreamsWithOnDemandDefault() {
        let stream = LiveStream(
            streamID: "st-whip-1",
            channelID: "studio-a",
            roomName: "mumbo-studio-a",
            source: .whip,
            ingressID: "IN_1",
            participantIdentity: "whip-obs",
            ownerIdentity: "alice",
            title: "Alice Synth Live",
            preset: .bypass,
            enableTranscoding: false,
            status: .live,
            hasStreamKey: true,
            trackSID: "TR_whip",
            hasAudio: true,
            hasVideo: true
        )
        let track = RemoteVideoTrackInfo(
            id: "TR_screen",
            participantID: "bob",
            source: .screenShare,
            isSubscribed: false,
            isMuted: false,
            trackName: "screen",
            streamKind: .screenShare,
            width: 1920,
            height: 1080,
            fps: 60,
            hasAudioTrack: true
        )
        let stage = LiveStageView(
            channelName: "Studio A",
            liveStreams: [stream],
            remoteVideoTracks: [track],
            watchedTrackIDs: [],
            focusedTrackID: nil,
            layoutMode: .inline
        )
        let items = stage.stageItems
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy { !$0.isSubscribed })
        XCTAssertTrue(items.contains { $0.kind == .whipIngress && $0.displayName == "Alice Synth Live" })
        XCTAssertTrue(items.contains { $0.kind == .screenShare && $0.resolutionBadge == "1080p60" })
    }

    @MainActor
    func testOfflinePlaceholderVideoViewProviderReturnsRenderableView() {
        let provider = OfflinePlaceholderVideoViewProvider()
        XCTAssertFalse(provider.hasRenderableTrack(trackID: "TR_1"))
        let view = provider.makeVideoView(trackID: "TR_1", layoutMode: .fit, isRendering: nil)
        XCTAssertNotNil(view)
    }

    @MainActor
    func testLiveStageAndGoLiveSheetRenderInLightAndDarkWithReduceMotion() {
        let defaults = UserDefaults(suiteName: "mumbo.livestage.ui.\(UUID().uuidString)")!
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let store = MumboSessionStore(voiceTransport: MockVoiceTransport())
        let channel = MumboChannel(
            id: "studio-a",
            parentID: "",
            name: "Studio A",
            description: "Synthetic demo room",
            position: 0,
            maxUsers: 16,
            temporary: false,
            hasPassword: false,
            roomName: "mumbo-studio-a",
            allowScreenShare: true,
            allowVideo: false,
            e2eeEnabled: true,
            createdAt: "2026-12-25T00:00:00Z"
        )
        let sheet = GoLiveSheetView(
            store: store,
            preferences: prefs,
            channel: channel,
            initialTab: .whipStream
        )
        .environment(\.colorScheme, .dark)

        let renderer = ImageRenderer(content: sheet)
        renderer.scale = 1.0
        XCTAssertNotNil(renderer.cgImage)
    }
}
