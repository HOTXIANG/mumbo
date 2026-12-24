import Foundation

/// Aggregated client media connection quality aligned with `protocol/openapi.yaml`.
public enum MediaConnectionQuality: String, Codable, CaseIterable, Equatable, Sendable {
    case unknown
    case excellent
    case good
    case poor
    case lost
}

/// Coarse media transport protocol enum aligned with `protocol/openapi.yaml`.
/// Never exposes raw candidate IPs, ports, TURN URLs, or credentials.
public enum MediaTransportType: String, Codable, CaseIterable, Equatable, Sendable {
    case unknown
    case udp
    case tcp
    case turn
    case webtransport
}

/// W3C ICE transport state (or `unknown`) aligned with `protocol/openapi.yaml`.
public enum MediaICEState: String, Codable, CaseIterable, Equatable, Sendable {
    case unknown
    case new
    case checking
    case connected
    case completed
    case disconnected
    case failed
    case closed
}

/// Standardized cross-platform client media QoS snapshot aligned with `protocol/openapi.yaml`.
/// Contains only aggregated network metrics and coarse transport/ICE state enums.
/// MUST NOT carry candidate IPs, ports, TURN credentials, or room JWTs.
public struct MediaQoSSnapshot: Codable, Equatable, Sendable {
    public static let maxCodecLength = 64

    public let connectionQuality: MediaConnectionQuality
    public let rttMs: Double?
    public let jitterMs: Double?
    public let packetLossRatio: Double?
    public let bitrateKbps: Double?
    public let audioCodec: String?
    public let transportType: MediaTransportType
    public let iceState: MediaICEState
    public let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case connectionQuality = "connection_quality"
        case rttMs = "rtt_ms"
        case jitterMs = "jitter_ms"
        case packetLossRatio = "packet_loss_ratio"
        case bitrateKbps = "bitrate_kbps"
        case audioCodec = "audio_codec"
        case transportType = "transport_type"
        case iceState = "ice_state"
        case updatedAt = "updated_at"
    }

    public init(
        connectionQuality: MediaConnectionQuality = .unknown,
        rttMs: Double? = nil,
        jitterMs: Double? = nil,
        packetLossRatio: Double? = nil,
        bitrateKbps: Double? = nil,
        audioCodec: String? = nil,
        transportType: MediaTransportType = .unknown,
        iceState: MediaICEState = .unknown,
        updatedAt: String = MediaQoSSnapshot.iso8601Now()
    ) {
        self.connectionQuality = connectionQuality
        self.rttMs = Self.sanitizeNonNegative(rttMs)
        self.jitterMs = Self.sanitizeNonNegative(jitterMs)
        self.packetLossRatio = Self.sanitizeRatio(packetLossRatio)
        self.bitrateKbps = Self.sanitizeNonNegative(bitrateKbps)
        self.audioCodec = Self.sanitizeCodec(audioCodec)
        self.transportType = transportType
        self.iceState = iceState
        self.updatedAt = updatedAt
    }

    /// Formats a timestamp as RFC3339 / ISO-8601 UTC string.
    public static func iso8601Now() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    /// Classifies a WebRTC local candidate into a coarse `MediaTransportType`
    /// without inspecting or retaining candidate IP addresses, ports, or URLs.
    public static func sanitizedTransportType(
        candidateType: String?,
        protocolName: String?,
        relayProtocol: String? = nil
    ) -> MediaTransportType {
        let candidate = candidateType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if candidate == "relay" {
            return .turn
        }

        let proto = protocolName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let relay = relayProtocol?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let effective = proto.isEmpty ? relay : proto

        switch effective {
        case "udp":
            return .udp
        case "tcp":
            return .tcp
        case "webtransport", "wt":
            return .webtransport
        default:
            return .unknown
        }
    }

    /// Computes a clamped packet loss ratio in `[0.0, 1.0]`, or `nil` when there are no packets.
    public static func computePacketLossRatio(
        packetsLost: Int64,
        packetsReceived: UInt64
    ) -> Double? {
        let nonNegativeLost = max(Int64(0), packetsLost)
        let denominator = Double(nonNegativeLost) + Double(packetsReceived)
        guard denominator > 0, denominator.isFinite else {
            return nil
        }
        return min(1.0, max(0.0, Double(nonNegativeLost) / denominator))
    }

    private static func sanitizeNonNegative(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }

    private static func sanitizeRatio(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(1.0, max(0.0, value))
    }

    private static func sanitizeCodec(_ codec: String?) -> String? {
        guard let codec else { return nil }
        let trimmed = codec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count <= maxCodecLength {
            return trimmed
        }
        return String(trimmed.prefix(maxCodecLength))
    }
}
