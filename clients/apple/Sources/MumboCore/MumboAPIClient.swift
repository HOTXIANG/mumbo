import Foundation

/// Privacy-safe numeric durations parsed from the optional `Server-Timing` HTTP response header.
/// Strictly retains only non-negative finite millisecond values for `acl`, `conflict`, and `mint`.
public struct MumboTokenServerTiming: Codable, Equatable, Sendable {
    public let aclMs: Double?
    public let conflictMs: Double?
    public let mintMs: Double?

    public init(
        aclMs: Double? = nil,
        conflictMs: Double? = nil,
        mintMs: Double? = nil
    ) {
        self.aclMs = Self.sanitize(aclMs)
        self.conflictMs = Self.sanitize(conflictMs)
        self.mintMs = Self.sanitize(mintMs)
    }

    public static func parse(headerValue: String?) -> MumboTokenServerTiming? {
        guard let headerValue, !headerValue.isEmpty else { return nil }
        var aclMs: Double?
        var conflictMs: Double?
        var mintMs: Double?

        for entry in headerValue.split(separator: ",") {
            let parts = entry.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let metricName = parts.first?.lowercased(),
                  metricName == "acl" || metricName == "conflict" || metricName == "mint" else {
                continue
            }
            for param in parts.dropFirst() {
                let kv = param.split(separator: "=", maxSplits: 1)
                guard kv.count == 2,
                      kv[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "dur" else {
                    continue
                }
                let rawValue = kv[1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard let parsed = Double(rawValue), let sanitized = sanitize(parsed) else {
                    continue
                }
                switch metricName {
                case "acl":
                    aclMs = sanitized
                case "conflict":
                    conflictMs = sanitized
                case "mint":
                    mintMs = sanitized
                default:
                    break
                }
            }
        }

        if aclMs == nil && conflictMs == nil && mintMs == nil {
            return nil
        }
        return MumboTokenServerTiming(aclMs: aclMs, conflictMs: conflictMs, mintMs: mintMs)
    }

    private static func sanitize(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0.0 else { return nil }
        return value
    }
}

public enum MumboAPIError: Error, Equatable, LocalizedError, Sendable {
    case invalidURL(String)
    case invalidResponse
    case httpError(statusCode: Int, code: String, message: String)
    case decodingFailed(String)

    public var isVersionConflict: Bool {
        if case let .httpError(statusCode, code, _) = self {
            return statusCode == 409 && code == "version_conflict"
        }
        return false
    }

    public var isStreamNotSplit: Bool {
        if case let .httpError(statusCode, code, _) = self {
            return statusCode == 409 && code == "stream_not_split"
        }
        return false
    }

    public var isAttachmentExpired: Bool {
        if case let .httpError(statusCode, _, _) = self {
            return statusCode == 410
        }
        return false
    }

    /// Returns `true` when the audio-mix preferences endpoint is missing or feature-disabled,
    /// indicating silent degradation to direct mode without surfacing a hard user error.
    public var isAudioMixEndpointUnavailable: Bool {
        guard case let .httpError(statusCode, code, _) = self else {
            return false
        }
        if statusCode == 404 || statusCode == 501 {
            return true
        }
        let normalizedCode = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if statusCode == 503 && (
            normalizedCode == "mixer_disabled"
                || normalizedCode == "feature_disabled"
                || normalizedCode == "audio_mix_disabled"
                || normalizedCode == "auth_unavailable"
        ) {
            return true
        }
        if statusCode == 409 && normalizedCode == "node_disabled" {
            return true
        }
        return false
    }

    public var isAudioMixE2EEForbidden: Bool {
        if case let .httpError(statusCode, code, _) = self {
            return statusCode == 409 && code == "e2ee_mix_forbidden"
        }
        return false
    }

    public var isAudioMixRateLimited: Bool {
        if case let .httpError(statusCode, code, _) = self {
            return statusCode == 429 && code == "rate_limited"
        }
        return false
    }

    public var isAudioMixStoreFull: Bool {
        if case let .httpError(statusCode, code, _) = self {
            return statusCode == 503 && code == "audio_mix_store_full"
        }
        return false
    }

    public var errorDescription: String? {
        switch self {
        case let .invalidURL(value):
            return "Invalid URL: \(value)"
        case .invalidResponse:
            return "Server returned a non-HTTP response."
        case let .httpError(statusCode, code, message):
            return "HTTP \(statusCode) (\(code)): \(message)"
        case let .decodingFailed(reason):
            return "Failed to decode response: \(reason)"
        }
    }
}

public struct MumboAPIClient: Sendable {
    public static let defaultHealthProbeTimeout: TimeInterval = 2.5

    public let baseURL: URL
    private let session: URLSession
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder

    public init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
        self.decoder = JSONDecoder()
        self.encoder = JSONEncoder()
    }

    public func healthz() async throws -> HealthResponse {
        let data = try await perform(
            method: "GET",
            path: "healthz",
            cachePolicy: .reloadIgnoringLocalCacheData,
            headers: ["Cache-Control": "no-cache"],
            timeoutInterval: Self.defaultHealthProbeTimeout,
            shouldHandleCookies: false
        )
        return try decode(HealthResponse.self, from: data)
    }

    /// Probes `GET /healthz` with cache-bypass headers, a bounded short timeout,
    /// zero cookies/auth, and persistent keep-alive `URLSession` reuse, returning
    /// wall-clock RTT and connection-reuse metadata.
    public func probeHealthz(
        timeoutInterval: TimeInterval = MumboAPIClient.defaultHealthProbeTimeout
    ) async throws -> MumboHealthProbeResult {
        var request = URLRequest(url: try makeURL(path: "healthz"))
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = timeoutInterval
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        let (data, rttMs, collected) = try await executeTimedProbeRequest(request)
        _ = try decode(HealthResponse.self, from: data)
        return MumboHealthProbeResult(
            rttMs: rttMs,
            isReusedConnection: collected.isReusedConnection,
            handshakeMs: collected.isReusedConnection ? nil : collected.handshakeMs
        )
    }

    public func fetchStatus() async throws -> MumboPublicStatus {
        let data = try await perform(method: "GET", path: "api/v1/status", cachePolicy: .reloadIgnoringLocalCacheData)
        return try decode(MumboPublicStatus.self, from: data)
    }

    /// Probes `GET /api/v1/status` and reports wall-clock RTT alongside whether
    /// the HTTP connection was reused (warm) or required an initial TCP/TLS handshake.
    public func probeStatus() async throws -> MumboStatusProbeResult {
        var request = URLRequest(url: try makeURL(path: "api/v1/status"))
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        let (data, rttMs, collected) = try await executeTimedProbeRequest(request)
        let status = try decode(MumboPublicStatus.self, from: data)
        return MumboStatusProbeResult(
            status: status,
            rttMs: rttMs,
            isReusedConnection: collected.isReusedConnection,
            handshakeMs: collected.isReusedConnection ? nil : collected.handshakeMs
        )
    }

    private func executeTimedProbeRequest(
        _ request: URLRequest
    ) async throws -> (Data, Int, StatusProbeMetricsDelegate.Snapshot) {
        let metricsDelegate = StatusProbeMetricsDelegate()
        let clock = ContinuousClock()
        let start = clock.now
        let (data, response) = try await session.data(for: request, delegate: metricsDelegate)
        let elapsed = start.duration(to: clock.now)
        let rttMs = max(
            0,
            Int(
                elapsed.components.seconds * 1000
                    + elapsed.components.attoseconds / 1_000_000_000_000_000
            )
        )

        guard let http = response as? HTTPURLResponse else {
            throw MumboAPIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw makeHTTPError(statusCode: http.statusCode, data: data, bearerToken: nil)
        }

        return (data, rttMs, metricsDelegate.snapshot())
    }

    public func fetchServerInfo() async throws -> MumboServerInfo {
        try await send(method: "GET", path: "api/v1/server")
    }

    public func listChannels(bearerToken: String? = nil) async throws -> [MumboChannel] {
        let data = try await perform(
            method: "GET",
            path: "api/v1/channels",
            bearerToken: bearerToken
        )
        let response = try decode(ChannelsResponse.self, from: data)
        return response.channels
    }

    public func fetchPresence() async throws -> [PresenceParticipant] {
        let response: PresenceResponse = try await send(method: "GET", path: "api/v1/presence")
        return response.participants
    }

    /// Builds the `GET /api/v1/events` `URLRequest` using header-only Bearer authentication
    /// (never appending tokens to query parameters).
    public func makeEventStreamRequest(
        lastEventID: String? = nil,
        bearerToken: String? = nil
    ) throws -> URLRequest {
        let trimmedBase = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(trimmedBase)/api/v1/events") else {
            throw MumboAPIError.invalidURL("\(trimmedBase)/api/v1/events")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.timeoutInterval = .infinity
        if let lastEventID, !lastEventID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            request.setValue(lastEventID.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "Last-Event-ID")
        }
        if let bearerToken {
            let trimmed = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
            }
        }
        return request
    }

    /// Subscribes to the real-time Server-Sent Events stream at `GET /api/v1/events`.
    /// Yields `MumboServerEvent` frames for channel mutations, presence updates, read receipts, and `lag`.
    /// Passes optional `bearerToken` strictly via the `Authorization: Bearer` header (never query string).
    public func streamEvents(
        lastEventID: String? = nil,
        bearerToken: String? = nil
    ) -> AsyncThrowingStream<MumboServerEvent, Error> {
        let session = self.session
        let decoder = self.decoder
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let request = try self.makeEventStreamRequest(
                        lastEventID: lastEventID,
                        bearerToken: bearerToken
                    )

                    let (bytes, response) = try await session.bytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw MumboAPIError.invalidResponse
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        var errorData = Data()
                        for try await byte in bytes {
                            errorData.append(byte)
                        }
                        if let envelope = try? decoder.decode(MumboAPIErrorEnvelope.self, from: errorData) {
                            throw MumboAPIError.httpError(
                                statusCode: http.statusCode,
                                code: envelope.error.code,
                                message: envelope.error.message
                            )
                        }
                        let fallback = String(data: errorData, encoding: .utf8) ?? "Unexpected HTTP error"
                        throw MumboAPIError.httpError(
                            statusCode: http.statusCode,
                            code: "http_error",
                            message: fallback
                        )
                    }

                    var parser = MumboSSEEventParser(decoder: decoder)
                    var lineBuffer = Data()

                    for try await byte in bytes {
                        if Task.isCancelled { break }
                        if byte == 0x0A { // '\n'
                            let line = String(data: lineBuffer, encoding: .utf8) ?? ""
                            lineBuffer.removeAll(keepingCapacity: true)
                            if let event = parser.feedLine(line) {
                                continuation.yield(event)
                            }
                        } else if byte != 0x0D { // ignore '\r'
                            lineBuffer.append(byte)
                        }
                    }

                    if !lineBuffer.isEmpty, let line = String(data: lineBuffer, encoding: .utf8) {
                        if let event = parser.feedLine(line) {
                            continuation.yield(event)
                        }
                    }
                    if let trailing = parser.finishFrame() {
                        continuation.yield(trailing)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Channel management requires a login session access token (not a join token).
    public func createChannel(
        _ request: CreateChannelRequest,
        bearerToken: String? = nil
    ) async throws -> MumboChannel {
        let data = try await perform(
            method: "POST",
            path: "api/v1/channels",
            bodyData: try encoder.encode(request),
            bearerToken: bearerToken
        )
        return try decode(MumboChannel.self, from: data)
    }

    public func updateChannel(
        id: String,
        request: UpdateChannelRequest,
        bearerToken: String? = nil
    ) async throws -> MumboChannel {
        let encodedID = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let data = try await perform(
            method: "PATCH",
            path: "api/v1/channels/\(encodedID)",
            bodyData: try encoder.encode(request),
            bearerToken: bearerToken
        )
        return try decode(MumboChannel.self, from: data)
    }

    public func deleteChannel(id: String, bearerToken: String? = nil) async throws {
        let encodedID = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        _ = try await perform(
            method: "DELETE",
            path: "api/v1/channels/\(encodedID)",
            bearerToken: bearerToken
        )
    }

    // MARK: - Hybrid auth & session lifecycle

    public func createAuthSession(_ request: AuthSessionRequest) async throws -> AuthSessionResponse {
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "POST",
            path: "api/v1/auth/session",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData
        )
        return try decode(AuthSessionResponse.self, from: data)
    }

    public func refreshAuthSession(_ request: AuthRefreshRequest) async throws -> AuthSessionResponse {
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "POST",
            path: "api/v1/auth/refresh",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData
        )
        return try decode(AuthSessionResponse.self, from: data)
    }

    public func logoutAuthSession(
        accessToken: String? = nil,
        refreshToken: String? = nil
    ) async throws {
        var bodyData: Data?
        if let refreshToken {
            bodyData = try encoder.encode(AuthLogoutRequest(refreshToken: refreshToken))
        }
        _ = try await perform(
            method: "POST",
            path: "api/v1/auth/logout",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: accessToken
        )
    }

    public func fetchAuthMe(accessToken: String) async throws -> AuthMeResponse {
        let data = try await perform(
            method: "GET",
            path: "api/v1/auth/me",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: accessToken
        )
        return try decode(AuthMeResponse.self, from: data)
    }

    public func requestJoinToken(
        channelID: String,
        request: JoinTokenRequest,
        bearerToken: String? = nil
    ) async throws -> JoinTokenResponse {
        let result = try await requestJoinTokenWithTiming(
            channelID: channelID,
            request: request,
            bearerToken: bearerToken
        )
        return result.response
    }

    public func requestJoinTokenWithTiming(
        channelID: String,
        request: JoinTokenRequest,
        bearerToken: String? = nil
    ) async throws -> (response: JoinTokenResponse, serverTiming: MumboTokenServerTiming?, elapsedMs: Double) {
        let encodedID = channelID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? channelID
        let bodyData = try encoder.encode(request)
        let startNs = mumboMonotonicNowNs()
        let (data, http) = try await performWithResponse(
            method: "POST",
            path: "api/v1/channels/\(encodedID)/token",
            bodyData: bodyData,
            bearerToken: bearerToken
        )
        let nowNs = mumboMonotonicNowNs()
        let elapsedMs = nowNs >= startNs ? Double(nowNs - startNs) / 1_000_000.0 : 0.0
        let serverTiming = MumboTokenServerTiming.parse(
            headerValue: http.value(forHTTPHeaderField: "Server-Timing")
        )
        let response = try decode(JoinTokenResponse.self, from: data)
        return (response: response, serverTiming: serverTiming, elapsedMs: elapsedMs)
    }

    /// Requests a refreshed LiveKit join token via `POST /api/v1/channels/{id}/token/refresh`,
    /// falling back cleanly to `POST /api/v1/channels/{id}/token` when the server returns HTTP 404.
    public func refreshJoinToken(
        channelID: String,
        request: JoinTokenRequest,
        bearerToken: String? = nil
    ) async throws -> JoinTokenResponse {
        let encodedID = channelID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? channelID
        do {
            let bodyData = try encoder.encode(request)
            let data = try await perform(
                method: "POST",
                path: "api/v1/channels/\(encodedID)/token/refresh",
                bodyData: bodyData,
                bearerToken: bearerToken
            )
            return try decode(JoinTokenResponse.self, from: data)
        } catch let MumboAPIError.httpError(statusCode, _, _) where statusCode == 404 {
            return try await requestJoinToken(channelID: channelID, request: request, bearerToken: bearerToken)
        }
    }

    // MARK: - Server-Side Mixed Downlink Audio Preferences (ADR-0009)

    /// Fetches the caller's effective server-side audio-mix preferences via
    /// `GET /api/v1/channels/{id}/audio-mix/preferences`.
    /// Returns `nil` when the endpoint is missing (`404`/`501`) or mixer/feature disabled so callers
    /// degrade silently to direct mode without presenting a user-visible hard error.
    public func fetchAudioMixPreferences(
        channelID: String,
        bearerToken: String,
        identity: String? = nil
    ) async throws -> MumboAudioMixPreferences? {
        let trimmedChannel = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedChannel.isEmpty else {
            throw MumboAPIError.invalidURL("channelID must not be empty")
        }
        let trimmedToken = try Self.requireBearerToken(bearerToken)
        let encodedID = Self.encodePathSegment(trimmedChannel)
        let headers = Self.audioMixIdentityHeaders(identity)
        do {
            let data = try await perform(
                method: "GET",
                path: "api/v1/channels/\(encodedID)/audio-mix/preferences",
                cachePolicy: .reloadIgnoringLocalCacheData,
                bearerToken: trimmedToken,
                headers: headers
            )
            return try decode(MumboAudioMixPreferences.self, from: data)
        } catch let error as MumboAPIError where error.isAudioMixEndpointUnavailable {
            return nil
        }
    }

    /// Updates the caller's downlink audio mode and/or per-speaker mix preferences via
    /// `PUT /api/v1/channels/{id}/audio-mix/preferences`.
    /// Returns `nil` when the endpoint is missing (`404`/`501`) or feature-disabled so callers
    /// degrade silently to direct mode without presenting a user-visible hard error.
    public func putAudioMixPreferences(
        channelID: String,
        request: MumboAudioMixPreferencesUpdate,
        bearerToken: String,
        identity: String? = nil
    ) async throws -> MumboAudioMixPreferences? {
        let trimmedChannel = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedChannel.isEmpty else {
            throw MumboAPIError.invalidURL("channelID must not be empty")
        }
        let trimmedToken = try Self.requireBearerToken(bearerToken)
        let encodedID = Self.encodePathSegment(trimmedChannel)
        let bodyData = try encoder.encode(request)
        let headers = Self.audioMixIdentityHeaders(identity)
        do {
            let data = try await perform(
                method: "PUT",
                path: "api/v1/channels/\(encodedID)/audio-mix/preferences",
                bodyData: bodyData,
                cachePolicy: .reloadIgnoringLocalCacheData,
                bearerToken: trimmedToken,
                headers: headers
            )
            return try decode(MumboAudioMixPreferences.self, from: data)
        } catch let error as MumboAPIError where error.isAudioMixEndpointUnavailable {
            return nil
        }
    }

    /// Resets the caller's downlink audio mode and per-speaker preferences to defaults via
    /// `DELETE /api/v1/channels/{id}/audio-mix/preferences`.
    /// Returns `nil` when the endpoint is missing (`404`/`501`) or feature-disabled so callers
    /// degrade silently to direct mode without presenting a user-visible hard error.
    public func deleteAudioMixPreferences(
        channelID: String,
        bearerToken: String,
        identity: String? = nil
    ) async throws -> MumboAudioMixPreferences? {
        let trimmedChannel = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedChannel.isEmpty else {
            throw MumboAPIError.invalidURL("channelID must not be empty")
        }
        let trimmedToken = try Self.requireBearerToken(bearerToken)
        let encodedID = Self.encodePathSegment(trimmedChannel)
        let headers = Self.audioMixIdentityHeaders(identity)
        do {
            let data = try await perform(
                method: "DELETE",
                path: "api/v1/channels/\(encodedID)/audio-mix/preferences",
                cachePolicy: .reloadIgnoringLocalCacheData,
                bearerToken: trimmedToken,
                headers: headers
            )
            return try decode(MumboAudioMixPreferences.self, from: data)
        } catch let error as MumboAPIError where error.isAudioMixEndpointUnavailable {
            return nil
        }
    }

    private static func audioMixIdentityHeaders(_ identity: String?) -> [String: String] {
        guard let trimmed = identity?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return [:]
        }
        return ["X-Mumbo-Identity": trimmed]
    }

    /// Creates an ephemeral private server audio loopback session via `POST /api/v1/loopback/session`.
    /// Disables local caching so ephemeral `publisher_token` / `subscriber_token` JWTs are never persisted.
    public func createLoopbackSession(
        _ request: LoopbackSessionRequest
    ) async throws -> LoopbackSessionResponse {
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "POST",
            path: "api/v1/loopback/session",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData
        )
        return try decode(LoopbackSessionResponse.self, from: data)
    }

    /// Idempotently deletes an ephemeral private server audio loopback session via
    /// `DELETE /api/v1/loopback/session/{session_id}`.
    public func deleteLoopbackSession(sessionID: String) async throws {
        let trimmed = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MumboAPIError.invalidURL("loopback session_id must not be empty")
        }
        let encodedID = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trimmed
        _ = try await perform(
            method: "DELETE",
            path: "api/v1/loopback/session/\(encodedID)",
            cachePolicy: .reloadIgnoringLocalCacheData
        )
    }

    // MARK: - Channel LiveStage & WHIP Ingress API (#484 / #486)

    /// Fetches sanitized live stream status for a channel via `GET /api/v1/channels/{id}/live`.
    /// Never caches responses; server omits `stream_key` and `whip_url`.
    public func fetchChannelLiveStreams(
        channelID: String,
        bearerToken: String? = nil
    ) async throws -> ChannelLiveStateResponse {
        let trimmed = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MumboAPIError.invalidURL("channelID must not be empty")
        }
        let encodedID = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trimmed
        let data = try await perform(
            method: "GET",
            path: "api/v1/channels/\(encodedID)/live",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken
        )
        return try decode(ChannelLiveStateResponse.self, from: data)
    }

    /// Mints a scoped LiveKit join token for a split channel live-stream room via
    /// `POST /api/v1/channels/{id}/live/token` (`409 stream_not_split` when unsplit).
    /// Strictly bypasses URL caches so minted JWTs are never persisted on disk.
    public func requestLiveJoinToken(
        channelID: String,
        role: LiveStreamTokenRole = .viewer,
        bearerToken: String
    ) async throws -> LiveStreamTokenResponse {
        let trimmed = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MumboAPIError.invalidURL("channelID must not be empty")
        }
        let encodedID = Self.encodePathSegment(trimmed)
        let bodyData = try encoder.encode(LiveStreamTokenRequest(role: role))
        let data = try await perform(
            method: "POST",
            path: "api/v1/channels/\(encodedID)/live/token",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken
        )
        return try decode(LiveStreamTokenResponse.self, from: data)
    }

    /// Creates a self-service WHIP ingest endpoint for a channel via `POST /api/v1/channels/{id}/live/whip`.
    /// Returns a one-time `stream_key` strictly in memory with `reloadIgnoringLocalCacheData`.
    public func createWhipIngress(
        channelID: String,
        request: CreateWhipIngressRequest = CreateWhipIngressRequest(),
        bearerToken: String
    ) async throws -> CreateWhipIngressResponse {
        let trimmed = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MumboAPIError.invalidURL("channelID must not be empty")
        }
        let encodedID = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trimmed
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "POST",
            path: "api/v1/channels/\(encodedID)/live/whip",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken
        )
        return try decode(CreateWhipIngressResponse.self, from: data)
    }

    /// Deletes a channel-scoped WHIP ingest endpoint via `DELETE /api/v1/channels/{id}/live/whip/{ingressID}`.
    public func deleteWhipIngress(
        channelID: String,
        ingressID: String,
        bearerToken: String
    ) async throws -> DeleteWhipIngressResponse {
        let trimmedChannel = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIngress = ingressID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedChannel.isEmpty, !trimmedIngress.isEmpty else {
            throw MumboAPIError.invalidURL("channelID and ingressID must not be empty")
        }
        let encodedChannel = trimmedChannel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trimmedChannel
        let encodedIngress = trimmedIngress.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trimmedIngress
        let data = try await perform(
            method: "DELETE",
            path: "api/v1/channels/\(encodedChannel)/live/whip/\(encodedIngress)",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken
        )
        return try decode(DeleteWhipIngressResponse.self, from: data)
    }

    // MARK: - Control-plane messaging & read cursors

    public func listChannelMessages(
        channelID: String,
        before: String? = nil,
        limit: Int = 50,
        bearerToken: String? = nil
    ) async throws -> MessageListResponse {
        let encodedID = channelID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? channelID
        let path = Self.appendPaginationQuery(path: "api/v1/channels/\(encodedID)/messages", before: before, limit: limit)
        let data = try await perform(method: "GET", path: path, bearerToken: bearerToken)
        return try decode(MessageListResponse.self, from: data)
    }

    public func sendChannelMessage(
        channelID: String,
        request: CreateMessageRequest,
        bearerToken: String
    ) async throws -> MessageMutationResponse {
        let encodedID = channelID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? channelID
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "POST",
            path: "api/v1/channels/\(encodedID)/messages",
            bodyData: bodyData,
            bearerToken: bearerToken
        )
        return try decode(MessageMutationResponse.self, from: data)
    }

    public func broadcastTreeMessage(
        channelID: String,
        request: CreateMessageRequest,
        bearerToken: String
    ) async throws -> TreeBroadcastResponse {
        let encodedID = channelID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? channelID
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "POST",
            path: "api/v1/channels/\(encodedID)/messages/tree",
            bodyData: bodyData,
            bearerToken: bearerToken
        )
        return try decode(TreeBroadcastResponse.self, from: data)
    }

    public func listDirectConversations(
        limit: Int = 50,
        bearerToken: String
    ) async throws -> DirectConversationListResponse {
        let clampedLimit = min(max(limit, 1), 100)
        let data = try await perform(
            method: "GET",
            path: "api/v1/direct-messages?limit=\(clampedLimit)",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            headers: ["Cache-Control": "no-store"]
        )
        return try decode(DirectConversationListResponse.self, from: data)
    }

    public func listDirectMessages(
        peerIdentity: String,
        before: String? = nil,
        limit: Int = 50,
        bearerToken: String
    ) async throws -> DirectMessageListResponse {
        let encodedPeer = peerIdentity.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? peerIdentity
        let path = Self.appendPaginationQuery(path: "api/v1/direct-messages/\(encodedPeer)", before: before, limit: limit)
        let data = try await perform(
            method: "GET",
            path: path,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            headers: ["Cache-Control": "no-store"]
        )
        return try decode(DirectMessageListResponse.self, from: data)
    }

    public func sendDirectMessage(
        peerIdentity: String,
        request: CreateMessageRequest,
        bearerToken: String
    ) async throws -> MessageMutationResponse {
        let encodedPeer = peerIdentity.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? peerIdentity
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "POST",
            path: "api/v1/direct-messages/\(encodedPeer)",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            headers: ["Cache-Control": "no-store"]
        )
        return try decode(MessageMutationResponse.self, from: data)
    }

    // MARK: - Message edit, delete & emoji reactions (#693 / #694 / #695)

    public func editChannelMessage(
        channelID: String,
        messageID: String,
        request: UpdateMessageRequest,
        bearerToken: String
    ) async throws -> MessageMutationResponse {
        let encodedChannel = Self.encodePathSegment(channelID)
        let encodedMessage = Self.encodePathSegment(messageID)
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "PATCH",
            path: "api/v1/channels/\(encodedChannel)/messages/\(encodedMessage)",
            bodyData: bodyData,
            bearerToken: bearerToken
        )
        return try decode(MessageMutationResponse.self, from: data)
    }

    public func deleteChannelMessage(
        channelID: String,
        messageID: String,
        bearerToken: String
    ) async throws -> MessageDeleteResponse {
        let encodedChannel = Self.encodePathSegment(channelID)
        let encodedMessage = Self.encodePathSegment(messageID)
        let data = try await perform(
            method: "DELETE",
            path: "api/v1/channels/\(encodedChannel)/messages/\(encodedMessage)",
            bearerToken: bearerToken
        )
        return try decode(MessageDeleteResponse.self, from: data)
    }

    public func editDirectMessage(
        peerIdentity: String,
        messageID: String,
        request: UpdateMessageRequest,
        bearerToken: String
    ) async throws -> MessageMutationResponse {
        let encodedPeer = Self.encodePathSegment(peerIdentity)
        let encodedMessage = Self.encodePathSegment(messageID)
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "PATCH",
            path: "api/v1/direct-messages/\(encodedPeer)/messages/\(encodedMessage)",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            headers: ["Cache-Control": "no-store"]
        )
        return try decode(MessageMutationResponse.self, from: data)
    }

    public func deleteDirectMessage(
        peerIdentity: String,
        messageID: String,
        bearerToken: String
    ) async throws -> MessageDeleteResponse {
        let encodedPeer = Self.encodePathSegment(peerIdentity)
        let encodedMessage = Self.encodePathSegment(messageID)
        let data = try await perform(
            method: "DELETE",
            path: "api/v1/direct-messages/\(encodedPeer)/messages/\(encodedMessage)",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            headers: ["Cache-Control": "no-store"]
        )
        return try decode(MessageDeleteResponse.self, from: data)
    }

    public func addChannelReaction(
        channelID: String,
        messageID: String,
        emoji: String,
        bearerToken: String
    ) async throws -> MessageReactionResponse {
        let encodedChannel = Self.encodePathSegment(channelID)
        let encodedMessage = Self.encodePathSegment(messageID)
        let encodedEmoji = Self.encodePathSegment(emoji)
        let data = try await perform(
            method: "PUT",
            path: "api/v1/channels/\(encodedChannel)/messages/\(encodedMessage)/reactions/\(encodedEmoji)",
            bearerToken: bearerToken
        )
        return try decode(MessageReactionResponse.self, from: data)
    }

    public func removeChannelReaction(
        channelID: String,
        messageID: String,
        emoji: String,
        bearerToken: String
    ) async throws -> MessageReactionResponse {
        let encodedChannel = Self.encodePathSegment(channelID)
        let encodedMessage = Self.encodePathSegment(messageID)
        let encodedEmoji = Self.encodePathSegment(emoji)
        let data = try await perform(
            method: "DELETE",
            path: "api/v1/channels/\(encodedChannel)/messages/\(encodedMessage)/reactions/\(encodedEmoji)",
            bearerToken: bearerToken
        )
        return try decode(MessageReactionResponse.self, from: data)
    }

    public func addDirectReaction(
        peerIdentity: String,
        messageID: String,
        emoji: String,
        bearerToken: String
    ) async throws -> MessageReactionResponse {
        let encodedPeer = Self.encodePathSegment(peerIdentity)
        let encodedMessage = Self.encodePathSegment(messageID)
        let encodedEmoji = Self.encodePathSegment(emoji)
        let data = try await perform(
            method: "PUT",
            path: "api/v1/direct-messages/\(encodedPeer)/messages/\(encodedMessage)/reactions/\(encodedEmoji)",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            headers: ["Cache-Control": "no-store"]
        )
        return try decode(MessageReactionResponse.self, from: data)
    }

    public func removeDirectReaction(
        peerIdentity: String,
        messageID: String,
        emoji: String,
        bearerToken: String
    ) async throws -> MessageReactionResponse {
        let encodedPeer = Self.encodePathSegment(peerIdentity)
        let encodedMessage = Self.encodePathSegment(messageID)
        let encodedEmoji = Self.encodePathSegment(emoji)
        let data = try await perform(
            method: "DELETE",
            path: "api/v1/direct-messages/\(encodedPeer)/messages/\(encodedMessage)/reactions/\(encodedEmoji)",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            headers: ["Cache-Control": "no-store"]
        )
        return try decode(MessageReactionResponse.self, from: data)
    }

    public func getReadCursor(
        channelID: String,
        bearerToken: String
    ) async throws -> MumboReadCursor {
        let encodedID = channelID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? channelID
        let data = try await perform(
            method: "GET",
            path: "api/v1/channels/\(encodedID)/read-cursor",
            bearerToken: bearerToken
        )
        return try decode(MumboReadCursor.self, from: data)
    }

    public func setReadCursor(
        channelID: String,
        request: SetReadCursorRequest,
        bearerToken: String
    ) async throws -> MumboReadCursor {
        let encodedID = channelID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? channelID
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "PUT",
            path: "api/v1/channels/\(encodedID)/read-cursor",
            bodyData: bodyData,
            bearerToken: bearerToken
        )
        return try decode(MumboReadCursor.self, from: data)
    }

    public func listChannelReadCursors(
        channelID: String,
        bearerToken: String
    ) async throws -> MumboChannelReadCursorsResponse {
        let encodedID = channelID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? channelID
        let data = try await perform(
            method: "GET",
            path: "api/v1/channels/\(encodedID)/read-cursors",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken
        )
        return try decode(MumboChannelReadCursorsResponse.self, from: data)
    }

    public func getDirectReadCursor(
        peerIdentity: String,
        bearerToken: String
    ) async throws -> MumboDirectReadCursorResponse {
        let encodedPeer = peerIdentity.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? peerIdentity
        let data = try await perform(
            method: "GET",
            path: "api/v1/direct-messages/\(encodedPeer)/read-cursor",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            headers: ["Cache-Control": "no-store"]
        )
        return try decode(MumboDirectReadCursorResponse.self, from: data)
    }

    public func setDirectReadCursor(
        peerIdentity: String,
        request: SetReadCursorRequest,
        bearerToken: String
    ) async throws -> MumboDirectReadCursorResponse {
        let encodedPeer = peerIdentity.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? peerIdentity
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "PUT",
            path: "api/v1/direct-messages/\(encodedPeer)/read-cursor",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            headers: ["Cache-Control": "no-store"]
        )
        return try decode(MumboDirectReadCursorResponse.self, from: data)
    }

    @discardableResult
    public func sendChannelTyping(
        channelID: String,
        isTyping: Bool,
        bearerToken: String
    ) async throws -> TypingStatusResponse {
        let encodedID = channelID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? channelID
        let bodyData = try encoder.encode(SetTypingRequest(isTyping: isTyping))
        let data = try await perform(
            method: "POST",
            path: "api/v1/channels/\(encodedID)/typing",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken
        )
        return try decode(TypingStatusResponse.self, from: data)
    }

    @discardableResult
    public func sendDirectTyping(
        peerIdentity: String,
        isTyping: Bool,
        bearerToken: String
    ) async throws -> TypingStatusResponse {
        let encodedPeer = peerIdentity.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? peerIdentity
        let bodyData = try encoder.encode(SetTypingRequest(isTyping: isTyping))
        let data = try await perform(
            method: "POST",
            path: "api/v1/direct-messages/\(encodedPeer)/typing",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            headers: ["Cache-Control": "no-store"]
        )
        return try decode(TypingStatusResponse.self, from: data)
    }

    // MARK: - Admin Auth, Moderation, Bans, Registered Users & Channel Role/ACL

    public static func strongETag(forVersion version: Int64) -> String {
        "\"\(version)\""
    }

    public func adminLogin(token: String) async throws -> AdminSessionResponse {
        let bodyData = try encoder.encode(AdminLoginRequest(token: token))
        let data = try await perform(
            method: "POST",
            path: "api/v1/admin/auth/login",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData
        )
        return try decode(AdminSessionResponse.self, from: data)
    }

    public func adminLogout(
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws {
        _ = try await perform(
            method: "POST",
            path: "api/v1/admin/auth/logout",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            csrfToken: csrfToken
        )
    }

    public func adminSessionMe(
        bearerToken: String? = nil
    ) async throws -> AdminSessionResponse {
        let data = try await perform(
            method: "GET",
            path: "api/v1/admin/auth/me",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken
        )
        return try decode(AdminSessionResponse.self, from: data)
    }

    public func adminKickParticipant(
        roomName: String,
        identity: String,
        reason: String? = nil,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws -> AdminModerationResponse {
        let encodedRoom = Self.encodePathSegment(roomName)
        let encodedIdentity = Self.encodePathSegment(identity)
        let bodyData = try encoder.encode(AdminKickRequest(reason: reason))
        let data = try await perform(
            method: "POST",
            path: "api/v1/admin/rooms/\(encodedRoom)/participants/\(encodedIdentity)/kick",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            csrfToken: csrfToken
        )
        return try decode(AdminModerationResponse.self, from: data)
    }

    public func adminMuteParticipant(
        roomName: String,
        identity: String,
        muted: Bool,
        reason: String? = nil,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws -> AdminModerationResponse {
        let encodedRoom = Self.encodePathSegment(roomName)
        let encodedIdentity = Self.encodePathSegment(identity)
        let bodyData = try encoder.encode(AdminMuteRequest(muted: muted, reason: reason))
        let data = try await perform(
            method: "POST",
            path: "api/v1/admin/rooms/\(encodedRoom)/participants/\(encodedIdentity)/mute",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            csrfToken: csrfToken
        )
        return try decode(AdminModerationResponse.self, from: data)
    }

    public func adminDeafenParticipant(
        roomName: String,
        identity: String,
        deafened: Bool,
        reason: String? = nil,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws -> AdminModerationResponse {
        let encodedRoom = Self.encodePathSegment(roomName)
        let encodedIdentity = Self.encodePathSegment(identity)
        let bodyData = try encoder.encode(AdminDeafenRequest(deafened: deafened, reason: reason))
        let data = try await perform(
            method: "POST",
            path: "api/v1/admin/rooms/\(encodedRoom)/participants/\(encodedIdentity)/deafen",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            csrfToken: csrfToken
        )
        return try decode(AdminModerationResponse.self, from: data)
    }

    public func adminMoveParticipant(
        roomName: String,
        identity: String,
        targetChannelID: String,
        reason: String? = nil,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws -> AdminModerationResponse {
        let encodedRoom = Self.encodePathSegment(roomName)
        let encodedIdentity = Self.encodePathSegment(identity)
        let bodyData = try encoder.encode(
            AdminMoveRequest(targetChannelID: targetChannelID, reason: reason)
        )
        let data = try await perform(
            method: "POST",
            path: "api/v1/admin/rooms/\(encodedRoom)/participants/\(encodedIdentity)/move",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            csrfToken: csrfToken
        )
        return try decode(AdminModerationResponse.self, from: data)
    }

    /// Moves a live participant between channels using the ACL-authorized endpoint
    /// `POST /api/v1/channels/{id}/participants/{identity}/move`.
    ///
    /// Authenticates strictly via `Authorization: Bearer <active LiveKit join JWT>`.
    /// Never sends caller identity via headers, query parameters, or request body.
    public func moveChannelParticipant(
        sourceChannelID: String,
        identity: String,
        targetChannelID: String,
        reason: String? = nil,
        password: String? = nil,
        bearerToken: String
    ) async throws -> AdminModerationResponse {
        let encodedChannelID = Self.encodePathSegment(sourceChannelID)
        let encodedIdentity = Self.encodePathSegment(identity)
        let bodyData = try encoder.encode(
            MoveChannelParticipantRequest(
                targetChannelID: targetChannelID,
                reason: reason,
                password: password
            )
        )
        let data = try await perform(
            method: "POST",
            path: "api/v1/channels/\(encodedChannelID)/participants/\(encodedIdentity)/move",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken
        )
        return try decode(AdminModerationResponse.self, from: data)
    }

    public func adminResetUserBio(
        userID: String,
        reason: String? = nil,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws -> AdminResetUserBioResponse {
        let encodedID = Self.encodePathSegment(userID)
        let bodyData = try encoder.encode(AdminResetUserBioRequest(reason: reason))
        let data = try await perform(
            method: "DELETE",
            path: "api/v1/admin/users/\(encodedID)/bio",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            csrfToken: csrfToken
        )
        return try decode(AdminResetUserBioResponse.self, from: data)
    }

    public func adminListBans(
        includeExpired: Bool = false,
        bearerToken: String? = nil
    ) async throws -> [AdminBan] {
        let path = includeExpired ? "api/v1/admin/bans?include_expired=true" : "api/v1/admin/bans"
        let data = try await perform(
            method: "GET",
            path: path,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken
        )
        let response = try decode(AdminBanListResponse.self, from: data)
        return response.bans
    }

    public func adminCreateBan(
        _ request: AdminCreateBanRequest,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws -> AdminBan {
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "POST",
            path: "api/v1/admin/bans",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            csrfToken: csrfToken
        )
        return try decode(AdminBan.self, from: data)
    }

    public func adminUpdateBan(
        id: String,
        request: AdminUpdateBanRequest,
        ifMatchVersion: Int64? = nil,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws -> AdminBan {
        let encodedID = Self.encodePathSegment(id)
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "PATCH",
            path: "api/v1/admin/bans/\(encodedID)",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            ifMatch: ifMatchVersion.map(Self.strongETag(forVersion:)),
            csrfToken: csrfToken
        )
        return try decode(AdminBan.self, from: data)
    }

    public func adminDeleteBan(
        id: String,
        ifMatchVersion: Int64? = nil,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws {
        let encodedID = Self.encodePathSegment(id)
        _ = try await perform(
            method: "DELETE",
            path: "api/v1/admin/bans/\(encodedID)",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            ifMatch: ifMatchVersion.map(Self.strongETag(forVersion:)),
            csrfToken: csrfToken
        )
    }

    // MARK: - Admin Media Nodes API (dist-1 / #771)

    /// Lists registered distributed media nodes (redacted; never exposes `api_secret` or raw `api_key`).
    public func adminListMediaNodes(
        bearerToken: String? = nil
    ) async throws -> [AdminMediaNode] {
        let data = try await perform(
            method: "GET",
            path: "api/v1/admin/nodes",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken
        )
        let response = try decode(MediaNodeListResponse.self, from: data)
        return response.items
    }

    /// Fetches a single redacted distributed media node via `GET /api/v1/admin/nodes/{id}`.
    public func adminGetMediaNode(
        id: String,
        bearerToken: String? = nil
    ) async throws -> AdminMediaNode {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MumboAPIError.invalidURL("node id must not be empty")
        }
        let encodedID = Self.encodePathSegment(trimmed)
        let data = try await perform(
            method: "GET",
            path: "api/v1/admin/nodes/\(encodedID)",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken
        )
        return try decode(AdminMediaNode.self, from: data)
    }

    /// Registers a new distributed media node via `POST /api/v1/admin/nodes`.
    /// `api_secret` is strictly write-only and never logged or cached.
    public func adminCreateMediaNode(
        request: CreateMediaNodeRequest,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws -> AdminMediaNode {
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "POST",
            path: "api/v1/admin/nodes",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            csrfToken: csrfToken
        )
        return try decode(AdminMediaNode.self, from: data)
    }

    /// Partially updates a media node via `PATCH /api/v1/admin/nodes/{id}`.
    public func adminUpdateMediaNode(
        id: String,
        request: UpdateMediaNodeRequest,
        force: Bool = false,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws -> AdminMediaNode {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MumboAPIError.invalidURL("node id must not be empty")
        }
        let encodedID = Self.encodePathSegment(trimmed)
        let query = force ? "?force=true" : ""
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "PATCH",
            path: "api/v1/admin/nodes/\(encodedID)\(query)",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            csrfToken: csrfToken
        )
        return try decode(AdminMediaNode.self, from: data)
    }

    /// Deletes a non-default media node via `DELETE /api/v1/admin/nodes/{id}`.
    public func adminDeleteMediaNode(
        id: String,
        reassignTo: String? = nil,
        force: Bool = false,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws -> DeleteMediaNodeResponse {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MumboAPIError.invalidURL("node id must not be empty")
        }
        let encodedID = Self.encodePathSegment(trimmed)
        var params: [String] = []
        if let reassign = reassignTo?.trimmingCharacters(in: .whitespacesAndNewlines), !reassign.isEmpty {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            let encoded = reassign.addingPercentEncoding(withAllowedCharacters: allowed) ?? reassign
            params.append("reassign_to=\(encoded)")
        }
        if force {
            params.append("force=true")
        }
        let query = params.isEmpty ? "" : "?\(params.joined(separator: "&"))"
        let data = try await perform(
            method: "DELETE",
            path: "api/v1/admin/nodes/\(encodedID)\(query)",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            csrfToken: csrfToken
        )
        return try decode(DeleteMediaNodeResponse.self, from: data)
    }

    /// Probes a distributed media node via `POST /api/v1/admin/nodes/{id}/probe`.
    public func adminProbeMediaNode(
        id: String,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws -> MediaNodeProbeResponse {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MumboAPIError.invalidURL("node id must not be empty")
        }
        let encodedID = Self.encodePathSegment(trimmed)
        let data = try await perform(
            method: "POST",
            path: "api/v1/admin/nodes/\(encodedID)/probe",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            csrfToken: csrfToken
        )
        return try decode(MediaNodeProbeResponse.self, from: data)
    }

    public func adminListRoles(
        bearerToken: String? = nil
    ) async throws -> [RBACRole] {
        let data = try await perform(
            method: "GET",
            path: "api/v1/admin/roles",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken
        )
        let response = try decode(RBACRoleListResponse.self, from: data)
        return response.roles
    }

    public func adminGetChannelRoleOverrides(
        channelID: String,
        bearerToken: String? = nil
    ) async throws -> ChannelRoleOverridesResponse {
        let encodedID = Self.encodePathSegment(channelID)
        let data = try await perform(
            method: "GET",
            path: "api/v1/admin/channels/\(encodedID)/role-overrides",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken
        )
        return try decode(ChannelRoleOverridesResponse.self, from: data)
    }

    public func adminPutChannelRoleOverrides(
        channelID: String,
        request: PutChannelRoleOverridesRequest,
        ifMatchVersion: Int64? = nil,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws -> PutChannelRoleOverridesResponse {
        let encodedID = Self.encodePathSegment(channelID)
        let bodyData = try encoder.encode(request)
        let ifMatch: String? = ifMatchVersion.flatMap { $0 > 0 ? Self.strongETag(forVersion: $0) : nil }
        let data = try await perform(
            method: "PUT",
            path: "api/v1/admin/channels/\(encodedID)/role-overrides",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            ifMatch: ifMatch,
            csrfToken: csrfToken
        )
        return try decode(PutChannelRoleOverridesResponse.self, from: data)
    }

    public func adminListUsers(
        query: String? = nil,
        role: String? = nil,
        status: RegisteredUserStatus? = nil,
        limit: Int = 100,
        offset: Int = 0,
        bearerToken: String? = nil
    ) async throws -> RegisteredUserListResponse {
        var items: [String] = [
            "limit=\(max(1, min(200, limit)))",
            "offset=\(max(0, offset))"
        ]
        if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
            items.append("q=\(encoded)")
        }
        if let role, !role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = role.trimmingCharacters(in: .whitespacesAndNewlines)
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
            items.append("role=\(encoded)")
        }
        if let status {
            items.append("status=\(status.rawValue)")
        }
        let path = "api/v1/admin/users?\(items.joined(separator: "&"))"
        let data = try await perform(
            method: "GET",
            path: path,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken
        )
        return try decode(RegisteredUserListResponse.self, from: data)
    }

    public func adminCreateUser(
        _ request: CreateRegisteredUserRequest,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws -> RegisteredUser {
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "POST",
            path: "api/v1/admin/users",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            csrfToken: csrfToken
        )
        return try decode(RegisteredUser.self, from: data)
    }

    public func adminUpdateUser(
        userID: String,
        request: UpdateRegisteredUserRequest,
        ifMatchVersion: Int64? = nil,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws -> RegisteredUserMutationResponse {
        let encodedID = Self.encodePathSegment(userID)
        let bodyData = try encoder.encode(request)
        let data = try await perform(
            method: "PATCH",
            path: "api/v1/admin/users/\(encodedID)",
            bodyData: bodyData,
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            ifMatch: ifMatchVersion.map(Self.strongETag(forVersion:)),
            csrfToken: csrfToken
        )
        return try decode(RegisteredUserMutationResponse.self, from: data)
    }

    public func adminDeleteUser(
        userID: String,
        ifMatchVersion: Int64? = nil,
        bearerToken: String? = nil,
        csrfToken: String? = nil
    ) async throws -> DeleteRegisteredUserResponse {
        let encodedID = Self.encodePathSegment(userID)
        let data = try await perform(
            method: "DELETE",
            path: "api/v1/admin/users/\(encodedID)",
            cachePolicy: .reloadIgnoringLocalCacheData,
            bearerToken: bearerToken,
            ifMatch: ifMatchVersion.map(Self.strongETag(forVersion:)),
            csrfToken: csrfToken
        )
        return try decode(DeleteRegisteredUserResponse.self, from: data)
    }

    // MARK: - Authenticated image attachments (#315)

    /// Uploads an image attachment via `POST /api/v1/attachments` using `multipart/form-data`.
    /// Never logs or includes the bearer token in error messages.
    public func uploadAttachment(
        data: Data,
        mimeType: String,
        filename: String,
        channelID: String? = nil,
        recipientIdentity: String? = nil,
        bearerToken: String
    ) async throws -> MumboAttachment {
        let trimmedToken = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            throw MumboAPIError.httpError(
                statusCode: 401,
                code: "unauthorized",
                message: "valid bearer join token is required"
            )
        }
        let boundary = "mumbo-\(UUID().uuidString.lowercased())"
        var body = Data()

        func appendField(name: String, value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }

        if let channelID = channelID?.trimmingCharacters(in: .whitespacesAndNewlines), !channelID.isEmpty {
            appendField(name: "channel_id", value: channelID)
        }
        if let recipientIdentity = recipientIdentity?.trimmingCharacters(in: .whitespacesAndNewlines), !recipientIdentity.isEmpty {
            appendField(name: "recipient_identity", value: recipientIdentity)
        }

        let safeFilename = filename
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        let safeMIMEType = mimeType
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(safeFilename)\"\r\n".utf8))
        body.append(Data("Content-Type: \(safeMIMEType)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: try makeURL(path: "api/v1/attachments"))
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let authHeader = trimmedToken.lowercased().hasPrefix("bearer ") ? trimmedToken : "Bearer \(trimmedToken)"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.httpBody = body

        let (respData, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MumboAPIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw makeHTTPError(statusCode: http.statusCode, data: respData, bearerToken: trimmedToken)
        }
        return try decode(MumboAttachment.self, from: respData)
    }

    /// Attaches a Live Photo companion video (`video/mp4`, `video/quicktime`, or opaque
    /// `application/octet-stream` for E2EE channels) via `PUT /api/v1/attachments/{id}/live-video`.
    /// Never exposes bearer tokens in URLs, logs, or thrown errors.
    public func uploadLivePhotoVideo(
        attachmentID: String,
        data: Data,
        mimeType: String,
        encrypted: Bool? = nil,
        bearerToken: String
    ) async throws -> MumboAttachment {
        let trimmedID = attachmentID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw MumboAPIError.invalidURL("attachment id must not be empty")
        }
        let trimmedToken = try Self.requireBearerToken(bearerToken)
        let encodedID = Self.encodePathSegment(trimmedID)
        let safeMIMEType = mimeType
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safeMIMEType.isEmpty else {
            throw MumboAPIError.httpError(
                statusCode: 415,
                code: "unsupported_media_type",
                message: "live video MIME type is required"
            )
        }
        let query = encrypted.map { "?encrypted=\($0 ? "true" : "false")" } ?? ""
        var request = URLRequest(url: try makeURL(path: "api/v1/attachments/\(encodedID)/live-video\(query)"))
        request.httpMethod = "PUT"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(safeMIMEType, forHTTPHeaderField: "Content-Type")
        request.setValue(Self.bearerHeaderValue(trimmedToken), forHTTPHeaderField: "Authorization")
        request.httpBody = data

        let (respData, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MumboAPIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw makeHTTPError(statusCode: http.statusCode, data: respData, bearerToken: trimmedToken)
        }
        return try decode(MumboAttachment.self, from: respData)
    }

    /// Downloads an authenticated attachment blob (`original`, `thumb`, or `live_video`) via
    /// `GET /api/v1/attachments/{id}` with optional `If-None-Match` ETag revalidation and
    /// optional HTTP `Range` header (for `variant=live_video`).
    /// Never exposes bearer tokens in URLs or thrown errors.
    public func downloadAttachment(
        id: String,
        variant: MumboAttachmentVariant = .thumb,
        bearerToken: String,
        ifNoneMatch: String? = nil,
        range: String? = nil
    ) async throws -> MumboAttachmentDownloadResult {
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw MumboAPIError.invalidURL("attachment id must not be empty")
        }
        let trimmedToken = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            throw MumboAPIError.httpError(
                statusCode: 401,
                code: "unauthorized",
                message: "valid bearer join token is required"
            )
        }
        var pathSegmentAllowed = CharacterSet.urlPathAllowed
        pathSegmentAllowed.remove(charactersIn: "/")
        let encodedID = trimmedID.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) ?? trimmedID
        let path: String
        switch variant {
        case .thumb:
            path = "api/v1/attachments/\(encodedID)?variant=thumb"
        case .liveVideo:
            path = "api/v1/attachments/\(encodedID)?variant=live_video"
        case .original:
            path = "api/v1/attachments/\(encodedID)"
        }
        var request = URLRequest(url: try makeURL(path: path))
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let authHeader = trimmedToken.lowercased().hasPrefix("bearer ") ? trimmedToken : "Bearer \(trimmedToken)"
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        if let ifNoneMatch = ifNoneMatch?.trimmingCharacters(in: .whitespacesAndNewlines), !ifNoneMatch.isEmpty {
            request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
        }
        if let range {
            guard !range.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) else {
                throw MumboAPIError.httpError(
                    statusCode: 400,
                    code: "invalid_header",
                    message: "Range header contains disallowed control characters"
                )
            }
            let trimmedRange = range.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedRange.isEmpty {
                request.setValue(trimmedRange, forHTTPHeaderField: "Range")
            }
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MumboAPIError.invalidResponse
        }
        if http.statusCode == 304 {
            return .notModified
        }
        guard (200..<300).contains(http.statusCode) else {
            throw makeHTTPError(statusCode: http.statusCode, data: data, bearerToken: trimmedToken)
        }
        let mimeType = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        let eTag = http.value(forHTTPHeaderField: "ETag")
        return .data(data, mimeType: mimeType, eTag: eTag)
    }

    // MARK: - User profiles, avatars & moderator bio reset (#327 / #350)

    /// Fetches a user's profile via `GET /api/v1/users/{id}/profile`.
    public func fetchUserProfile(
        userID: String,
        bearerToken: String
    ) async throws -> MumboUserProfile {
        let encodedID = try Self.encodedUserIDPathSegment(userID)
        let trimmedToken = try Self.requireBearerToken(bearerToken)
        var request = URLRequest(url: try makeURL(path: "api/v1/users/\(encodedID)/profile"))
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.bearerHeaderValue(trimmedToken), forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MumboAPIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw makeHTTPError(statusCode: http.statusCode, data: data, bearerToken: trimmedToken)
        }
        return try decode(MumboUserProfile.self, from: data)
    }

    /// Updates the authenticated user's own profile via `PATCH /api/v1/users/{id}/profile`.
    public func updateUserProfile(
        userID: String,
        request payload: MumboUpdateUserProfileRequest,
        bearerToken: String
    ) async throws -> MumboUserProfile {
        let encodedID = try Self.encodedUserIDPathSegment(userID)
        let trimmedToken = try Self.requireBearerToken(bearerToken)
        guard payload.displayName != nil || payload.bio != nil else {
            throw MumboProfileValidationError.emptyUpdate
        }
        var request = URLRequest(url: try makeURL(path: "api/v1/users/\(encodedID)/profile"))
        request.httpMethod = "PATCH"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.bearerHeaderValue(trimmedToken), forHTTPHeaderField: "Authorization")
        request.httpBody = try encoder.encode(payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MumboAPIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw makeHTTPError(statusCode: http.statusCode, data: data, bearerToken: trimmedToken)
        }
        return try decode(MumboUserProfile.self, from: data)
    }

    /// Uploads raw validated avatar bytes via `PUT /api/v1/users/{id}/avatar`.
    public func uploadUserAvatar(
        userID: String,
        data: Data,
        contentType: String,
        bearerToken: String
    ) async throws -> MumboAvatarUploadResponse {
        let encodedID = try Self.encodedUserIDPathSegment(userID)
        let trimmedToken = try Self.requireBearerToken(bearerToken)
        let safeContentType = try MumboProfileValidation.validateAvatarUpload(data: data, contentType: contentType)

        var request = URLRequest(url: try makeURL(path: "api/v1/users/\(encodedID)/avatar"))
        request.httpMethod = "PUT"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(safeContentType, forHTTPHeaderField: "Content-Type")
        request.setValue(Self.bearerHeaderValue(trimmedToken), forHTTPHeaderField: "Authorization")
        request.httpBody = data

        let (respData, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MumboAPIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw makeHTTPError(statusCode: http.statusCode, data: respData, bearerToken: trimmedToken)
        }
        return try decode(MumboAvatarUploadResponse.self, from: respData)
    }

    /// Downloads a user's avatar via `GET /api/v1/users/{id}/avatar` with optional `If-None-Match`
    /// ETag revalidation (`304 Not Modified` returns `.notModified`).
    public func downloadUserAvatar(
        userID: String,
        bearerToken: String,
        ifNoneMatch: String? = nil
    ) async throws -> MumboAvatarDownloadResult {
        let encodedID = try Self.encodedUserIDPathSegment(userID)
        let trimmedToken = try Self.requireBearerToken(bearerToken)

        var request = URLRequest(url: try makeURL(path: "api/v1/users/\(encodedID)/avatar"))
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(Self.bearerHeaderValue(trimmedToken), forHTTPHeaderField: "Authorization")
        if let ifNoneMatch {
            guard !ifNoneMatch.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) else {
                throw MumboAPIError.httpError(
                    statusCode: 400,
                    code: "invalid_header",
                    message: "If-None-Match header contains disallowed control characters"
                )
            }
            let trimmedETag = ifNoneMatch.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedETag.isEmpty {
                request.setValue(trimmedETag, forHTTPHeaderField: "If-None-Match")
            }
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MumboAPIError.invalidResponse
        }
        if http.statusCode == 304 {
            return .notModified
        }
        guard (200..<300).contains(http.statusCode) else {
            throw makeHTTPError(statusCode: http.statusCode, data: data, bearerToken: trimmedToken)
        }
        let mimeType = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        let eTag = http.value(forHTTPHeaderField: "ETag")
        return .data(data, mimeType: mimeType, eTag: eTag)
    }

    /// Deletes the authenticated user's own avatar via `DELETE /api/v1/users/{id}/avatar`.
    public func deleteUserAvatar(
        userID: String,
        bearerToken: String
    ) async throws {
        let encodedID = try Self.encodedUserIDPathSegment(userID)
        let trimmedToken = try Self.requireBearerToken(bearerToken)

        var request = URLRequest(url: try makeURL(path: "api/v1/users/\(encodedID)/avatar"))
        request.httpMethod = "DELETE"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(Self.bearerHeaderValue(trimmedToken), forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MumboAPIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw makeHTTPError(statusCode: http.statusCode, data: data, bearerToken: trimmedToken)
        }
    }

    /// Moderator/admin reset of a target user's bio via `DELETE /api/v1/admin/users/{id}/bio`.
    /// Requires an explicit moderator/admin bearer token; never falls back to a regular join JWT.
    public func adminResetUserBio(
        userID: String,
        reason: String? = nil,
        adminBearerToken: String
    ) async throws -> MumboAdminResetUserBioResponse {
        let encodedID = try Self.encodedUserIDPathSegment(userID)
        let trimmedToken = try Self.requireBearerToken(adminBearerToken)

        var request = URLRequest(url: try makeURL(path: "api/v1/admin/users/\(encodedID)/bio"))
        request.httpMethod = "DELETE"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.bearerHeaderValue(trimmedToken), forHTTPHeaderField: "Authorization")
        if let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try encoder.encode(MumboAdminResetUserBioRequest(reason: reason))
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MumboAPIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw makeHTTPError(statusCode: http.statusCode, data: data, bearerToken: trimmedToken)
        }
        return try decode(MumboAdminResetUserBioResponse.self, from: data)
    }

    private static func encodedUserIDPathSegment(_ userID: String) throws -> String {
        let validated = try MumboProfileValidation.validateUserID(userID)
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/\\")
        guard let encoded = validated.addingPercentEncoding(withAllowedCharacters: allowed), !encoded.isEmpty else {
            throw MumboAPIError.invalidURL("invalid user id")
        }
        return encoded
    }

    private static func requireBearerToken(_ token: String) throws -> String {
        guard !token.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" }) else {
            throw MumboAPIError.httpError(
                statusCode: 401,
                code: "unauthorized",
                message: "valid bearer token is required"
            )
        }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MumboAPIError.httpError(
                statusCode: 401,
                code: "unauthorized",
                message: "valid bearer token is required"
            )
        }
        return trimmed
    }

    private static func bearerHeaderValue(_ trimmedToken: String) -> String {
        trimmedToken.lowercased().hasPrefix("bearer ") ? trimmedToken : "Bearer \(trimmedToken)"
    }

    private func makeHTTPError(statusCode: Int, data: Data, bearerToken: String?) -> MumboAPIError {
        let rawToken = bearerToken.map {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("bearer ") {
                return String(trimmed.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return trimmed
        }
        func redact(_ text: String) -> String {
            guard let rawToken, !rawToken.isEmpty else { return text }
            return text.replacingOccurrences(of: rawToken, with: "[redacted]")
        }
        if let envelope = try? decoder.decode(MumboAPIErrorEnvelope.self, from: data) {
            return .httpError(
                statusCode: statusCode,
                code: envelope.error.code,
                message: redact(envelope.error.message)
            )
        }
        let fallback = String(data: data, encoding: .utf8) ?? "Unexpected HTTP error"
        return .httpError(
            statusCode: statusCode,
            code: "http_error",
            message: redact(fallback)
        )
    }

    // MARK: - Private helpers

    private static func encodePathSegment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?&=#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func appendPaginationQuery(path: String, before: String?, limit: Int) -> String {
        var items: [String] = ["limit=\(max(1, min(100, limit)))"]
        if let before, !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = before.trimmingCharacters(in: .whitespacesAndNewlines)
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
            items.append("before=\(encoded)")
        }
        return "\(path)?\(items.joined(separator: "&"))"
    }

    private func makeURL(path: String) throws -> URL {
        let trimmedBase = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let trimmedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fullString = "\(trimmedBase)/\(trimmedPath)"
        guard let url = URL(string: fullString) else {
            throw MumboAPIError.invalidURL(fullString)
        }
        return url
    }

    private func send<Response: Decodable>(
        method: String,
        path: String
    ) async throws -> Response {
        let data = try await perform(method: method, path: path, bodyData: nil)
        return try decode(Response.self, from: data)
    }

    private func send<Body: Encodable, Response: Decodable>(
        method: String,
        path: String,
        body: Body
    ) async throws -> Response {
        let bodyData = try encoder.encode(body)
        let data = try await perform(method: method, path: path, bodyData: bodyData)
        return try decode(Response.self, from: data)
    }

    private func perform(
        method: String,
        path: String,
        bodyData: Data? = nil,
        cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
        bearerToken: String? = nil,
        ifMatch: String? = nil,
        csrfToken: String? = nil,
        headers: [String: String] = [:],
        timeoutInterval: TimeInterval? = nil,
        shouldHandleCookies: Bool = true
    ) async throws -> Data {
        let (data, _) = try await performWithResponse(
            method: method,
            path: path,
            bodyData: bodyData,
            cachePolicy: cachePolicy,
            bearerToken: bearerToken,
            ifMatch: ifMatch,
            csrfToken: csrfToken,
            headers: headers,
            timeoutInterval: timeoutInterval,
            shouldHandleCookies: shouldHandleCookies
        )
        return data
    }

    private func performWithResponse(
        method: String,
        path: String,
        bodyData: Data? = nil,
        cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
        bearerToken: String? = nil,
        ifMatch: String? = nil,
        csrfToken: String? = nil,
        headers: [String: String] = [:],
        timeoutInterval: TimeInterval? = nil,
        shouldHandleCookies: Bool = true
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: try makeURL(path: path))
        request.httpMethod = method
        request.cachePolicy = cachePolicy
        if let timeoutInterval {
            request.timeoutInterval = timeoutInterval
        }
        request.httpShouldHandleCookies = shouldHandleCookies
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (headerName, headerValue) in headers {
            let trimmedName = headerName.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedValue = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedName.isEmpty, !trimmedValue.isEmpty {
                request.setValue(trimmedValue, forHTTPHeaderField: trimmedName)
            }
        }
        if let bearerToken {
            let trimmed = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let value = trimmed.lowercased().hasPrefix("bearer ") ? trimmed : "Bearer \(trimmed)"
                request.setValue(value, forHTTPHeaderField: "Authorization")
            }
        }
        if let ifMatch {
            let trimmed = ifMatch.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                request.setValue(trimmed, forHTTPHeaderField: "If-Match")
            }
        }
        if let csrfToken {
            let trimmed = csrfToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                request.setValue(trimmed, forHTTPHeaderField: "X-CSRF-Token")
            }
        }
        if let bodyData {
            request.httpBody = bodyData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MumboAPIError.invalidResponse
        }

        guard (200..<300).contains(http.statusCode) else {
            throw makeHTTPError(statusCode: http.statusCode, data: data, bearerToken: bearerToken)
        }

        return (data, http)
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw MumboAPIError.decodingFailed(error.localizedDescription)
        }
    }
}

private final class StatusProbeMetricsDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    struct Snapshot: Sendable {
        var isReusedConnection: Bool = false
        var handshakeMs: Int?
    }

    private let lock = NSLock()
    private var collected = Snapshot()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        guard let tx = metrics.transactionMetrics.last else { return }
        var handshakeSeconds: TimeInterval = 0
        var hasHandshake = false

        if let start = tx.connectStartDate, let end = tx.connectEndDate {
            handshakeSeconds += max(0, end.timeIntervalSince(start))
            hasHandshake = true
        }
        // `secureConnectionStart/End` is included inside `connectStart/End` on Apple platforms,
        // so only add TLS duration when TCP connect bounds are absent.
        if !hasHandshake, let start = tx.secureConnectionStartDate, let end = tx.secureConnectionEndDate {
            handshakeSeconds += max(0, end.timeIntervalSince(start))
            hasHandshake = true
        }

        let snap = Snapshot(
            isReusedConnection: tx.isReusedConnection,
            handshakeMs: (!tx.isReusedConnection && hasHandshake) ? max(0, Int((handshakeSeconds * 1000).rounded())) : nil
        )
        lock.lock()
        collected = snap
        lock.unlock()
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return collected
    }
}
