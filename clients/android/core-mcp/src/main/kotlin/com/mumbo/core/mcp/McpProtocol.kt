package com.mumbo.core.mcp

import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.descriptors.SerialDescriptor
import kotlinx.serialization.descriptors.buildClassSerialDescriptor
import kotlinx.serialization.descriptors.element
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.JsonDecoder
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonEncoder
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put

/** Supported Model Context Protocol specification version. */
const val MCP_PROTOCOL_VERSION: String = "2025-03-26"

/** JSON-RPC protocol version required by MCP. */
const val JSONRPC_VERSION: String = "2.0"

/** Default loopback HTTP port for Android debug MCP bridge (`adb forward tcp:8083 tcp:8083`). */
const val DEFAULT_ANDROID_DEBUG_HTTP_PORT: Int = 8083

/** Maximum number of events retained in the FIFO diagnostic ring buffer. */
const val MAX_EVENT_LOG_CAPACITY: Int = 256

/** Maximum number of entries retained in the FIFO diagnostics log ring buffer. */
const val MAX_DIAGNOSTICS_LOG_CAPACITY: Int = 512

/** Default maximum number of events returned by `client_list_events`. */
const val DEFAULT_EVENT_LIMIT: Int = 50

/** Number of logarithmic buckets in audio callback latency histograms. */
const val AUDIO_HEALTH_BUCKET_COUNT: Int = 32

/** Default bidirectional audio callback stall threshold in milliseconds (5s). */
const val DEFAULT_WATCHDOG_STALL_THRESHOLD_MS: Long = 5000L

// JSON-RPC 2.0 error codes.
const val ERR_PARSE_ERROR: Int = -32700
const val ERR_INVALID_REQUEST: Int = -32600
const val ERR_METHOD_NOT_FOUND: Int = -32601
const val ERR_INVALID_PARAMS: Int = -32602
const val ERR_INTERNAL_ERROR: Int = -32603

@Serializable
data class JsonRpcError(
    val code: Int,
    val message: String,
    val data: JsonElement? = null,
)

@Serializable
data class JsonRpcRequest(
    val jsonrpc: String = JSONRPC_VERSION,
    val id: JsonElement? = null,
    val method: String,
    val params: JsonObject? = null,
)

@Serializable
data class JsonRpcResponse(
    val jsonrpc: String = JSONRPC_VERSION,
    val id: JsonElement = kotlinx.serialization.json.JsonNull,
    val result: JsonElement? = null,
    val error: JsonRpcError? = null,
)

@Serializable
data class McpToolDefinition(
    val name: String,
    val description: String? = null,
    val inputSchema: JsonObject,
)

@Serializable
data class McpResourceDefinition(
    val uri: String,
    val name: String,
    val mimeType: String? = null,
    val description: String? = null,
)

@Serializable
data class McpPromptArgument(
    val name: String,
    val description: String? = null,
    val required: Boolean = false,
)

@Serializable
data class McpPromptDefinition(
    val name: String,
    val description: String? = null,
    val arguments: List<McpPromptArgument> = emptyList(),
)

@Serializable
data class McpContentBlock(
    val type: String = "text",
    val text: String,
)

@Serializable
data class McpToolResult(
    val content: List<McpContentBlock>,
    val structuredContent: JsonElement? = null,
    val isError: Boolean? = null,
)

@Serializable
data class McpServerInfo(
    val name: String,
    val version: String,
)

@Serializable
data class McpInitializeResult(
    val protocolVersion: String = MCP_PROTOCOL_VERSION,
    val capabilities: JsonObject,
    val serverInfo: McpServerInfo,
    val instructions: String? = null,
)

/** Speaking state matching `protocol/mcp.yaml` and Rust/Web/Apple clients. */
@Serializable
enum class TalkingState {
    @SerialName("passive")
    PASSIVE,

    @SerialName("talking")
    TALKING,
}

/** Participant model tracked in client debug state. */
@Serializable
data class McpParticipant(
    val id: String,
    @SerialName("display_name")
    val displayName: String,
    @SerialName("channel_id")
    val channelId: String,
    @SerialName("is_muted")
    val isMuted: Boolean = false,
    @SerialName("is_deafened")
    val isDeafened: Boolean = false,
    @SerialName("talking_state")
    val talkingState: TalkingState = TalkingState.PASSIVE,
)

/**
 * Voice transport connection state aligned with Rust `VoiceConnectionState` and
 * Web `WebConnectionState`, serialized using a `"status"` discriminator field.
 */
@Serializable(with = McpConnectionStateSerializer::class)
sealed class McpConnectionState {
    data object Disconnected : McpConnectionState()
    data class Connecting(val roomName: String) : McpConnectionState()
    data class Connected(val roomName: String) : McpConnectionState()
    data class Failed(val message: String) : McpConnectionState()
}

object McpConnectionStateSerializer : KSerializer<McpConnectionState> {
    override val descriptor: SerialDescriptor = buildClassSerialDescriptor("McpConnectionState") {
        element<String>("status")
        element<String>("room_name", isOptional = true)
        element<String>("message", isOptional = true)
    }

    override fun serialize(encoder: Encoder, value: McpConnectionState) {
        val jsonEncoder = encoder as? JsonEncoder
            ?: throw SerializationException("McpConnectionStateSerializer supports only JSON")
        val obj = buildJsonObject {
            when (value) {
                is McpConnectionState.Disconnected -> put("status", "disconnected")
                is McpConnectionState.Connecting -> {
                    put("status", "connecting")
                    put("room_name", value.roomName)
                }
                is McpConnectionState.Connected -> {
                    put("status", "connected")
                    put("room_name", value.roomName)
                }
                is McpConnectionState.Failed -> {
                    put("status", "failed")
                    put("message", value.message)
                }
            }
        }
        jsonEncoder.encodeJsonElement(obj)
    }

    override fun deserialize(decoder: Decoder): McpConnectionState {
        val jsonDecoder = decoder as? JsonDecoder
            ?: throw SerializationException("McpConnectionStateSerializer supports only JSON")
        val obj = jsonDecoder.decodeJsonElement().jsonObject
        return when (val status = obj["status"]?.jsonPrimitive?.content) {
            "disconnected" -> McpConnectionState.Disconnected
            "connecting" -> McpConnectionState.Connecting(
                roomName = obj["room_name"]?.jsonPrimitive?.content
                    ?: throw SerializationException("connecting state requires room_name"),
            )
            "connected" -> McpConnectionState.Connected(
                roomName = obj["room_name"]?.jsonPrimitive?.content
                    ?: throw SerializationException("connected state requires room_name"),
            )
            "failed" -> McpConnectionState.Failed(
                message = obj["message"]?.jsonPrimitive?.content
                    ?: throw SerializationException("failed state requires message"),
            )
            else -> throw SerializationException("unknown connection status: $status")
        }
    }
}

/** Structured diagnostic event stored in the bounded FIFO ring buffer. */
@Serializable
data class McpDebugEvent(
    val id: Long,
    val timestamp: String,
    val type: String,
    val summary: String,
    val data: JsonObject? = null,
)

/** Aggregated client media connection quality aligned with `protocol/openapi.yaml`. */
@Serializable
enum class MediaConnectionQuality {
    @SerialName("unknown")
    UNKNOWN,

    @SerialName("excellent")
    EXCELLENT,

    @SerialName("good")
    GOOD,

    @SerialName("poor")
    POOR,

    @SerialName("lost")
    LOST,
}

/**
 * Coarse media transport type aligned with `protocol/openapi.yaml`.
 * Never exposes raw candidate IPs, ports, TURN URLs, or credentials.
 */
@Serializable
enum class MediaTransportType {
    @SerialName("unknown")
    UNKNOWN,

    @SerialName("udp")
    UDP,

    @SerialName("tcp")
    TCP,

    @SerialName("turn")
    TURN,

    @SerialName("webtransport")
    WEBTRANSPORT,
}

/** W3C ICE transport state (or `unknown`) aligned with `protocol/openapi.yaml`. */
@Serializable
enum class MediaICEState {
    @SerialName("unknown")
    UNKNOWN,

    @SerialName("new")
    NEW,

    @SerialName("checking")
    CHECKING,

    @SerialName("connected")
    CONNECTED,

    @SerialName("completed")
    COMPLETED,

    @SerialName("disconnected")
    DISCONNECTED,

    @SerialName("failed")
    FAILED,

    @SerialName("closed")
    CLOSED,
}

/**
 * Standardized cross-platform client media QoS snapshot aligned with `protocol/openapi.yaml`.
 * Contains only aggregated network metrics and coarse transport/ICE state enums — never
 * ICE candidate IPs, TURN URLs, credentials, or room JWTs.
 */
@Serializable
data class MediaQoSSnapshot(
    @SerialName("connection_quality")
    val connectionQuality: MediaConnectionQuality = MediaConnectionQuality.UNKNOWN,
    @SerialName("rtt_ms")
    val rttMs: Double? = null,
    @SerialName("jitter_ms")
    val jitterMs: Double? = null,
    @SerialName("packet_loss_ratio")
    val packetLossRatio: Double? = null,
    @SerialName("bitrate_kbps")
    val bitrateKbps: Double? = null,
    @SerialName("audio_codec")
    val audioCodec: String? = null,
    @SerialName("transport_type")
    val transportType: MediaTransportType = MediaTransportType.UNKNOWN,
    @SerialName("ice_state")
    val iceState: MediaICEState = MediaICEState.UNKNOWN,
    @SerialName("updated_at")
    val updatedAt: String,
)

/** Snapshot of client debug session state returned by `client_get_state` and `mumbo-client://state`. */
@Serializable
data class McpClientDebugState(
    val platform: String,
    @SerialName("server_url")
    val serverUrl: String? = null,
    @SerialName("connection_state")
    val connectionState: McpConnectionState,
    @SerialName("selected_channel_id")
    val selectedChannelId: String? = null,
    val identity: String? = null,
    @SerialName("is_muted")
    val isMuted: Boolean,
    @SerialName("is_deafened")
    val isDeafened: Boolean,
    @SerialName("channel_count")
    val channelCount: Int,
    @SerialName("participant_count")
    val participantCount: Int,
    @SerialName("event_count")
    val eventCount: Int,
)

/** Join parameters passed to [ClientMcpActionHandler.onConnect]. */
@Serializable
data class McpConnectParams(
    @SerialName("channel_id")
    val channelId: String,
    @SerialName("room_name")
    val roomName: String,
    val url: String,
    val token: String,
    val identity: String,
    @SerialName("display_name")
    val displayName: String = "",
) {
    /** Redacts the raw signed JWT from accidental log or exception formatting. */
    override fun toString(): String {
        return "McpConnectParams(channelId=$channelId, roomName=$roomName, url=$url, " +
            "token=<redacted>, identity=$identity, displayName=$displayName)"
    }
}

internal fun JsonPrimitive.stringOrNullStrict(): String? = if (isString) content else null

/** 32-bucket logarithmic callback latency histogram snapshot (never audio samples). */
@Serializable
data class AudioLatencyHistogramSnapshot(
    @SerialName("sample_count")
    val sampleCount: Long = 0L,
    @SerialName("avg_us")
    val avgUs: Double = 0.0,
    @SerialName("max_us")
    val maxUs: Double = 0.0,
    @SerialName("p95_us")
    val p95Us: Double = 0.0,
    @SerialName("p99_us")
    val p99Us: Double = 0.0,
    val buckets: List<Long> = List(AUDIO_HEALTH_BUCKET_COUNT) { 0L },
)

/** 5s bidirectional audio callback watchdog snapshot. */
@Serializable
data class AudioWatchdogSnapshot(
    @SerialName("is_active")
    val isActive: Boolean = false,
    @SerialName("is_monitoring")
    val isMonitoring: Boolean = false,
    @SerialName("stall_threshold_ms")
    val stallThresholdMs: Long = DEFAULT_WATCHDOG_STALL_THRESHOLD_MS,
    @SerialName("stalled_directions")
    val stalledDirections: List<String> = emptyList(),
    @SerialName("backoff_attempt")
    val backoffAttempt: Int = 0,
    @SerialName("next_recovery_allowed_in_ms")
    val nextRecoveryAllowedInMs: Long = 0L,
    @SerialName("alert_emitted")
    val alertEmitted: Boolean = false,
    @SerialName("input_ms_since_last_callback")
    val inputMsSinceLastCallback: Long? = null,
    @SerialName("output_ms_since_last_callback")
    val outputMsSinceLastCallback: Long? = null,
)

/** Strictly redacted audio health snapshot exposed by `get_audio_health` and `mumbo-client://audio-health`. */
@Serializable
data class AudioHealthSnapshot(
    val watchdog: AudioWatchdogSnapshot = AudioWatchdogSnapshot(),
    @SerialName("input_latency")
    val inputLatency: AudioLatencyHistogramSnapshot = AudioLatencyHistogramSnapshot(),
    @SerialName("output_latency")
    val outputLatency: AudioLatencyHistogramSnapshot = AudioLatencyHistogramSnapshot(),
    @SerialName("updated_at")
    val updatedAt: String,
)

/** Severity levels for structured diagnostics logging, ordered least-to-most severe. */
@Serializable
enum class DiagnosticsLogLevel {
    @SerialName("verbose")
    VERBOSE,

    @SerialName("debug")
    DEBUG,

    @SerialName("info")
    INFO,

    @SerialName("warning")
    WARNING,

    @SerialName("error")
    ERROR,
    ;

    val label: String
        get() = name.lowercase()

    companion object {
        fun parse(raw: String): DiagnosticsLogLevel? =
            entries.firstOrNull { it.label == raw.trim().lowercase() }
    }
}

/** Functional categories for structured diagnostics logging. */
@Serializable
enum class DiagnosticsLogCategory {
    @SerialName("session")
    SESSION,

    @SerialName("transport")
    TRANSPORT,

    @SerialName("audio")
    AUDIO,

    @SerialName("rack")
    RACK,

    @SerialName("network")
    NETWORK,

    @SerialName("ui")
    UI,

    @SerialName("mcp")
    MCP,

    @SerialName("security")
    SECURITY,
    ;

    val label: String
        get() = name.lowercase()

    companion object {
        fun parse(raw: String): DiagnosticsLogCategory? =
            entries.firstOrNull { it.label == raw.trim().lowercase() }
    }
}

/** A single structured, strictly redacted diagnostics log record. */
@Serializable
data class DiagnosticsLogEntry(
    @SerialName("sequence_id")
    val sequenceId: Long,
    val timestamp: String,
    val level: DiagnosticsLogLevel,
    val category: DiagnosticsLogCategory,
    val message: String,
    val metadata: Map<String, String> = emptyMap(),
)
