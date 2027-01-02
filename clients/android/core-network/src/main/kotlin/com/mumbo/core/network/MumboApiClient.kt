package com.mumbo.core.network

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.serialization.DeserializationStrategy
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.SerializationException
import kotlinx.serialization.SerializationStrategy
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import okhttp3.CacheControl
import okhttp3.Call
import okhttp3.Callback
import okhttp3.CookieJar
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MultipartBody
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.net.URI
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

sealed class MumboApiException(message: String, cause: Throwable? = null) :
    RuntimeException(message, cause) {

    class InvalidUrl(val rawUrl: String) :
        MumboApiException("Invalid URL: $rawUrl")

    class HttpError(
        val statusCode: Int,
        val code: String,
        val detailMessage: String,
    ) : MumboApiException("HTTP $statusCode ($code): $detailMessage") {
        val isAttachmentExpired: Boolean
            get() = statusCode == 410 || code == "attachment_expired"

        val isStreamNotSplit: Boolean
            get() = statusCode == 409 && code == "stream_not_split"

        val isMessageDeleted: Boolean
            get() = statusCode == 409 && code == "message_deleted"

        val isAccountRequired: Boolean
            get() = statusCode == 403 && code == "account_required"

        /**
         * True when `/api/v1/channels/{id}/audio-mix/preferences` is missing or feature-disabled
         * (legacy server or disabled mixer), indicating silent degradation to Direct mode.
         */
        val isAudioMixEndpointUnavailable: Boolean
            get() {
                if (statusCode == 404 || statusCode == 405 || statusCode == 501) return true
                val normalized = code.trim().lowercase(java.util.Locale.US)
                if (statusCode == 503 && normalized in setOf(
                        "mixer_disabled",
                        "feature_disabled",
                        "audio_mix_disabled",
                        "auth_unavailable",
                    )
                ) {
                    return true
                }
                if (statusCode == 409 && normalized == "node_disabled") {
                    return true
                }
                return false
            }

        val isAudioMixE2EEForbidden: Boolean
            get() = statusCode == 409 && code == "e2ee_mix_forbidden"

        val isAudioMixStoreFull: Boolean
            get() = statusCode == 503 && code == "audio_mix_store_full"

        val isAudioMixRateLimited: Boolean
            get() = statusCode == 429 && code == "rate_limited"

        val isAuthSessionInvalid: Boolean
            get() {
                val normalized = code.trim().lowercase(java.util.Locale.US)
                return when (statusCode) {
                    401 -> normalized in setOf(
                        "unauthorized",
                        "session_revoked",
                        "refresh_token_reused",
                        "refresh_token_expired",
                        "invalid_refresh_token",
                    )
                    403 -> normalized in setOf(
                        "session_revoked",
                        "refresh_token_reused",
                        "refresh_token_expired",
                        "invalid_refresh_token",
                    )
                    else -> false
                }
            }
    }

    class DecodingError(reason: String, cause: Throwable? = null) :
        MumboApiException("Failed to decode response: $reason", cause)

    class NetworkError(reason: String, cause: Throwable? = null) :
        MumboApiException("Network request failed: $reason", cause)
}

/**
 * Contract interface for Mumbo Go control plane REST operations (`protocol/openapi.yaml`).
 */
interface MumboControlPlaneClient {
    suspend fun healthz(): HealthResponse

    /**
     * Lightweight anonymous `GET /healthz` probe used for `1 s` RTT polling.
     * Implementations force network validation (`CacheControl.FORCE_NETWORK`), send zero
     * auth/cookie/identity headers, and enforce a bounded call timeout (`~2.5 s`).
     */
    suspend fun healthzProbe(): HealthResponse = healthz()

    /**
     * Lightweight anonymous public status probe (`GET /api/v1/status`).
     * Default fallback calls [healthz] without fabricating user counts (`null`).
     */
    suspend fun getPublicStatus(): PublicStatusResponse {
        val health = healthz()
        return PublicStatusResponse(
            status = health.status,
            version = "",
            channelCount = 0,
            activeUsers = null,
            maxUsers = null,
            allowAnonymous = false,
            serverLoopbackEnabled = null,
            serverTime = "",
        )
    }

    suspend fun getServerInfo(): ServerInfo
    suspend fun listChannels(): List<Channel>
    suspend fun listChannels(bearerToken: String?): List<Channel> = listChannels()
    suspend fun createChannel(request: CreateChannelRequest): Channel
    suspend fun deleteChannel(id: String)
    suspend fun createChannelToken(channelId: String, request: CreateTokenRequest): JoinTokenResponse

    /**
     * Optional authenticated variant sending [bearerToken] via header-only `Authorization: Bearer`.
     */
    suspend fun createChannelToken(
        channelId: String,
        request: CreateTokenRequest,
        bearerToken: String?,
    ): JoinTokenResponse = createChannelToken(channelId, request)

    /**
     * Fetches a signed LiveKit join token paired with privacy-safe numeric `Server-Timing`
     * durations (when emitted by the server) and client-measured round-trip latency.
     */
    suspend fun createChannelTokenWithTiming(
        channelId: String,
        request: CreateTokenRequest,
    ): JoinTokenResult {
        val startNs = System.nanoTime()
        val token = createChannelToken(channelId, request)
        val elapsedMs = ((System.nanoTime() - startNs).coerceAtLeast(0L)) / 1_000_000.0
        return JoinTokenResult(token = token, serverTiming = null, tokenMintMs = elapsedMs)
    }

    /**
     * Optional authenticated variant sending [bearerToken] via header-only `Authorization: Bearer`
     * and `Cache-Control: no-store`.
     */
    suspend fun createChannelTokenWithTiming(
        channelId: String,
        request: CreateTokenRequest,
        bearerToken: String?,
    ): JoinTokenResult = createChannelTokenWithTiming(channelId, request)

    /**
     * Refreshes an active channel join token via `POST /api/v1/channels/{id}/token/refresh`,
     * sending explicit `preferred_audio_mix_mode` and redacting tokens on all errors.
     */
    suspend fun refreshChannelToken(
        channelId: String,
        request: RefreshTokenRequest,
        bearerToken: String? = null,
    ): JoinTokenResponse = createChannelToken(
        channelId = channelId,
        request = CreateTokenRequest(
            identity = request.identity,
            displayName = request.displayName,
            metadata = request.metadata,
            preferredAudioMixMode = request.preferredAudioMixMode,
        ),
        bearerToken = bearerToken,
    )

    /**
     * Fetches the caller's effective server-side audio-mix preferences via
     * `GET /api/v1/channels/{id}/audio-mix/preferences`.
     * Returns `null` when the endpoint is missing (`404`/`501`) or feature-disabled.
     */
    suspend fun getAudioMixPreferences(
        channelId: String,
        joinToken: String,
    ): AudioMixPreferences? = null

    /**
     * Updates the caller's downlink mode and/or per-speaker mix preferences via
     * `PUT /api/v1/channels/{id}/audio-mix/preferences`.
     * Returns `null` when the endpoint is missing (`404`/`501`) or feature-disabled.
     */
    suspend fun putAudioMixPreferences(
        channelId: String,
        joinToken: String,
        request: AudioMixPreferencesUpdate,
    ): AudioMixPreferences? = null

    /**
     * Resets the caller's server-side audio-mix preferences to defaults via
     * `DELETE /api/v1/channels/{id}/audio-mix/preferences`.
     * Returns `null` when the endpoint is missing (`404`/`501`) or feature-disabled.
     */
    suspend fun deleteAudioMixPreferences(
        channelId: String,
        joinToken: String,
    ): AudioMixPreferences? = null

    /** Creates an authenticated user session via `POST /api/v1/auth/session`. */
    suspend fun createAuthSession(request: AuthSessionRequest): AuthSessionResponse {
        throw UnsupportedOperationException("createAuthSession is not implemented")
    }

    /** Rotates a single-use refresh token via `POST /api/v1/auth/refresh`. */
    suspend fun refreshAuthSession(request: AuthRefreshRequest): AuthSessionResponse {
        throw UnsupportedOperationException("refreshAuthSession is not implemented")
    }

    /** Revokes the current session token family via `POST /api/v1/auth/logout`. */
    suspend fun logoutAuthSession(
        bearerToken: String? = null,
        refreshToken: String? = null,
    ) {
        throw UnsupportedOperationException("logoutAuthSession is not implemented")
    }

    /** Reads the currently authenticated user session via `GET /api/v1/auth/me`. */
    suspend fun getAuthMe(bearerToken: String): AuthMeResponse {
        throw UnsupportedOperationException("getAuthMe is not implemented")
    }

    /**
     * Performs a bounded, best-effort DNS/TLS pre-warm toward the SFU host decoded from
     * `ServerInfo.livekitUrl`. Implementations validate allowed schemes (`ws`/`wss`/`http`/`https`)
     * without userinfo, send zero auth headers/tokens, and never throw non-cancellation errors.
     */
    suspend fun prewarmSfuHost(livekitUrl: String): Boolean = false

    suspend fun listPresence(): List<PresenceParticipant>

    /**
     * Subscribes to the real-time Server-Sent Events stream at `GET /api/v1/events`.
     * Implementations should reconnect with exponential backoff and send `Last-Event-ID`.
     * When [bearerToken] is provided, it must be sent strictly via `Authorization: Bearer` header
     * (never as a URL query parameter).
     */
    fun streamEvents(
        lastEventId: String? = null,
        types: List<String> = emptyList(),
        bearerToken: String? = null,
    ): Flow<PublicEvent> = emptyFlow()

    /**
     * Uploads a sanitized image attachment via `POST /api/v1/attachments`.
     */
    suspend fun uploadAttachment(
        joinToken: String,
        bytes: ByteArray,
        filename: String,
        mimeType: String,
        channelId: String? = null,
        recipientIdentity: String? = null,
    ): AttachmentResponse {
        throw UnsupportedOperationException("uploadAttachment is not implemented")
    }

    /**
     * Attaches a Live Photo companion video (`video/mp4` or `video/quicktime`) to an existing
     * attachment via `PUT /api/v1/attachments/{id}/live-video`.
     */
    suspend fun uploadAttachmentLiveVideo(
        joinToken: String,
        attachmentId: String,
        bytes: ByteArray,
        filename: String,
        mimeType: String,
    ): AttachmentResponse {
        throw UnsupportedOperationException("uploadAttachmentLiveVideo is not implemented")
    }

    /**
     * Downloads an image attachment, its thumbnail, or a Live Photo companion video via
     * `GET /api/v1/attachments/{id}`. Supports HTTP `Range` (`206 Partial Content`) on
     * [AttachmentVariant.LIVE_VIDEO] and returns [AttachmentDownloadResult.NotModified] on HTTP 304
     * when [ifNoneMatch] matches.
     */
    suspend fun downloadAttachment(
        joinToken: String,
        attachmentId: String,
        variant: AttachmentVariant = AttachmentVariant.THUMB,
        ifNoneMatch: String? = null,
        rangeHeader: String? = null,
    ): AttachmentDownloadResult {
        throw UnsupportedOperationException("downloadAttachment is not implemented")
    }

    /** Reads a user's public profile via `GET /api/v1/users/{id}/profile`. */
    suspend fun getUserProfile(joinToken: String, userId: String): UserProfile {
        throw UnsupportedOperationException("getUserProfile is not implemented")
    }

    /**
     * Reads avatar image bytes via `GET /api/v1/users/{id}/avatar`.
     * Returns null when the user has no avatar (HTTP 404).
     */
    suspend fun getUserAvatar(joinToken: String, userId: String): ByteArray? {
        throw UnsupportedOperationException("getUserAvatar is not implemented")
    }

    /**
     * Posts a channel message (with optional attachment IDs) via `POST /api/v1/channels/{id}/messages`.
     */
    suspend fun sendChannelMessage(
        joinToken: String,
        channelId: String,
        request: CreateMessageRequest,
    ): MessageMutationResponse {
        throw UnsupportedOperationException("sendChannelMessage is not implemented")
    }

    /**
     * Updates an authored channel message via `PATCH /api/v1/channels/{id}/messages/{messageId}`.
     */
    suspend fun updateChannelMessage(
        channelId: String,
        messageId: String,
        request: UpdateMessageRequest,
        joinToken: String,
    ): MessageMutationResponse {
        throw UnsupportedOperationException("updateChannelMessage is not implemented")
    }

    /**
     * Deletes a channel message as a tombstone via `DELETE /api/v1/channels/{id}/messages/{messageId}`.
     */
    suspend fun deleteChannelMessage(
        channelId: String,
        messageId: String,
        joinToken: String,
    ): MessageDeleteResponse {
        throw UnsupportedOperationException("deleteChannelMessage is not implemented")
    }

    /**
     * Adds an emoji reaction to a channel message via
     * `PUT /api/v1/channels/{id}/messages/{messageId}/reactions/{emoji}`.
     */
    suspend fun addChannelMessageReaction(
        channelId: String,
        messageId: String,
        emoji: String,
        joinToken: String,
    ): MessageReactionResponse {
        throw UnsupportedOperationException("addChannelMessageReaction is not implemented")
    }

    /**
     * Removes caller's emoji reaction from a channel message via
     * `DELETE /api/v1/channels/{id}/messages/{messageId}/reactions/{emoji}`.
     */
    suspend fun removeChannelMessageReaction(
        channelId: String,
        messageId: String,
        emoji: String,
        joinToken: String,
    ): MessageReactionResponse {
        throw UnsupportedOperationException("removeChannelMessageReaction is not implemented")
    }

    /**
     * Lists paginated channel messages (newest-first) via `GET /api/v1/channels/{id}/messages`.
     */
    suspend fun listChannelMessages(
        channelId: String,
        before: String? = null,
        limit: Int = 50,
        joinToken: String? = null,
    ): MessageListResponse {
        throw UnsupportedOperationException("listChannelMessages is not implemented")
    }

    /**
     * Gets the authenticated caller's read cursor via `GET /api/v1/channels/{id}/read-cursor`.
     */
    suspend fun getChannelReadCursor(
        channelId: String,
        bearerToken: String,
    ): ReadCursorDto {
        throw UnsupportedOperationException("getChannelReadCursor is not implemented")
    }

    /**
     * Updates the authenticated caller's read cursor via `PUT /api/v1/channels/{id}/read-cursor`.
     */
    suspend fun putChannelReadCursor(
        channelId: String,
        request: SetReadCursorRequest,
        bearerToken: String,
    ): ReadCursorDto {
        throw UnsupportedOperationException("putChannelReadCursor is not implemented")
    }

    /**
     * Lists all reader cursors for a channel via `GET /api/v1/channels/{id}/read-cursors`.
     */
    suspend fun getChannelReadCursors(
        channelId: String,
        bearerToken: String,
    ): ChannelReadCursorsResponse {
        throw UnsupportedOperationException("getChannelReadCursors is not implemented")
    }

    /**
     * Lists the authenticated caller's direct-message conversations sorted by recency
     * via `GET /api/v1/direct-messages`.
     */
    suspend fun listDirectConversations(
        bearerToken: String,
        limit: Int? = null,
    ): DirectConversationListResponse {
        throw UnsupportedOperationException("listDirectConversations is not implemented")
    }

    /**
     * Sends a cross-channel direct message via `POST /api/v1/direct-messages/{identity}`.
     * Must fail closed client-side if `request.mentionAll == true`.
     */
    suspend fun sendDirectMessage(
        peerIdentity: String,
        request: CreateMessageRequest,
        bearerToken: String,
    ): MessageMutationResponse {
        throw UnsupportedOperationException("sendDirectMessage is not implemented")
    }

    /**
     * Updates an authored direct message via `PATCH /api/v1/direct-messages/{identity}/messages/{messageId}`.
     * Must set `Cache-Control: no-store` and fail closed client-side if `request.mentionAll == true`.
     */
    suspend fun updateDirectMessage(
        peerIdentity: String,
        messageId: String,
        request: UpdateMessageRequest,
        bearerToken: String,
    ): MessageMutationResponse {
        throw UnsupportedOperationException("updateDirectMessage is not implemented")
    }

    /**
     * Deletes an authored direct message as a tombstone via
     * `DELETE /api/v1/direct-messages/{identity}/messages/{messageId}`.
     * Always sets `Cache-Control: no-store`.
     */
    suspend fun deleteDirectMessage(
        peerIdentity: String,
        messageId: String,
        bearerToken: String,
    ): MessageDeleteResponse {
        throw UnsupportedOperationException("deleteDirectMessage is not implemented")
    }

    /**
     * Adds an emoji reaction to a direct message via
     * `PUT /api/v1/direct-messages/{identity}/messages/{messageId}/reactions/{emoji}`.
     * Always sets `Cache-Control: no-store`.
     */
    suspend fun addDirectMessageReaction(
        peerIdentity: String,
        messageId: String,
        emoji: String,
        bearerToken: String,
    ): MessageReactionResponse {
        throw UnsupportedOperationException("addDirectMessageReaction is not implemented")
    }

    /**
     * Removes caller's emoji reaction from a direct message via
     * `DELETE /api/v1/direct-messages/{identity}/messages/{messageId}/reactions/{emoji}`.
     * Always sets `Cache-Control: no-store`.
     */
    suspend fun removeDirectMessageReaction(
        peerIdentity: String,
        messageId: String,
        emoji: String,
        bearerToken: String,
    ): MessageReactionResponse {
        throw UnsupportedOperationException("removeDirectMessageReaction is not implemented")
    }

    /**
     * Lists paginated direct messages via `GET /api/v1/direct-messages/{identity}`.
     */
    suspend fun listDirectMessages(
        peerIdentity: String,
        before: String? = null,
        limit: Int = 50,
        bearerToken: String,
    ): DirectMessageListResponse {
        throw UnsupportedOperationException("listDirectMessages is not implemented")
    }

    /**
     * Gets direct-message read cursors via `GET /api/v1/direct-messages/{identity}/read-cursor`.
     */
    suspend fun getDirectReadCursor(
        peerIdentity: String,
        bearerToken: String,
    ): DirectReadCursorResponse {
        throw UnsupportedOperationException("getDirectReadCursor is not implemented")
    }

    /**
     * Updates direct-message read cursor via `PUT /api/v1/direct-messages/{identity}/read-cursor`.
     */
    suspend fun putDirectReadCursor(
        peerIdentity: String,
        request: SetReadCursorRequest,
        bearerToken: String,
    ): DirectReadCursorResponse {
        throw UnsupportedOperationException("putDirectReadCursor is not implemented")
    }

    /**
     * Updates ephemeral channel typing indicator via `POST /api/v1/channels/{id}/typing`.
     */
    suspend fun setChannelTyping(
        channelId: String,
        isTyping: Boolean,
        bearerToken: String,
    ): TypingStatusResponse {
        throw UnsupportedOperationException("setChannelTyping is not implemented")
    }

    /**
     * Updates ephemeral direct-message typing indicator via
     * `POST /api/v1/direct-messages/{identity}/typing` with `Cache-Control: no-store`.
     */
    suspend fun setDirectTyping(
        peerIdentity: String,
        isTyping: Boolean,
        bearerToken: String,
        selfIdentity: String? = null,
    ): TypingStatusResponse {
        throw UnsupportedOperationException("setDirectTyping is not implemented")
    }

    /**
     * Lists sanitized live streams and capability metadata via `GET /api/v1/channels/{id}/live`.
     */
    suspend fun listChannelLiveStreams(
        channelId: String,
        bearerToken: String? = null,
    ): ChannelLiveResponse {
        throw UnsupportedOperationException("listChannelLiveStreams is not implemented")
    }

    /**
     * Mints a scoped LiveKit join token for a split channel Live-Stream room via
     * `POST /api/v1/channels/{id}/live/token`. Throws [MumboApiException.HttpError] with
     * `statusCode == 409` and `code == "stream_not_split"` when the channel shares one node.
     */
    suspend fun requestLiveStreamToken(
        channelId: String,
        bearerToken: String,
        request: LiveStreamTokenRequest = LiveStreamTokenRequest(),
    ): LiveStreamTokenResponse {
        throw UnsupportedOperationException("requestLiveStreamToken is not implemented")
    }

    /**
     * Lists registered distributed media nodes (redacted; no `api_secret` / raw `api_key`)
     * via `GET /api/v1/admin/nodes`.
     */
    suspend fun listMediaNodes(
        adminBearerToken: String? = null,
    ): List<MediaNodeSummary> {
        throw UnsupportedOperationException("listMediaNodes is not implemented")
    }

    /**
     * Updates a channel via `PATCH /api/v1/admin/channels/{id}` (when [adminBearerToken] is
     * provided, supporting `voice_node_id` / `stream_node_id` bindings) or
     * `PATCH /api/v1/channels/{id}`.
     */
    suspend fun updateChannel(
        id: String,
        request: UpdateChannelRequest,
        adminBearerToken: String? = null,
    ): Channel {
        throw UnsupportedOperationException("updateChannel is not implemented")
    }

    /**
     * Creates a self-service WHIP live stream ingress endpoint via `POST /api/v1/channels/{id}/live/whip`.
     * The returned `stream_key` is a one-time secret and must never be persisted or logged.
     */
    suspend fun createWhipIngress(
        channelId: String,
        bearerToken: String,
        request: CreateWhipIngressRequest,
    ): CreateWhipIngressResponse {
        throw UnsupportedOperationException("createWhipIngress is not implemented")
    }

    /**
     * Deletes a channel-scoped WHIP ingress endpoint via `DELETE /api/v1/channels/{id}/live/whip/{ingressID}`.
     */
    suspend fun deleteWhipIngress(
        channelId: String,
        bearerToken: String,
        ingressId: String,
    ): DeleteWhipIngressResponse {
        throw UnsupportedOperationException("deleteWhipIngress is not implemented")
    }

    /**
     * Moves a live participant to another channel using ACL authorization via
     * `POST /api/v1/channels/{id}/participants/{identity}/move`.
     * Authenticates strictly via `Authorization: Bearer <joinJwt>` header.
     */
    suspend fun moveChannelParticipant(
        sourceChannelId: String,
        identity: String,
        request: MoveChannelParticipantRequest,
        joinJwt: String,
    ): MoveChannelParticipantResponse {
        throw UnsupportedOperationException("moveChannelParticipant is not implemented")
    }

    /**
     * Moderator fallback move via `POST /api/v1/admin/rooms/{roomName}/participants/{identity}/move`.
     * Authenticates strictly via `Authorization: Bearer <adminBearerToken>` header.
     */
    suspend fun adminMoveParticipant(
        roomName: String,
        identity: String,
        request: AdminMoveRequest,
        adminBearerToken: String,
    ): MoveChannelParticipantResponse {
        throw UnsupportedOperationException("adminMoveParticipant is not implemented")
    }
}

/**
 * OkHttp + kotlinx.serialization client implementing [MumboControlPlaneClient].
 */
class MumboApiClient(
    baseUrl: String,
    private val client: OkHttpClient = defaultHttpClient(),
    private val json: Json = defaultJson(),
) : MumboControlPlaneClient {

    private val parsedBaseUrl: HttpUrl = baseUrl.trim().trimEnd('/').toHttpUrlOrNull()
        ?: throw MumboApiException.InvalidUrl(baseUrl)

    // Shares the caller's ConnectionPool and Dispatcher while enforcing a bounded probe timeout
    // and zero cookies; reuses the singleton wrapper when backed by [sharedHttpClient].
    internal val healthzClient: OkHttpClient by lazy {
        if (client === sharedPooledHttpClient) {
            sharedHealthzProbeClient
        } else {
            client.newBuilder()
                .callTimeout(HEALTHZ_PROBE_TIMEOUT_MS, TimeUnit.MILLISECONDS)
                .cookieJar(CookieJar.NO_COOKIES)
                .build()
        }
    }

    override suspend fun healthz(): HealthResponse {
        return get(HealthResponse.serializer(), "healthz")
    }

    override suspend fun healthzProbe(): HealthResponse =
        healthzProbe(timeoutMs = HEALTHZ_PROBE_TIMEOUT_MS)

    suspend fun healthzProbe(timeoutMs: Long): HealthResponse {
        val safeTimeoutMs = timeoutMs.coerceIn(1L, 30_000L)
        val probeClient = if (safeTimeoutMs == HEALTHZ_PROBE_TIMEOUT_MS) {
            healthzClient
        } else {
            client.newBuilder()
                .callTimeout(safeTimeoutMs, TimeUnit.MILLISECONDS)
                .cookieJar(CookieJar.NO_COOKIES)
                .build()
        }
        val request = Request.Builder()
            .url(buildUrl("healthz"))
            .cacheControl(CacheControl.FORCE_NETWORK)
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .get()
            .build()
        val body = executeWithClient(probeClient, request)
        return decode(HealthResponse.serializer(), body)
    }

    override suspend fun getPublicStatus(): PublicStatusResponse {
        val request = Request.Builder()
            .url(buildUrl("api", "v1", "status"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .get()
            .build()
        return try {
            val body = execute(request)
            decode(PublicStatusResponse.serializer(), body)
        } catch (err: MumboApiException.HttpError) {
            if (err.statusCode == 404) {
                val health = healthzProbe()
                PublicStatusResponse(
                    status = health.status,
                    version = "",
                    channelCount = 0,
                    activeUsers = null,
                    maxUsers = null,
                    allowAnonymous = false,
                    serverLoopbackEnabled = null,
                    serverTime = "",
                )
            } else {
                // Propagate HTTP 429 and all other non-404 errors without internal retry loops.
                throw err
            }
        }
    }

    override suspend fun getServerInfo(): ServerInfo {
        val request = Request.Builder()
            .url(buildUrl("api", "v1", "server"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .get()
            .build()
        val body = execute(request)
        return decodeServerInfo(body)
    }

    override suspend fun listChannels(): List<Channel> {
        return listChannels(bearerToken = null)
    }

    override suspend fun listChannels(bearerToken: String?): List<Channel> {
        val cleanToken = bearerToken?.trim()?.takeIf { it.isNotEmpty() }
        val reqBuilder = Request.Builder()
            .url(buildUrl("api", "v1", "channels"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .get()
        // Never send spoofable ?identity= or X-Mumbo-Identity; optional Bearer join JWT only.
        cleanToken?.let { reqBuilder.header("Authorization", "Bearer $it") }
        val body = execute(reqBuilder.build(), cleanToken)
        return decode(ChannelListResponse.serializer(), body).channels
    }

    override suspend fun createChannel(request: CreateChannelRequest): Channel {
        return post(
            requestSerializer = CreateChannelRequest.serializer(),
            requestBody = request,
            responseSerializer = Channel.serializer(),
            "api",
            "v1",
            "channels",
        )
    }

    override suspend fun deleteChannel(id: String) {
        require(id.isNotBlank()) { "Channel id must not be blank" }
        val request = Request.Builder()
            .url(buildUrl("api", "v1", "channels", id))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .delete()
            .build()
        execute(request)
    }

    override suspend fun createChannelToken(
        channelId: String,
        request: CreateTokenRequest,
    ): JoinTokenResponse = createChannelToken(channelId, request, bearerToken = null)

    override suspend fun createChannelToken(
        channelId: String,
        request: CreateTokenRequest,
        bearerToken: String?,
    ): JoinTokenResponse = createChannelTokenWithTiming(channelId, request, bearerToken).token

    override suspend fun createChannelTokenWithTiming(
        channelId: String,
        request: CreateTokenRequest,
    ): JoinTokenResult = createChannelTokenWithTiming(channelId, request, bearerToken = null)

    override suspend fun createChannelTokenWithTiming(
        channelId: String,
        request: CreateTokenRequest,
        bearerToken: String?,
    ): JoinTokenResult {
        require(channelId.isNotBlank()) { "Channel id must not be blank" }
        val startNs = System.nanoTime()
        val (token, serverTiming) = postWithTiming(
            requestSerializer = CreateTokenRequest.serializer(),
            requestBody = request,
            responseSerializer = JoinTokenResponse.serializer(),
            bearerToken = bearerToken,
            "api",
            "v1",
            "channels",
            channelId,
            "token",
        )
        val elapsedMs = ((System.nanoTime() - startNs).coerceAtLeast(0L)) / 1_000_000.0
        return JoinTokenResult(
            token = token,
            serverTiming = serverTiming,
            tokenMintMs = elapsedMs,
        )
    }

    override suspend fun refreshChannelToken(
        channelId: String,
        request: RefreshTokenRequest,
        bearerToken: String?,
    ): JoinTokenResponse {
        val cleanChannel = channelId.trim()
        require(cleanChannel.isNotEmpty()) { "Channel id must not be blank" }
        val cleanBearer = bearerToken?.trim()?.takeIf { it.isNotEmpty() }
        val cleanPrev = request.previousToken?.trim()?.takeIf { it.isNotEmpty() }
        val sanitizedRequest = request.copy(previousToken = cleanPrev)
        val encoded = json.encodeToString(RefreshTokenRequest.serializer(), sanitizedRequest)
        val reqBuilder = Request.Builder()
            .url(buildUrl("api", "v1", "channels", cleanChannel, "token", "refresh"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .post(encoded.toRequestBody(JSON_MEDIA_TYPE))
        cleanBearer?.let { reqBuilder.header("Authorization", "Bearer $it") }
        val body = execute(
            request = reqBuilder.build(),
            redactSecret = cleanBearer,
            extraSecrets = listOfNotNull(cleanPrev),
        )
        return decode(JoinTokenResponse.serializer(), body)
    }

    override suspend fun getAudioMixPreferences(
        channelId: String,
        joinToken: String,
    ): AudioMixPreferences? {
        val cleanChannel = channelId.trim()
        require(cleanChannel.isNotEmpty()) { "Channel id must not be blank" }
        val cleanToken = joinToken.trim()
        require(cleanToken.isNotEmpty()) { "Join token must not be blank" }
        val request = Request.Builder()
            .url(buildUrl("api", "v1", "channels", cleanChannel, "audio-mix", "preferences"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .get()
            .build()
        return try {
            val body = execute(request, redactSecret = cleanToken)
            decode(AudioMixPreferences.serializer(), body)
        } catch (err: MumboApiException.HttpError) {
            if (err.isAudioMixEndpointUnavailable) null else throw err
        }
    }

    override suspend fun putAudioMixPreferences(
        channelId: String,
        joinToken: String,
        request: AudioMixPreferencesUpdate,
    ): AudioMixPreferences? {
        val cleanChannel = channelId.trim()
        require(cleanChannel.isNotEmpty()) { "Channel id must not be blank" }
        val cleanToken = joinToken.trim()
        require(cleanToken.isNotEmpty()) { "Join token must not be blank" }
        val sanitizedRequest = AudioMixPreferencesUpdate(
            identity = request.identity?.trim()?.takeIf { it.isNotEmpty() },
            mode = request.mode,
            speakers = request.speakers?.let { SpeakerMixPreference.sanitizedSpeakerMap(it) },
        )
        val encoded = json.encodeToString(AudioMixPreferencesUpdate.serializer(), sanitizedRequest)
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "channels", cleanChannel, "audio-mix", "preferences"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .put(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        return try {
            val body = execute(httpRequest, redactSecret = cleanToken)
            decode(AudioMixPreferences.serializer(), body)
        } catch (err: MumboApiException.HttpError) {
            if (err.isAudioMixEndpointUnavailable) null else throw err
        }
    }

    override suspend fun deleteAudioMixPreferences(
        channelId: String,
        joinToken: String,
    ): AudioMixPreferences? {
        val cleanChannel = channelId.trim()
        require(cleanChannel.isNotEmpty()) { "Channel id must not be blank" }
        val cleanToken = joinToken.trim()
        require(cleanToken.isNotEmpty()) { "Join token must not be blank" }
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "channels", cleanChannel, "audio-mix", "preferences"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .delete()
            .build()
        return try {
            val body = execute(httpRequest, redactSecret = cleanToken)
            decode(AudioMixPreferences.serializer(), body)
        } catch (err: MumboApiException.HttpError) {
            if (err.isAudioMixEndpointUnavailable) null else throw err
        }
    }

    override suspend fun createAuthSession(request: AuthSessionRequest): AuthSessionResponse {
        val encoded = json.encodeToString(AuthSessionRequest.serializer(), request)
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "auth", "session"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .post(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        val secrets = listOfNotNull(
            request.password?.takeIf { it.isNotEmpty() },
            request.passphrase?.takeIf { it.isNotEmpty() },
            request.inviteCode?.takeIf { it.isNotEmpty() },
        )
        val body = execute(httpRequest, redactSecret = null, extraSecrets = secrets)
        return decode(AuthSessionResponse.serializer(), body)
    }

    override suspend fun refreshAuthSession(request: AuthRefreshRequest): AuthSessionResponse {
        val cleanRefresh = request.refreshToken.trim()
        require(cleanRefresh.isNotEmpty()) { "Refresh token must not be blank" }
        val encoded = json.encodeToString(
            AuthRefreshRequest.serializer(),
            AuthRefreshRequest(refreshToken = cleanRefresh),
        )
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "auth", "refresh"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .post(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        val body = execute(httpRequest, redactSecret = cleanRefresh)
        return decode(AuthSessionResponse.serializer(), body)
    }

    override suspend fun logoutAuthSession(
        bearerToken: String?,
        refreshToken: String?,
    ) {
        val cleanBearer = bearerToken?.trim()?.takeIf { it.isNotEmpty() }
        val cleanRefresh = refreshToken?.trim()?.takeIf { it.isNotEmpty() }
        val encoded = json.encodeToString(
            AuthLogoutRequest.serializer(),
            AuthLogoutRequest(refreshToken = cleanRefresh),
        )
        val reqBuilder = Request.Builder()
            .url(buildUrl("api", "v1", "auth", "logout"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .post(encoded.toRequestBody(JSON_MEDIA_TYPE))
        cleanBearer?.let { reqBuilder.header("Authorization", "Bearer $it") }
        execute(
            request = reqBuilder.build(),
            redactSecret = cleanBearer,
            extraSecrets = listOfNotNull(cleanRefresh),
        )
    }

    override suspend fun getAuthMe(bearerToken: String): AuthMeResponse {
        val cleanBearer = bearerToken.trim()
        require(cleanBearer.isNotEmpty()) { "Bearer token must not be blank" }
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "auth", "me"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanBearer")
            .get()
            .build()
        val body = execute(httpRequest, redactSecret = cleanBearer)
        return decode(AuthMeResponse.serializer(), body)
    }

    override suspend fun prewarmSfuHost(livekitUrl: String): Boolean =
        prewarmSfuEndpoint(livekitUrl, timeoutMs = SFU_PREWARM_TIMEOUT_MS)

    override suspend fun listPresence(): List<PresenceParticipant> {
        return get(PresenceResponse.serializer(), "api", "v1", "presence").participants
    }

    override suspend fun uploadAttachment(
        joinToken: String,
        bytes: ByteArray,
        filename: String,
        mimeType: String,
        channelId: String?,
        recipientIdentity: String?,
    ): AttachmentResponse {
        val cleanToken = joinToken.trim()
        require(cleanToken.isNotEmpty()) { "Join token must not be blank" }
        require(bytes.isNotEmpty()) { "Attachment bytes must not be empty" }
        require(bytes.size <= AttachmentUploadLimits.MAX_UPLOAD_BYTES) {
            "Attachment exceeds max size of ${AttachmentUploadLimits.MAX_UPLOAD_BYTES} bytes"
        }
        val cleanMime = mimeType.substringBefore(';').trim().lowercase()
        require(cleanMime in AttachmentUploadLimits.ALLOWED_MIME_TYPES) {
            "Unsupported image MIME type: $cleanMime"
        }
        val safeFilename = sanitizeMultipartFilename(filename)
        val multipartBuilder = MultipartBody.Builder()
            .setType(MultipartBody.FORM)
            .addFormDataPart(
                "file",
                safeFilename,
                bytes.toRequestBody(cleanMime.toMediaType()),
            )
        channelId?.trim()?.takeIf { it.isNotEmpty() }?.let {
            multipartBuilder.addFormDataPart("channel_id", it)
        }
        recipientIdentity?.trim()?.takeIf { it.isNotEmpty() }?.let {
            multipartBuilder.addFormDataPart("recipient_identity", it)
        }

        val request = Request.Builder()
            .url(buildUrl("api", "v1", "attachments"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Authorization", "Bearer $cleanToken")
            .post(multipartBuilder.build())
            .build()
        val body = execute(request, cleanToken)
        return decode(AttachmentResponse.serializer(), body)
    }

    override suspend fun uploadAttachmentLiveVideo(
        joinToken: String,
        attachmentId: String,
        bytes: ByteArray,
        filename: String,
        mimeType: String,
    ): AttachmentResponse {
        val cleanToken = joinToken.trim()
        require(cleanToken.isNotEmpty()) { "Join token must not be blank" }
        require(isValidAttachmentId(attachmentId)) { "Invalid attachment ID" }
        require(bytes.isNotEmpty()) { "Live video bytes must not be empty" }
        require(bytes.size <= AttachmentUploadLimits.MAX_LIVE_VIDEO_BYTES) {
            "Live video exceeds max size of ${AttachmentUploadLimits.MAX_LIVE_VIDEO_BYTES} bytes"
        }
        val cleanMime = mimeType.substringBefore(';').trim().lowercase(java.util.Locale.US)
        require(cleanMime in AttachmentUploadLimits.ALLOWED_LIVE_VIDEO_MIME_TYPES) {
            "Unsupported live video MIME type: $cleanMime"
        }
        val safeFilename = sanitizeMultipartFilename(filename, defaultName = "live.mov")
        val multipartBody = MultipartBody.Builder()
            .setType(MultipartBody.FORM)
            .addFormDataPart(
                "file",
                safeFilename,
                bytes.toRequestBody(cleanMime.toMediaType()),
            )
            .build()

        val request = Request.Builder()
            .url(buildUrl("api", "v1", "attachments", attachmentId, "live-video"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .put(multipartBody)
            .build()
        val body = execute(request, cleanToken)
        return decode(AttachmentResponse.serializer(), body)
    }

    override suspend fun downloadAttachment(
        joinToken: String,
        attachmentId: String,
        variant: AttachmentVariant,
        ifNoneMatch: String?,
        rangeHeader: String?,
    ): AttachmentDownloadResult {
        val cleanToken = joinToken.trim()
        require(cleanToken.isNotEmpty()) { "Join token must not be blank" }
        require(isValidAttachmentId(attachmentId)) { "Invalid attachment ID" }
        val cleanRange = rangeHeader?.trim()?.takeIf { it.isNotEmpty() }
        if (cleanRange != null) {
            require(!cleanRange.contains('\r') && !cleanRange.contains('\n')) {
                "Invalid Range header"
            }
        }

        val url = buildUrl("api", "v1", "attachments", attachmentId)
            .newBuilder()
            .addQueryParameter("variant", variant.wireValue)
            .build()
        val reqBuilder = Request.Builder()
            .url(url)
            .header("Authorization", "Bearer $cleanToken")
            .get()
        ifNoneMatch?.trim()?.takeIf { it.isNotEmpty() }?.let {
            reqBuilder.header("If-None-Match", it)
        }
        cleanRange?.let {
            reqBuilder.header("Range", it)
        }

        val maxDownloadBytes = if (variant == AttachmentVariant.LIVE_VIDEO) {
            AttachmentUploadLimits.MAX_LIVE_VIDEO_BYTES
        } else {
            AttachmentUploadLimits.MAX_DOWNLOAD_BYTES
        }
        val allowedMimeTypes = if (variant == AttachmentVariant.LIVE_VIDEO) {
            AttachmentUploadLimits.ALLOWED_LIVE_VIDEO_MIME_TYPES
        } else {
            AttachmentUploadLimits.ALLOWED_MIME_TYPES
        }

        val response = client.newCall(reqBuilder.build()).await()
        return response.use { res ->
            if (res.code == 304) {
                return@use AttachmentDownloadResult.NotModified
            }
            if (!res.isSuccessful) {
                val rawBody = res.body?.byteStream()?.use { stream ->
                    readBoundedBytes(stream, MAX_ERROR_BODY_BYTES).toString(Charsets.UTF_8)
                }.orEmpty()
                throw parseHttpError(res.code, res.message, rawBody, cleanToken)
            }
            val body = res.body
                ?: throw MumboApiException.NetworkError("Attachment response body was null")
            val contentLength = body.contentLength()
            if (contentLength > maxDownloadBytes.toLong()) {
                throw MumboApiException.NetworkError(
                    "Attachment response exceeds $maxDownloadBytes byte cap",
                )
            }
            val contentType = res.header("Content-Type")
                ?.substringBefore(';')
                ?.trim()
                ?.lowercase(java.util.Locale.US)
                .orEmpty()
            if (contentType !in allowedMimeTypes) {
                throw MumboApiException.DecodingError("Unsupported attachment content type: $contentType")
            }
            val bytes = try {
                body.byteStream().use { stream ->
                    readBoundedBytes(stream, maxDownloadBytes)
                }
            } catch (err: AttachmentSizeExceededException) {
                throw MumboApiException.NetworkError(
                    "Attachment response exceeds $maxDownloadBytes byte cap",
                    err,
                )
            } catch (err: IOException) {
                throw MumboApiException.NetworkError(err.message ?: "Failed to read attachment body", err)
            }
            AttachmentDownloadResult.Data(
                bytes = bytes,
                mimeType = contentType,
                eTag = res.header("ETag"),
                contentRange = res.header("Content-Range"),
                acceptRanges = res.header("Accept-Ranges"),
                isPartial = res.code == 206,
            )
        }
    }

    override suspend fun sendChannelMessage(
        joinToken: String,
        channelId: String,
        request: CreateMessageRequest,
    ): MessageMutationResponse {
        val cleanToken = joinToken.trim()
        require(cleanToken.isNotEmpty()) { "Join token must not be blank" }
        require(channelId.isNotBlank()) { "Channel id must not be blank" }
        require(request.clientMsgId.isNotBlank()) { "clientMsgId must not be blank" }
        require(request.attachmentIds.size <= AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE) {
            "Maximum ${AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE} attachments per message"
        }
        require(request.attachmentIds.all { isValidAttachmentId(it) }) {
            "All attachmentIds must match ^att_[0-9a-f]{32}$"
        }
        require(request.body.isNotBlank() || request.attachmentIds.isNotEmpty()) {
            "Message body or attachmentIds must not be empty"
        }

        val encoded = json.encodeToString(CreateMessageRequest.serializer(), request)
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "channels", channelId, "messages"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Authorization", "Bearer $cleanToken")
            .post(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        val body = execute(httpRequest, cleanToken)
        return decode(MessageMutationResponse.serializer(), body)
    }

    override suspend fun updateChannelMessage(
        channelId: String,
        messageId: String,
        request: UpdateMessageRequest,
        joinToken: String,
    ): MessageMutationResponse {
        val cleanChannel = channelId.trim()
        val cleanMessageId = messageId.trim()
        val cleanToken = joinToken.trim()
        require(cleanChannel.isNotEmpty()) { "Channel id must not be blank" }
        require(cleanMessageId.isNotEmpty()) { "Message id must not be blank" }
        require(cleanToken.isNotEmpty()) { "Join token must not be blank" }

        val encoded = json.encodeToString(UpdateMessageRequest.serializer(), request)
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "channels", cleanChannel, "messages", cleanMessageId))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Authorization", "Bearer $cleanToken")
            .patch(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        val body = execute(httpRequest, redactSecret = cleanToken)
        return decode(MessageMutationResponse.serializer(), body)
    }

    override suspend fun deleteChannelMessage(
        channelId: String,
        messageId: String,
        joinToken: String,
    ): MessageDeleteResponse {
        val cleanChannel = channelId.trim()
        val cleanMessageId = messageId.trim()
        val cleanToken = joinToken.trim()
        require(cleanChannel.isNotEmpty()) { "Channel id must not be blank" }
        require(cleanMessageId.isNotEmpty()) { "Message id must not be blank" }
        require(cleanToken.isNotEmpty()) { "Join token must not be blank" }

        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "channels", cleanChannel, "messages", cleanMessageId))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Authorization", "Bearer $cleanToken")
            .delete()
            .build()
        val body = execute(httpRequest, redactSecret = cleanToken)
        return decode(MessageDeleteResponse.serializer(), body)
    }

    override suspend fun addChannelMessageReaction(
        channelId: String,
        messageId: String,
        emoji: String,
        joinToken: String,
    ): MessageReactionResponse {
        val cleanChannel = channelId.trim()
        val cleanMessageId = messageId.trim()
        val cleanEmoji = emoji.trim()
        val cleanToken = joinToken.trim()
        require(cleanChannel.isNotEmpty()) { "Channel id must not be blank" }
        require(cleanMessageId.isNotEmpty()) { "Message id must not be blank" }
        require(cleanEmoji.isNotEmpty()) { "Emoji must not be blank" }
        require(cleanEmoji.toByteArray(Charsets.UTF_8).size <= 64) { "Emoji exceeds 64 UTF-8 bytes" }
        require(cleanToken.isNotEmpty()) { "Join token must not be blank" }

        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "channels", cleanChannel, "messages", cleanMessageId, "reactions", cleanEmoji))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Authorization", "Bearer $cleanToken")
            .put(ByteArray(0).toRequestBody(null))
            .build()
        val body = execute(httpRequest, redactSecret = cleanToken)
        return decode(MessageReactionResponse.serializer(), body)
    }

    override suspend fun removeChannelMessageReaction(
        channelId: String,
        messageId: String,
        emoji: String,
        joinToken: String,
    ): MessageReactionResponse {
        val cleanChannel = channelId.trim()
        val cleanMessageId = messageId.trim()
        val cleanEmoji = emoji.trim()
        val cleanToken = joinToken.trim()
        require(cleanChannel.isNotEmpty()) { "Channel id must not be blank" }
        require(cleanMessageId.isNotEmpty()) { "Message id must not be blank" }
        require(cleanEmoji.isNotEmpty()) { "Emoji must not be blank" }
        require(cleanEmoji.toByteArray(Charsets.UTF_8).size <= 64) { "Emoji exceeds 64 UTF-8 bytes" }
        require(cleanToken.isNotEmpty()) { "Join token must not be blank" }

        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "channels", cleanChannel, "messages", cleanMessageId, "reactions", cleanEmoji))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Authorization", "Bearer $cleanToken")
            .delete()
            .build()
        val body = execute(httpRequest, redactSecret = cleanToken)
        return decode(MessageReactionResponse.serializer(), body)
    }

    override suspend fun listChannelMessages(
        channelId: String,
        before: String?,
        limit: Int,
        joinToken: String?,
    ): MessageListResponse {
        require(channelId.isNotBlank()) { "Channel id must not be blank" }
        val boundedLimit = limit.coerceIn(1, 100)
        val urlBuilder = buildUrl("api", "v1", "channels", channelId, "messages")
            .newBuilder()
            .addQueryParameter("limit", boundedLimit.toString())
        before?.trim()?.takeIf { it.isNotEmpty() }?.let {
            urlBuilder.addQueryParameter("before", it)
        }
        val reqBuilder = Request.Builder()
            .url(urlBuilder.build())
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .get()
        joinToken?.trim()?.takeIf { it.isNotEmpty() }?.let {
            reqBuilder.header("Authorization", "Bearer $it")
        }
        val body = execute(reqBuilder.build(), joinToken?.trim())
        return decode(MessageListResponse.serializer(), body)
    }

    override suspend fun getChannelReadCursor(
        channelId: String,
        bearerToken: String,
    ): ReadCursorDto {
        require(channelId.isNotBlank()) { "Channel id must not be blank" }
        val cleanToken = bearerToken.trim()
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }
        val request = Request.Builder()
            .url(buildUrl("api", "v1", "channels", channelId, "read-cursor"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .get()
            .build()
        val body = execute(request, cleanToken)
        return decode(ReadCursorDto.serializer(), body)
    }

    override suspend fun putChannelReadCursor(
        channelId: String,
        request: SetReadCursorRequest,
        bearerToken: String,
    ): ReadCursorDto {
        require(channelId.isNotBlank()) { "Channel id must not be blank" }
        require(request.lastReadMessageId.isNotBlank()) { "lastReadMessageId must not be blank" }
        val cleanToken = bearerToken.trim()
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }
        val encoded = json.encodeToString(SetReadCursorRequest.serializer(), request)
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "channels", channelId, "read-cursor"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .put(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        val body = execute(httpRequest, cleanToken)
        return decode(ReadCursorDto.serializer(), body)
    }

    override suspend fun getChannelReadCursors(
        channelId: String,
        bearerToken: String,
    ): ChannelReadCursorsResponse {
        require(channelId.isNotBlank()) { "Channel id must not be blank" }
        val cleanToken = bearerToken.trim()
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }
        val request = Request.Builder()
            .url(buildUrl("api", "v1", "channels", channelId, "read-cursors"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .get()
            .build()
        val body = execute(request, cleanToken)
        return decode(ChannelReadCursorsResponse.serializer(), body)
    }

    override suspend fun listDirectConversations(
        bearerToken: String,
        limit: Int?,
    ): DirectConversationListResponse {
        val cleanToken = bearerToken.trim()
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }
        val urlBuilder = buildUrl("api", "v1", "direct-messages").newBuilder()
        if (limit != null) {
            urlBuilder.addQueryParameter("limit", limit.coerceIn(1, 100).toString())
        }
        val request = Request.Builder()
            .url(urlBuilder.build())
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .get()
            .build()
        val body = execute(request, cleanToken)
        return decode(DirectConversationListResponse.serializer(), body)
    }

    override suspend fun sendDirectMessage(
        peerIdentity: String,
        request: CreateMessageRequest,
        bearerToken: String,
    ): MessageMutationResponse {
        val cleanPeer = peerIdentity.trim()
        require(cleanPeer.isNotEmpty()) { "Peer identity must not be blank" }
        require(!request.mentionAll) { "mention_all is forbidden on direct messages" }
        val cleanToken = bearerToken.trim()
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }
        val sanitizedRequest = request.copy(mentionAll = false)
        val encoded = json.encodeToString(CreateMessageRequest.serializer(), sanitizedRequest)
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "direct-messages", cleanPeer))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .post(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        val extraRedactions = listOfNotNull(
            sanitizedRequest.body.takeIf { it.isNotEmpty() },
            cleanPeer,
        )
        val body = execute(httpRequest, redactSecret = cleanToken, extraSecrets = extraRedactions)
        return decode(MessageMutationResponse.serializer(), body)
    }

    override suspend fun updateDirectMessage(
        peerIdentity: String,
        messageId: String,
        request: UpdateMessageRequest,
        bearerToken: String,
    ): MessageMutationResponse {
        val cleanPeer = peerIdentity.trim()
        val cleanMessageId = messageId.trim()
        val cleanToken = bearerToken.trim()
        require(cleanPeer.isNotEmpty()) { "Peer identity must not be blank" }
        require(cleanMessageId.isNotEmpty()) { "Message id must not be blank" }
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }
        require(request.mentionAll != true) { "mention_all is forbidden on direct messages" }

        val encoded = json.encodeToString(UpdateMessageRequest.serializer(), request)
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "direct-messages", cleanPeer, "messages", cleanMessageId))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .patch(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        val extraRedactions = listOfNotNull(
            request.body.takeIf { it.isNotEmpty() },
            cleanPeer,
            cleanMessageId,
        )
        val body = execute(httpRequest, redactSecret = cleanToken, extraSecrets = extraRedactions)
        return decode(MessageMutationResponse.serializer(), body)
    }

    override suspend fun deleteDirectMessage(
        peerIdentity: String,
        messageId: String,
        bearerToken: String,
    ): MessageDeleteResponse {
        val cleanPeer = peerIdentity.trim()
        val cleanMessageId = messageId.trim()
        val cleanToken = bearerToken.trim()
        require(cleanPeer.isNotEmpty()) { "Peer identity must not be blank" }
        require(cleanMessageId.isNotEmpty()) { "Message id must not be blank" }
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }

        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "direct-messages", cleanPeer, "messages", cleanMessageId))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .delete()
            .build()
        val body = execute(
            httpRequest,
            redactSecret = cleanToken,
            extraSecrets = listOf(cleanPeer, cleanMessageId),
        )
        return decode(MessageDeleteResponse.serializer(), body)
    }

    override suspend fun addDirectMessageReaction(
        peerIdentity: String,
        messageId: String,
        emoji: String,
        bearerToken: String,
    ): MessageReactionResponse {
        val cleanPeer = peerIdentity.trim()
        val cleanMessageId = messageId.trim()
        val cleanEmoji = emoji.trim()
        val cleanToken = bearerToken.trim()
        require(cleanPeer.isNotEmpty()) { "Peer identity must not be blank" }
        require(cleanMessageId.isNotEmpty()) { "Message id must not be blank" }
        require(cleanEmoji.isNotEmpty()) { "Emoji must not be blank" }
        require(cleanEmoji.toByteArray(Charsets.UTF_8).size <= 64) { "Emoji exceeds 64 UTF-8 bytes" }
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }

        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "direct-messages", cleanPeer, "messages", cleanMessageId, "reactions", cleanEmoji))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .put(ByteArray(0).toRequestBody(null))
            .build()
        val body = execute(
            httpRequest,
            redactSecret = cleanToken,
            extraSecrets = listOf(cleanPeer, cleanMessageId),
        )
        return decode(MessageReactionResponse.serializer(), body)
    }

    override suspend fun removeDirectMessageReaction(
        peerIdentity: String,
        messageId: String,
        emoji: String,
        bearerToken: String,
    ): MessageReactionResponse {
        val cleanPeer = peerIdentity.trim()
        val cleanMessageId = messageId.trim()
        val cleanEmoji = emoji.trim()
        val cleanToken = bearerToken.trim()
        require(cleanPeer.isNotEmpty()) { "Peer identity must not be blank" }
        require(cleanMessageId.isNotEmpty()) { "Message id must not be blank" }
        require(cleanEmoji.isNotEmpty()) { "Emoji must not be blank" }
        require(cleanEmoji.toByteArray(Charsets.UTF_8).size <= 64) { "Emoji exceeds 64 UTF-8 bytes" }
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }

        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "direct-messages", cleanPeer, "messages", cleanMessageId, "reactions", cleanEmoji))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .delete()
            .build()
        val body = execute(
            httpRequest,
            redactSecret = cleanToken,
            extraSecrets = listOf(cleanPeer, cleanMessageId),
        )
        return decode(MessageReactionResponse.serializer(), body)
    }

    override suspend fun listDirectMessages(
        peerIdentity: String,
        before: String?,
        limit: Int,
        bearerToken: String,
    ): DirectMessageListResponse {
        require(peerIdentity.isNotBlank()) { "Peer identity must not be blank" }
        val cleanToken = bearerToken.trim()
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }
        val boundedLimit = limit.coerceIn(1, 100)
        val urlBuilder = buildUrl("api", "v1", "direct-messages", peerIdentity)
            .newBuilder()
            .addQueryParameter("limit", boundedLimit.toString())
        before?.trim()?.takeIf { it.isNotEmpty() }?.let {
            urlBuilder.addQueryParameter("before", it)
        }
        val request = Request.Builder()
            .url(urlBuilder.build())
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .get()
            .build()
        val body = execute(request, cleanToken)
        return decode(DirectMessageListResponse.serializer(), body)
    }

    override suspend fun getDirectReadCursor(
        peerIdentity: String,
        bearerToken: String,
    ): DirectReadCursorResponse {
        require(peerIdentity.isNotBlank()) { "Peer identity must not be blank" }
        val cleanToken = bearerToken.trim()
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }
        val request = Request.Builder()
            .url(buildUrl("api", "v1", "direct-messages", peerIdentity, "read-cursor"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .get()
            .build()
        val body = execute(request, cleanToken)
        return decode(DirectReadCursorResponse.serializer(), body)
    }

    override suspend fun putDirectReadCursor(
        peerIdentity: String,
        request: SetReadCursorRequest,
        bearerToken: String,
    ): DirectReadCursorResponse {
        require(peerIdentity.isNotBlank()) { "Peer identity must not be blank" }
        require(request.lastReadMessageId.isNotBlank()) { "lastReadMessageId must not be blank" }
        val cleanToken = bearerToken.trim()
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }
        val encoded = json.encodeToString(SetReadCursorRequest.serializer(), request)
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "direct-messages", peerIdentity, "read-cursor"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .put(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        val body = execute(httpRequest, cleanToken)
        return decode(DirectReadCursorResponse.serializer(), body)
    }

    override suspend fun setChannelTyping(
        channelId: String,
        isTyping: Boolean,
        bearerToken: String,
    ): TypingStatusResponse {
        val cleanChannelId = channelId.trim()
        require(cleanChannelId.isNotEmpty()) { "Channel id must not be blank" }
        val cleanToken = bearerToken.trim()
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }
        val encoded = json.encodeToString(SetTypingRequest.serializer(), SetTypingRequest(isTyping = isTyping))
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "channels", cleanChannelId, "typing"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Authorization", "Bearer $cleanToken")
            .post(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        val body = execute(httpRequest, cleanToken)
        return decode(TypingStatusResponse.serializer(), body)
    }

    override suspend fun setDirectTyping(
        peerIdentity: String,
        isTyping: Boolean,
        bearerToken: String,
        selfIdentity: String?,
    ): TypingStatusResponse {
        val cleanPeer = peerIdentity.trim()
        require(cleanPeer.isNotEmpty()) { "Peer identity must not be blank" }
        val cleanToken = bearerToken.trim()
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }
        val resolvedSelf = selfIdentity?.trim()?.takeIf { it.isNotEmpty() }
            ?: extractJwtSubjectClaim(cleanToken)
        require(resolvedSelf == null || cleanPeer != resolvedSelf) {
            "Cannot send direct typing indicator to yourself"
        }
        val encoded = json.encodeToString(SetTypingRequest.serializer(), SetTypingRequest(isTyping = isTyping))
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "direct-messages", cleanPeer, "typing"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .post(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        val extraRedactions = listOfNotNull(cleanPeer, resolvedSelf)
        val body = execute(httpRequest, redactSecret = cleanToken, extraSecrets = extraRedactions)
        return decode(TypingStatusResponse.serializer(), body)
    }

    override suspend fun listChannelLiveStreams(
        channelId: String,
        bearerToken: String?,
    ): ChannelLiveResponse {
        require(channelId.isNotBlank()) { "Channel id must not be blank" }
        val cleanToken = bearerToken?.trim()?.takeIf { it.isNotEmpty() }
        val reqBuilder = Request.Builder()
            .url(buildUrl("api", "v1", "channels", channelId, "live"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .get()
        cleanToken?.let { reqBuilder.header("Authorization", "Bearer $it") }
        val body = execute(reqBuilder.build(), cleanToken)
        return decode(ChannelLiveResponse.serializer(), body)
    }

    override suspend fun requestLiveStreamToken(
        channelId: String,
        bearerToken: String,
        request: LiveStreamTokenRequest,
    ): LiveStreamTokenResponse {
        require(channelId.isNotBlank()) { "Channel id must not be blank" }
        val cleanToken = bearerToken.trim()
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }
        val encoded = json.encodeToString(LiveStreamTokenRequest.serializer(), request)
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "channels", channelId, "live", "token"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .post(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        val body = execute(httpRequest, redactSecret = cleanToken)
        return decode(LiveStreamTokenResponse.serializer(), body)
    }

    override suspend fun listMediaNodes(
        adminBearerToken: String?,
    ): List<MediaNodeSummary> {
        val cleanToken = adminBearerToken?.trim()?.takeIf { it.isNotEmpty() }
        val reqBuilder = Request.Builder()
            .url(buildUrl("api", "v1", "admin", "nodes"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .get()
        cleanToken?.let { reqBuilder.header("Authorization", "Bearer $it") }
        val body = execute(reqBuilder.build(), redactSecret = cleanToken)
        return decode(MediaNodeListResponse.serializer(), body).items
    }

    override suspend fun updateChannel(
        id: String,
        request: UpdateChannelRequest,
        adminBearerToken: String?,
    ): Channel {
        require(id.isNotBlank()) { "Channel id must not be blank" }
        val cleanToken = adminBearerToken?.trim()?.takeIf { it.isNotEmpty() }
        val encoded = json.encodeToString(UpdateChannelRequest.serializer(), request)
        val url = if (cleanToken != null) {
            buildUrl("api", "v1", "admin", "channels", id)
        } else {
            buildUrl("api", "v1", "channels", id)
        }
        val reqBuilder = Request.Builder()
            .url(url)
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .patch(encoded.toRequestBody(JSON_MEDIA_TYPE))
        cleanToken?.let { reqBuilder.header("Authorization", "Bearer $it") }
        val body = execute(reqBuilder.build(), redactSecret = cleanToken)
        return decode(Channel.serializer(), body)
    }

    override suspend fun createWhipIngress(
        channelId: String,
        bearerToken: String,
        request: CreateWhipIngressRequest,
    ): CreateWhipIngressResponse {
        require(channelId.isNotBlank()) { "Channel id must not be blank" }
        val cleanToken = bearerToken.trim()
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }
        val trimmedTitle = request.title?.trim()?.takeIf { it.isNotEmpty() }
        if (trimmedTitle != null) {
            val codePointCount = trimmedTitle.codePointCount(0, trimmedTitle.length)
            require(codePointCount <= CreateWhipIngressRequest.MAX_TITLE_CODE_POINTS) {
                "Stream title must be at most ${CreateWhipIngressRequest.MAX_TITLE_CODE_POINTS} characters"
            }
        }
        val cleanPassword = request.password?.takeIf { it.isNotEmpty() }
        val sanitizedRequest = CreateWhipIngressRequest(
            title = trimmedTitle,
            preset = request.preset ?: LiveStreamPreset.BYPASS,
            password = cleanPassword,
        )
        val encoded = json.encodeToString(CreateWhipIngressRequest.serializer(), sanitizedRequest)
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "channels", channelId, "live", "whip"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .post(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        val body = execute(
            request = httpRequest,
            redactSecret = cleanToken,
            extraSecrets = listOfNotNull(cleanPassword),
        )
        return decode(CreateWhipIngressResponse.serializer(), body)
    }

    override suspend fun deleteWhipIngress(
        channelId: String,
        bearerToken: String,
        ingressId: String,
    ): DeleteWhipIngressResponse {
        require(channelId.isNotBlank()) { "Channel id must not be blank" }
        require(ingressId.isNotBlank()) { "Ingress id must not be blank" }
        val cleanToken = bearerToken.trim()
        require(cleanToken.isNotEmpty()) { "Bearer token must not be blank" }
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "channels", channelId, "live", "whip", ingressId))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Authorization", "Bearer $cleanToken")
            .delete()
            .build()
        val body = execute(httpRequest, cleanToken)
        return decode(DeleteWhipIngressResponse.serializer(), body)
    }

    override suspend fun moveChannelParticipant(
        sourceChannelId: String,
        identity: String,
        request: MoveChannelParticipantRequest,
        joinJwt: String,
    ): MoveChannelParticipantResponse {
        require(sourceChannelId.isNotBlank()) { "Source channel id must not be blank" }
        require(identity.isNotBlank()) { "Participant identity must not be blank" }
        require(identity.codePointCount(0, identity.length) <= MoveChannelParticipantRequest.MAX_IDENTITY_CODE_POINTS) {
            "Participant identity must be at most ${MoveChannelParticipantRequest.MAX_IDENTITY_CODE_POINTS} characters"
        }
        require(request.targetChannelId.isNotBlank()) { "Target channel id must not be blank" }
        val cleanToken = joinJwt.trim()
        require(cleanToken.isNotEmpty()) { "Join JWT must not be blank" }
        val trimmedReason = request.reason?.trim()?.takeIf { it.isNotEmpty() }
        if (trimmedReason != null) {
            require(trimmedReason.codePointCount(0, trimmedReason.length) <= MoveChannelParticipantRequest.MAX_REASON_CODE_POINTS) {
                "Move reason must be at most ${MoveChannelParticipantRequest.MAX_REASON_CODE_POINTS} characters"
            }
        }
        val cleanPassword = request.password?.takeIf { it.isNotEmpty() }
        val sanitizedRequest = MoveChannelParticipantRequest(
            targetChannelId = request.targetChannelId.trim(),
            reason = trimmedReason,
            password = cleanPassword,
        )
        val encoded = json.encodeToString(MoveChannelParticipantRequest.serializer(), sanitizedRequest)
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "channels", sourceChannelId, "participants", identity, "move"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .post(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        val body = execute(
            request = httpRequest,
            redactSecret = cleanToken,
            extraSecrets = listOfNotNull(cleanPassword),
        )
        return decode(MoveChannelParticipantResponse.serializer(), body)
    }

    override suspend fun adminMoveParticipant(
        roomName: String,
        identity: String,
        request: AdminMoveRequest,
        adminBearerToken: String,
    ): MoveChannelParticipantResponse {
        require(roomName.isNotBlank()) { "Room name must not be blank" }
        require(identity.isNotBlank()) { "Participant identity must not be blank" }
        require(identity.codePointCount(0, identity.length) <= MoveChannelParticipantRequest.MAX_IDENTITY_CODE_POINTS) {
            "Participant identity must be at most ${MoveChannelParticipantRequest.MAX_IDENTITY_CODE_POINTS} characters"
        }
        require(request.targetChannelId.isNotBlank()) { "Target channel id must not be blank" }
        val cleanToken = adminBearerToken.trim()
        require(cleanToken.isNotEmpty()) { "Admin bearer token must not be blank" }
        val trimmedReason = request.reason?.trim()?.takeIf { it.isNotEmpty() }
        if (trimmedReason != null) {
            require(trimmedReason.codePointCount(0, trimmedReason.length) <= MoveChannelParticipantRequest.MAX_REASON_CODE_POINTS) {
                "Move reason must be at most ${MoveChannelParticipantRequest.MAX_REASON_CODE_POINTS} characters"
            }
        }
        val sanitizedRequest = AdminMoveRequest(
            targetChannelId = request.targetChannelId.trim(),
            reason = trimmedReason,
        )
        val encoded = json.encodeToString(AdminMoveRequest.serializer(), sanitizedRequest)
        val httpRequest = Request.Builder()
            .url(buildUrl("api", "v1", "admin", "rooms", roomName, "participants", identity, "move"))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-store")
            .header("Authorization", "Bearer $cleanToken")
            .post(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        val body = execute(httpRequest, redactSecret = cleanToken)
        return decode(MoveChannelParticipantResponse.serializer(), body)
    }

    internal fun buildEventStreamRequest(
        lastEventId: String?,
        types: List<String>,
        bearerToken: String?,
    ): Request {
        val urlBuilder = parsedBaseUrl.newBuilder()
            .addPathSegment("api")
            .addPathSegment("v1")
            .addPathSegment("events")
        val cleanTypes = types.map { it.trim() }.filter { it.isNotEmpty() }
        if (cleanTypes.isNotEmpty()) {
            urlBuilder.addQueryParameter("types", cleanTypes.joinToString(","))
        }
        val reqBuilder = Request.Builder()
            .url(urlBuilder.build())
            .header("Accept", SSE_MEDIA_TYPE_VALUE)
            .header("Cache-Control", "no-cache")
            .get()
        lastEventId?.trim()?.takeIf { it.isNotEmpty() }?.let {
            reqBuilder.header("Last-Event-ID", it)
        }
        // Strictly send Bearer join JWT in Authorization header only (never URL query parameter).
        bearerToken?.trim()?.takeIf { it.isNotEmpty() }?.let {
            reqBuilder.header("Authorization", "Bearer $it")
        }
        return reqBuilder.build()
    }

    override fun streamEvents(
        lastEventId: String?,
        types: List<String>,
        bearerToken: String?,
    ): Flow<PublicEvent> = flow {
        val sseClient = client.newBuilder()
            .readTimeout(0, TimeUnit.MILLISECONDS)
            .build()

        val cleanToken = bearerToken?.trim()?.takeIf { it.isNotEmpty() }
        var cursor: String? = lastEventId?.takeIf { it.isNotBlank() }
        var attempt = 0

        while (currentCoroutineContext().isActive) {
            val request = buildEventStreamRequest(
                lastEventId = cursor,
                types = types,
                bearerToken = cleanToken,
            )

            var retryDelayMs = computeBackoffMs(attempt)
            try {
                val response = sseClient.newCall(request).await()
                response.use { res ->
                    if (!res.isSuccessful) {
                        val rawBody = res.body?.string().orEmpty()
                        throw MumboApiException.HttpError(
                            statusCode = res.code,
                            code = if (res.code == 404 || res.code == 405) "sse_unsupported" else "http_error",
                            detailMessage = scrubSecrets(
                                rawBody.ifBlank { res.message.ifBlank { "SSE request failed" } },
                                cleanToken,
                            ),
                        )
                    }
                    attempt = 0
                    val source = res.body?.source()
                        ?: throw MumboApiException.NetworkError("SSE response body was null")
                    val frameLines = mutableListOf<String>()
                    while (currentCoroutineContext().isActive) {
                        val line = source.readUtf8Line() ?: break
                        if (line.isEmpty()) {
                            val frame = parseSseEventLines(frameLines)
                            frameLines.clear()
                            if (frame != null) {
                                frame.retryMillis?.let { retryDelayMs = it.coerceIn(250L, MAX_SSE_BACKOFF_MS) }
                                if (frame.data.isNotBlank()) {
                                    val event = decode(PublicEvent.serializer(), frame.data)
                                    val isEphemeralPrivate = isEphemeralPrivateEvent(event)
                                    if (!isEphemeralPrivate) {
                                        // Preserve existing cursor when an SSE frame omits `id:` or emits private ephemeral events.
                                        frame.id?.takeIf { it.isNotBlank() && it != "0" }?.let { cursor = it }
                                        if (frame.id.isNullOrBlank() && cursor == null && event.id > 0L) {
                                            cursor = event.id.toString()
                                        }
                                    }
                                    emit(event)
                                } else {
                                    frame.id?.takeIf { it.isNotBlank() && it != "0" }?.let { cursor = it }
                                }
                            }
                        } else {
                            frameLines.add(line)
                        }
                    }
                    if (frameLines.isNotEmpty()) {
                        val trailing = parseSseEventLines(frameLines)
                        if (trailing != null && trailing.data.isNotBlank()) {
                            val event = decode(PublicEvent.serializer(), trailing.data)
                            if (!isEphemeralPrivateEvent(event)) {
                                trailing.id?.takeIf { it.isNotBlank() && it != "0" }?.let { cursor = it }
                                if (trailing.id.isNullOrBlank() && cursor == null && event.id > 0L) {
                                    cursor = event.id.toString()
                                }
                            }
                            emit(event)
                        }
                    }
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (httpErr: MumboApiException.HttpError) {
                // Server does not support SSE or rejected the request permanently: let caller fall back.
                if (httpErr.statusCode == 404 || httpErr.statusCode == 405 || httpErr.statusCode == 401 || httpErr.statusCode == 403) {
                    throw httpErr
                }
                attempt += 1
            } catch (_: IOException) {
                attempt += 1
            } catch (_: MumboApiException.NetworkError) {
                attempt += 1
            } catch (_: MumboApiException.DecodingError) {
                attempt += 1
            }

            if (!currentCoroutineContext().isActive) break
            delay(retryDelayMs)
        }
    }

    private suspend fun <T> get(
        responseSerializer: DeserializationStrategy<T>,
        vararg segments: String,
    ): T {
        val request = Request.Builder()
            .url(buildUrl(*segments))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .get()
            .build()
        val body = execute(request)
        return decode(responseSerializer, body)
    }

    private suspend fun <Req, Resp> post(
        requestSerializer: SerializationStrategy<Req>,
        requestBody: Req,
        responseSerializer: DeserializationStrategy<Resp>,
        vararg segments: String,
    ): Resp {
        val encoded = json.encodeToString(requestSerializer, requestBody)
        val request = Request.Builder()
            .url(buildUrl(*segments))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .post(encoded.toRequestBody(JSON_MEDIA_TYPE))
            .build()
        val body = execute(request)
        return decode(responseSerializer, body)
    }

    private suspend fun <Req, Resp> postWithTiming(
        requestSerializer: SerializationStrategy<Req>,
        requestBody: Req,
        responseSerializer: DeserializationStrategy<Resp>,
        bearerToken: String? = null,
        vararg segments: String,
    ): Pair<Resp, TokenServerTiming?> {
        val encoded = json.encodeToString(requestSerializer, requestBody)
        val cleanToken = bearerToken?.trim()?.takeIf { it.isNotEmpty() }
        val reqBuilder = Request.Builder()
            .url(buildUrl(*segments))
            .header("Accept", JSON_MEDIA_TYPE_VALUE)
            .post(encoded.toRequestBody(JSON_MEDIA_TYPE))
        if (cleanToken != null) {
            reqBuilder.header("Cache-Control", "no-store")
            reqBuilder.header("Authorization", "Bearer $cleanToken")
        }
        val call = client.newCall(reqBuilder.build())
        val response = call.await()
        val (rawBody, serverTiming) = response.use { res ->
            val bodyText = res.body?.string().orEmpty()
            if (!res.isSuccessful) {
                throw parseHttpError(res.code, res.message, bodyText, redactSecret = cleanToken)
            }
            val timingHeader = res.headers("Server-Timing")
                .takeIf { it.isNotEmpty() }
                ?.joinToString(", ")
            bodyText to TokenServerTiming.parse(timingHeader)
        }
        return decode(responseSerializer, rawBody) to serverTiming
    }

    override suspend fun getUserProfile(joinToken: String, userId: String): UserProfile {
        val cleanToken = joinToken.trim()
        val request = userRequest(cleanToken, userId, "profile")
        return decode(UserProfile.serializer(), execute(request, cleanToken))
    }

    override suspend fun getUserAvatar(joinToken: String, userId: String): ByteArray? {
        val cleanToken = joinToken.trim()
        val response = client.newCall(userRequest(cleanToken, userId, "avatar")).await()
        return response.use { res ->
            if (res.code == 404) return@use null
            if (!res.isSuccessful) {
                val rawBody = res.body?.byteStream()?.use { stream ->
                    readBoundedBytes(stream, MAX_ERROR_BODY_BYTES).toString(Charsets.UTF_8)
                }.orEmpty()
                throw parseHttpError(res.code, res.message, rawBody, cleanToken)
            }
            val contentType = res.header("Content-Type")
                ?.substringBefore(';')
                ?.trim()
                ?.lowercase(java.util.Locale.US)
                .orEmpty()
            if (contentType !in ALLOWED_AVATAR_MIME_TYPES) {
                throw MumboApiException.DecodingError("Unsupported avatar content type: $contentType")
            }
            try {
                res.body?.byteStream()?.use { readBoundedBytes(it, MAX_AVATAR_BYTES) }
            } catch (err: AttachmentSizeExceededException) {
                throw MumboApiException.NetworkError("Avatar response exceeds $MAX_AVATAR_BYTES byte cap", err)
            } catch (err: IOException) {
                throw MumboApiException.NetworkError(err.message ?: "Failed to read avatar body", err)
            }
        }
    }

    private fun userRequest(joinToken: String, userId: String, resource: String): Request {
        val cleanId = userId.trim()
        require(joinToken.isNotEmpty()) { "Join token must not be blank" }
        // OkHttp resolves dot segments, which would change the request path.
        require(cleanId.isNotEmpty() && cleanId != "." && cleanId != "..") { "Invalid user ID" }
        return Request.Builder()
            .url(buildUrl("api", "v1", "users", cleanId, resource))
            .header("Authorization", "Bearer $joinToken")
            .get()
            .build()
    }

    private fun buildUrl(vararg segments: String): HttpUrl {
        val builder = parsedBaseUrl.newBuilder()
        for (segment in segments) {
            builder.addPathSegment(segment)
        }
        return builder.build()
    }

    private suspend fun execute(
        request: Request,
        redactSecret: String? = null,
        extraSecrets: List<String> = emptyList(),
    ): String = executeWithClient(client, request, redactSecret, extraSecrets)

    private suspend fun executeWithClient(
        targetClient: OkHttpClient,
        request: Request,
        redactSecret: String? = null,
        extraSecrets: List<String> = emptyList(),
    ): String {
        val call = targetClient.newCall(request)
        val response = call.await()
        return response.use { res ->
            val rawBody = res.body?.string().orEmpty()
            if (!res.isSuccessful) {
                throw parseHttpError(res.code, res.message, rawBody, redactSecret, extraSecrets)
            }
            rawBody
        }
    }

    private fun parseHttpError(
        statusCode: Int,
        statusMessage: String,
        rawBody: String,
        redactSecret: String? = null,
        extraSecrets: List<String> = emptyList(),
    ): MumboApiException.HttpError {
        val parsed = runCatching {
            json.decodeFromString(ErrorResponse.serializer(), rawBody)
        }.getOrNull()
        if (parsed != null) {
            return MumboApiException.HttpError(
                statusCode = statusCode,
                code = scrubSecrets(parsed.error.code, redactSecret, extraSecrets),
                detailMessage = scrubSecrets(parsed.error.message, redactSecret, extraSecrets),
            )
        }
        val fallback = rawBody.ifBlank { statusMessage.ifBlank { "Unexpected HTTP error" } }
        return MumboApiException.HttpError(
            statusCode = statusCode,
            code = "http_error",
            detailMessage = scrubSecrets(fallback, redactSecret, extraSecrets),
        )
    }

    private class AttachmentSizeExceededException : IOException()

    private fun decodeServerInfo(rawBody: String): ServerInfo {
        return try {
            json.decodeFromString(ServerInfo.serializer(), rawBody)
        } catch (err: SerializationException) {
            val obj = try {
                json.parseToJsonElement(rawBody) as? JsonObject
            } catch (_: SerializationException) {
                null
            } catch (_: IllegalArgumentException) {
                null
            }
            val existing = obj?.get("livekit_url")
            if (obj != null && (existing == null || existing is JsonNull)) {
                val patched = JsonObject(obj + ("livekit_url" to JsonPrimitive("")))
                try {
                    json.decodeFromJsonElement(ServerInfo.serializer(), patched)
                } catch (retryErr: SerializationException) {
                    throw MumboApiException.DecodingError(retryErr.message ?: "Invalid JSON", retryErr)
                } catch (retryErr: IllegalArgumentException) {
                    throw MumboApiException.DecodingError(retryErr.message ?: "Malformed JSON", retryErr)
                }
            } else {
                throw MumboApiException.DecodingError(err.message ?: "Invalid JSON", err)
            }
        } catch (err: IllegalArgumentException) {
            throw MumboApiException.DecodingError(err.message ?: "Malformed JSON", err)
        }
    }

    private fun <T> decode(deserializer: DeserializationStrategy<T>, rawBody: String): T {
        return try {
            json.decodeFromString(deserializer, rawBody)
        } catch (err: SerializationException) {
            throw MumboApiException.DecodingError(err.message ?: "Invalid JSON", err)
        } catch (err: IllegalArgumentException) {
            throw MumboApiException.DecodingError(err.message ?: "Malformed JSON", err)
        }
    }

    private suspend fun Call.await(): Response = suspendCancellableCoroutine { continuation ->
        continuation.invokeOnCancellation { cancel() }
        enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) {
                if (continuation.isCancelled) return
                continuation.resumeWithException(
                    MumboApiException.NetworkError(e.message ?: "I/O failure", e),
                )
            }

            override fun onResponse(call: Call, response: Response) {
                if (continuation.isCancelled) {
                    response.close()
                    return
                }
                continuation.resume(response)
            }
        })
    }

    companion object {
        private const val JSON_MEDIA_TYPE_VALUE = "application/json"
        private const val SSE_MEDIA_TYPE_VALUE = "text/event-stream"
        private const val INITIAL_SSE_BACKOFF_MS = 1_000L
        private const val MAX_SSE_BACKOFF_MS = 30_000L
        private const val MAX_ERROR_BODY_BYTES = 64 * 1024
        private const val MAX_AVATAR_BYTES = 8 * 1024 * 1024
        private val ALLOWED_AVATAR_MIME_TYPES = setOf("image/png", "image/jpeg", "image/webp")
        internal const val SFU_PREWARM_TIMEOUT_MS = 2_000
        const val HEALTHZ_PROBE_TIMEOUT_MS = 2_500L
        private val JSON_MEDIA_TYPE = JSON_MEDIA_TYPE_VALUE.toMediaType()
        private val JWT_TOKEN_REGEX = Regex("eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+")
        private val SESSION_TOKEN_REGEX = Regex("mb[sr]_[A-Za-z0-9_-]+")

        /**
         * Validated SFU endpoint coordinates with path, query, fragment, and userinfo stripped.
         */
        data class SfuPrewarmTarget(
            val scheme: String,
            val host: String,
            val port: Int,
            val useTls: Boolean,
        )

        /**
         * Validates [rawUrl] for bounded DNS/TLS pre-warming. Accepts only `ws://`, `wss://`,
         * `http://`, and `https://` without userinfo (`@`), backslashes, whitespace, control
         * characters, or invalid ports.
         */
        fun parseSfuPrewarmTarget(rawUrl: String): SfuPrewarmTarget? {
            val trimmed = rawUrl.trim()
            if (trimmed.isEmpty() || trimmed.contains('\\')) return null
            if (trimmed.any { it.isWhitespace() || it.isISOControl() }) return null
            val schemeSep = trimmed.indexOf("://")
            if (schemeSep <= 0) return null
            val afterScheme = trimmed.substring(schemeSep + 3)
            val authorityEnd = afterScheme.indexOfFirst { it == '/' || it == '?' || it == '#' }
                .takeIf { it >= 0 } ?: afterScheme.length
            val authority = afterScheme.substring(0, authorityEnd)
            if (authority.isEmpty() || authority.contains('@')) return null
            val uri = try {
                URI(trimmed)
            } catch (_: IllegalArgumentException) {
                return null
            } catch (_: java.net.URISyntaxException) {
                return null
            }
            if (uri.rawUserInfo != null) return null
            val scheme = uri.scheme?.lowercase(java.util.Locale.US) ?: return null
            if (scheme != "ws" && scheme != "wss" && scheme != "http" && scheme != "https") {
                return null
            }
            val host = uri.host?.lowercase(java.util.Locale.US)?.takeIf { it.isNotEmpty() }
                ?: return null
            val useTls = scheme == "wss" || scheme == "https"
            val port = when (val explicitPort = uri.port) {
                -1 -> if (useTls) 443 else 80
                in 1..65535 -> explicitPort
                else -> return null
            }
            return SfuPrewarmTarget(
                scheme = scheme,
                host = host,
                port = port,
                useTls = useTls,
            )
        }

        /**
         * Best-effort bounded DNS + TCP (and TLS handshake for `wss`/`https`) pre-warm.
         * Never sends HTTP requests, query strings, or auth credentials, and returns `false`
         * on invalid URLs or network errors while preserving coroutine cancellation.
         */
        suspend fun prewarmSfuEndpoint(
            livekitUrl: String,
            timeoutMs: Int = SFU_PREWARM_TIMEOUT_MS,
        ): Boolean {
            val target = parseSfuPrewarmTarget(livekitUrl) ?: return false
            val boundedTimeout = timeoutMs.coerceIn(100, 10_000)
            return withContext(Dispatchers.IO) {
                var rawSocket: Socket? = null
                var tlsSocket: SSLSocket? = null
                try {
                    currentCoroutineContext().ensureActive()
                    val resolved = InetAddress.getByName(target.host)
                    currentCoroutineContext().ensureActive()
                    val socket = Socket()
                    rawSocket = socket
                    socket.soTimeout = boundedTimeout
                    socket.connect(InetSocketAddress(resolved, target.port), boundedTimeout)
                    if (target.useTls) {
                        currentCoroutineContext().ensureActive()
                        val sslFactory = SSLSocketFactory.getDefault() as SSLSocketFactory
                        val wrapped = sslFactory.createSocket(
                            socket,
                            target.host,
                            target.port,
                            true,
                        ) as SSLSocket
                        tlsSocket = wrapped
                        wrapped.soTimeout = boundedTimeout
                        wrapped.startHandshake()
                    }
                    true
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (_: Throwable) {
                    false
                } finally {
                    try {
                        tlsSocket?.close()
                    } catch (_: Throwable) {
                    }
                    try {
                        rawSocket?.close()
                    } catch (_: Throwable) {
                    }
                }
            }
        }

        private fun scrubSecrets(
            text: String,
            secret: String?,
            extraSecrets: List<String> = emptyList(),
        ): String {
            var cleaned = text
            val trimmed = secret?.trim()
            if (!trimmed.isNullOrEmpty()) {
                cleaned = cleaned.replace(trimmed, "<redacted>")
            }
            for (extra in extraSecrets) {
                val candidate = extra.trim()
                if (candidate.isNotEmpty()) {
                    cleaned = cleaned.replace(candidate, "<redacted>")
                }
            }
            return SESSION_TOKEN_REGEX.replace(
                JWT_TOKEN_REGEX.replace(cleaned, "<redacted>"),
                "<redacted>",
            )
        }

        private fun sanitizeMultipartFilename(raw: String, defaultName: String = "image.jpg"): String {
            val cleaned = raw
                .substringAfterLast('/')
                .substringAfterLast('\\')
                .replace("\"", "_")
                .replace("\r", "")
                .replace("\n", "")
                .trim()
            return cleaned.ifEmpty { defaultName }
        }

        private fun readBoundedBytes(stream: InputStream, maxBytes: Int): ByteArray {
            val output = ByteArrayOutputStream(minOf(maxBytes, 16 * 1024))
            val buffer = ByteArray(8192)
            var total = 0
            while (true) {
                val read = stream.read(buffer)
                if (read < 0) break
                total += read
                if (total > maxBytes) {
                    throw AttachmentSizeExceededException()
                }
                output.write(buffer, 0, read)
            }
            return output.toByteArray()
        }

        /**
         * Parses raw SSE lines (for a single event block separated by a blank line) into a
         * structured [SseEventFrame]. Comment lines starting with `:` are ignored.
         */
        internal fun parseSseEventLines(lines: List<String>): SseEventFrame? {
            if (lines.isEmpty()) return null
            var id: String? = null
            var event: String? = null
            var retryMillis: Long? = null
            val dataLines = mutableListOf<String>()

            for (line in lines) {
                if (line.startsWith(":")) continue
                val colonIndex = line.indexOf(':')
                val field = if (colonIndex >= 0) line.substring(0, colonIndex) else line
                val rawValue = if (colonIndex >= 0) line.substring(colonIndex + 1) else ""
                val value = if (rawValue.startsWith(" ")) rawValue.substring(1) else rawValue
                when (field) {
                    "id" -> if (!value.contains('\u0000')) id = value
                    "event" -> event = value
                    "data" -> dataLines.add(value)
                    "retry" -> retryMillis = value.trim().toLongOrNull()
                }
            }

            if (dataLines.isEmpty() && id == null && event == null && retryMillis == null) {
                return null
            }
            return SseEventFrame(
                id = id,
                event = event,
                data = dataLines.joinToString("\n"),
                retryMillis = retryMillis,
            )
        }

        /**
         * Returns `true` for ephemeral private/transient SSE events that must never advance the
         * public `Last-Event-ID` replay cursor (`direct_message_created`, direct
         * `read_cursor_updated`, and all `typing_updated` frames).
         */
        internal fun isEphemeralPrivateEvent(event: PublicEvent): Boolean =
            event.type == PublicEvent.TYPE_DIRECT_MESSAGE_CREATED ||
                event.type == PublicEvent.TYPE_DIRECT_MESSAGE_UPDATED ||
                event.type == PublicEvent.TYPE_DIRECT_MESSAGE_EDITED ||
                event.type == PublicEvent.TYPE_DIRECT_MESSAGE_DELETED ||
                event.type == PublicEvent.TYPE_TYPING_UPDATED ||
                (event.type == PublicEvent.TYPE_READ_CURSOR_UPDATED && event.readCursor?.scope == "direct") ||
                (event.type == PublicEvent.TYPE_MESSAGE_REACTIONS_UPDATED && event.reaction?.scope == "direct")

        /**
         * Best-effort extraction of the `sub` claim from a JWT payload without signature
         * verification, strictly for client-side self-DM typing rejection. Pure Kotlin
         * implementation to stay compatible with Android `minSdk = 24`.
         */
        private fun extractJwtSubjectClaim(token: String): String? {
            val parts = token.split('.')
            if (parts.size != 3) return null
            val payloadBytes = decodeBase64Url(parts[1]) ?: return null
            val payloadJson = runCatching {
                defaultJson().decodeFromString(
                    kotlinx.serialization.json.JsonObject.serializer(),
                    payloadBytes.decodeToString(),
                )
            }.getOrNull() ?: return null
            val subElement = payloadJson["sub"] as? kotlinx.serialization.json.JsonPrimitive ?: return null
            return if (subElement.isString) subElement.content.trim().takeIf { it.isNotEmpty() } else null
        }

        private fun decodeBase64Url(encoded: String): ByteArray? {
            if (encoded.isEmpty()) return null
            val out = ByteArrayOutputStream((encoded.length * 3) / 4 + 1)
            var buffer = 0
            var bits = 0
            for (ch in encoded) {
                val value = when (ch) {
                    in 'A'..'Z' -> ch - 'A'
                    in 'a'..'z' -> ch - 'a' + 26
                    in '0'..'9' -> ch - '0' + 52
                    '-', '+' -> 62
                    '_', '/' -> 63
                    '=' -> break
                    else -> return null
                }
                buffer = (buffer shl 6) or value
                bits += 6
                if (bits >= 8) {
                    bits -= 8
                    out.write((buffer shr bits) and 0xFF)
                }
            }
            return out.toByteArray()
        }

        internal fun computeBackoffMs(attempt: Int): Long {
            val clampedShift = attempt.coerceIn(0, 5)
            val delay = INITIAL_SSE_BACKOFF_MS * (1L shl clampedShift)
            return delay.coerceAtMost(MAX_SSE_BACKOFF_MS)
        }

        @OptIn(ExperimentalSerializationApi::class)
        fun defaultJson(): Json = Json {
            ignoreUnknownKeys = true
            encodeDefaults = true
            explicitNulls = false
        }

        private val sharedPooledHttpClient: OkHttpClient by lazy {
            OkHttpClient.Builder()
                .connectTimeout(10, TimeUnit.SECONDS)
                .readTimeout(15, TimeUnit.SECONDS)
                .writeTimeout(15, TimeUnit.SECONDS)
                .build()
        }

        private val sharedHealthzProbeClient: OkHttpClient by lazy {
            sharedPooledHttpClient.newBuilder()
                .callTimeout(HEALTHZ_PROBE_TIMEOUT_MS, TimeUnit.MILLISECONDS)
                .cookieJar(CookieJar.NO_COOKIES)
                .build()
        }

        /**
         * Returns the process-wide pooled [OkHttpClient] shared across probes and default
         * API clients so `1 Hz` `/healthz` ticks reuse keep-alive connections without
         * allocating a fresh connection pool or dispatcher per probe.
         */
        fun sharedHttpClient(): OkHttpClient = sharedPooledHttpClient

        fun defaultHttpClient(): OkHttpClient = OkHttpClient.Builder()
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(15, TimeUnit.SECONDS)
            .writeTimeout(15, TimeUnit.SECONDS)
            .build()
    }
}
