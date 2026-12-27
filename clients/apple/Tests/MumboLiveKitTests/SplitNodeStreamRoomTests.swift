import XCTest
@testable import MumboCore
@testable import MumboLiveKit

final class SplitNodeStreamRoomTests: XCTestCase {
    func testRoutingDecisionTruthTable() {
        // Same-origin unsplit -> unsplit
        let d1 = SplitStreamRoutingDecision.evaluate(
            activeVoiceURL: "wss://node-a.example.invalid",
            nextVoiceURL: "wss://node-a.example.invalid",
            previousStreamSplit: false,
            previousStreamNodeID: nil,
            previousLiveRoomName: nil,
            previousStreamConnected: false,
            nextStreamSplit: false,
            nextStreamNodeID: "node-a",
            nextLiveRoomName: nil
        )
        XCTAssertTrue(d1.isSameVoiceOriginWarmEligible)
        XCTAssertFalse(d1.shouldConnectSecondaryStreamRoom)
        XCTAssertFalse(d1.shouldDisconnectSecondaryStreamRoom)

        // Same-origin voice, split Node B -> Node C reconnects secondary room
        let d2 = SplitStreamRoutingDecision.evaluate(
            activeVoiceURL: "wss://node-a.example.invalid",
            nextVoiceURL: "wss://node-a.example.invalid",
            previousStreamSplit: true,
            previousStreamNodeID: "node-b",
            previousLiveRoomName: "mumbo-live-ch1",
            previousStreamConnected: true,
            nextStreamSplit: true,
            nextStreamNodeID: "node-c",
            nextLiveRoomName: "mumbo-live-ch2"
        )
        XCTAssertTrue(d2.isSameVoiceOriginWarmEligible)
        XCTAssertTrue(d2.shouldConnectSecondaryStreamRoom)
        XCTAssertTrue(d2.shouldDisconnectSecondaryStreamRoom)

        // Split -> unsplit disconnects secondary room
        let d3 = SplitStreamRoutingDecision.evaluate(
            activeVoiceURL: "wss://node-a.example.invalid",
            nextVoiceURL: "wss://node-a.example.invalid",
            previousStreamSplit: true,
            previousStreamNodeID: "node-b",
            previousLiveRoomName: "mumbo-live-ch1",
            previousStreamConnected: true,
            nextStreamSplit: false,
            nextStreamNodeID: "node-a",
            nextLiveRoomName: nil
        )
        XCTAssertTrue(d3.isSameVoiceOriginWarmEligible)
        XCTAssertFalse(d3.shouldConnectSecondaryStreamRoom)
        XCTAssertTrue(d3.shouldDisconnectSecondaryStreamRoom)

        // Cross-origin Node A -> Node B is NEVER warm-eligible
        let d4 = SplitStreamRoutingDecision.evaluate(
            activeVoiceURL: "wss://node-a.example.invalid",
            nextVoiceURL: "wss://node-b.example.invalid",
            previousStreamSplit: true,
            previousStreamNodeID: "node-b",
            previousLiveRoomName: "mumbo-live-ch1",
            previousStreamConnected: true,
            nextStreamSplit: true,
            nextStreamNodeID: "node-b",
            nextLiveRoomName: "mumbo-live-ch2"
        )
        XCTAssertFalse(d4.isSameVoiceOriginWarmEligible)
        XCTAssertTrue(d4.shouldConnectSecondaryStreamRoom)
        XCTAssertTrue(d4.shouldDisconnectSecondaryStreamRoom)
    }

    @MainActor
    func testZeroMicrophoneInvariantAndCleanDisconnect() async {
        let manager = SplitNodeStreamRoomManager()
        XCTAssertEqual(manager.microphoneCaptureInvocationCount, 0)
        XCTAssertEqual(manager.state, .disconnected)
        XCTAssertFalse(manager.isConnected)
        XCTAssertFalse(manager.isActive)
        XCTAssertTrue(manager.remoteVideoTracks.isEmpty)

        await manager.disconnect()
        XCTAssertEqual(manager.microphoneCaptureInvocationCount, 0)
        XCTAssertEqual(manager.state, .disconnected)
        XCTAssertNil(manager.activeStreamURL)
        XCTAssertNil(manager.activeRole)
    }

    @MainActor
    func testRedactsJWTsAndURLQueryStrings() {
        let raw = "Connect failed for wss://egress.example.invalid/rtc?access_token=abc123&foo=bar with eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.signature"
        let redacted = SplitNodeStreamRoomManager.redactSensitiveText(raw)
        XCTAssertFalse(redacted.contains("access_token"))
        XCTAssertFalse(redacted.contains("abc123"))
        XCTAssertFalse(redacted.contains("eyJhbGciOiJIUzI1NiJ9"))
        XCTAssertTrue(redacted.contains("wss://egress.example.invalid/rtc"))
        XCTAssertTrue(redacted.contains("[REDACTED_JWT]"))
    }
}
