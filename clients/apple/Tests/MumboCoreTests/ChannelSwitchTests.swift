import Foundation
import XCTest
@testable import MumboCore

final class ChannelSwitchTests: XCTestCase {
    private let sentinelToken = "eyJhbGciOiJIUzI1NiJ9.super-secret-switch-payload.signature"

    private func makeCommandJSON(
        requestID: String = "sw_001",
        sourceRoom: String = "mumbo-root",
        targetChannelID: String = "team",
        targetRoomName: String = "mumbo-team",
        url: String = "ws://localhost:7880",
        token: String? = nil,
        reason: String? = "regroup",
        issuedAt: Date = Date(),
        ttl: TimeInterval = 45
    ) -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var dict: [String: Any] = [
            "request_id": requestID,
            "source_room": sourceRoom,
            "target_channel_id": targetChannelID,
            "target_room_name": targetRoomName,
            "url": url,
            "token": token ?? sentinelToken,
            "issued_at": fmt.string(from: issuedAt),
            "expires_at": fmt.string(from: issuedAt.addingTimeInterval(ttl))
        ]
        if let reason {
            dict["reason"] = reason
        }
        let data = try! JSONSerialization.data(withJSONObject: dict)
        return String(data: data, encoding: .utf8)!
    }

    func testCommandDescriptionRedactsToken() throws {
        let raw = makeCommandJSON()
        let cmd = try JSONDecoder().decode(ChannelSwitchCommand.self, from: Data(raw.utf8))
        XCTAssertFalse(String(describing: cmd).contains(sentinelToken))
        XCTAssertFalse(String(reflecting: cmd).contains(sentinelToken))
        XCTAssertTrue(String(describing: cmd).contains("<redacted>"))
    }

    func testValidatorAcceptsServerOriginatedRPCAndRejectsAttacks() throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        var validator = ChannelSwitchValidator()

        // Valid LiveKit OSS v1.14.1 server-originated RPC (callerIdentity == rpcRequestID).
        let validPayload = makeCommandJSON(requestID: "sw_valid_1", issuedAt: now, ttl: 60)
        let cmd = try validator.validate(
            payload: validPayload,
            callerIdentity: "rpc-uuid-1",
            rpcRequestID: "rpc-uuid-1",
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: ["bob"],
            now: now
        )
        XCTAssertEqual(cmd.targetChannelID, "team")
        XCTAssertEqual(cmd.targetRoomName, "mumbo-team")

        // Duplicate request_id rejected (replay protection).
        XCTAssertThrowsError(try validator.validate(
            payload: validPayload,
            callerIdentity: "rpc-uuid-2",
            rpcRequestID: "rpc-uuid-2",
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: ["bob"],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .duplicateRequest)
            XCTAssertFalse(err.localizedDescription.contains(self.sentinelToken))
        }

        // Empty callerIdentity allowed (proxy / alternate LiveKit version).
        _ = try validator.validate(
            payload: makeCommandJSON(requestID: "sw_valid_empty_caller", issuedAt: now, ttl: 30),
            callerIdentity: "",
            rpcRequestID: "rpc-uuid-3",
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: ["bob"],
            now: now
        )

        // Peer participant spoofing rejected (even if matching rpcRequestID).
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_spoof_1", issuedAt: now, ttl: 30),
            callerIdentity: "bob",
            rpcRequestID: "bob",
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: ["bob"],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .untrustedCaller)
        }

        // Mismatched callerIdentity != rpcRequestID rejected.
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_spoof_2", issuedAt: now, ttl: 30),
            callerIdentity: "mallory",
            rpcRequestID: "rpc-uuid-4",
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: [],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .untrustedCaller)
        }

        // Expired command rejected.
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_expired", issuedAt: now.addingTimeInterval(-120), ttl: 60),
            callerIdentity: "rpc-uuid-5",
            rpcRequestID: "rpc-uuid-5",
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: [],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .expired)
        }

        // TTL > 60s rejected.
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_ttl", issuedAt: now, ttl: 90),
            callerIdentity: "rpc-uuid-6",
            rpcRequestID: "rpc-uuid-6",
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: [],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .ttlTooLong)
        }

        // Source room mismatch rejected.
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_room", sourceRoom: "mumbo-other", issuedAt: now, ttl: 30),
            callerIdentity: "rpc-uuid-7",
            rpcRequestID: "rpc-uuid-7",
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: [],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .sourceRoomMismatch)
        }

        // Untrusted URL origin & invalid scheme rejected.
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_origin", url: "wss://evil.example.com", issuedAt: now, ttl: 30),
            callerIdentity: "rpc-uuid-8",
            rpcRequestID: "rpc-uuid-8",
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: [],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .untrustedOrigin)
        }

        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_scheme", url: "http://localhost:7880", issuedAt: now, ttl: 30),
            callerIdentity: "rpc-uuid-9",
            rpcRequestID: "rpc-uuid-9",
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: [],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .invalidURL)
        }
    }

    @MainActor
    func testSessionControllerHandlesChannelSwitchWithGenerationIsolationAndRedaction() async throws {
        let transport = MockVoiceTransport()
        transport.connectionOptions = VoiceConnectionOptions(singlePeerConnection: true)
        XCTAssertTrue(transport.connectionOptions.singlePeerConnection)
        transport.connectionOptions.singlePeerConnection = false
        XCTAssertFalse(transport.connectionOptions.singlePeerConnection)

        let controller = MumboSessionController(transport: transport)
        let initialJoin = JoinTokenResponse(
            url: "ws://localhost:7880",
            token: "initial-jwt-token",
            channelID: "root",
            roomName: "mumbo-root",
            identity: "alice",
            displayName: "Alice",
            expiresAt: "2026-12-25T12:00:00Z"
        )
        try await controller.connect(using: initialJoin)
        try await controller.setMuted(true)
        let initialGen = transport.connectionGeneration

        // Accepted switch RPC updates channel, bumps generation, preserves mute state, and redacts JWT.
        let now = Date()
        let switchPayload = makeCommandJSON(requestID: "sw_ctrl_1", issuedAt: now, ttl: 45)
        let ack = await transport.simulateIncomingChannelSwitchRPC(
            payload: switchPayload,
            callerIdentity: "rpc-100",
            rpcRequestID: "rpc-100",
            now: now
        )
        XCTAssertTrue(ack.accepted)
        XCTAssertEqual(ack.requestID, "sw_ctrl_1")
        XCTAssertEqual(controller.selectedChannelID, "team")
        XCTAssertEqual(controller.connectionState, .connected(roomName: "mumbo-team"))
        XCTAssertTrue(controller.isMuted)
        XCTAssertGreaterThan(transport.connectionGeneration, initialGen)

        // Stale disconnect callback from previous room generation is ignored.
        XCTAssertFalse(transport.simulateDisconnect(forGeneration: initialGen))
        XCTAssertEqual(controller.connectionState, .connected(roomName: "mumbo-team"))

        // Replayed command with old source_room is rejected as source_room_mismatch.
        let staleAck = await transport.simulateIncomingChannelSwitchRPC(
            payload: switchPayload,
            callerIdentity: "rpc-101",
            rpcRequestID: "rpc-101",
            now: now
        )
        XCTAssertFalse(staleAck.accepted)
        XCTAssertEqual(staleAck.errorCode, "source_room_mismatch")

        // Duplicate request_id targeting the current room is rejected as duplicate_request.
        let dupPayload = makeCommandJSON(requestID: "sw_ctrl_1", sourceRoom: "mumbo-team", targetChannelID: "root", targetRoomName: "mumbo-root", issuedAt: now, ttl: 45)
        let dupAck = await transport.simulateIncomingChannelSwitchRPC(
            payload: dupPayload,
            callerIdentity: "rpc-102",
            rpcRequestID: "rpc-102",
            now: now
        )
        XCTAssertFalse(dupAck.accepted)
        XCTAssertEqual(dupAck.errorCode, "duplicate_request")
        XCTAssertEqual(controller.connectionState, .connected(roomName: "mumbo-team"))

        // Ensure raw JWT never appears in controller event log JSON.
        let eventData = try JSONEncoder().encode(controller.eventLog)
        let eventJSON = String(data: eventData, encoding: .utf8) ?? ""
        XCTAssertTrue(eventJSON.contains("sw_ctrl_1"))
        XCTAssertTrue(eventJSON.contains("channel_switch_requested"))
        XCTAssertFalse(eventJSON.contains(sentinelToken))
    }
}
