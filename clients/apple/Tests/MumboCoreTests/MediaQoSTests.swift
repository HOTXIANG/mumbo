import Foundation
import XCTest
@testable import MumboCore

final class MediaQoSTests: XCTestCase {
    func testMediaQoSSnapshotCodableRoundTripAndSnakeCaseKeys() throws {
        let snapshot = MediaQoSSnapshot(
            connectionQuality: .good,
            rttMs: 28.5,
            jitterMs: 3.2,
            packetLossRatio: 0.015,
            bitrateKbps: 48.0,
            audioCodec: "audio/opus",
            transportType: .turn,
            iceState: .connected,
            updatedAt: "2026-12-24T16:00:00.000Z"
        )

        let data = try JSONEncoder().encode(snapshot)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(Set(json.keys), [
            "connection_quality",
            "rtt_ms",
            "jitter_ms",
            "packet_loss_ratio",
            "bitrate_kbps",
            "audio_codec",
            "transport_type",
            "ice_state",
            "updated_at"
        ])
        XCTAssertEqual(json["connection_quality"] as? String, "good")
        XCTAssertEqual(json["transport_type"] as? String, "turn")
        XCTAssertEqual(json["ice_state"] as? String, "connected")

        let decoded = try JSONDecoder().decode(MediaQoSSnapshot.self, from: data)
        XCTAssertEqual(decoded, snapshot)
    }

    func testSanitizationClampsOutOfRangeAndNonFiniteMetrics() {
        let snapshot = MediaQoSSnapshot(
            connectionQuality: .poor,
            rttMs: -5.0,
            jitterMs: .nan,
            packetLossRatio: 1.75,
            bitrateKbps: .infinity,
            audioCodec: "   \(String(repeating: "x", count: 80))   ",
            transportType: .unknown,
            iceState: .checking,
            updatedAt: "2026-12-24T16:00:00Z"
        )

        XCTAssertNil(snapshot.rttMs)
        XCTAssertNil(snapshot.jitterMs)
        XCTAssertEqual(snapshot.packetLossRatio, 1.0)
        XCTAssertNil(snapshot.bitrateKbps)
        XCTAssertEqual(snapshot.audioCodec?.count, MediaQoSSnapshot.maxCodecLength)

        let negativeLoss = MediaQoSSnapshot(packetLossRatio: -0.25, audioCodec: "   ")
        XCTAssertEqual(negativeLoss.packetLossRatio, 0.0)
        XCTAssertNil(negativeLoss.audioCodec)
    }

    func testSanitizedTransportTypeClassification() {
        XCTAssertEqual(
            MediaQoSSnapshot.sanitizedTransportType(candidateType: "host", protocolName: "UDP"),
            .udp
        )
        XCTAssertEqual(
            MediaQoSSnapshot.sanitizedTransportType(candidateType: "srflx", protocolName: "tcp"),
            .tcp
        )
        XCTAssertEqual(
            MediaQoSSnapshot.sanitizedTransportType(candidateType: "relay", protocolName: "udp", relayProtocol: "tls"),
            .turn
        )
        XCTAssertEqual(
            MediaQoSSnapshot.sanitizedTransportType(candidateType: "host", protocolName: "webtransport"),
            .webtransport
        )
        XCTAssertEqual(
            MediaQoSSnapshot.sanitizedTransportType(candidateType: nil, protocolName: nil),
            .unknown
        )
        XCTAssertEqual(
            MediaQoSSnapshot.sanitizedTransportType(candidateType: "prflx", protocolName: "sctp"),
            .unknown
        )
    }

    func testComputePacketLossRatioEdgeCases() {
        XCTAssertNil(MediaQoSSnapshot.computePacketLossRatio(packetsLost: 0, packetsReceived: 0))
        XCTAssertNil(MediaQoSSnapshot.computePacketLossRatio(packetsLost: -3, packetsReceived: 0))
        XCTAssertEqual(MediaQoSSnapshot.computePacketLossRatio(packetsLost: 0, packetsReceived: 100), 0.0)
        let ratio = MediaQoSSnapshot.computePacketLossRatio(packetsLost: 5, packetsReceived: 95)
        XCTAssertNotNil(ratio)
        XCTAssertEqual(ratio ?? -1, 0.05, accuracy: 0.0001)
    }

    @MainActor
    func testMockVoiceTransportMediaQoSLifecycle() async throws {
        let transport = MockVoiceTransport()
        XCTAssertNil(transport.currentMediaQoS)
        let disconnectedQoS = await transport.fetchMediaQoS()
        XCTAssertNil(disconnectedQoS)

        let join = JoinTokenResponse(
            url: "ws://127.0.0.1:7880",
            token: "secret-room-jwt",
            channelID: "root",
            roomName: "mumbo-root",
            identity: "alice",
            displayName: "Alice",
            expiresAt: "2026-12-25T00:00:00Z"
        )
        try await transport.connect(using: join)

        let defaultQoS = await transport.fetchMediaQoS()
        XCTAssertNotNil(defaultQoS)
        XCTAssertEqual(defaultQoS?.connectionQuality, .excellent)
        XCTAssertEqual(defaultQoS?.transportType, .udp)
        XCTAssertEqual(defaultQoS?.iceState, .connected)

        let custom = MediaQoSSnapshot(
            connectionQuality: .poor,
            rttMs: 180.0,
            jitterMs: 24.5,
            packetLossRatio: 0.08,
            bitrateKbps: 28.0,
            audioCodec: "audio/opus",
            transportType: .turn,
            iceState: .connected,
            updatedAt: "2026-12-24T16:01:00Z"
        )
        transport.mockMediaQoS = custom
        XCTAssertEqual(transport.currentMediaQoS, custom)

        await transport.disconnect()
        XCTAssertNil(transport.currentMediaQoS)
        let afterDisconnect = await transport.fetchMediaQoS()
        XCTAssertNil(afterDisconnect)
    }
}
