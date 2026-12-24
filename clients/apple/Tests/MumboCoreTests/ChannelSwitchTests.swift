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

        // Valid LiveKit OSS v1.14.1 server-originated RPC (callerIdentity == rpcRequestID, valid UUID).
        let validRPCID = "11111111-1111-4111-8111-111111111111"
        let validPayload = makeCommandJSON(requestID: "sw_valid_1", issuedAt: now, ttl: 60)
        let cmd = try validator.validate(
            payload: validPayload,
            callerIdentity: validRPCID,
            rpcRequestID: validRPCID,
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: ["bob"],
            now: now
        )
        XCTAssertEqual(cmd.targetChannelID, "team")
        XCTAssertEqual(cmd.targetRoomName, "mumbo-team")

        // Duplicate request_id rejected (replay protection).
        let dupRPCID = "22222222-2222-4222-8222-222222222222"
        XCTAssertThrowsError(try validator.validate(
            payload: validPayload,
            callerIdentity: dupRPCID,
            rpcRequestID: dupRPCID,
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: ["bob"],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .duplicateRequest)
            XCTAssertFalse(err.localizedDescription.contains(self.sentinelToken))
        }

        // Empty callerIdentity MUST be rejected (blocks hidden-participant spoofing in LiveKit OSS v1.14.1).
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_empty_caller", issuedAt: now, ttl: 30),
            callerIdentity: "",
            rpcRequestID: "33333333-3333-4333-8333-333333333333",
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: ["bob"],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .untrustedCaller)
        }

        // Empty rpcRequestID and non-UUID callerIdentity == rpcRequestID MUST be rejected.
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_empty_rpc_id", issuedAt: now, ttl: 30),
            callerIdentity: "",
            rpcRequestID: "",
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: ["bob"],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .untrustedCaller)
        }
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_non_uuid_caller", issuedAt: now, ttl: 30),
            callerIdentity: "bob",
            rpcRequestID: "bob",
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: [],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .untrustedCaller)
        }

        // Peer participant spoofing rejected even when identity is a valid UUID matching rpcRequestID.
        let peerUUID = "44444444-4444-4444-8444-444444444444"
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_spoof_1", issuedAt: now, ttl: 30),
            callerIdentity: peerUUID,
            rpcRequestID: peerUUID,
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: [peerUUID],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .untrustedCaller)
        }

        // Mismatched callerIdentity != rpcRequestID rejected.
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_spoof_2", issuedAt: now, ttl: 30),
            callerIdentity: "mallory",
            rpcRequestID: "55555555-5555-4555-8555-555555555555",
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: [],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .untrustedCaller)
        }

        // Expired command rejected.
        let expRPCID = "66666666-6666-4666-8666-666666666666"
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_expired", issuedAt: now.addingTimeInterval(-120), ttl: 60),
            callerIdentity: expRPCID,
            rpcRequestID: expRPCID,
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: [],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .expired)
        }

        // TTL > 60s rejected.
        let ttlRPCID = "77777777-7777-4777-8777-777777777777"
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_ttl", issuedAt: now, ttl: 90),
            callerIdentity: ttlRPCID,
            rpcRequestID: ttlRPCID,
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: [],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .ttlTooLong)
        }

        // Source room mismatch rejected.
        let roomRPCID = "88888888-8888-4888-8888-888888888888"
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_room", sourceRoom: "mumbo-other", issuedAt: now, ttl: 30),
            callerIdentity: roomRPCID,
            rpcRequestID: roomRPCID,
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: [],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .sourceRoomMismatch)
        }

        // Untrusted URL origin & invalid scheme rejected.
        let originRPCID = "99999999-9999-4999-8999-999999999999"
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_origin", url: "wss://evil.example.com", issuedAt: now, ttl: 30),
            callerIdentity: originRPCID,
            rpcRequestID: originRPCID,
            activeRoomName: "mumbo-root",
            activeServerURL: "ws://localhost:7880",
            localIdentity: "alice",
            remoteParticipantIdentities: [],
            now: now
        )) { err in
            XCTAssertEqual(err as? ChannelSwitchValidationError, .untrustedOrigin)
        }

        let schemeRPCID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        XCTAssertThrowsError(try validator.validate(
            payload: makeCommandJSON(requestID: "sw_scheme", url: "http://localhost:7880", issuedAt: now, ttl: 30),
            callerIdentity: schemeRPCID,
            rpcRequestID: schemeRPCID,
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
            callerIdentity: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
            rpcRequestID: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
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
            callerIdentity: "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
            rpcRequestID: "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
            now: now
        )
        XCTAssertFalse(staleAck.accepted)
        XCTAssertEqual(staleAck.errorCode, "source_room_mismatch")

        // Duplicate request_id targeting the current room is rejected as duplicate_request.
        let dupPayload = makeCommandJSON(requestID: "sw_ctrl_1", sourceRoom: "mumbo-team", targetChannelID: "root", targetRoomName: "mumbo-root", issuedAt: now, ttl: 45)
        let dupAck = await transport.simulateIncomingChannelSwitchRPC(
            payload: dupPayload,
            callerIdentity: "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
            rpcRequestID: "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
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
