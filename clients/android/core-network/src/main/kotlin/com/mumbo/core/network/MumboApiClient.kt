package com.mumbo.core.network

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.serialization.DeserializationStrategy
import kotlinx.serialization.SerializationException
import kotlinx.serialization.SerializationStrategy
import kotlinx.serialization.json.Json
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import java.io.IOException
import java.util.concurrent.TimeUnit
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
    ) : MumboApiException("HTTP $statusCode ($code): $detailMessage")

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
    suspend fun getServerInfo(): ServerInfo
    suspend fun listChannels(): List<Channel>
    suspend fun createChannel(request: CreateChannelRequest): Channel
    suspend fun deleteChannel(id: String)
    suspend fun createChannelToken(channelId: String, request: CreateTokenRequest): JoinTokenResponse
    suspend fun listPresence(): List<PresenceParticipant>

    /**
     * Subscribes to the real-time Server-Sent Events stream at `GET /api/v1/events`.
     * Implementations should reconnect with exponential backoff and send `Last-Event-ID`.
     */
    fun streamEvents(
        lastEventId: String? = null,
        types: List<String> = emptyList(),
    ): Flow<PublicEvent> = emptyFlow()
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

    override suspend fun healthz(): HealthResponse {
        return get(HealthResponse.serializer(), "healthz")
    }

    override suspend fun getServerInfo(): ServerInfo {
        return get(ServerInfo.serializer(), "api", "v1", "server")
    }

    override suspend fun listChannels(): List<Channel> {
        return get(ChannelListResponse.serializer(), "api", "v1", "channels").channels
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
    ): JoinTokenResponse {
        require(channelId.isNotBlank()) { "Channel id must not be blank" }
        return post(
            requestSerializer = CreateTokenRequest.serializer(),
            requestBody = request,
            responseSerializer = JoinTokenResponse.serializer(),
            "api",
            "v1",
            "channels",
            channelId,
            "token",
        )
    }

    override suspend fun listPresence(): List<PresenceParticipant> {
        return get(PresenceResponse.serializer(), "api", "v1", "presence").participants
    }

    override fun streamEvents(
        lastEventId: String?,
        types: List<String>,
    ): Flow<PublicEvent> = flow {
        val sseClient = client.newBuilder()
            .readTimeout(0, TimeUnit.MILLISECONDS)
            .build()

        var cursor: String? = lastEventId?.takeIf { it.isNotBlank() }
        var attempt = 0

        while (currentCoroutineContext().isActive) {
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
            cursor?.let { reqBuilder.header("Last-Event-ID", it) }

            var retryDelayMs = computeBackoffMs(attempt)
            try {
                val response = sseClient.newCall(reqBuilder.build()).await()
                response.use { res ->
                    if (!res.isSuccessful) {
                        val rawBody = res.body?.string().orEmpty()
                        throw MumboApiException.HttpError(
                            statusCode = res.code,
                            code = if (res.code == 404 || res.code == 405) "sse_unsupported" else "http_error",
                            detailMessage = rawBody.ifBlank { res.message.ifBlank { "SSE request failed" } },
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
                                frame.id?.takeIf { it.isNotBlank() }?.let { cursor = it }
                                if (frame.data.isNotBlank()) {
                                    val event = decode(PublicEvent.serializer(), frame.data)
                                    if (cursor == null) {
                                        cursor = event.id.toString()
                                    }
                                    emit(event)
                                }
                            }
                        } else {
                            frameLines.add(line)
                        }
                    }
                    if (frameLines.isNotEmpty()) {
                        val trailing = parseSseEventLines(frameLines)
                        if (trailing != null && trailing.data.isNotBlank()) {
                            trailing.id?.takeIf { it.isNotBlank() }?.let { cursor = it }
                            val event = decode(PublicEvent.serializer(), trailing.data)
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

    private fun buildUrl(vararg segments: String): HttpUrl {
        val builder = parsedBaseUrl.newBuilder()
        for (segment in segments) {
            builder.addPathSegment(segment)
        }
        return builder.build()
    }

    private suspend fun execute(request: Request): String {
        val call = client.newCall(request)
        val response = call.await()
        return response.use { res ->
            val rawBody = res.body?.string().orEmpty()
            if (!res.isSuccessful) {
                val parsed = runCatching {
                    json.decodeFromString(ErrorResponse.serializer(), rawBody)
                }.getOrNull()
                if (parsed != null) {
                    throw MumboApiException.HttpError(
                        statusCode = res.code,
                        code = parsed.error.code,
                        detailMessage = parsed.error.message,
                    )
                }
                throw MumboApiException.HttpError(
                    statusCode = res.code,
                    code = "http_error",
                    detailMessage = rawBody.ifBlank { res.message.ifBlank { "Unexpected HTTP error" } },
                )
            }
            rawBody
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
        private val JSON_MEDIA_TYPE = JSON_MEDIA_TYPE_VALUE.toMediaType()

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

        internal fun computeBackoffMs(attempt: Int): Long {
            val clampedShift = attempt.coerceIn(0, 5)
            val delay = INITIAL_SSE_BACKOFF_MS * (1L shl clampedShift)
            return delay.coerceAtMost(MAX_SSE_BACKOFF_MS)
        }

        fun defaultJson(): Json = Json {
            ignoreUnknownKeys = true
            encodeDefaults = true
        }

        fun defaultHttpClient(): OkHttpClient = OkHttpClient.Builder()
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(15, TimeUnit.SECONDS)
            .writeTimeout(15, TimeUnit.SECONDS)
            .build()
    }
}
