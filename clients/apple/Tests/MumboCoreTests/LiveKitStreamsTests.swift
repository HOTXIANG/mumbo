import Foundation
import XCTest
@testable import MumboCore

final class LiveKitStreamsTests: XCTestCase {
    private func makeJoinToken(
        identity: String = "alice",
        displayName: String = "Alice",
        channelID: String = "chan-general",
        roomName: String = "mumbo-general"
    ) -> JoinTokenResponse {
        JoinTokenResponse(
            url: "ws://127.0.0.1:7880",
            token: "test-token",
            channelID: channelID,
            roomName: roomName,
            identity: identity,
            displayName: displayName,
            expiresAt: "2026-12-25T12:00:00Z"
        )
    }

    // MARK: - Topic & Method Validation

    func testTopicAndRPCMethodValidation() {
        XCTAssertTrue(MumboRealtimeTopics.isValidTextTopic(MumboRealtimeTopics.textChat))
        XCTAssertTrue(MumboRealtimeTopics.isValidTextTopic(MumboRealtimeTopics.textTyping))
        XCTAssertTrue(MumboRealtimeTopics.isValidTextTopic(MumboRealtimeTopics.textCaption))
        XCTAssertFalse(MumboRealtimeTopics.isValidTextTopic("mumbo.text."))
        XCTAssertFalse(MumboRealtimeTopics.isValidTextTopic("mumbo.chat"))
        XCTAssertFalse(MumboRealtimeTopics.isValidTextTopic("lk.rpc_request"))

        XCTAssertTrue(MumboRealtimeTopics.isValidByteTopic(MumboRealtimeTopics.bytesAttachment))
        XCTAssertTrue(MumboRealtimeTopics.isValidByteTopic(MumboRealtimeTopics.bytesPreset))
        XCTAssertFalse(MumboRealtimeTopics.isValidByteTopic("mumbo.bytes."))
        XCTAssertFalse(MumboRealtimeTopics.isValidByteTopic("lk.rpc_bytes"))

        XCTAssertTrue(MumboRealtimeTopics.isValidTelemetryTopic(MumboRealtimeTopics.telemetryAudioLevel))
        XCTAssertTrue(MumboRealtimeTopics.isValidTelemetryTopic(MumboRealtimeTopics.telemetrySpatial))
        XCTAssertFalse(MumboRealtimeTopics.isValidTelemetryTopic("mumbo.telemetry."))

        XCTAssertTrue(MumboRealtimeTopics.isValidRPCMethod(MumboRealtimeTopics.rpcPing))
        XCTAssertTrue(MumboRealtimeTopics.isValidRPCMethod(MumboRealtimeTopics.rpcChannelSync))
        XCTAssertFalse(MumboRealtimeTopics.isValidRPCMethod("mumbo.rpc."))
        XCTAssertFalse(MumboRealtimeTopics.isValidRPCMethod("lk.rpc_request"))
    }

    // MARK: - Bounded Chunk Accumulators

    func testBoundedByteAccumulatorChunksAndLimits() throws {
        var acc = try MumboBoundedByteAccumulator(maxBytes: 10, declaredTotalBytes: 6)
        try acc.append(Data([1, 2, 3]))
        XCTAssertEqual(acc.currentByteCount, 3)
        XCTAssertThrowsError(try acc.finalize()) { error in
            XCTAssertEqual(error as? MumboStreamError, .incompleteStream(expected: 6, received: 3))
        }
        try acc.append(Data([4, 5, 6]))
        XCTAssertEqual(try acc.finalize(), Data([1, 2, 3, 4, 5, 6]))

        XCTAssertThrowsError(try acc.append(Data([7]))) { error in
            XCTAssertEqual(error as? MumboStreamError, .payloadTooLarge(limit: 6, actual: 7))
        }

        XCTAssertThrowsError(try MumboBoundedByteAccumulator(maxBytes: 5, declaredTotalBytes: 8)) { error in
            XCTAssertEqual(error as? MumboStreamError, .payloadTooLarge(limit: 5, actual: 8))
        }

        var unboundedHeader = try MumboBoundedByteAccumulator(maxBytes: 4)
        try unboundedHeader.append(Data([0xAA, 0xBB]))
        XCTAssertThrowsError(try unboundedHeader.append(Data([0xCC, 0xDD, 0xEE]))) { error in
            XCTAssertEqual(error as? MumboStreamError, .payloadTooLarge(limit: 4, actual: 5))
        }
    }

    func testBoundedTextAccumulatorUTF8Bytes() throws {
        // Multi-byte UTF-8 character ("é" = 2 bytes, "中" = 3 bytes).
        var acc = try MumboBoundedTextAccumulator(maxBytes: 5, declaredTotalBytes: 5)
        try acc.append("é")
        XCTAssertEqual(acc.currentByteCount, 2)
        try acc.append("中")
        XCTAssertEqual(acc.currentByteCount, 5)
        XCTAssertEqual(try acc.finalize(), "é中")

        XCTAssertThrowsError(try acc.append("a")) { error in
            XCTAssertEqual(error as? MumboStreamError, .payloadTooLarge(limit: 5, actual: 6))
        }
    }

    func testConcurrencyGateEnforcesLimitAndReleases() async throws {
        let gate = MumboStreamConcurrencyGate(maxConcurrent: 2)
        let first = await gate.tryAcquire()
        let second = await gate.tryAcquire()
        let third = await gate.tryAcquire()
        XCTAssertTrue(first)
        XCTAssertTrue(second)
        XCTAssertFalse(third)
        let activeCount = await gate.activeCount()
        XCTAssertEqual(activeCount, 2)

        await gate.release()
        let fourth = await gate.tryAcquire()
        XCTAssertTrue(fourth)

        await gate.release()
        await gate.release()
        let finalActiveCount = await gate.activeCount()
        XCTAssertEqual(finalActiveCount, 0)
    }

    // MARK: - Anti-Spoofing & Validation

    func testTextStreamDecodeRemotePreventsSpoofingAndEnforcesLimits() throws {
        let spoofed = MumboTextMessage(
            topic: MumboRealtimeTopics.textChat,
            senderID: "admin",
            senderName: "Fake Admin",
            channelID: "other-channel",
            body: "hello world",
            operation: .create,
            generated: false
        )
        let encoded = try spoofed.encodedPayload()

        let result = MumboTextMessage.decodeRemote(
            text: encoded,
            topic: MumboRealtimeTopics.textChat,
            senderIdentity: "mallory",
            senderName: "Mallory",
            activeChannelID: "chan-general",
            localIdentity: "alice"
        )
        guard case let .success(verified) = result else {
            return XCTFail("Expected success, got \(result)")
        }
        XCTAssertEqual(verified.senderID, "mallory")
        XCTAssertEqual(verified.senderName, "Mallory")
        XCTAssertEqual(verified.channelID, "chan-general")
        XCTAssertEqual(verified.body, "hello world")

        // Self-echo rejected.
        let selfEcho = MumboTextMessage.decodeRemote(
            text: encoded,
            topic: MumboRealtimeTopics.textChat,
            senderIdentity: "alice",
            senderName: "Alice",
            activeChannelID: "chan-general",
            localIdentity: "alice"
        )
        XCTAssertEqual(selfEcho, .failure(.selfSenderIgnored))

        // Missing sender rejected.
        let missingSender = MumboTextMessage.decodeRemote(
            text: encoded,
            topic: MumboRealtimeTopics.textChat,
            senderIdentity: nil,
            senderName: "Ghost",
            activeChannelID: "chan-general",
            localIdentity: "alice"
        )
        XCTAssertEqual(missingSender, .failure(.unverifiedSender))

        // Oversized payload rejected.
        let oversized = MumboTextMessage.decodeRemote(
            text: encoded,
            topic: MumboRealtimeTopics.textChat,
            senderIdentity: "mallory",
            senderName: "Mallory",
            activeChannelID: "chan-general",
            maxBytes: 16
        )
        guard case .failure(.payloadTooLarge) = oversized else {
            return XCTFail("Expected payloadTooLarge, got \(oversized)")
        }

        // Unsupported version rejected.
        let futurePayload = #"{"version":99,"id":"00000000-0000-0000-0000-000000000001","body":"hi","operation":"create","generated":false,"sent_at":0}"#
        let badVersion = MumboTextMessage.decodeRemote(
            text: futurePayload,
            topic: MumboRealtimeTopics.textChat,
            senderIdentity: "mallory",
            senderName: "Mallory",
            activeChannelID: "chan-general"
        )
        XCTAssertEqual(badVersion, .failure(.unsupportedVersion(99)))

        // Invalid JSON rejected.
        let badJSON = MumboTextMessage.decodeRemote(
            text: "{not-json",
            topic: MumboRealtimeTopics.textChat,
            senderIdentity: "mallory",
            senderName: "Mallory",
            activeChannelID: "chan-general"
        )
        guard case .failure(.invalidPayload) = badJSON else {
            return XCTFail("Expected invalidPayload, got \(badJSON)")
        }
    }

    func testTelemetryAndByteStreamVerification() {
        let oversizedFrame = Data(repeating: 0x01, count: MumboStreamLimits.maxDataTrackFrameBytes + 1)
        let badTelemetry = MumboTelemetryFrame.decodeRemote(
            payload: oversizedFrame,
            trackName: MumboRealtimeTopics.telemetryAudioLevel,
            publisherIdentity: "bob",
            activeChannelID: "chan-general",
            localIdentity: "alice"
        )
        guard case .failure(.payloadTooLarge) = badTelemetry else {
            return XCTFail("Expected payloadTooLarge, got \(badTelemetry)")
        }

        let goodTelemetry = MumboTelemetryFrame.decodeRemote(
            payload: Data([0x10, 0x20]),
            trackName: MumboRealtimeTopics.telemetrySpatial,
            publisherIdentity: "bob",
            activeChannelID: "chan-general",
            localIdentity: "alice",
            timestampMs: 12345
        )
        guard case let .success(frame) = goodTelemetry else {
            return XCTFail("Expected success, got \(goodTelemetry)")
        }
        XCTAssertEqual(frame.senderID, "bob")
        XCTAssertEqual(frame.topic, MumboRealtimeTopics.telemetrySpatial)
        XCTAssertEqual(frame.timestampMs, 12345)

        let badByteStream = MumboByteStreamMessage.buildVerified(
            id: "s1",
            topic: MumboRealtimeTopics.bytesPreset,
            senderIdentity: "alice",
            senderName: "Alice",
            activeChannelID: "chan-general",
            localIdentity: "alice",
            name: "preset.json",
            mimeType: "application/json",
            data: Data("{}".utf8)
        )
        XCTAssertEqual(badByteStream, .failure(.selfSenderIgnored))
    }

    // MARK: - MockVoiceTransport End-to-End Offline Tests

    @MainActor
    func testMockVoiceTransportStreamsMigrationAndRPC() async throws {
        let transport = MockVoiceTransport()
        try await transport.connect(using: makeJoinToken())

        var receivedChat: [MumboChatMessage] = []
        var receivedText: [MumboTextMessage] = []
        var receivedBytes: [MumboByteStreamMessage] = []
        var receivedTelemetry: [MumboTelemetryFrame] = []

        transport.onChatMessageReceived = { receivedChat.append($0) }
        transport.onTextStreamReceived = { receivedText.append($0) }
        transport.onByteStreamReceived = { receivedBytes.append($0) }
        transport.onTelemetryFrameReceived = { receivedTelemetry.append($0) }

        // Default textStream mode sends structured text stream + updates legacy chat callback.
        try await transport.sendChatMessage("hi via stream")
        XCTAssertEqual(transport.sentTextStreams.count, 1)
        XCTAssertEqual(receivedText.count, 1)
        XCTAssertEqual(receivedChat.count, 1)
        XCTAssertEqual(receivedChat.first?.body, "hi via stream")

        // Switchable legacy mode avoids emitting structured text stream.
        transport.chatTransportMode = .legacy
        try await transport.sendChatMessage("hi via legacy")
        XCTAssertEqual(transport.sentTextStreams.count, 1)
        XCTAssertEqual(receivedChat.count, 2)

        // Byte stream & telemetry happy paths.
        try await transport.sendByteStream(
            Data("{\"gain\":1}".utf8),
            topic: MumboRealtimeTopics.bytesPreset,
            name: "rack.json",
            mimeType: "application/json"
        )
        XCTAssertEqual(receivedBytes.count, 1)
        XCTAssertEqual(receivedBytes.first?.name, "rack.json")

        try await transport.publishTelemetryFrame(Data([0x01, 0x02]), trackName: MumboRealtimeTopics.telemetryAudioLevel, timestampMs: 99)
        XCTAssertEqual(receivedTelemetry.count, 1)
        XCTAssertEqual(receivedTelemetry.first?.timestampMs, 99)

        // RPC registration, dispatch, unsupported method, and timeout paths.
        try await transport.registerRPCHandler(method: MumboRealtimeTopics.rpcPing) { req in
            "pong:\(req.payload)"
        }
        let reply = try await transport.performRPC(
            destinationIdentity: "bob",
            method: MumboRealtimeTopics.rpcPing,
            payload: "123"
        )
        XCTAssertEqual(reply, "pong:123")

        do {
            _ = try await transport.performRPC(
                destinationIdentity: "bob",
                method: MumboRealtimeTopics.rpcChannelSync,
                payload: "{}"
            )
            XCTFail("Expected unsupported method error")
        } catch let error as MumboStreamError {
            XCTAssertEqual(error, .rpcUnsupportedMethod(method: MumboRealtimeTopics.rpcChannelSync))
        }

        transport.mockRPCError = MumboStreamError.rpcTimeout(method: MumboRealtimeTopics.rpcPing)
        do {
            _ = try await transport.performRPC(
                destinationIdentity: "bob",
                method: MumboRealtimeTopics.rpcPing,
                payload: "timeout"
            )
            XCTFail("Expected timeout error")
        } catch let error as MumboStreamError {
            XCTAssertEqual(error, .rpcTimeout(method: MumboRealtimeTopics.rpcPing))
        }
        transport.mockRPCError = nil

        await transport.unregisterRPCHandler(method: MumboRealtimeTopics.rpcPing)
        do {
            _ = try await transport.performRPC(
                destinationIdentity: "bob",
                method: MumboRealtimeTopics.rpcPing,
                payload: "after-unregister"
            )
            XCTFail("Expected unsupported method after unregister")
        } catch let error as MumboStreamError {
            XCTAssertEqual(error, .rpcUnsupportedMethod(method: MumboRealtimeTopics.rpcPing))
        }
    }
}
