import Foundation

/// Broadcast source type for a channel live stream aligned with `protocol/openapi.yaml` (`ChannelLiveStream.source`).
public enum LiveStreamSource: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case screenShare = "screen_share"
    case whip = "whip"

    public var displayName: String {
        switch self {
        case .screenShare: return "Screen"
        case .whip: return "WHIP"
        }
    }

    public var symbolName: String {
        switch self {
        case .screenShare: return "rectangle.on.rectangle"
        case .whip: return "antenna.radiowaves.left.and.right"
        }
    }
}

/// Lifecycle state of a channel live stream aligned with `protocol/openapi.yaml` (`ChannelLiveStream.status`).
public enum LiveStreamStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case pending
    case buffering
    case live
    case ending
    case error

    public var isActive: Bool {
        switch self {
        case .pending, .buffering, .live:
            return true
        case .ending, .error:
            return false
        }
    }

    public var displayName: String {
        switch self {
        case .pending: return "Waiting for signal"
        case .buffering: return "Buffering…"
        case .live: return "LIVE"
        case .ending: return "Ending…"
        case .error: return "Error"
        }
    }
}

/// WHIP ingest transcoding preset aligned with `protocol/openapi.yaml`.
/// Default is `.bypass` (`enable_transcoding: false`) for lowest latency.
public enum LiveWhipPreset: String, Codable, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case bypass
    case p720_30 = "720p30"
    case p1080_60 = "1080p60"

    public var id: String { rawValue }

    public var enableTranscoding: Bool {
        switch self {
        case .bypass: return false
        case .p720_30, .p1080_60: return true
        }
    }

    public var displayName: String {
        switch self {
        case .bypass: return "Bypass (Passthrough)"
        case .p720_30: return "720p 30fps"
        case .p1080_60: return "1080p 60fps"
        }
    }

    public var shortLabel: String {
        switch self {
        case .bypass: return "Bypass"
        case .p720_30: return "720p30"
        case .p1080_60: return "1080p60"
        }
    }

    public var detailText: String {
        switch self {
        case .bypass: return "Zero transcoding overhead; lowest latency (recommended for OBS 30+)."
        case .p720_30: return "Server-side adaptive transcode to 1280×720 @ 30 fps."
        case .p1080_60: return "Server-side adaptive transcode to 1920×1080 @ 60 fps."
        }
    }
}

/// Client-side screen/window share quality preset for Track 1 (Direct Screen Share).
public enum ScreenShareQualityPreset: String, Codable, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case p720_30 = "720p30"
    case p1080_60 = "1080p60"
    case source = "source"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .p720_30: return "720p · 30 fps"
        case .p1080_60: return "1080p · 60 fps"
        case .source: return "Source"
        }
    }

    public var shortLabel: String {
        switch self {
        case .p720_30: return "720p30"
        case .p1080_60: return "1080p60"
        case .source: return "Source"
        }
    }

    public var targetWidth: Int {
        switch self {
        case .p720_30: return 1280
        case .p1080_60: return 1920
        case .source: return 3840
        }
    }

    public var targetHeight: Int {
        switch self {
        case .p720_30: return 720
        case .p1080_60: return 1080
        case .source: return 2160
        }
    }

    public var targetFPS: Int {
        switch self {
        case .p720_30: return 30
        case .p1080_60: return 60
        case .source: return 60
        }
    }

    public var maxBitrateBps: Int {
        switch self {
        case .p720_30: return 2_500_000
        case .p1080_60: return 6_000_000
        case .source: return 10_000_000
        }
    }
}

/// Capture configuration passed to `VoiceTransport.setScreenShareEnabled(_:config:)`.
/// `excludeCurrentProcessAudio` defaults strictly to `true` to prevent Mumbo voice echo loops.
public struct ScreenShareCaptureOptionsConfig: Equatable, Hashable, Sendable {
    public var preset: ScreenShareQualityPreset
    public var showCursor: Bool
    public var includeSystemAudio: Bool
    public var excludeCurrentProcessAudio: Bool
    public var selectionToken: String?

    public static let `default` = ScreenShareCaptureOptionsConfig()

    public init(
        preset: ScreenShareQualityPreset = .p1080_60,
        showCursor: Bool = true,
        includeSystemAudio: Bool = false,
        excludeCurrentProcessAudio: Bool = true,
        selectionToken: String? = nil
    ) {
        self.preset = preset
        self.showCursor = showCursor
        self.includeSystemAudio = includeSystemAudio
        self.excludeCurrentProcessAudio = excludeCurrentProcessAudio
        self.selectionToken = selectionToken
    }
}

/// Video stream classification for rendering and badge display in `LiveStageView`.
public enum LiveStreamKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case screenShare = "screen_share"
    case whipIngress = "whip_ingress"
    case camera = "camera"

    public var displayName: String {
        switch self {
        case .screenShare: return "Screen"
        case .whipIngress: return "WHIP"
        case .camera: return "Camera"
        }
    }

    public var symbolName: String {
        switch self {
        case .screenShare: return "rectangle.on.rectangle"
        case .whipIngress: return "antenna.radiowaves.left.and.right"
        case .camera: return "video.fill"
        }
    }
}

/// Video content layout mode shared across `MumboCore`, `MumboUI`, and `MumboLiveKit`.
public enum LiveVideoLayoutMode: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    /// Video fits completely within the container (preferred for screen shares and main stage).
    case fit
    /// Video fills the container bounds (preferred for compact thumbnails).
    case fill
}

/// Layout presentation modes supported by `LiveStageView`.
public enum LiveStageLayoutMode: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case hidden
    case inline
    case theatre
    case fullscreen
    case pip

    public var displayName: String {
        switch self {
        case .hidden: return "Hidden"
        case .inline: return "Inline"
        case .theatre: return "Theatre"
        case .fullscreen: return "Fullscreen"
        case .pip: return "Picture in Picture"
        }
    }
}

/// Sanitized live stream entry aligned verbatim with `protocol/openapi.yaml` (`ChannelLiveStream`).
/// Strictly omits `stream_key` and `whip_url`.
public struct LiveStream: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let streamID: String
    public let channelID: String
    public let roomName: String
    public let source: LiveStreamSource
    public let ingressID: String?
    public let participantIdentity: String
    public let ownerIdentity: String?
    public let title: String?
    public let preset: LiveWhipPreset?
    public let enableTranscoding: Bool?
    public let status: LiveStreamStatus
    public let hasStreamKey: Bool?
    public let trackSID: String?
    public let hasAudio: Bool
    public let hasVideo: Bool
    public let startedAt: String?
    public let updatedAt: String?

    public var id: String { streamID }

    public var isActive: Bool { status.isActive }

    public var displayTitle: String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return "\(participantIdentity) · \(source.displayName)"
    }

    enum CodingKeys: String, CodingKey {
        case streamID = "stream_id"
        case channelID = "channel_id"
        case roomName = "room_name"
        case source
        case ingressID = "ingress_id"
        case participantIdentity = "participant_identity"
        case ownerIdentity = "owner_identity"
        case title
        case preset
        case enableTranscoding = "enable_transcoding"
        case status
        case hasStreamKey = "has_stream_key"
        case trackSID = "track_sid"
        case hasAudio = "has_audio"
        case hasVideo = "has_video"
        case startedAt = "started_at"
        case updatedAt = "updated_at"
    }

    public init(
        streamID: String,
        channelID: String,
        roomName: String,
        source: LiveStreamSource,
        ingressID: String? = nil,
        participantIdentity: String,
        ownerIdentity: String? = nil,
        title: String? = nil,
        preset: LiveWhipPreset? = nil,
        enableTranscoding: Bool? = nil,
        status: LiveStreamStatus,
        hasStreamKey: Bool? = nil,
        trackSID: String? = nil,
        hasAudio: Bool,
        hasVideo: Bool,
        startedAt: String? = nil,
        updatedAt: String? = nil
    ) {
        self.streamID = streamID
        self.channelID = channelID
        self.roomName = roomName
        self.source = source
        self.ingressID = ingressID
        self.participantIdentity = participantIdentity
        self.ownerIdentity = ownerIdentity
        self.title = title
        self.preset = preset
        self.enableTranscoding = enableTranscoding
        self.status = status
        self.hasStreamKey = hasStreamKey
        self.trackSID = trackSID
        self.hasAudio = hasAudio
        self.hasVideo = hasVideo
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }
}

/// Capability and concurrency metadata for a channel's live stage.
public struct ChannelLiveMeta: Equatable, Hashable, Sendable {
    public let channelID: String
    public let roomName: String
    public let voiceNodeID: String?
    public let streamNodeID: String?
    public let streamNodeRegion: String?
    public let streamSplit: Bool?
    public let e2eeEnabled: Bool
    public let whipAvailable: Bool
    public let maxConcurrentStreams: Int
    public let activeCount: Int

    public init(
        channelID: String,
        roomName: String = "",
        voiceNodeID: String? = nil,
        streamNodeID: String? = nil,
        streamNodeRegion: String? = nil,
        streamSplit: Bool? = nil,
        e2eeEnabled: Bool = false,
        whipAvailable: Bool = false,
        maxConcurrentStreams: Int = 2,
        activeCount: Int = 0
    ) {
        self.channelID = channelID
        self.roomName = roomName
        self.voiceNodeID = voiceNodeID
        self.streamNodeID = streamNodeID
        self.streamNodeRegion = streamNodeRegion
        self.streamSplit = streamSplit
        self.e2eeEnabled = e2eeEnabled
        self.whipAvailable = whipAvailable
        self.maxConcurrentStreams = max(1, maxConcurrentStreams)
        self.activeCount = max(0, activeCount)
    }

    public var isStreamSplit: Bool {
        streamSplit ?? false
    }

    public var splitBadgeLabel: String? {
        guard isStreamSplit else { return nil }
        let region = streamNodeRegion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !region.isEmpty {
            return "Stream · \(region)"
        }
        let node = streamNodeID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !node.isEmpty {
            return "Stream · \(node)"
        }
        return "Stream · Split"
    }

    public var hasCapacity: Bool {
        activeCount < maxConcurrentStreams
    }

    public var canStartWhip: Bool {
        !e2eeEnabled && whipAvailable && hasCapacity
    }
}

/// Response from `GET /api/v1/channels/{id}/live` aligned verbatim with `protocol/openapi.yaml` (`ChannelLiveResponse`).
public struct ChannelLiveStateResponse: Codable, Equatable, Sendable {
    public let channelID: String
    public let roomName: String
    public let voiceNodeID: String?
    public let streamNodeID: String?
    public let streamNodeRegion: String?
    public let streamSplit: Bool?
    public let e2eeEnabled: Bool
    public let whipAvailable: Bool
    public let maxConcurrentStreams: Int
    public let activeCount: Int
    public let streams: [LiveStream]

    enum CodingKeys: String, CodingKey {
        case channelID = "channel_id"
        case roomName = "room_name"
        case voiceNodeID = "voice_node_id"
        case streamNodeID = "stream_node_id"
        case streamNodeRegion = "stream_node_region"
        case streamSplit = "stream_split"
        case e2eeEnabled = "e2ee_enabled"
        case whipAvailable = "whip_available"
        case maxConcurrentStreams = "max_concurrent_streams"
        case activeCount = "active_count"
        case streams
    }

    public init(
        channelID: String,
        roomName: String,
        voiceNodeID: String? = nil,
        streamNodeID: String? = nil,
        streamNodeRegion: String? = nil,
        streamSplit: Bool? = nil,
        e2eeEnabled: Bool,
        whipAvailable: Bool,
        maxConcurrentStreams: Int,
        activeCount: Int,
        streams: [LiveStream]
    ) {
        self.channelID = channelID
        self.roomName = roomName
        self.voiceNodeID = voiceNodeID
        self.streamNodeID = streamNodeID
        self.streamNodeRegion = streamNodeRegion
        self.streamSplit = streamSplit
        self.e2eeEnabled = e2eeEnabled
        self.whipAvailable = whipAvailable
        self.maxConcurrentStreams = max(1, maxConcurrentStreams)
        self.activeCount = max(0, activeCount)
        self.streams = streams
    }

    public var meta: ChannelLiveMeta {
        ChannelLiveMeta(
            channelID: channelID,
            roomName: roomName,
            voiceNodeID: voiceNodeID,
            streamNodeID: streamNodeID,
            streamNodeRegion: streamNodeRegion,
            streamSplit: streamSplit,
            e2eeEnabled: e2eeEnabled,
            whipAvailable: whipAvailable,
            maxConcurrentStreams: maxConcurrentStreams,
            activeCount: activeCount
        )
    }
}

/// Request body for `POST /api/v1/channels/{id}/live/whip` aligned verbatim with `protocol/openapi.yaml`.
public struct CreateWhipIngressRequest: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let maxTitleLength = 128

    public let title: String?
    public let preset: LiveWhipPreset?
    public let password: String?

    enum CodingKeys: String, CodingKey {
        case title
        case preset
        case password
    }

    public init(
        title: String? = nil,
        preset: LiveWhipPreset? = .bypass,
        password: String? = nil
    ) {
        if let rawTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTitle.isEmpty {
            self.title = String(rawTitle.prefix(Self.maxTitleLength))
        } else {
            self.title = nil
        }
        self.preset = preset
        if let rawPassword = password, !rawPassword.isEmpty {
            self.password = rawPassword
        } else {
            self.password = nil
        }
    }

    public var description: String {
        let titleDesc = title.map { "\"\($0)\"" } ?? "nil"
        let presetDesc = preset?.rawValue ?? "nil"
        let pwdDesc = password == nil ? "nil" : "[REDACTED]"
        return "CreateWhipIngressRequest(title: \(titleDesc), preset: \(presetDesc), password: \(pwdDesc))"
    }

    public var debugDescription: String { description }
}

/// Response from `POST /api/v1/channels/{id}/live/whip` aligned verbatim with `protocol/openapi.yaml`.
/// Redacts `stream_key` from `description` and `debugDescription` to prevent accidental log leakage.
public struct CreateWhipIngressResponse: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let ingressID: String
    public let channelID: String
    public let roomName: String
    public let participantIdentity: String
    public let ownerIdentity: String
    public let title: String
    public let preset: LiveWhipPreset
    public let enableTranscoding: Bool
    public let whipURL: String
    public let streamKey: String
    public let hasStreamKey: Bool
    public let status: String
    public let createdAt: String
    public let idleExpiresAt: String?

    enum CodingKeys: String, CodingKey {
        case ingressID = "ingress_id"
        case channelID = "channel_id"
        case roomName = "room_name"
        case participantIdentity = "participant_identity"
        case ownerIdentity = "owner_identity"
        case title
        case preset
        case enableTranscoding = "enable_transcoding"
        case whipURL = "whip_url"
        case streamKey = "stream_key"
        case hasStreamKey = "has_stream_key"
        case status
        case createdAt = "created_at"
        case idleExpiresAt = "idle_expires_at"
    }

    public init(
        ingressID: String,
        channelID: String,
        roomName: String,
        participantIdentity: String,
        ownerIdentity: String,
        title: String,
        preset: LiveWhipPreset,
        enableTranscoding: Bool,
        whipURL: String,
        streamKey: String,
        hasStreamKey: Bool,
        status: String,
        createdAt: String,
        idleExpiresAt: String? = nil
    ) {
        self.ingressID = ingressID
        self.channelID = channelID
        self.roomName = roomName
        self.participantIdentity = participantIdentity
        self.ownerIdentity = ownerIdentity
        self.title = title
        self.preset = preset
        self.enableTranscoding = enableTranscoding
        self.whipURL = whipURL
        self.streamKey = streamKey
        self.hasStreamKey = hasStreamKey
        self.status = status
        self.createdAt = createdAt
        self.idleExpiresAt = idleExpiresAt
    }

    public var description: String {
        "CreateWhipIngressResponse(ingressID: \(ingressID), channelID: \(channelID), roomName: \(roomName), preset: \(preset.rawValue), enableTranscoding: \(enableTranscoding), hasStreamKey: \(hasStreamKey), streamKey: [REDACTED], status: \(status))"
    }

    public var debugDescription: String { description }
}

/// Response from `DELETE /api/v1/channels/{id}/live/whip/{ingressID}` aligned verbatim with `protocol/openapi.yaml`.
public struct DeleteWhipIngressResponse: Codable, Equatable, Sendable {
    public let ingressID: String
    public let channelID: String
    public let roomName: String
    public let deleted: Bool

    enum CodingKeys: String, CodingKey {
        case ingressID = "ingress_id"
        case channelID = "channel_id"
        case roomName = "room_name"
        case deleted
    }

    public init(
        ingressID: String,
        channelID: String,
        roomName: String,
        deleted: Bool
    ) {
        self.ingressID = ingressID
        self.channelID = channelID
        self.roomName = roomName
        self.deleted = deleted
    }
}

/// Volatile in-memory WHIP broadcast session holding the one-time `stream_key` as a byte buffer
/// that can be explicitly zeroized via `wipeSecret()`. Never persisted, logged, or serialized.
public struct ActiveWhipSession: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let ingressID: String
    public let channelID: String
    public let roomName: String
    public let participantIdentity: String
    public let ownerIdentity: String
    public let title: String
    public let preset: LiveWhipPreset
    public let enableTranscoding: Bool
    public let whipURL: String
    public var status: String
    public let createdAt: String
    public let idleExpiresAt: String?
    public var hasCopiedStreamKey: Bool
    public private(set) var isSecretWiped: Bool
    private var secretBytes: [UInt8]

    public var streamKey: String {
        guard !isSecretWiped, !secretBytes.isEmpty else { return "" }
        return String(decoding: secretBytes, as: UTF8.self)
    }

    public var hasLiveSecret: Bool {
        !isSecretWiped && !secretBytes.isEmpty
    }

    public init(response: CreateWhipIngressResponse) {
        self.ingressID = response.ingressID
        self.channelID = response.channelID
        self.roomName = response.roomName
        self.participantIdentity = response.participantIdentity
        self.ownerIdentity = response.ownerIdentity
        self.title = response.title
        self.preset = response.preset
        self.enableTranscoding = response.enableTranscoding
        self.whipURL = response.whipURL
        self.status = response.status
        self.createdAt = response.createdAt
        self.idleExpiresAt = response.idleExpiresAt
        self.hasCopiedStreamKey = false
        let bytes = Array(response.streamKey.utf8)
        self.secretBytes = bytes
        self.isSecretWiped = bytes.isEmpty
    }

    /// Explicitly overwrites all in-memory stream key bytes with zeros and clears the buffer.
    public mutating func wipeSecret() {
        for index in secretBytes.indices {
            secretBytes[index] = 0
        }
        secretBytes.removeAll(keepingCapacity: false)
        isSecretWiped = true
    }

    public var description: String {
        "ActiveWhipSession(ingressID: \(ingressID), channelID: \(channelID), preset: \(preset.rawValue), status: \(status), streamKey: [REDACTED], isSecretWiped: \(isSecretWiped))"
    }

    public var debugDescription: String { description }

    public static func == (lhs: ActiveWhipSession, rhs: ActiveWhipSession) -> Bool {
        lhs.ingressID == rhs.ingressID &&
            lhs.channelID == rhs.channelID &&
            lhs.roomName == rhs.roomName &&
            lhs.participantIdentity == rhs.participantIdentity &&
            lhs.ownerIdentity == rhs.ownerIdentity &&
            lhs.title == rhs.title &&
            lhs.preset == rhs.preset &&
            lhs.enableTranscoding == rhs.enableTranscoding &&
            lhs.whipURL == rhs.whipURL &&
            lhs.status == rhs.status &&
            lhs.createdAt == rhs.createdAt &&
            lhs.idleExpiresAt == rhs.idleExpiresAt &&
            lhs.hasCopiedStreamKey == rhs.hasCopiedStreamKey &&
            lhs.isSecretWiped == rhs.isSecretWiped &&
            lhs.secretBytes == rhs.secretBytes
    }
}

/// Pure, LiveKit-independent snapshot of the active channel's LiveStage state.
public struct LiveStageState: Equatable, Sendable {
    public let channelID: String?
    public let streams: [LiveStream]
    public let meta: ChannelLiveMeta?
    public let watchedTrackIDs: Set<String>
    public let focusedTrackID: String?
    public let layoutMode: LiveStageLayoutMode
    public let streamVolumes: [String: Double]
    public let mutedTrackIDs: Set<String>

    public init(
        channelID: String? = nil,
        streams: [LiveStream] = [],
        meta: ChannelLiveMeta? = nil,
        watchedTrackIDs: Set<String> = [],
        focusedTrackID: String? = nil,
        layoutMode: LiveStageLayoutMode = .hidden,
        streamVolumes: [String: Double] = [:],
        mutedTrackIDs: Set<String> = []
    ) {
        self.channelID = channelID
        self.streams = streams
        self.meta = meta
        self.watchedTrackIDs = watchedTrackIDs
        self.focusedTrackID = focusedTrackID
        self.layoutMode = layoutMode
        self.streamVolumes = streamVolumes
        self.mutedTrackIDs = mutedTrackIDs
    }

    public var maxConcurrentStreams: Int {
        meta?.maxConcurrentStreams ?? 2
    }
}

/// Maps server LiveStage / WHIP error codes to clear, redacted user-facing messages.
public enum LiveStageErrorMapper {
    public static func message(for error: Error) -> String {
        guard case let MumboAPIError.httpError(statusCode, code, fallback) = error else {
            return MumboClientError.redactSecrets(error.localizedDescription)
        }
        switch (statusCode, code) {
        case (400, "invalid_channel_id"):
            return "Invalid channel identifier."
        case (400, "invalid_ingress_id"):
            return "Invalid WHIP ingress identifier."
        case (400, "invalid_live_preset"):
            return "Unsupported WHIP quality preset. Choose Bypass, 720p30, or 1080p60."
        case (400, "invalid_request"):
            return "Invalid live stream request. Verify your stream title (max 128 characters) and preset."
        case (401, "unauthorized"):
            return "Voice session authorization expired. Rejoin the channel and try again."
        case (403, "screen_share_forbidden"):
            return "You do not have permission to broadcast in this channel."
        case (403, "channel_password_required"):
            return "Enter the channel password to create a WHIP stream key."
        case (403, "invalid_channel_password"):
            return "Incorrect channel password. Please try again."
        case (403, "forbidden"):
            return "You are not permitted to manage this WHIP stream."
        case (404, "channel_not_found"):
            return "This channel is no longer available."
        case (404, "ingress_not_found"):
            return "The WHIP stream session was already removed."
        case (409, "e2ee_ingress_forbidden"):
            return "WHIP ingest is unavailable in end-to-end encrypted channels. Use Quick Share instead."
        case (409, "live_stream_limit_reached"):
            return "This channel has reached its maximum number of concurrent live streams."
        case (502, "ingress_error"):
            return "The streaming ingress service reported an error. Please try again."
        case (503, "ingress_unavailable"):
            return "WHIP streaming is currently unavailable on this server."
        default:
            return MumboClientError.redactSecrets(fallback.isEmpty ? "Live stream operation failed (HTTP \(statusCode))." : fallback)
        }
    }
}
