import Foundation
import XCTest
@testable import MumboCore

final class OpenAPIFixturesTests: XCTestCase {
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    private func loadFixture(_ name: String) throws -> Data {
        let fixturesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MumboCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // apple
            .deletingLastPathComponent() // clients
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("protocol")
            .appendingPathComponent("fixtures")
        let url = fixturesDir.appendingPathComponent(name)
        return try Data(contentsOf: url)
    }

    private func dataWithoutKey(_ key: String, from data: Data) throws -> Data {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(object.removeValue(forKey: key), "expected fixture to contain key \(key)")
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testServerInfoFixtureRoundTripAndMissingRequiredKey() throws {
        let data = try loadFixture("server_info.json")
        let decoded = try decoder.decode(MumboServerInfo.self, from: data)
        XCTAssertEqual(decoded.name, "Mumbo")
        XCTAssertEqual(decoded.version, "0.1.0")
        XCTAssertEqual(decoded.protocolVersion, "1")
        XCTAssertEqual(decoded.livekitURL, "ws://localhost:7880")
        XCTAssertEqual(decoded.rootChannelID, "root")
        XCTAssertEqual(decoded.channelCount, 3)
        XCTAssertEqual(decoded.mcpEndpoint, "/mcp")

        let roundTripped = try decoder.decode(MumboServerInfo.self, from: encoder.encode(decoded))
        XCTAssertEqual(roundTripped, decoded)

        let missingOptional = try dataWithoutKey("livekit_url", from: data)
        let decodedWithoutURL = try decoder.decode(MumboServerInfo.self, from: missingOptional)
        XCTAssertNil(decodedWithoutURL.livekitURL)
        XCTAssertEqual(decodedWithoutURL.name, "Mumbo")

        let missingRequired = try dataWithoutKey("root_channel_id", from: data)
        XCTAssertThrowsError(try decoder.decode(MumboServerInfo.self, from: missingRequired))
    }

    func testChannelFixtureRoundTripAndMissingRequiredKey() throws {
        let data = try loadFixture("channel.json")
        let decoded = try decoder.decode(MumboChannel.self, from: data)
        XCTAssertEqual(decoded.id, "general")
        XCTAssertEqual(decoded.parentID, "root")
        XCTAssertEqual(decoded.name, "General")
        XCTAssertEqual(decoded.roomName, "mumbo-general")
        XCTAssertEqual(decoded.audioProfile, .voice)
        XCTAssertEqual(decoded.allowScreenShare, true)
        XCTAssertEqual(decoded.allowVideo, false)
        XCTAssertEqual(decoded.e2eeMode, E2EEMode.none)
        XCTAssertEqual(decoded.myPermissions?.speak, true)
        XCTAssertEqual(decoded.myPermissions?.writeACL, false)

        let roundTripped = try decoder.decode(MumboChannel.self, from: encoder.encode(decoded))
        XCTAssertEqual(roundTripped, decoded)

        let missing = try dataWithoutKey("room_name", from: data)
        XCTAssertThrowsError(try decoder.decode(MumboChannel.self, from: missing))
    }

    func testJoinTokenResponseFixtureRoundTripAndMissingRequiredKey() throws {
        let data = try loadFixture("join_token_response.json")
        let decoded = try decoder.decode(JoinTokenResponse.self, from: data)
        XCTAssertEqual(decoded.channelID, "general")
        XCTAssertEqual(decoded.roomName, "mumbo-general")
        XCTAssertEqual(decoded.identity, "alice")
        XCTAssertEqual(decoded.token, "synthetic-test-token-not-a-jwt")
        XCTAssertEqual(decoded.audioProfile, .voice)
        XCTAssertEqual(decoded.audioPreset?.maxBitrateBps, 128_000)
        XCTAssertEqual(decoded.audioPreset?.sampleRateHz, 48_000)
        XCTAssertEqual(decoded.audioPreset?.noiseCancellationMode, .webrtcNS)
        XCTAssertEqual(decoded.serverTime, "2026-12-24T12:00:00Z")

        let roundTripped = try decoder.decode(JoinTokenResponse.self, from: encoder.encode(decoded))
        XCTAssertEqual(roundTripped, decoded)

        let missing = try dataWithoutKey("token", from: data)
        XCTAssertThrowsError(try decoder.decode(JoinTokenResponse.self, from: missing))
    }

    func testPresenceResponseFixtureRoundTripAndMissingRequiredKey() throws {
        let data = try loadFixture("presence_response.json")
        let decoded = try decoder.decode(PresenceResponse.self, from: data)
        XCTAssertEqual(decoded.participants.count, 2)
        XCTAssertEqual(decoded.participants[0].identity, "alice")
        XCTAssertFalse(decoded.participants[0].isMuted)
        XCTAssertEqual(decoded.participants[1].identity, "bob")
        XCTAssertEqual(decoded.participants[1].serverMuted, true)

        let roundTripped = try decoder.decode(PresenceResponse.self, from: encoder.encode(decoded))
        XCTAssertEqual(roundTripped, decoded)

        let missing = try dataWithoutKey("participants", from: data)
        XCTAssertThrowsError(try decoder.decode(PresenceResponse.self, from: missing))
    }

    func testMediaQoSSnapshotFixtureRoundTripAndMissingRequiredKey() throws {
        let data = try loadFixture("media_qos_snapshot.json")
        let decoded = try decoder.decode(MediaQoSSnapshot.self, from: data)
        XCTAssertEqual(decoded.connectionQuality, .excellent)
        XCTAssertEqual(decoded.transportType, .udp)
        XCTAssertEqual(decoded.iceState, .connected)
        XCTAssertEqual(decoded.audioCodec, "audio/opus")
        XCTAssertEqual(decoded.rttMs, 18.5)
        XCTAssertEqual(decoded.packetLossRatio, 0.004)

        let roundTripped = try decoder.decode(MediaQoSSnapshot.self, from: encoder.encode(decoded))
        XCTAssertEqual(roundTripped, decoded)

        let missing = try dataWithoutKey("connection_quality", from: data)
        XCTAssertThrowsError(try decoder.decode(MediaQoSSnapshot.self, from: missing))
    }

    func testErrorResponseFixtureRoundTripAndMissingRequiredKey() throws {
        let data = try loadFixture("error_response.json")
        let decoded = try decoder.decode(MumboAPIErrorEnvelope.self, from: data)
        XCTAssertEqual(decoded.error.code, "channel_not_found")
        XCTAssertEqual(decoded.error.message, "channel not found")

        let roundTripped = try decoder.decode(MumboAPIErrorEnvelope.self, from: encoder.encode(decoded))
        XCTAssertEqual(roundTripped, decoded)

        let missing = try dataWithoutKey("error", from: data)
        XCTAssertThrowsError(try decoder.decode(MumboAPIErrorEnvelope.self, from: missing))
    }

    func testSSEEventFixturesRoundTripAndMissingRequiredKey() throws {
        let createdData = try loadFixture("sse_channel_created.json")
        let created = try decoder.decode(MumboServerEvent.self, from: createdData)
        XCTAssertEqual(created.id, 10)
        XCTAssertEqual(created.type, "channel_created")
        XCTAssertEqual(created.channel?.roomName, "mumbo-general")
        XCTAssertEqual(try decoder.decode(MumboServerEvent.self, from: encoder.encode(created)), created)

        let updatedData = try loadFixture("sse_channel_updated.json")
        let updated = try decoder.decode(MumboServerEvent.self, from: updatedData)
        XCTAssertEqual(updated.id, 11)
        XCTAssertEqual(updated.type, "channel_updated")
        XCTAssertEqual(updated.channel?.e2eeMode, .sframeSharedKey)
        XCTAssertEqual(updated.channel?.audioProfile, .musicHiFi)

        let deletedData = try loadFixture("sse_channel_deleted.json")
        let deleted = try decoder.decode(MumboServerEvent.self, from: deletedData)
        XCTAssertEqual(deleted.id, 12)
        XCTAssertEqual(deleted.type, "channel_deleted")
        XCTAssertEqual(deleted.channelID, "temp-room")

        let presenceData = try loadFixture("sse_presence_updated.json")
        let presence = try decoder.decode(MumboServerEvent.self, from: presenceData)
        XCTAssertEqual(presence.id, 13)
        XCTAssertEqual(presence.type, "presence_updated")
        XCTAssertEqual(presence.participants?.count, 1)
        XCTAssertEqual(presence.participants?.first?.identity, "alice")

        let messageData = try loadFixture("sse_message_created.json")
        let message = try decoder.decode(MumboServerEvent.self, from: messageData)
        XCTAssertEqual(message.id, 14)
        XCTAssertEqual(message.type, "message_created")
        XCTAssertEqual(message.message?.id, "msg-1001")
        XCTAssertEqual(message.message?.seq, 42)
        XCTAssertEqual(message.message?.scope, .channel)
        XCTAssertEqual(message.message?.format, .plain)

        let missingType = try dataWithoutKey("type", from: messageData)
        XCTAssertThrowsError(try decoder.decode(MumboServerEvent.self, from: missingType))
    }

    func testAudioMixCapabilitiesAndTokenDescriptorOpenAPIShapeRoundTrip() throws {
        let serverData = try loadFixture("server_info.json")
        var serverObj = try XCTUnwrap(JSONSerialization.jsonObject(with: serverData) as? [String: Any])
        serverObj["capabilities"] = [
            "server_audio_mix": true,
            "default_downlink_audio_mode": "mixed"
        ]
        let enrichedServer = try decoder.decode(
            MumboServerInfo.self,
            from: try JSONSerialization.data(withJSONObject: serverObj)
        )
        XCTAssertTrue(enrichedServer.supportsServerAudioMix)
        XCTAssertEqual(enrichedServer.defaultDownlinkAudioMode, .mixed)

        let tokenData = try loadFixture("join_token_response.json")
        var tokenObj = try XCTUnwrap(JSONSerialization.jsonObject(with: tokenData) as? [String: Any])
        tokenObj["audio_mix"] = [
            "mode": "mixed",
            "reason": "default",
            "mixer_identity": "mumbo-mixer",
            "mix_track_name": "mumbo-mix:alice",
            "sample_rate_hz": 48000,
            "channels": 2
        ]
        let enrichedToken = try decoder.decode(
            JoinTokenResponse.self,
            from: try JSONSerialization.data(withJSONObject: tokenObj)
        )
        XCTAssertEqual(enrichedToken.audioMix?.mode, .mixed)
        XCTAssertEqual(enrichedToken.audioMix?.reason, .default)
        XCTAssertEqual(enrichedToken.audioMix?.mixTrackName, "mumbo-mix:alice")
        let roundTripped = try decoder.decode(JoinTokenResponse.self, from: encoder.encode(enrichedToken))
        XCTAssertEqual(roundTripped, enrichedToken)
    }
}
