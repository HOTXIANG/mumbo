import Foundation

// MARK: - Standardized LiveKit Realtime Topics & Limits (aligned with protocol/openapi.yaml)

public enum MumboRealtimeTopics {
    /// Legacy raw data-channel topic kept read-compatible during migration.
    public static let legacyChat = "mumbo.chat"

    // Text Streams (chat, typing indicator, live captions)
    public static let textPrefix = "mumbo.text."
    public static let textChat = "mumbo.text.chat"
    public static let textTyping = "mumbo.text.typing"
    public static let textCaption = "mumbo.text.caption"
    public static let defaultTextTopics: [String] = [textChat, textTyping, textCaption]

    // Byte Streams (temporary attachments, DAW preset JSON sync, opaque E2EE envelopes)
    public static let bytesPrefix = "mumbo.bytes."
    public static let bytesAttachment = "mumbo.bytes.attachment"
    public static let bytesPreset = "mumbo.bytes.preset"
    public static let bytesE2EEEnvelope = "mumbo.bytes.e2ee_envelope"
    public static let defaultByteTopics: [String] = [bytesAttachment, bytesPreset, bytesE2EEEnvelope]

    // Data Tracks (low-latency, lossy telemetry; never for reliable commands)
    public static let telemetryPrefix = "mumbo.telemetry."
    public static let telemetryAudioLevel = "mumbo.telemetry.audio_level"
    public static let telemetrySpatial = "mumbo.telemetry.spatial"
    public static let telemetryState = "mumbo.telemetry.state"

    // Participant-to-Participant RPC methods
    public static let rpcPrefix = "mumbo.rpc."
    public static let rpcPing = "mumbo.rpc.ping"
    public static let rpcChannelSync = "mumbo.rpc.channel_sync"
    public static let rpcPresetRequest = "mumbo.rpc.preset_request"
    public static let rpcE2EEPublicKey = "mumbo.rpc.e2ee_public_key"
    public static let rpcE2EEKeyExchange = "mumbo.rpc.e2ee_key_exchange"

    /// Reserved prefix used internally by LiveKit SDK RPC v2 data streams.
    public static let reservedLiveKitRPCPrefix = "lk.rpc"

    public static func isValidTextTopic(_ topic: String) -> Bool {
        let trimmed = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.utf8.count <= 256
            && !trimmed.hasPrefix(reservedLiveKitRPCPrefix)
            && trimmed.hasPrefix(textPrefix)
            && trimmed.count > textPrefix.count
    }

    public static func isValidByteTopic(_ topic: String) -> Bool {
        let trimmed = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.utf8.count <= 256
            && !trimmed.hasPrefix(reservedLiveKitRPCPrefix)
            && trimmed.hasPrefix(bytesPrefix)
            && trimmed.count > bytesPrefix.count
    }

    public static func isValidTelemetryTopic(_ topic: String) -> Bool {
        let trimmed = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.utf8.count <= 256
            && !trimmed.hasPrefix(reservedLiveKitRPCPrefix)
            && trimmed.hasPrefix(telemetryPrefix)
            && trimmed.count > telemetryPrefix.count
    }

    public static func isValidRPCMethod(_ method: String) -> Bool {
        let trimmed = method.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.utf8.count <= 256
            && !trimmed.hasPrefix(reservedLiveKitRPCPrefix)
            && trimmed.hasPrefix(rpcPrefix)
            && trimmed.count > rpcPrefix.count
    }
}

public enum MumboStreamLimits {
    public static let payloadVersion = 1
    public static let maxTextBytes = 65_536            // 64 KiB UTF-8
    public static let maxByteStreamBytes = 10_485_760  // 10 MiB
    public static let maxDataTrackFrameBytes = 16_384  // 16 KiB
    public static let maxRPCPayloadBytes = 65_536      // 64 KiB
    public static let maxConcurrentStreams = 16
    public static let defaultRPCTimeoutSeconds: TimeInterval = 15
    public static let defaultRPCMaxRoundTripLatencySeconds: TimeInterval = 7
    public static let dataNonceBytes = 16
}

public enum MumboChatTransportMode: String, Codable, Equatable, Sendable {
    case legacy
    case textStream = "text_stream"
}

// MARK: - Stream & RPC Errors

public enum MumboStreamError: Error, Equatable, LocalizedError, Sendable {
    case notConnected
    case invalidTopic(String)
    case invalidPayload(String)
    case payloadTooLarge(limit: Int, actual: Int)
    case incompleteStream(expected: Int, received: Int)
    case unsupportedVersion(Int)
    case tooManyConcurrentStreams(limit: Int)
    case unverifiedSender
    case selfSenderIgnored
    case emptyDestination
    case rpcTimeout(method: String)
    case rpcUnsupportedMethod(method: String)
    case rpcFailed(code: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to a voice room."
        case let .invalidTopic(topic):
            return "Invalid realtime topic or RPC method: \(topic)"
        case let .invalidPayload(reason):
            return "Invalid realtime payload: \(reason)"
        case let .payloadTooLarge(limit, actual):
            return "Payload size (\(actual) bytes) exceeds limit (\(limit) bytes)."
        case let .incompleteStream(expected, received):
            return "Stream ended early: expected \(expected) bytes, received \(received) bytes."
        case let .unsupportedVersion(version):
            return "Unsupported realtime payload version: \(version)."
        case let .tooManyConcurrentStreams(limit):
            return "Too many concurrent incoming streams (limit: \(limit))."
        case .unverifiedSender:
            return "Missing SFU-verified sender identity."
        case .selfSenderIgnored:
            return "Ignored loopback message from local participant identity."
        case .emptyDestination:
            return "RPC destination identity must not be empty."
        case let .rpcTimeout(method):
            return "RPC call '\(method)' timed out."
        case let .rpcUnsupportedMethod(method):
            return "RPC method '\(method)' is not supported by destination."
        case let .rpcFailed(code, message):
            return "RPC call failed (\(code)): \(message)"
        }
    }
}

// MARK: - Bounded Stream Accumulators & Concurrency Gate

/// Incrementally validates and buffers incoming byte stream chunks without
/// allowing memory usage to grow beyond `maxBytes`.
public struct MumboBoundedByteAccumulator: Sendable {
    public let maxBytes: Int
    public let declaredTotalBytes: Int?
    private var buffer: Data

    public init(maxBytes: Int = MumboStreamLimits.maxByteStreamBytes, declaredTotalBytes: Int? = nil) throws {
        guard maxBytes >= 0 else {
            throw MumboStreamError.invalidPayload("maxBytes must be non-negative")
        }
        if let declared = declaredTotalBytes {
            guard declared >= 0 else {
                throw MumboStreamError.invalidPayload("declaredTotalBytes must be non-negative")
            }
            if declared > maxBytes {
                throw MumboStreamError.payloadTooLarge(limit: maxBytes, actual: declared)
            }
        }
        self.maxBytes = maxBytes
        self.declaredTotalBytes = declaredTotalBytes
        self.buffer = Data()
        if let declared = declaredTotalBytes, declared <= 65_536 {
            self.buffer.reserveCapacity(declared)
        }
    }

    public var currentByteCount: Int { buffer.count }

    public mutating func append(_ chunk: Data) throws {
        let remaining = maxBytes - buffer.count
        if chunk.count > remaining {
            throw MumboStreamError.payloadTooLarge(limit: maxBytes, actual: buffer.count + chunk.count)
        }
        if let declared = declaredTotalBytes, chunk.count > declared - buffer.count {
            throw MumboStreamError.payloadTooLarge(limit: declared, actual: buffer.count + chunk.count)
        }
        buffer.append(chunk)
    }

    public func finalize() throws -> Data {
        if let declared = declaredTotalBytes, buffer.count != declared {
            throw MumboStreamError.incompleteStream(expected: declared, received: buffer.count)
        }
        return buffer
    }
}

/// Incrementally validates and buffers incoming UTF-8 text stream chunks without
/// exceeding `maxBytes`.
public struct MumboBoundedTextAccumulator: Sendable {
    public let maxBytes: Int
    public let declaredTotalBytes: Int?
    private var utf8ByteCount: Int = 0
    private var buffer: String = ""

    public init(maxBytes: Int = MumboStreamLimits.maxTextBytes, declaredTotalBytes: Int? = nil) throws {
        guard maxBytes >= 0 else {
            throw MumboStreamError.invalidPayload("maxBytes must be non-negative")
        }
        if let declared = declaredTotalBytes {
            guard declared >= 0 else {
                throw MumboStreamError.invalidPayload("declaredTotalBytes must be non-negative")
            }
            if declared > maxBytes {
                throw MumboStreamError.payloadTooLarge(limit: maxBytes, actual: declared)
            }
        }
        self.maxBytes = maxBytes
        self.declaredTotalBytes = declaredTotalBytes
    }

    public var currentByteCount: Int { utf8ByteCount }

    public mutating func append(_ chunk: String) throws {
        let chunkBytes = chunk.utf8.count
        let remaining = maxBytes - utf8ByteCount
        if chunkBytes > remaining {
            throw MumboStreamError.payloadTooLarge(limit: maxBytes, actual: utf8ByteCount + chunkBytes)
        }
        if let declared = declaredTotalBytes, chunkBytes > declared - utf8ByteCount {
            throw MumboStreamError.payloadTooLarge(limit: declared, actual: utf8ByteCount + chunkBytes)
        }
        utf8ByteCount += chunkBytes
        buffer.append(chunk)
    }

    public func finalize() throws -> String {
        if let declared = declaredTotalBytes, utf8ByteCount != declared {
            throw MumboStreamError.incompleteStream(expected: declared, received: utf8ByteCount)
        }
        return buffer
    }
}

/// Non-blocking concurrency gate preventing unbounded simultaneous stream reads.
public actor MumboStreamConcurrencyGate {
    public let maxConcurrent: Int
    private var inFlight: Int = 0

    public init(maxConcurrent: Int = MumboStreamLimits.maxConcurrentStreams) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    public func activeCount() -> Int {
        inFlight
    }

    public func tryAcquire() -> Bool {
        guard inFlight < maxConcurrent else { return false }
        inFlight += 1
        return true
    }

    public func release() {
        inFlight = max(0, inFlight - 1)
    }

    public func withPermit<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        guard tryAcquire() else {
            throw MumboStreamError.tooManyConcurrentStreams(limit: maxConcurrent)
        }
        defer { release() }
        return try await operation()
    }
}

// MARK: - Structured Stream & Data Track Models

public struct MumboTextMessage: Codable, Identifiable, Equatable, Sendable {
    public enum Operation: String, Codable, Equatable, Sendable {
        case create
        case update
        case delete
        case reaction
    }

    public let version: Int
    public let id: UUID
    public let topic: String
    public let senderID: String
    public let senderName: String
    public let channelID: String
    public let body: String
    public let operation: Operation
    public let generated: Bool
    public let sentAt: Date

    enum CodingKeys: String, CodingKey {
        case version
        case id
        case topic
        case senderID = "sender_id"
        case senderName = "sender_name"
        case channelID = "channel_id"
        case body
        case operation
        case generated
        case sentAt = "sent_at"
    }

    public init(
        version: Int = MumboStreamLimits.payloadVersion,
        id: UUID = UUID(),
        topic: String = MumboRealtimeTopics.textChat,
        senderID: String,
        senderName: String,
        channelID: String,
        body: String,
        operation: Operation = .create,
        generated: Bool = false,
        sentAt: Date = Date()
    ) {
        self.version = version
        self.id = id
        self.topic = topic
        self.senderID = senderID
        self.senderName = senderName
        self.channelID = channelID
        self.body = body
        self.operation = operation
        self.generated = generated
        self.sentAt = sentAt
    }

    public func encodedPayload(
        maxBytes: Int = MumboStreamLimits.maxTextBytes,
        encoder: JSONEncoder = JSONEncoder()
    ) throws -> String {
        guard MumboRealtimeTopics.isValidTextTopic(topic) else {
            throw MumboStreamError.invalidTopic(topic)
        }
        let data = try encoder.encode(self)
        guard data.count <= maxBytes else {
            throw MumboStreamError.payloadTooLarge(limit: maxBytes, actual: data.count)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw MumboStreamError.invalidPayload("failed to encode UTF-8 JSON")
        }
        return text
    }

    /// Decodes an incoming remote Text Stream payload and strictly replaces
    /// `senderID`, `senderName`, and `channelID` with SFU-verified identity and
    /// local active channel context to prevent spoofing and cross-channel injection.
    public static func decodeRemote(
        text: String,
        topic: String,
        senderIdentity: String?,
        senderName: String?,
        activeChannelID: String,
        localIdentity: String? = nil,
        maxBytes: Int = MumboStreamLimits.maxTextBytes,
        decoder: JSONDecoder = JSONDecoder()
    ) -> Result<MumboTextMessage, MumboStreamError> {
        let verifiedTopic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MumboRealtimeTopics.isValidTextTopic(verifiedTopic) else {
            return .failure(.invalidTopic(topic))
        }
        let byteCount = text.utf8.count
        guard byteCount <= maxBytes else {
            return .failure(.payloadTooLarge(limit: maxBytes, actual: byteCount))
        }
        let verifiedSenderID = senderIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let verifiedChannelID = activeChannelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !verifiedSenderID.isEmpty, !verifiedChannelID.isEmpty else {
            return .failure(.unverifiedSender)
        }
        if let local = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
           !local.isEmpty,
           verifiedSenderID == local {
            return .failure(.selfSenderIgnored)
        }
        guard let data = text.data(using: .utf8) else {
            return .failure(.invalidPayload("invalid UTF-8"))
        }
        let wire: WirePayload
        do {
            wire = try decoder.decode(WirePayload.self, from: data)
        } catch {
            return .failure(.invalidPayload(error.localizedDescription))
        }
        guard wire.version == MumboStreamLimits.payloadVersion else {
            return .failure(.unsupportedVersion(wire.version))
        }
        let trimmedName = senderName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let verifiedSenderName = trimmedName.isEmpty ? verifiedSenderID : trimmedName
        return .success(
            MumboTextMessage(
                version: wire.version,
                id: wire.id,
                topic: verifiedTopic,
                senderID: verifiedSenderID,
                senderName: verifiedSenderName,
                channelID: verifiedChannelID,
                body: wire.body,
                operation: wire.operation,
                generated: wire.generated,
                sentAt: wire.sentAt
            )
        )
    }

    public func asChatMessage() -> MumboChatMessage {
        MumboChatMessage(
            id: id,
            senderID: senderID,
            senderName: senderName,
            channelID: channelID,
            body: body,
            sentAt: sentAt
        )
    }

    private struct WirePayload: Decodable {
        let version: Int
        let id: UUID
        let body: String
        let operation: Operation
        let generated: Bool
        let sentAt: Date

        enum CodingKeys: String, CodingKey {
            case version
            case id
            case body
            case operation
            case generated
            case sentAt = "sent_at"
        }
    }
}

public struct MumboByteStreamMessage: Identifiable, Equatable, Sendable {
    public let id: String
    public let topic: String
    public let senderID: String
    public let senderName: String
    public let channelID: String
    public let name: String?
    public let mimeType: String
    public let data: Data
    public let attributes: [String: String]
    public let receivedAt: Date

    public init(
        id: String,
        topic: String,
        senderID: String,
        senderName: String,
        channelID: String,
        name: String? = nil,
        mimeType: String = "application/octet-stream",
        data: Data,
        attributes: [String: String] = [:],
        receivedAt: Date = Date()
    ) {
        self.id = id
        self.topic = topic
        self.senderID = senderID
        self.senderName = senderName
        self.channelID = channelID
        self.name = name
        self.mimeType = mimeType
        self.data = data
        self.attributes = attributes
        self.receivedAt = receivedAt
    }

    /// Rebuilds a received Byte Stream message using strictly SFU-verified sender metadata.
    public static func buildVerified(
        id: String,
        topic: String,
        senderIdentity: String?,
        senderName: String?,
        activeChannelID: String,
        localIdentity: String? = nil,
        name: String?,
        mimeType: String,
        data: Data,
        attributes: [String: String] = [:],
        maxBytes: Int = MumboStreamLimits.maxByteStreamBytes,
        receivedAt: Date = Date()
    ) -> Result<MumboByteStreamMessage, MumboStreamError> {
        let verifiedTopic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MumboRealtimeTopics.isValidByteTopic(verifiedTopic) else {
            return .failure(.invalidTopic(topic))
        }
        guard data.count <= maxBytes else {
            return .failure(.payloadTooLarge(limit: maxBytes, actual: data.count))
        }
        let verifiedSenderID = senderIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let verifiedChannelID = activeChannelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !verifiedSenderID.isEmpty, !verifiedChannelID.isEmpty else {
            return .failure(.unverifiedSender)
        }
        if let local = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
           !local.isEmpty,
           verifiedSenderID == local {
            return .failure(.selfSenderIgnored)
        }
        let trimmedName = senderName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let verifiedSenderName = trimmedName.isEmpty ? verifiedSenderID : trimmedName
        let cleanMime = mimeType.trimmingCharacters(in: .whitespacesAndNewlines)
        return .success(
            MumboByteStreamMessage(
                id: id,
                topic: verifiedTopic,
                senderID: verifiedSenderID,
                senderName: verifiedSenderName,
                channelID: verifiedChannelID,
                name: name,
                mimeType: cleanMime.isEmpty ? "application/octet-stream" : cleanMime,
                data: data,
                attributes: attributes,
                receivedAt: receivedAt
            )
        )
    }
}

public struct MumboTelemetryFrame: Equatable, Sendable {
    public let version: Int
    public let topic: String
    public let senderID: String
    public let channelID: String
    public let timestampMs: UInt64
    public let payload: Data

    public init(
        version: Int = MumboStreamLimits.payloadVersion,
        topic: String,
        senderID: String,
        channelID: String,
        timestampMs: UInt64,
        payload: Data
    ) {
        self.version = version
        self.topic = topic
        self.senderID = senderID
        self.channelID = channelID
        self.timestampMs = timestampMs
        self.payload = payload
    }

    public static func decodeRemote(
        payload: Data,
        trackName: String,
        publisherIdentity: String?,
        activeChannelID: String,
        localIdentity: String? = nil,
        timestampMs: UInt64? = nil,
        maxBytes: Int = MumboStreamLimits.maxDataTrackFrameBytes
    ) -> Result<MumboTelemetryFrame, MumboStreamError> {
        let verifiedTopic = trackName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MumboRealtimeTopics.isValidTelemetryTopic(verifiedTopic) else {
            return .failure(.invalidTopic(trackName))
        }
        guard payload.count <= maxBytes else {
            return .failure(.payloadTooLarge(limit: maxBytes, actual: payload.count))
        }
        let verifiedSenderID = publisherIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let verifiedChannelID = activeChannelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !verifiedSenderID.isEmpty, !verifiedChannelID.isEmpty else {
            return .failure(.unverifiedSender)
        }
        if let local = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
           !local.isEmpty,
           verifiedSenderID == local {
            return .failure(.selfSenderIgnored)
        }
        let ts = timestampMs ?? UInt64(max(0, Date().timeIntervalSince1970 * 1000))
        return .success(
            MumboTelemetryFrame(
                topic: verifiedTopic,
                senderID: verifiedSenderID,
                channelID: verifiedChannelID,
                timestampMs: ts,
                payload: payload
            )
        )
    }
}

// MARK: - Participant RPC Models

public struct MumboRPCInvocation: Equatable, Sendable {
    public let requestID: String
    public let method: String
    public let callerIdentity: String
    public let payload: String
    public let responseTimeout: TimeInterval

    public init(
        requestID: String,
        method: String,
        callerIdentity: String,
        payload: String,
        responseTimeout: TimeInterval = MumboStreamLimits.defaultRPCTimeoutSeconds
    ) {
        self.requestID = requestID
        self.method = method
        self.callerIdentity = callerIdentity
        self.payload = payload
        self.responseTimeout = responseTimeout
    }
}

public typealias MumboRPCHandler = @Sendable (MumboRPCInvocation) async throws -> String

// MARK: - Zero-Knowledge E2EE Key Exchange Wire Payloads (LiveKit RPC / Byte Stream)

/// Non-secret ephemeral public key announcement exchanged peer-to-peer over
/// `mumbo.rpc.e2ee_public_key`. Never carries private or symmetric keys.
public struct MumboE2EEPublicKeyAnnouncement: Codable, Equatable, Sendable {
    public let version: Int
    public let participantIdentity: String
    public let publicKeyB64: String
    public let epoch: UInt64

    enum CodingKeys: String, CodingKey {
        case version
        case participantIdentity = "participant_identity"
        case publicKeyB64 = "public_key_b64"
        case epoch
    }

    public init(
        version: Int = MumboStreamLimits.payloadVersion,
        participantIdentity: String,
        publicKeyB64: String,
        epoch: UInt64 = 0
    ) {
        self.version = version
        self.participantIdentity = participantIdentity
        self.publicKeyB64 = publicKeyB64
        self.epoch = epoch
    }

    public func encodedPayload(
        maxBytes: Int = MumboStreamLimits.maxRPCPayloadBytes,
        encoder: JSONEncoder = JSONEncoder()
    ) throws -> String {
        let data = try encoder.encode(self)
        guard data.count <= maxBytes else {
            throw MumboStreamError.payloadTooLarge(limit: maxBytes, actual: data.count)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw MumboStreamError.invalidPayload("failed to encode UTF-8 JSON")
        }
        return text
    }

    /// Decodes a remote public-key announcement and enforces SFU-verified caller identity.
    public static func decodeRemote(
        payload: String,
        callerIdentity: String?,
        localIdentity: String? = nil,
        maxBytes: Int = MumboStreamLimits.maxRPCPayloadBytes,
        decoder: JSONDecoder = JSONDecoder()
    ) -> Result<MumboE2EEPublicKeyAnnouncement, MumboStreamError> {
        let byteCount = payload.utf8.count
        guard byteCount <= maxBytes else {
            return .failure(.payloadTooLarge(limit: maxBytes, actual: byteCount))
        }
        let verifiedCaller = callerIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !verifiedCaller.isEmpty else {
            return .failure(.unverifiedSender)
        }
        if let local = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
           !local.isEmpty,
           verifiedCaller == local {
            return .failure(.selfSenderIgnored)
        }
        guard let data = payload.data(using: .utf8) else {
            return .failure(.invalidPayload("invalid UTF-8"))
        }
        let decoded: MumboE2EEPublicKeyAnnouncement
        do {
            decoded = try decoder.decode(MumboE2EEPublicKeyAnnouncement.self, from: data)
        } catch {
            return .failure(.invalidPayload(error.localizedDescription))
        }
        guard decoded.version == MumboStreamLimits.payloadVersion else {
            return .failure(.unsupportedVersion(decoded.version))
        }
        guard decoded.participantIdentity == verifiedCaller else {
            return .failure(.invalidPayload("announcement participant_identity does not match SFU caller"))
        }
        guard let rawKey = Data(base64Encoded: decoded.publicKeyB64), rawKey.count == 32 else {
            return .failure(.invalidPayload("public_key_b64 must decode to 32-byte X25519 public key"))
        }
        return .success(decoded)
    }
}

/// Wire codec for opaque `E2EEKeyEnvelope` payloads carried over LiveKit RPC
/// (`mumbo.rpc.e2ee_key_exchange`) or Byte Streams (`mumbo.bytes.e2ee_envelope`).
/// Strictly binds `sender_identity` to the SFU-verified caller identity.
public enum MumboE2EEEnvelopeWireCodec {
    public static func encode(
        _ envelope: E2EEKeyEnvelope,
        maxBytes: Int = MumboStreamLimits.maxRPCPayloadBytes,
        encoder: JSONEncoder = JSONEncoder()
    ) throws -> String {
        let data = try encoder.encode(envelope)
        guard data.count <= maxBytes else {
            throw MumboStreamError.payloadTooLarge(limit: maxBytes, actual: data.count)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw MumboStreamError.invalidPayload("failed to encode E2EEKeyEnvelope UTF-8 JSON")
        }
        return text
    }

    public static func decodeRemote(
        payload: String,
        callerIdentity: String?,
        localIdentity: String? = nil,
        maxBytes: Int = MumboStreamLimits.maxRPCPayloadBytes,
        decoder: JSONDecoder = JSONDecoder()
    ) -> Result<E2EEKeyEnvelope, MumboStreamError> {
        let byteCount = payload.utf8.count
        guard byteCount <= maxBytes else {
            return .failure(.payloadTooLarge(limit: maxBytes, actual: byteCount))
        }
        let verifiedCaller = callerIdentity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !verifiedCaller.isEmpty else {
            return .failure(.unverifiedSender)
        }
        if let local = localIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
           !local.isEmpty,
           verifiedCaller == local {
            return .failure(.selfSenderIgnored)
        }
        guard let data = payload.data(using: .utf8) else {
            return .failure(.invalidPayload("invalid UTF-8"))
        }
        let envelope: E2EEKeyEnvelope
        do {
            envelope = try decoder.decode(E2EEKeyEnvelope.self, from: data)
        } catch {
            return .failure(.invalidPayload(error.localizedDescription))
        }
        guard envelope.version == E2EEKeyEnvelope.currentVersion else {
            return .failure(.unsupportedVersion(envelope.version))
        }
        guard envelope.senderIdentity == verifiedCaller else {
            return .failure(.invalidPayload("envelope sender_identity does not match SFU caller"))
        }
        return .success(envelope)
    }
}
