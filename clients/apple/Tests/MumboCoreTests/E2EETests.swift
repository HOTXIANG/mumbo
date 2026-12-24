import Foundation
import XCTest
@testable import MumboCore
#if canImport(CryptoKit)
import CryptoKit
#endif

@MainActor
final class E2EETests: XCTestCase {
    private func makeJoinToken(
        roomName: String = "mumbo-secret",
        channelID: String = "secret",
        identity: String = "alice",
        e2eeEnabled: Bool? = nil,
        e2eeMode: E2EEMode? = nil
    ) -> JoinTokenResponse {
        JoinTokenResponse(
            url: "ws://127.0.0.1:7880",
            token: "test-jwt-placeholder",
            channelID: channelID,
            roomName: roomName,
            identity: identity,
            displayName: "Alice",
            e2eeEnabled: e2eeEnabled,
            e2eeMode: e2eeMode,
            expiresAt: "2026-12-25T00:00:00Z"
        )
    }

    // MARK: - DTO & Policy Alignment

    func testChannelAndTokenE2EEDecodingAndBackwardsCompatibility() throws {
        let legacyChannelJSON = """
        {
          "id": "root",
          "parent_id": null,
          "name": "Root",
          "description": "Default",
          "position": 0,
          "max_users": 0,
          "room_name": "mumbo-root",
          "created_at": "2026-12-24T12:00:00Z"
        }
        """.data(using: .utf8)!
        let legacyChannel = try JSONDecoder().decode(MumboChannel.self, from: legacyChannelJSON)
        XCTAssertFalse(legacyChannel.isE2EEEnabled)
        XCTAssertEqual(legacyChannel.effectiveE2EEMode, .none)

        let encryptedChannelJSON = """
        {
          "id": "vault",
          "parent_id": "root",
          "name": "Vault",
          "description": "Encrypted",
          "position": 1,
          "max_users": 8,
          "room_name": "mumbo-vault",
          "e2ee_enabled": true,
          "e2ee_mode": "sframe_ratchet",
          "created_at": "2026-12-24T12:00:00Z"
        }
        """.data(using: .utf8)!
        let encryptedChannel = try JSONDecoder().decode(MumboChannel.self, from: encryptedChannelJSON)
        XCTAssertTrue(encryptedChannel.isE2EEEnabled)
        XCTAssertEqual(encryptedChannel.effectiveE2EEMode, .sframeRatchet)

        let createReq = CreateChannelRequest(
            parentID: "root",
            name: "Private",
            e2eeEnabled: true,
            e2eeMode: .sframeSharedKey
        )
        let reqData = try JSONEncoder().encode(createReq)
        let reqObject = try XCTUnwrap(JSONSerialization.jsonObject(with: reqData) as? [String: Any])
        XCTAssertEqual(reqObject["e2ee_enabled"] as? Bool, true)
        XCTAssertEqual(reqObject["e2ee_mode"] as? String, "sframe_shared_key")

        let tokenJSON = """
        {
          "url": "ws://127.0.0.1:7880",
          "token": "eyJhbGciOiJIUzI1NiJ9.test.sig",
          "channel_id": "vault",
          "room_name": "mumbo-vault",
          "identity": "alice",
          "display_name": "Alice",
          "e2ee_enabled": true,
          "e2ee_mode": "sframe_shared_key",
          "expires_at": "2026-12-25T00:00:00Z"
        }
        """.data(using: .utf8)!
        let token = try JSONDecoder().decode(JoinTokenResponse.self, from: tokenJSON)
        XCTAssertTrue(token.isE2EEEnabled)
        XCTAssertEqual(token.effectiveE2EEMode, .sframeSharedKey)
    }

    func testConfigurationNormalizationAndStateRawValues() {
        XCTAssertEqual(E2EEMode.none.rawValue, "none")
        XCTAssertEqual(E2EEMode.sframeSharedKey.rawValue, "sframe_shared_key")
        XCTAssertEqual(E2EEMode.sframeRatchet.rawValue, "sframe_ratchet")

        XCTAssertEqual(MumboE2EEState.disabled.rawValue, "disabled")
        XCTAssertEqual(MumboE2EEState.active.rawValue, "active")
        XCTAssertEqual(MumboE2EEState.keyMismatch.rawValue, "key_mismatch")
        XCTAssertEqual(MumboE2EEState.error.rawValue, "error")

        let disabledMismatch = MumboE2EEConfiguration(enabled: false, mode: .sframeRatchet).normalized()
        XCTAssertFalse(disabledMismatch.enabled)
        XCTAssertEqual(disabledMismatch.mode, .none)

        let enabledNone = MumboE2EEConfiguration(enabled: true, mode: .none, keyRingSize: 0).normalized()
        XCTAssertTrue(enabledNone.enabled)
        XCTAssertEqual(enabledNone.mode, .sframeSharedKey)
        XCTAssertEqual(enabledNone.keyRingSize, 1)

        let ratchetConfig = MumboE2EEConfiguration.forMode(.sframeRatchet)
        XCTAssertTrue(ratchetConfig.enabled)
        XCTAssertEqual(ratchetConfig.keyDerivationAlgorithm, .hkdf)
        XCTAssertGreaterThan(ratchetConfig.ratchetWindowSize, 0)
        XCTAssertTrue(ratchetConfig.discardFrameWhenCryptorNotReady)
    }

    // MARK: - Key Material, Ratchet & Zeroization

    func testKeyMaterialGenerationRatchetAndZeroization() throws {
        let keyA = try MumboE2EEKeyMaterial.generate(byteCount: 32, keyIndex: 2, epoch: 0, mode: .sframeRatchet)
        let keyB = try MumboE2EEKeyMaterial.generate(byteCount: 32, keyIndex: 2, epoch: 0, mode: .sframeRatchet)
        var dataA0 = try XCTUnwrap(keyA.copyKeyData())
        var dataB0 = try XCTUnwrap(keyB.copyKeyData())
        defer {
            MumboE2EEKeyMaterial.secureZero(&dataA0)
            MumboE2EEKeyMaterial.secureZero(&dataB0)
        }
        XCTAssertEqual(dataA0.count, 32)
        XCTAssertNotEqual(dataA0, dataB0)

        let nextEpoch = try keyA.ratchetForward()
        XCTAssertEqual(nextEpoch, 1)
        XCTAssertEqual(keyA.epoch, 1)
        var dataA1 = try XCTUnwrap(keyA.copyKeyData())
        defer { MumboE2EEKeyMaterial.secureZero(&dataA1) }
        XCTAssertNotEqual(dataA0, dataA1)

        // Determinism check for matching input/salt/epoch.
        let clone = try MumboE2EEKeyMaterial(keyData: dataA0, keyIndex: 2, epoch: 0, mode: .sframeRatchet)
        let cloneEpoch = try clone.ratchetForward()
        XCTAssertEqual(cloneEpoch, 1)
        var cloneData1 = try XCTUnwrap(clone.copyKeyData())
        defer { MumboE2EEKeyMaterial.secureZero(&cloneData1) }
        XCTAssertEqual(cloneData1, dataA1)

        // Zeroization prevents further reads or ratcheting.
        keyA.zeroize()
        XCTAssertTrue(keyA.isZeroized)
        XCTAssertNil(keyA.copyKeyData())
        XCTAssertThrowsError(try keyA.ratchetForward()) { error in
            XCTAssertEqual(error as? MumboE2EEError, .keyZeroized)
        }
        XCTAssertThrowsError(try keyA.withKeyBytes { $0.count }) { error in
            XCTAssertEqual(error as? MumboE2EEError, .keyZeroized)
        }
    }

    func testKeyMaterialRejectsShortKeys() {
        XCTAssertThrowsError(try MumboE2EEKeyMaterial(keyBytes: [UInt8](repeating: 0xAA, count: 15))) { error in
            XCTAssertEqual(error as? MumboE2EEError, .invalidKeyLength(expectedMinimum: 16, actual: 15))
        }
        XCTAssertThrowsError(try MumboE2EEKeyMaterial.generateRandomKeyBytes(byteCount: 8)) { error in
            XCTAssertEqual(error as? MumboE2EEError, .invalidKeyLength(expectedMinimum: 16, actual: 8))
        }
    }

    // MARK: - Safety Number & Ephemeral Envelope Exchange

    func testSafetyNumberIsSymmetricAndSensitiveToInputs() {
        let pubA = Data(repeating: 0x11, count: 32)
        let pubB = Data(repeating: 0x22, count: 32)
        let pubC = Data(repeating: 0x33, count: 32)

        let ab = MumboE2EESafetyNumber.compute(
            localIdentity: "alice",
            remoteIdentity: "bob",
            localPublicKey: pubA,
            remotePublicKey: pubB
        )
        let ba = MumboE2EESafetyNumber.compute(
            localIdentity: "bob",
            remoteIdentity: "alice",
            localPublicKey: pubB,
            remotePublicKey: pubA
        )
        let ac = MumboE2EESafetyNumber.compute(
            localIdentity: "alice",
            remoteIdentity: "bob",
            localPublicKey: pubA,
            remotePublicKey: pubC
        )

        XCTAssertEqual(ab, ba)
        XCTAssertNotEqual(ab, ac)
        let groups = ab.split(separator: " ")
        XCTAssertEqual(groups.count, MumboE2EESafetyNumber.groupCount)
        XCTAssertTrue(groups.allSatisfy { $0.count == MumboE2EESafetyNumber.digitsPerGroup && $0.allSatisfy(\.isNumber) })
    }

    #if canImport(CryptoKit)
    func testEphemeralKeyEnvelopeSealOpenAndTamperRejection() throws {
        let aliceEphemeral = MumboE2EEKeyExchange.generateEphemeralKeyPair()
        let bobEphemeral = MumboE2EEKeyExchange.generateEphemeralKeyPair()
        let malloryEphemeral = MumboE2EEKeyExchange.generateEphemeralKeyPair()

        let roomKey = try MumboE2EEKeyMaterial.generate(byteCount: 32, keyIndex: 5, epoch: 1, mode: .sframeRatchet)
        var rawRoomKey = try XCTUnwrap(roomKey.copyKeyData())
        defer { MumboE2EEKeyMaterial.secureZero(&rawRoomKey) }

        let envelope = try MumboE2EEKeyExchange.sealEnvelope(
            keyMaterial: roomKey,
            senderIdentity: "alice",
            recipientIdentity: "bob",
            senderPrivateKey: aliceEphemeral,
            recipientPublicKey: bobEphemeral.publicKey
        )

        XCTAssertEqual(envelope.version, 1)
        XCTAssertEqual(envelope.keyIndex, 5)
        XCTAssertEqual(envelope.mode, .sframeRatchet)
        XCTAssertNotEqual(envelope.ciphertextB64, rawRoomKey.base64EncodedString())

        let encoded = try JSONEncoder().encode(envelope)
        let decoded = try JSONDecoder().decode(E2EEKeyEnvelope.self, from: encoded)

        let opened = try MumboE2EEKeyExchange.openEnvelope(
            decoded,
            recipientIdentity: "bob",
            recipientPrivateKey: bobEphemeral,
            epoch: 1
        )
        var openedData = try XCTUnwrap(opened.copyKeyData())
        defer { MumboE2EEKeyMaterial.secureZero(&openedData) }
        XCTAssertEqual(openedData, rawRoomKey)
        XCTAssertEqual(opened.keyIndex, 5)

        // Wrong recipient key fails closed.
        XCTAssertThrowsError(
            try MumboE2EEKeyExchange.openEnvelope(decoded, recipientIdentity: "bob", recipientPrivateKey: malloryEphemeral)
        ) { error in
            XCTAssertEqual(error as? MumboE2EEError, .decryptionFailed("envelope authentication failed"))
        }

        // Tampered ciphertext fails authentication.
        var tamperedBytes = try XCTUnwrap(Data(base64Encoded: decoded.ciphertextB64))
        tamperedBytes[0] ^= 0xFF
        let tampered = E2EEKeyEnvelope(
            version: decoded.version,
            keyIndex: decoded.keyIndex,
            mode: decoded.mode,
            senderIdentity: decoded.senderIdentity,
            recipientIdentity: decoded.recipientIdentity,
            senderPublicKeyB64: decoded.senderPublicKeyB64,
            ciphertextB64: tamperedBytes.base64EncodedString(),
            nonceB64: decoded.nonceB64
        )
        XCTAssertThrowsError(
            try MumboE2EEKeyExchange.openEnvelope(tampered, recipientIdentity: "bob", recipientPrivateKey: bobEphemeral)
        ) { error in
            XCTAssertEqual(error as? MumboE2EEError, .decryptionFailed("envelope authentication failed"))
        }
    }
    #endif

    // MARK: - Redaction & Zero-Knowledge Diagnostics

    func testNoPlaintextKeyLeakageInDescriptionsMirrorsOrDiagnosticsLogs() throws {
        let sentinelBytes = [UInt8](0xA0..<0xC0)
        let sentinelBase64 = Data(sentinelBytes).base64EncodedString()
        let sentinelHex = sentinelBytes.map { String(format: "%02x", $0) }.joined()
        let material = try MumboE2EEKeyMaterial(keyBytes: sentinelBytes, keyIndex: 3, epoch: 7, mode: .sframeRatchet)
        let envelope = E2EEKeyEnvelope(
            keyIndex: 3,
            mode: .sframeRatchet,
            senderIdentity: "alice",
            recipientIdentity: "bob",
            senderPublicKeyB64: "cHViLWtleS1zZW50aW5lbA==",
            ciphertextB64: sentinelBase64,
            nonceB64: "bm9uY2Utc2VudGluZWw="
        )

        let descriptions = [
            String(describing: material),
            String(reflecting: material),
            String(describing: envelope),
            String(reflecting: envelope),
            Mirror(reflecting: material).children.map { "\($0.label ?? "")=\($0.value)" }.joined(separator: ","),
            Mirror(reflecting: envelope).children.map { "\($0.label ?? "")=\($0.value)" }.joined(separator: ",")
        ]

        for text in descriptions {
            XCTAssertFalse(text.contains(sentinelBase64))
            XCTAssertFalse(text.contains(sentinelHex))
            XCTAssertFalse(text.contains("cHViLWtleS1zZW50aW5lbA=="))
            XCTAssertFalse(text.contains("bm9uY2Utc2VudGluZWw="))
            XCTAssertTrue(text.contains("<redacted>"))
        }

        let buffer = MumboDiagnosticsLogBuffer(policy: MumboLogPolicy(defaultLevel: .debug))
        buffer.log(level: .info, category: .security, message: "E2EE state \(material) envelope \(envelope)")
        let exporter = MumboDiagnosticsExporter()
        let jsonl = try exporter.exportJSONL(entries: buffer.entries())
        let plain = exporter.exportPlainText(entries: buffer.entries())
        XCTAssertFalse(jsonl.contains(sentinelBase64))
        XCTAssertFalse(jsonl.contains(sentinelHex))
        XCTAssertFalse(plain.contains(sentinelBase64))
        XCTAssertFalse(plain.contains(sentinelHex))
    }

    // MARK: - MockVoiceTransport E2EE Lifecycle

    func testMockVoiceTransportE2EELifecycleRotationAndDisconnectZeroization() async throws {
        let transport = MockVoiceTransport()
        var observedStates: [MumboE2EEState] = []
        var rotationEvents: [MumboE2EEKeyRotationEvent] = []
        var failureEvents: [MumboE2EEDecryptionFailureEvent] = []
        transport.onE2EEStateChange = { observedStates.append($0) }
        transport.onE2EEKeyRotation = { rotationEvents.append($0) }
        transport.onE2EEDecryptionFailure = { failureEvents.append($0) }

        // Default non-E2EE channel remains disabled.
        try await transport.connect(using: makeJoinToken(e2eeEnabled: false, e2eeMode: E2EEMode.none))
        XCTAssertEqual(transport.e2eeState, .disabled)
        do {
            _ = try await transport.rotateE2EEKey(keyData: Data(repeating: 0x01, count: 32))
            XCTFail("Expected rotateE2EEKey to throw when E2EE is disabled")
        } catch {
            XCTAssertEqual(error as? MumboE2EEError, .notEnabled)
        }
        await transport.disconnect()

        // Joining E2EE channel without key material fails closed to .keyMismatch.
        try await transport.connect(using: makeJoinToken(e2eeEnabled: true, e2eeMode: .sframeRatchet))
        XCTAssertEqual(transport.e2eeState, .keyMismatch)
        XCTAssertFalse(transport.hasRetainedE2EEKeyMaterial)

        // Supplying an initial key transitions to .active.
        let initialKey = try MumboE2EEKeyMaterial.generate(byteCount: 32, keyIndex: 15, epoch: 0, mode: .sframeRatchet, keyRingSize: 16)
        try await transport.configureE2EE(MumboE2EEConfiguration.forMode(.sframeRatchet), initialKey: initialKey)
        XCTAssertEqual(transport.e2eeState, .active)
        XCTAssertEqual(transport.e2eeKeyIndex, 15)
        XCTAssertTrue(transport.hasRetainedE2EEKeyMaterial)

        // Reject undersized rotation key for 256-bit mode.
        do {
            _ = try await transport.rotateE2EEKey(keyData: Data(repeating: 0x02, count: 16))
            XCTFail("Expected rotateE2EEKey to reject 16-byte key under 256-bit config")
        } catch {
            XCTAssertEqual(error as? MumboE2EEError, .invalidKeyLength(expectedMinimum: 32, actual: 16))
        }

        // Rotation wraps keyIndex modulo keyRingSize (15 -> 0) and advances epoch.
        let rotated = try await transport.rotateE2EEKey(keyData: Data(repeating: 0x33, count: 32))
        XCTAssertEqual(rotated.keyIndex, 0)
        XCTAssertEqual(rotated.epoch, 1)
        XCTAssertEqual(transport.e2eeKeyIndex, 0)
        XCTAssertEqual(transport.e2eeEpoch, 1)

        // Forward-secrecy ratchet advances epoch without changing keyIndex.
        let ratcheted = try await transport.ratchetE2EEKey()
        XCTAssertEqual(ratcheted.keyIndex, 0)
        XCTAssertEqual(ratcheted.epoch, 2)
        XCTAssertEqual(transport.e2eeEpoch, 2)
        XCTAssertEqual(rotationEvents.count, 2)

        // Generation isolation: stale events from previous connection are dropped.
        let staleGen = transport.connectionGeneration - 1
        XCTAssertFalse(transport.simulateE2EEState(.error, forGeneration: staleGen))
        XCTAssertFalse(transport.simulateE2EEDecryptionFailure(source: .media, reason: "decryption_failed", forGeneration: staleGen))
        XCTAssertEqual(transport.e2eeState, .active)
        XCTAssertTrue(failureEvents.isEmpty)

        // Current-generation decryption failure transitions to .keyMismatch without dropping connection.
        XCTAssertTrue(
            transport.simulateE2EEDecryptionFailure(
                participantIdentity: "bob",
                trackSID: "TR_audio_1",
                source: .media,
                reason: "decryption_failed",
                forGeneration: transport.connectionGeneration
            )
        )
        XCTAssertEqual(transport.e2eeState, .keyMismatch)
        XCTAssertEqual(transport.connectionState, .connected(roomName: "mumbo-secret"))
        XCTAssertEqual(failureEvents.count, 1)
        XCTAssertEqual(failureEvents[0].participantIdentity, "bob")

        // Error isolation: encryption_failed maps to .error.
        XCTAssertTrue(
            transport.simulateE2EEDecryptionFailure(
                source: .dataTrack,
                reason: "encryption_failed",
                forGeneration: transport.connectionGeneration
            )
        )
        XCTAssertEqual(transport.e2eeState, .error)

        // Disconnect zeroizes retained key material and resets state.
        await transport.disconnect()
        XCTAssertEqual(transport.e2eeState, .disabled)
        XCTAssertEqual(transport.e2eeConfiguration, .disabled)
        XCTAssertEqual(transport.e2eeKeyIndex, 0)
        XCTAssertEqual(transport.e2eeEpoch, 0)
        XCTAssertFalse(transport.hasRetainedE2EEKeyMaterial)
        XCTAssertTrue(initialKey.isZeroized)
        XCTAssertTrue(observedStates.contains(.keyMismatch))
        XCTAssertTrue(observedStates.contains(.active))
        XCTAssertTrue(observedStates.contains(.error))
        XCTAssertEqual(observedStates.last, .disabled)

        // Joining a plain channel after leaving an E2EE channel stays disabled.
        try await transport.connect(using: makeJoinToken(roomName: "mumbo-public", channelID: "root", e2eeEnabled: false, e2eeMode: E2EEMode.none))
        XCTAssertEqual(transport.e2eeState, .disabled)
        XCTAssertEqual(transport.e2eeConfiguration, .disabled)
    }

    func testDirectChannelSwitchWithoutDisconnectZeroizesKeysAndResetsState() async throws {
        let transport = MockVoiceTransport()

        // Join encrypted channel A with a key.
        let keyA = try MumboE2EEKeyMaterial.generate(byteCount: 32, keyIndex: 4, epoch: 1, mode: .sframeRatchet)
        try await transport.configureE2EE(MumboE2EEConfiguration.forMode(.sframeRatchet), initialKey: keyA)
        try await transport.connect(using: makeJoinToken(roomName: "mumbo-a", channelID: "a", e2eeEnabled: true, e2eeMode: .sframeRatchet))
        XCTAssertEqual(transport.e2eeState, .active)
        XCTAssertTrue(transport.hasRetainedE2EEKeyMaterial)

        // Direct switch to encrypted channel B without staging a new key must NOT reuse keyA.
        try await transport.connect(using: makeJoinToken(roomName: "mumbo-b", channelID: "b", e2eeEnabled: true, e2eeMode: .sframeRatchet))
        XCTAssertTrue(keyA.isZeroized)
        XCTAssertFalse(transport.hasRetainedE2EEKeyMaterial)
        XCTAssertEqual(transport.e2eeState, .keyMismatch)
        XCTAssertEqual(transport.e2eeKeyIndex, 0)
        XCTAssertEqual(transport.e2eeEpoch, 0)

        // Stage keyB, join encrypted channel B, then directly switch to plain channel C without disconnect().
        let keyB = try MumboE2EEKeyMaterial.generate(byteCount: 32, keyIndex: 2, epoch: 0, mode: .sframeSharedKey)
        try await transport.configureE2EE(MumboE2EEConfiguration.forMode(.sframeSharedKey), initialKey: keyB)
        XCTAssertEqual(transport.e2eeState, .active)
        try await transport.connect(using: makeJoinToken(roomName: "mumbo-plain", channelID: "root", e2eeEnabled: false, e2eeMode: E2EEMode.none))
        XCTAssertTrue(keyB.isZeroized)
        XCTAssertFalse(transport.hasRetainedE2EEKeyMaterial)
        XCTAssertEqual(transport.e2eeState, .disabled)
        XCTAssertEqual(transport.e2eeConfiguration, .disabled)
        XCTAssertEqual(transport.e2eeKeyIndex, 0)
        XCTAssertEqual(transport.e2eeEpoch, 0)
    }
}
