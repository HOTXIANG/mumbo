package com.mumbo.core.network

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
        private val JSON_MEDIA_TYPE = JSON_MEDIA_TYPE_VALUE.toMediaType()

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
