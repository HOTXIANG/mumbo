import Foundation
import XCTest
@testable import MumboCore

final class ScreenShareAndVideoTests: XCTestCase {
    private func makeJoinToken(channelID: String = "root", roomName: String = "mumbo-root") -> JoinTokenResponse {
        JoinTokenResponse(
            url: "ws://127.0.0.1:7880",
            token: "test-room-token",
            channelID: channelID,
            roomName: roomName,
            identity: "alice",
            displayName: "Alice",
            expiresAt: "2026-12-25T00:00:00Z"
        )
    }

    func testChannelMediaACLAudioOnlyDefaultsAndCodable() throws {
        let defaultACL = ChannelMediaACL()
        XCTAssertEqual(defaultACL, .audioOnly)
        XCTAssertFalse(defaultACL.allowScreenShare)
        XCTAssertFalse(defaultACL.allowVideo)
        XCTAssertEqual(defaultACL.allowedPublishSources, ["microphone"])

        let screenOnly = ChannelMediaACL(allowScreenShare: true, allowVideo: false)
        XCTAssertEqual(screenOnly.allowedPublishSources, ["microphone", "screen_share", "screen_share_audio"])

        let videoOnly = ChannelMediaACL(allowScreenShare: false, allowVideo: true)
        XCTAssertEqual(videoOnly.allowedPublishSources, ["microphone", "camera"])

        let both = ChannelMediaACL(allowScreenShare: true, allowVideo: true)
        XCTAssertEqual(both.allowedPublishSources, ["microphone", "screen_share", "screen_share_audio", "camera"])
        XCTAssertEqual(both.intersecting(with: screenOnly), screenOnly)
        XCTAssertEqual(screenOnly.intersecting(with: videoOnly), .audioOnly)

        let encoded = try JSONEncoder().encode(screenOnly)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(json["allow_screen_share"] as? Bool, true)
        XCTAssertEqual(json["allow_video"] as? Bool, false)
        XCTAssertEqual(try JSONDecoder().decode(ChannelMediaACL.self, from: encoded), screenOnly)
    }

    func testVideoPublishDefaultsEnableDynacastAndSimulcastAndClampBounds() {
        let defaults = VideoPublishDefaults.default
        XCTAssertTrue(defaults.dynacast)
        XCTAssertTrue(defaults.adaptiveStream)
        XCTAssertTrue(defaults.simulcast)
        XCTAssertFalse(defaults.screenShareIncludeAppAudio)
        XCTAssertEqual(defaults.screenShareFPS, 15)
        XCTAssertEqual(defaults.screenShareMaxBitrateBps, 2_500_000)
        XCTAssertEqual(defaults.cameraFPS, 30)
        XCTAssertEqual(defaults.cameraMaxBitrateBps, 1_700_000)

        let clamped = VideoPublishDefaults(
            screenShareFPS: 120,
            screenShareMaxBitrateBps: 50,
            cameraFPS: 0,
            cameraMaxBitrateBps: 999_999_999
        )
        XCTAssertEqual(clamped.screenShareFPS, 60)
        XCTAssertEqual(clamped.screenShareMaxBitrateBps, 100_000)
        XCTAssertEqual(clamped.cameraFPS, 1)
        XCTAssertEqual(clamped.cameraMaxBitrateBps, 10_000_000)
    }

    @MainActor
    func testNoAutoCaptureOnLaunchOrJoinAndAudioOnlyRejectsPublish() async throws {
        let transport = MockVoiceTransport()
        XCTAssertEqual(transport.channelMediaACL, .audioOnly)
        XCTAssertFalse(transport.isScreenShareEnabled)
        XCTAssertFalse(transport.isCameraEnabled)
        XCTAssertNil(transport.screenShareCaptureBackend)
        XCTAssertEqual(transport.screenShareActivationCount, 0)
        XCTAssertEqual(transport.cameraActivationCount, 0)

        // Disconnected attempts fail cleanly.
        do {
            try await transport.setScreenShareEnabled(true)
            XCTFail("Expected notConnected error for screen share while disconnected")
        } catch let error as MediaPublishError {
            XCTAssertEqual(error, .notConnected)
        }
        do {
            try await transport.setCameraEnabled(true)
            XCTFail("Expected notConnected error for camera while disconnected")
        } catch let error as MediaPublishError {
            XCTAssertEqual(error, .notConnected)
        }

        // Joining an audio-only channel must never auto-start capture.
        try await transport.connect(using: makeJoinToken())
        XCTAssertEqual(transport.channelMediaACL, .audioOnly)
        XCTAssertFalse(transport.isScreenShareEnabled)
        XCTAssertFalse(transport.isCameraEnabled)
        XCTAssertEqual(transport.screenShareActivationCount, 0)
        XCTAssertEqual(transport.cameraActivationCount, 0)

        // Explicit publish attempts must be rejected in audio-only channels.
        do {
            try await transport.setScreenShareEnabled(true)
            XCTFail("Expected screenShareNotAllowed in audio-only channel")
        } catch let error as MediaPublishError {
            XCTAssertEqual(error, .screenShareNotAllowed)
        }
        do {
            try await transport.setCameraEnabled(true)
            XCTFail("Expected videoNotAllowed in audio-only channel")
        } catch let error as MediaPublishError {
            XCTAssertEqual(error, .videoNotAllowed)
        }

        XCTAssertFalse(transport.isScreenShareEnabled)
        XCTAssertFalse(transport.isCameraEnabled)
        XCTAssertEqual(transport.screenShareActivationCount, 0)
        XCTAssertEqual(transport.cameraActivationCount, 0)
    }

    @MainActor
    func testExplicitStartStopTransitionsAndLiveACLRevocation() async throws {
        let transport = MockVoiceTransport()
        var mediaCallbacks = 0
        transport.onMediaStateChange = { mediaCallbacks += 1 }

        try await transport.connect(
            using: makeJoinToken(channelID: "stage", roomName: "mumbo-stage"),
            mediaACL: ChannelMediaACL(allowScreenShare: true, allowVideo: true)
        )
        // Even when ACL allows both, nothing starts automatically on join.
        XCTAssertFalse(transport.isScreenShareEnabled)
        XCTAssertFalse(transport.isCameraEnabled)
        XCTAssertEqual(transport.screenShareActivationCount, 0)
        XCTAssertEqual(transport.cameraActivationCount, 0)

        // Explicit start screen share with app audio.
        try await transport.setScreenShareEnabled(true, includeAppAudio: true)
        XCTAssertTrue(transport.isScreenShareEnabled)
        XCTAssertEqual(transport.screenShareCaptureBackend, .simulated)
        XCTAssertTrue(transport.lastScreenShareIncludeAppAudio)
        XCTAssertEqual(transport.screenShareActivationCount, 1)

        // Explicit start camera.
        try await transport.setCameraEnabled(true)
        XCTAssertTrue(transport.isCameraEnabled)
        XCTAssertEqual(transport.cameraActivationCount, 1)

        // Live ACL downgrade to audio-only immediately stops active screen share and camera.
        transport.setChannelMediaACL(.audioOnly)
        XCTAssertFalse(transport.isScreenShareEnabled)
        XCTAssertFalse(transport.isCameraEnabled)
        XCTAssertNil(transport.screenShareCaptureBackend)
        XCTAssertFalse(transport.lastScreenShareIncludeAppAudio)
        XCTAssertGreaterThan(mediaCallbacks, 0)

        // Explicit stop remains idempotent and non-throwing after ACL revocation.
        try await transport.setScreenShareEnabled(false)
        try await transport.setCameraEnabled(false)
    }

    @MainActor
    func testDefenseInDepthSFUPermissionDenialAndRevocation() async throws {
        let transport = MockVoiceTransport()
        try await transport.connect(
            using: makeJoinToken(channelID: "media", roomName: "mumbo-media"),
            mediaACL: ChannelMediaACL(allowScreenShare: true, allowVideo: true)
        )

        // Simulate SFU JWT narrowing permissions to camera-only (no screen_share).
        transport.simulateSFUMediaACL(ChannelMediaACL(allowScreenShare: false, allowVideo: true))
        XCTAssertEqual(transport.channelMediaACL, ChannelMediaACL(allowScreenShare: false, allowVideo: true))

        do {
            try await transport.setScreenShareEnabled(true)
            XCTFail("Expected sfuPermissionDenied for screen share")
        } catch let error as MediaPublishError {
            XCTAssertEqual(error, .sfuPermissionDenied(source: .screenShare))
        }

        // Camera is permitted by both channel ACL and SFU JWT.
        try await transport.setCameraEnabled(true)
        XCTAssertTrue(transport.isCameraEnabled)

        // Mid-session SFU revocation stops active camera immediately.
        transport.simulateSFUMediaACL(.audioOnly)
        XCTAssertFalse(transport.isCameraEnabled)
        XCTAssertEqual(transport.channelMediaACL, .audioOnly)
    }

    @MainActor
    func testRemoteVideoTrackSubscriptionAndDisconnectReset() async throws {
        let transport = MockVoiceTransport()
        try await transport.connect(
            using: makeJoinToken(channelID: "demo", roomName: "mumbo-demo"),
            mediaACL: ChannelMediaACL(allowScreenShare: true, allowVideo: false)
        )

        let screenTrack = RemoteVideoTrackInfo(
            id: "TR_screen_1",
            participantID: "bob",
            source: .screenShare,
            isSubscribed: false,
            isMuted: false
        )
        transport.simulateRemoteVideoTrack(screenTrack)
        XCTAssertEqual(transport.remoteVideoTracks, [screenTrack])

        try await transport.setRemoteVideoTrackSubscribed(trackID: "TR_screen_1", subscribed: true)
        XCTAssertEqual(transport.remoteVideoTracks.first?.isSubscribed, true)

        try await transport.setRemoteVideoTrackSubscribed(trackID: "TR_screen_1", subscribed: false)
        XCTAssertEqual(transport.remoteVideoTracks.first?.isSubscribed, false)

        do {
            try await transport.setRemoteVideoTrackSubscribed(trackID: "TR_missing", subscribed: true)
            XCTFail("Expected trackNotFound")
        } catch let error as MediaPublishError {
            XCTAssertEqual(error, .trackNotFound(trackID: "TR_missing"))
        }

        transport.simulateRemoteVideoTrackRemoved(id: "TR_screen_1")
        XCTAssertTrue(transport.remoteVideoTracks.isEmpty)

        // Re-add track and enable screen share, then verify disconnect clears all media state.
        transport.simulateRemoteVideoTrack(screenTrack)
        try await transport.setScreenShareEnabled(true)
        XCTAssertTrue(transport.isScreenShareEnabled)

        await transport.disconnect()
        XCTAssertEqual(transport.channelMediaACL, .audioOnly)
        XCTAssertFalse(transport.isScreenShareEnabled)
        XCTAssertFalse(transport.isCameraEnabled)
        XCTAssertNil(transport.screenShareCaptureBackend)
        XCTAssertTrue(transport.remoteVideoTracks.isEmpty)
    }
}
