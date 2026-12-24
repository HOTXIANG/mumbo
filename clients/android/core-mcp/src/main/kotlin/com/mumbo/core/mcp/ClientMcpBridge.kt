package com.mumbo.core.mcp

import com.mumbo.core.network.Channel
import com.mumbo.core.network.ChannelNode
import com.mumbo.core.network.buildChannelTree
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.encodeToJsonElement
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import java.time.Instant
import java.util.regex.Pattern
import kotlin.math.max

/**
 * Optional host hook allowing future Android debug wiring (`ChannelSessionViewModel` / `VoiceTransport`)
 * to observe or execute MCP-triggered debug actions without coupling `:core-mcp` to Android SDK types.
 */
interface ClientMcpActionHandler {
    fun onSelectChannel(channelId: String) {}
    fun onConnect(params: McpConnectParams) {}
    fun onDisconnect() {}
    fun onAudioStateChanged(muted: Boolean, deafened: Boolean) {}
    fun onChannelsSynced(channels: List<Channel>) {}
}

/** Default no-op [ClientMcpActionHandler] for offline tests and standalone debug usage. */
object NoopClientMcpActionHandler : ClientMcpActionHandler

/**
 * Canonical Mumbo Client MCP Debug Bridge (`protocol/mcp.yaml`, spec `2025-03-26`, JSON-RPC 2.0).
 *
 * Implements all 11 canonical tools, 5 canonical resources, and 2 canonical prompts with:
 * - 256-entry FIFO diagnostic event ring buffer
 * - `deafened = true` implies `muted = true`
 * - Strict JWT redaction (raw `token` passed to `client_connect` is never stored or logged)
 * - Deterministic channel tree building reusing `buildChannelTree` from `:core-network`
 */
@OptIn(ExperimentalSerializationApi::class)
class ClientMcpBridge(
    private val platform: String = "android",
    initialServerUrl: String? = null,
    private val actionHandler: ClientMcpActionHandler = NoopClientMcpActionHandler,
    private val clock: () -> Instant = Instant::now,
) {
    private val lock = Any()
    private val json = Json {
        encodeDefaults = true
        explicitNulls = true
        ignoreUnknownKeys = true
    }
    private val prettyJson = Json {
        prettyPrint = true
        encodeDefaults = true
        explicitNulls = true
        ignoreUnknownKeys = true
    }

    private var serverUrl: String? = initialServerUrl
    private var connectionState: McpConnectionState = McpConnectionState.Disconnected
    private var selectedChannelId: String? = null
    private var identity: String? = null
    private var isMuted: Boolean = false
    private var isDeafened: Boolean = false
    private var channels: List<Channel> = emptyList()
    private val participants: MutableList<McpParticipant> = mutableListOf()
    private val events: ArrayDeque<McpDebugEvent> = ArrayDeque(MAX_EVENT_LOG_CAPACITY)
    private val diagnosticsLogs: ArrayDeque<DiagnosticsLogEntry> = ArrayDeque(MAX_DIAGNOSTICS_LOG_CAPACITY)
    private var mediaQoS: MediaQoSSnapshot? = null
    private var audioHealth: AudioHealthSnapshot? = null
    private var nextEventId: Long = 1L
    private var nextDiagnosticsLogId: Long = 1L

    init {
        recordEventLocked("mcp_initialized", "Android ClientMcpBridge ready")
    }

    /** Updates the advertised control-plane server URL for diagnostic state snapshots. */
    fun setServerUrl(url: String?) {
        synchronized(lock) {
            serverUrl = url
        }
    }

    /** Returns the currently cached sanitized [MediaQoSSnapshot], if available. */
    fun getMediaQoS(): MediaQoSSnapshot? = synchronized(lock) { mediaQoS }

    /** Updates the cached sanitized [MediaQoSSnapshot] served by `get_media_qos` and `mumbo-client://media-qos`. */
    fun setMediaQoS(snapshot: MediaQoSSnapshot?) {
        synchronized(lock) {
            mediaQoS = snapshot?.let(::sanitizeMediaQoS)
        }
    }

    /** Returns the currently cached sanitized [AudioHealthSnapshot], if available. */
    fun getAudioHealth(): AudioHealthSnapshot? = synchronized(lock) { audioHealth }

    /** Updates the cached sanitized [AudioHealthSnapshot] served by `get_audio_health` and `mumbo-client://audio-health`. */
    fun setAudioHealth(snapshot: AudioHealthSnapshot?) {
        synchronized(lock) {
            audioHealth = snapshot?.let(::sanitizeAudioHealth)
        }
    }

    /** Appends a strictly redacted structured log record to the bounded diagnostics ring buffer. */
    fun recordDiagnosticsLog(
        level: DiagnosticsLogLevel,
        category: DiagnosticsLogCategory,
        message: String,
        metadata: Map<String, String> = emptyMap(),
    ): DiagnosticsLogEntry = synchronized(lock) {
        recordDiagnosticsLogLocked(level, category, message, metadata)
    }

    /** Returns a snapshot of the current client debug session state. */
    fun getState(): McpClientDebugState = synchronized(lock) { stateSnapshotLocked() }

    /** Appends a diagnostic event to the bounded 256-entry FIFO ring buffer. */
    fun recordEvent(type: String, summary: String, data: JsonObject? = null) {
        synchronized(lock) {
            recordEventLocked(type, summary, data)
        }
    }

    /**
     * Processes a single JSON-RPC 2.0 request, notification, or batch JSON string.
     * Returns `null` when no response should be emitted (notifications or notification-only batches).
     */
    fun handleJson(raw: String): String? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) {
            return encodeErrorResponse(JsonNull, ERR_PARSE_ERROR, "empty JSON-RPC payload")
        }

        val parsed: JsonElement = try {
            json.parseToJsonElement(trimmed)
        } catch (err: Exception) {
            return encodeErrorResponse(JsonNull, ERR_PARSE_ERROR, "parse error: ${err.message ?: err}")
        }

        return synchronized(lock) {
            when (parsed) {
                is JsonArray -> {
                    if (parsed.isEmpty()) {
                        return@synchronized encodeErrorResponse(
                            JsonNull,
                            ERR_INVALID_REQUEST,
                            "empty JSON-RPC batch",
                        )
                    }
                    val responses = parsed.mapNotNull { item -> handleElementLocked(item) }
                    if (responses.isEmpty()) {
                        null
                    } else {
                        json.encodeToString(JsonArray.serializer(), JsonArray(responses))
                    }
                }
                else -> {
                    val response = handleElementLocked(parsed)
                    response?.let { json.encodeToString(JsonObject.serializer(), it) }
                }
            }
        }
    }

    private fun stateSnapshotLocked(): McpClientDebugState = McpClientDebugState(
        platform = platform,
        serverUrl = serverUrl,
        connectionState = connectionState,
        selectedChannelId = selectedChannelId,
        identity = identity,
        isMuted = isMuted,
        isDeafened = isDeafened,
        channelCount = channels.size,
        participantCount = participants.size,
        eventCount = events.size,
    )

    private fun recordEventLocked(type: String, summary: String, data: JsonObject? = null) {
        val event = McpDebugEvent(
            id = nextEventId++,
            timestamp = clock().toString(),
            type = type,
            summary = summary,
            data = data,
        )
        if (events.size >= MAX_EVENT_LOG_CAPACITY) {
            events.removeFirst()
        }
        events.addLast(event)
        val meta = data?.entries?.mapNotNull { (k, v) ->
            if (v is JsonPrimitive) k to v.content else null
        }?.toMap().orEmpty()
        recordDiagnosticsLogLocked(
            level = DiagnosticsLogLevel.INFO,
            category = inferLogCategory(type),
            message = "$type: $summary",
            metadata = meta,
        )
    }

    private fun recordDiagnosticsLogLocked(
        level: DiagnosticsLogLevel,
        category: DiagnosticsLogCategory,
        message: String,
        metadata: Map<String, String>,
    ): DiagnosticsLogEntry {
        val entry = DiagnosticsLogEntry(
            sequenceId = nextDiagnosticsLogId++,
            timestamp = clock().toString(),
            level = level,
            category = category,
            message = redactDiagnosticsText(message),
            metadata = redactDiagnosticsMetadata(metadata),
        )
        if (diagnosticsLogs.size >= MAX_DIAGNOSTICS_LOG_CAPACITY) {
            diagnosticsLogs.removeFirst()
        }
        diagnosticsLogs.addLast(entry)
        return entry
    }

    private fun handleElementLocked(element: JsonElement): JsonObject? {
        val obj = element as? JsonObject
            ?: return errorResponseObject(JsonNull, ERR_INVALID_REQUEST, "JSON-RPC request must be an object")

        val hasId = obj.containsKey("id")
        val rawId = obj["id"]
        val isNotification = !hasId
        val replyId: JsonElement = if (isNotification) JsonNull else (rawId ?: JsonNull)

        if (hasId && rawId != null && rawId !is JsonNull && (rawId !is JsonPrimitive || (!rawId.isString && rawId.booleanOrNull != null))) {
            return errorResponseObject(JsonNull, ERR_INVALID_REQUEST, "invalid JSON-RPC id")
        }
        if (hasId && (rawId is JsonObject || rawId is JsonArray)) {
            return errorResponseObject(JsonNull, ERR_INVALID_REQUEST, "invalid JSON-RPC id")
        }

        val jsonrpc = (obj["jsonrpc"] as? JsonPrimitive)?.stringOrNullStrict()
        val method = (obj["method"] as? JsonPrimitive)?.stringOrNullStrict()
        if (jsonrpc != JSONRPC_VERSION || method.isNullOrEmpty()) {
            return if (isNotification) {
                null
            } else {
                errorResponseObject(replyId, ERR_INVALID_REQUEST, "invalid JSON-RPC 2.0 request")
            }
        }

        if (method.startsWith("notifications/") || isNotification) {
            return null
        }

        val rawParams = obj["params"]
        val params: JsonObject = when (rawParams) {
            null, JsonNull -> buildJsonObject {}
            is JsonObject -> rawParams
            else -> return errorResponseObject(replyId, ERR_INVALID_PARAMS, "params must be an object")
        }

        return try {
            val result = dispatchLocked(method, params)
            buildJsonObject {
                put("jsonrpc", JSONRPC_VERSION)
                put("id", replyId)
                put("result", result)
            }
        } catch (err: RpcDispatchException) {
            errorResponseObject(replyId, err.code, err.message ?: "RPC error")
        } catch (err: Exception) {
            errorResponseObject(replyId, ERR_INTERNAL_ERROR, err.message ?: err.toString())
        }
    }

    private fun dispatchLocked(method: String, params: JsonObject): JsonElement = when (method) {
        "initialize" -> buildJsonObject {
            put("protocolVersion", MCP_PROTOCOL_VERSION)
            putJsonObject("capabilities") {
                putJsonObject("tools") {}
                putJsonObject("resources") {}
                putJsonObject("prompts") {}
            }
            putJsonObject("serverInfo") {
                put("name", "mumbo-android-mcp")
                put("version", "0.1.0")
            }
            put(
                "instructions",
                "Use these tools to inspect and debug the Mumbo Android client session, channel tree, mock participants, audio mute/deafen state, media QoS, and diagnostic events.",
            )
        }

        "ping" -> buildJsonObject {}

        "tools/list" -> buildJsonObject {
            put("tools", json.encodeToJsonElement(toolDefinitions()))
        }

        "tools/call" -> {
            val name = (params["name"] as? JsonPrimitive)?.stringOrNullStrict()?.takeIf { it.isNotEmpty() }
                ?: throw RpcDispatchException(ERR_INVALID_PARAMS, "tools/call requires 'name'")
            val args = when (val rawArgs = params["arguments"]) {
                null, JsonNull -> buildJsonObject {}
                is JsonObject -> rawArgs
                else -> throw RpcDispatchException(ERR_INVALID_PARAMS, "tools/call 'arguments' must be an object")
            }
            callToolLocked(name, args)
        }

        "resources/list" -> buildJsonObject {
            put("resources", json.encodeToJsonElement(resourceDefinitions()))
        }

        "resources/read" -> {
            val uri = (params["uri"] as? JsonPrimitive)?.stringOrNullStrict()?.takeIf { it.isNotEmpty() }
                ?: throw RpcDispatchException(ERR_INVALID_PARAMS, "resources/read requires 'uri'")
            val text = readResourceLocked(uri)
            buildJsonObject {
                putJsonArray("contents") {
                    add(
                        buildJsonObject {
                            put("uri", uri)
                            put("mimeType", "application/json")
                            put("text", text)
                        },
                    )
                }
            }
        }

        "prompts/list" -> buildJsonObject {
            put("prompts", json.encodeToJsonElement(promptDefinitions()))
        }

        "prompts/get" -> {
            val name = (params["name"] as? JsonPrimitive)?.stringOrNullStrict()?.takeIf { it.isNotEmpty() }
                ?: throw RpcDispatchException(ERR_INVALID_PARAMS, "prompts/get requires 'name'")
            val args = when (val rawArgs = params["arguments"]) {
                null, JsonNull -> emptyMap()
                is JsonObject -> rawArgs.entries.mapNotNull { (k, v) ->
                    (v as? JsonPrimitive)?.stringOrNullStrict()?.let { k to it }
                }.toMap()
                else -> throw RpcDispatchException(ERR_INVALID_PARAMS, "prompts/get 'arguments' must be an object")
            }
            getPrompt(name, args)
        }

        else -> throw RpcDispatchException(ERR_METHOD_NOT_FOUND, "method not found: $method")
    }

    private fun callToolLocked(name: String, args: JsonObject): JsonObject {
        return when (name) {
        "client_get_state" -> toolJsonResult(json.encodeToJsonElement(stateSnapshotLocked()))

        "client_get_channel_tree" -> toolJsonResult(
            buildJsonObject {
                put("channel_count", channels.size)
                put("tree", channelTreeToJson(buildChannelTree(channels)))
            },
        )

        "client_select_channel" -> {
            val channelId = args.stringArg("channel_id")?.trim().orEmpty()
            if (channelId.isEmpty()) {
                return toolErrorResult("channel_id is required")
            }
            selectedChannelId = channelId
            actionHandler.onSelectChannel(channelId)
            recordEventLocked(
                type = "channel_selected",
                summary = channelId,
                data = buildJsonObject { put("channel_id", channelId) },
            )
            toolJsonResult(buildJsonObject { put("selected_channel_id", channelId) })
        }

        "client_connect" -> {
            val channelId = args.stringArg("channel_id")?.trim().orEmpty()
            val roomName = args.stringArg("room_name")?.trim().orEmpty()
            val url = args.stringArg("url")?.trim().orEmpty()
            val token = args.stringArg("token")?.trim().orEmpty()
            val ident = args.stringArg("identity")?.trim().orEmpty()
            val displayName = args.stringArg("display_name")?.trim().orEmpty()
            if (channelId.isEmpty() || roomName.isEmpty() || url.isEmpty() || token.isEmpty() || ident.isEmpty()) {
                return toolErrorResult("channel_id, room_name, url, token, and identity are required")
            }
            val connectParams = McpConnectParams(
                channelId = channelId,
                roomName = roomName,
                url = url,
                token = token,
                identity = ident,
                displayName = displayName,
            )
            selectedChannelId = channelId
            identity = ident
            connectionState = McpConnectionState.Connected(roomName = roomName)
            actionHandler.onConnect(connectParams)
            // Security invariant: never store or emit raw JWT token in event logs or responses.
            recordEventLocked(
                type = "connected",
                summary = roomName,
                data = buildJsonObject {
                    put("channel_id", channelId)
                    put("room_name", roomName)
                    put("identity", ident)
                },
            )
            toolJsonResult(json.encodeToJsonElement(stateSnapshotLocked()))
        }

        "client_disconnect" -> {
            connectionState = McpConnectionState.Disconnected
            mediaQoS = null
            audioHealth = null
            actionHandler.onDisconnect()
            recordEventLocked("disconnected", "voice transport disconnected")
            toolJsonResult(json.encodeToJsonElement(stateSnapshotLocked()))
        }

        "client_set_audio_state" -> {
            args.booleanArg("muted")?.let { isMuted = it }
            args.booleanArg("deafened")?.let { deafened ->
                isDeafened = deafened
                if (deafened) {
                    isMuted = true
                }
            }
            actionHandler.onAudioStateChanged(isMuted, isDeafened)
            recordEventLocked(
                type = "audio_state_changed",
                summary = "updated mute/deafen state",
                data = buildJsonObject {
                    put("is_muted", isMuted)
                    put("is_deafened", isDeafened)
                },
            )
            toolJsonResult(
                buildJsonObject {
                    put("is_muted", isMuted)
                    put("is_deafened", isDeafened)
                },
            )
        }

        "client_list_participants" -> {
            val filter = args.stringArg("channel_id")?.trim().orEmpty()
            val items = if (filter.isNotEmpty()) {
                participants.filter { it.channelId == filter }
            } else {
                participants.toList()
            }
            toolJsonResult(
                buildJsonObject {
                    put("count", items.size)
                    put("participants", json.encodeToJsonElement(items))
                },
            )
        }

        "client_list_events" -> {
            val rawLimit = args.intArg("limit") ?: DEFAULT_EVENT_LIMIT
            val limit = rawLimit.coerceIn(1, MAX_EVENT_LOG_CAPACITY)
            val items = if (events.size <= limit) {
                events.toList()
            } else {
                events.toList().takeLast(limit)
            }
            toolJsonResult(
                buildJsonObject {
                    put("count", items.size)
                    put("events", json.encodeToJsonElement(items.map(::eventToJson)))
                },
            )
        }

        "client_sync_channels" -> {
            val rawChannels = args["channels"] as? JsonArray
                ?: return toolErrorResult("channels array is required")
            val normalized = mutableListOf<Channel>()
            for (item in rawChannels) {
                val obj = item as? JsonObject
                    ?: return toolErrorResult("each channel must be an object")
                val id = obj.stringArg("id")
                val chName = obj.stringArg("name")
                val roomName = obj.stringArg("room_name")
                if (id == null || chName == null || roomName == null) {
                    return toolErrorResult("each channel requires id, name, and room_name")
                }
                val parentId = obj["parent_id"]?.let { el ->
                    when (el) {
                        JsonNull -> null
                        is JsonPrimitive -> el.stringOrNullStrict()
                        else -> return toolErrorResult("channel parent_id must be a string or null")
                    }
                }
                normalized.add(
                    Channel(
                        id = id,
                        parentId = parentId,
                        name = chName,
                        description = obj.stringArg("description") ?: "",
                        position = obj.intArg("position") ?: 0,
                        maxUsers = obj.intArg("max_users") ?: 0,
                        roomName = roomName,
                        createdAt = obj.stringArg("created_at") ?: "",
                    ),
                )
            }
            channels = normalized
            actionHandler.onChannelsSynced(normalized)
            recordEventLocked(
                type = "channels_synced",
                summary = "synced ${normalized.size} channels",
                data = buildJsonObject { put("channel_count", normalized.size) },
            )
            toolJsonResult(
                buildJsonObject {
                    put("synced", true)
                    put("channel_count", normalized.size)
                    put("tree", channelTreeToJson(buildChannelTree(normalized)))
                },
            )
        }

        "client_simulate_participant" -> {
            val action = args.stringArg("action")?.trim().orEmpty()
            val id = args.stringArg("id")?.trim().orEmpty()
            if (id.isEmpty()) {
                return toolErrorResult("id is required")
            }
            when (action) {
                "remove" -> {
                    val removed = participants.removeAll { it.id == id }
                    recordEventLocked(
                        type = "participant_removed",
                        summary = id,
                        data = buildJsonObject {
                            put("id", id)
                            put("removed", removed)
                        },
                    )
                    toolJsonResult(
                        buildJsonObject {
                            put("action", "remove")
                            put("id", id)
                            put("removed", removed)
                            put("participant_count", participants.size)
                        },
                    )
                }

                "upsert" -> {
                    val displayName = args.stringArg("display_name")?.trim().takeIf { !it.isNullOrEmpty() } ?: id
                    val channelId = args.stringArg("channel_id")?.trim().takeIf { !it.isNullOrEmpty() }
                        ?: selectedChannelId
                        ?: "root"
                    val deafened = args.booleanArg("is_deafened") ?: false
                    val muted = (args.booleanArg("is_muted") ?: false) || deafened
                    val talkingState = if (args.stringArg("talking_state") == "talking") {
                        TalkingState.TALKING
                    } else {
                        TalkingState.PASSIVE
                    }
                    val participant = McpParticipant(
                        id = id,
                        displayName = displayName,
                        channelId = channelId,
                        isMuted = muted,
                        isDeafened = deafened,
                        talkingState = talkingState,
                    )
                    val existingIdx = participants.indexOfFirst { it.id == id }
                    if (existingIdx >= 0) {
                        participants[existingIdx] = participant
                    } else {
                        participants.add(participant)
                    }
                    recordEventLocked(
                        type = "participant_upserted",
                        summary = id,
                        data = buildJsonObject {
                            put("id", id)
                            put("channel_id", channelId)
                        },
                    )
                    toolJsonResult(
                        buildJsonObject {
                            put("action", "upsert")
                            put("participant", json.encodeToJsonElement(participant))
                            put("participant_count", participants.size)
                        },
                    )
                }

                else -> toolErrorResult("action must be 'upsert' or 'remove'")
            }
        }

        "get_media_qos" -> toolJsonResult(mediaQoSPayloadLocked())

        "get_audio_health" -> toolJsonResult(audioHealthPayloadLocked())

        "query_diagnostics_logs" -> {
            val rawLevel = args.stringArg("level")?.trim().orEmpty()
            val minLevel: DiagnosticsLogLevel? = if (rawLevel.isNotEmpty()) {
                DiagnosticsLogLevel.parse(rawLevel)
                    ?: return toolErrorResult("invalid level: expected one of verbose, debug, info, warning, error")
            } else {
                null
            }
            val rawCategory = args.stringArg("category")?.trim().orEmpty()
            val category: DiagnosticsLogCategory? = if (rawCategory.isNotEmpty()) {
                DiagnosticsLogCategory.parse(rawCategory)
                    ?: return toolErrorResult("invalid category: expected one of session, transport, audio, rack, network, ui, mcp, security")
            } else {
                null
            }
            val limit = (args.intArg("limit") ?: DEFAULT_EVENT_LIMIT).coerceIn(1, MAX_EVENT_LOG_CAPACITY)
            val matched = diagnosticsLogs.filter { entry ->
                (minLevel == null || entry.level.ordinal >= minLevel.ordinal) &&
                    (category == null || entry.category == category)
            }
            val slice = if (matched.size <= limit) matched else matched.takeLast(limit)
            val redactedSlice = slice.map { entry ->
                entry.copy(
                    message = redactDiagnosticsText(entry.message),
                    metadata = redactDiagnosticsMetadata(entry.metadata),
                )
            }
            toolJsonResult(
                buildJsonObject {
                    put("count", redactedSlice.size)
                    put("total_buffered", diagnosticsLogs.size)
                    putJsonObject("filters") {
                        if (minLevel != null) put("level", minLevel.label) else put("level", JsonNull)
                        if (category != null) put("category", category.label) else put("category", JsonNull)
                        put("limit", limit)
                    }
                    put("entries", json.encodeToJsonElement(redactedSlice))
                },
            )
        }

        else -> throw RpcDispatchException(ERR_METHOD_NOT_FOUND, "unknown tool: $name")
        }
    }

    private fun readResourceLocked(uri: String): String {
        val payload: JsonElement = when (uri) {
            "mumbo-client://state" -> json.encodeToJsonElement(stateSnapshotLocked())
            "mumbo-client://channels" -> buildJsonObject {
                put("channels", buildJsonArray { channels.forEach { add(channelToJson(it)) } })
                put("tree", channelTreeToJson(buildChannelTree(channels)))
            }
            "mumbo-client://participants" -> buildJsonObject {
                put("count", participants.size)
                put("participants", json.encodeToJsonElement(participants.toList()))
            }
            "mumbo-client://events" -> buildJsonObject {
                put("count", events.size)
                put("events", buildJsonArray { events.forEach { add(eventToJson(it)) } })
            }
            "mumbo-client://media-qos" -> mediaQoSPayloadLocked()
            "mumbo-client://audio-health" -> audioHealthPayloadLocked()
            else -> throw RpcDispatchException(ERR_INVALID_PARAMS, "unknown resource: $uri")
        }
        return prettyJson.encodeToString(JsonElement.serializer(), payload)
    }

    private fun mediaQoSPayloadLocked(): JsonObject = buildJsonObject {
        put("available", mediaQoS != null)
        put("connection_state", json.encodeToJsonElement(connectionState))
        val qos = mediaQoS
        if (qos != null) {
            put("qos", json.encodeToJsonElement(qos))
        } else {
            put("qos", JsonNull)
        }
    }

    private fun audioHealthPayloadLocked(): JsonObject {
        val snap = audioHealth
        return if (snap != null) {
            buildJsonObject {
                put("available", true)
                put("connection_state", json.encodeToJsonElement(connectionState))
                put("watchdog", json.encodeToJsonElement(snap.watchdog))
                putJsonObject("latency") {
                    put("input", json.encodeToJsonElement(snap.inputLatency))
                    put("output", json.encodeToJsonElement(snap.outputLatency))
                }
                put("updated_at", snap.updatedAt)
            }
        } else {
            buildJsonObject {
                put("available", false)
                put("connection_state", json.encodeToJsonElement(connectionState))
                put("watchdog", json.encodeToJsonElement(AudioWatchdogSnapshot()))
                putJsonObject("latency") {
                    put("input", json.encodeToJsonElement(AudioLatencyHistogramSnapshot()))
                    put("output", json.encodeToJsonElement(AudioLatencyHistogramSnapshot()))
                }
                put("updated_at", clock().toString())
            }
        }
    }

    private fun eventToJson(event: McpDebugEvent): JsonObject = buildJsonObject {
        put("id", event.id)
        put("timestamp", event.timestamp)
        put("type", event.type)
        put("summary", event.summary)
        event.data?.let { put("data", it) }
    }

    private fun toolJsonResult(payload: JsonElement): JsonObject = buildJsonObject {
        putJsonArray("content") {
            add(
                buildJsonObject {
                    put("type", "text")
                    put("text", prettyJson.encodeToString(JsonElement.serializer(), payload))
                },
            )
        }
        put("structuredContent", payload)
    }

    private fun toolErrorResult(message: String): JsonObject = buildJsonObject {
        putJsonArray("content") {
            add(
                buildJsonObject {
                    put("type", "text")
                    put("text", message)
                },
            )
        }
        put("isError", true)
    }

    private fun errorResponseObject(id: JsonElement, code: Int, message: String): JsonObject = buildJsonObject {
        put("jsonrpc", JSONRPC_VERSION)
        put("id", id)
        putJsonObject("error") {
            put("code", code)
            put("message", message)
        }
    }

    private fun encodeErrorResponse(id: JsonElement, code: Int, message: String): String =
        json.encodeToString(JsonObject.serializer(), errorResponseObject(id, code, message))

    private fun channelToJson(channel: Channel): JsonObject = buildJsonObject {
        put("id", channel.id)
        if (channel.parentId != null) put("parent_id", channel.parentId) else put("parent_id", JsonNull)
        put("name", channel.name)
        put("description", channel.description)
        put("position", channel.position)
        put("max_users", channel.maxUsers)
        put("room_name", channel.roomName)
        put("created_at", channel.createdAt)
    }

    private fun channelNodeToJson(node: ChannelNode): JsonObject = buildJsonObject {
        put("channel", channelToJson(node.channel))
        putJsonArray("children") {
            node.children.forEach { add(channelNodeToJson(it)) }
        }
    }

    private fun channelTreeToJson(nodes: List<ChannelNode>): JsonArray = buildJsonArray {
        nodes.forEach { add(channelNodeToJson(it)) }
    }

    private fun getPrompt(name: String, args: Map<String, String>): JsonObject = when (name) {
        "diagnose_client_session" -> buildJsonObject {
            put("description", "Diagnose the current Mumbo Android client session.")
            putJsonArray("messages") {
                add(
                    buildJsonObject {
                        put("role", "user")
                        putJsonObject("content") {
                            put("type", "text")
                            put(
                                "text",
                                "Call client_get_state, client_list_participants, get_media_qos, and client_list_events. Summarize connection health, mute/deafen state, active channel, QoS metrics, and any unexpected transitions.",
                            )
                        }
                    },
                )
            }
        }

        "verify_channel_tree_ui" -> {
            val channelId = args["channel_id"]?.trim()?.takeIf { it.isNotEmpty() } ?: "root"
            buildJsonObject {
                put("description", "Verify channel tree hierarchy and participant UI offline.")
                putJsonArray("messages") {
                    add(
                        buildJsonObject {
                            put("role", "user")
                            putJsonObject("content") {
                                put("type", "text")
                                put(
                                    "text",
                                    "Call client_get_channel_tree, client_select_channel(channel_id=\"$channelId\"), client_simulate_participant to add a talking mock user in \"$channelId\", and verify client_list_participants reflects the update cleanly.",
                                )
                            }
                        },
                    )
                }
            }
        }

        else -> throw RpcDispatchException(ERR_INVALID_PARAMS, "unknown prompt: $name")
    }

    private class RpcDispatchException(val code: Int, message: String) : RuntimeException(message)

    companion object {
        private const val REDACTED_VALUE = "<redacted>"
        private const val REDACTED_IP = "<redacted-ip>"

        private val SENSITIVE_DIAGNOSTICS_KEYS = setOf(
            "token",
            "jwt",
            "password",
            "secret",
            "authorization",
            "api_key",
            "apikey",
            "access_token",
            "refresh_token",
            "livekit_api_secret",
            "mumbo_mcp_auth_token",
            "pcm",
            "audio_samples",
            "samples",
            "raw_audio",
            "ip",
            "client_ip",
            "remote_ip",
            "candidate_ip",
            "turn_credential",
        )

        private val BEARER_PATTERN: Pattern = Pattern.compile(
            "(?i)\\b(Bearer)\\s+([^\\s,;\"'<>\\])]+)",
        )
        private val JWT_PATTERN: Pattern = Pattern.compile(
            "(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]+={0,2}\\.[A-Za-z0-9_-]+={0,2}\\.[A-Za-z0-9_-]+={0,2}(?![A-Za-z0-9_=-])",
        )
        private val KV_SECRET_PATTERN: Pattern = Pattern.compile(
            "(?i)(?<![A-Za-z0-9_])(livekit[_-]api[_-]secret|mumbo[_-]mcp[_-]auth[_-]token|access[_-]token|refresh[_-]token|turn[_-]credential|audio[_-]samples|raw[_-]audio|api[_-]?key|password|secret|token|jwt|pcm)(\\s*=\\s*)(\"[^\"]*\"|'[^']*'|\\[[^\\]]*\\]|[^\\s&,;\"'<>\\])]+)",
        )
        private val COLON_SECRET_PATTERN: Pattern = Pattern.compile(
            "(?i)(?<![A-Za-z0-9_])([\"']?(?:livekit[_-]api[_-]secret|mumbo[_-]mcp[_-]auth[_-]token|access[_-]token|refresh[_-]token|turn[_-]credential|audio[_-]samples|raw[_-]audio|api[_-]?key|password|secret|token|jwt|pcm)[\"']?)(\\s*:\\s*)(\"[^\"]*\"|'[^']*'|\\[[^\\]]*\\]|[^\\s&,;\"'<>\\])]+)",
        )
        private val IPV4_PATTERN: Pattern = Pattern.compile(
            "(?<![\\d.])(?:(?:25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)\\.){3}(?:25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)(?![\\d.])",
        )
        private val IPV6_PATTERN: Pattern = Pattern.compile(
            "(?<![A-Za-z0-9:])(?:(?:(?:[0-9a-fA-F]{1,4}:){6}|::(?:[0-9a-fA-F]{1,4}:){0,5}|(?:[0-9a-fA-F]{1,4}:){1,4}:(?:[0-9a-fA-F]{1,4}:){0,4})(?:(?:25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)\\.){3}(?:25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)(?!\\d)|(?:[0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}|(?:[0-9a-fA-F]{1,4}:){1,7}:|:(?::[0-9a-fA-F]{1,4}){1,7}|(?:[0-9a-fA-F]{1,4}:){1,6}:[0-9a-fA-F]{1,4}|(?:[0-9a-fA-F]{1,4}:){1,5}(?::[0-9a-fA-F]{1,4}){1,2}|(?:[0-9a-fA-F]{1,4}:){1,4}(?::[0-9a-fA-F]{1,4}){1,3}|(?:[0-9a-fA-F]{1,4}:){1,3}(?::[0-9a-fA-F]{1,4}){1,4}|(?:[0-9a-fA-F]{1,4}:){1,2}(?::[0-9a-fA-F]{1,4}){1,5}|[0-9a-fA-F]{1,4}:(?:(?::[0-9a-fA-F]{1,4}){1,6}))(?:%[A-Za-z0-9_.-]+)?(?![A-Za-z0-9:])",
        )

        private fun sanitizeNonNegativeDouble(value: Double): Double =
            if (value.isFinite() && value >= 0.0) value else 0.0

        private fun sanitizeLatencyHistogram(h: AudioLatencyHistogramSnapshot): AudioLatencyHistogramSnapshot {
            val buckets = MutableList(AUDIO_HEALTH_BUCKET_COUNT) { 0L }
            val limit = minOf(h.buckets.size, AUDIO_HEALTH_BUCKET_COUNT)
            for (i in 0 until limit) {
                buckets[i] = max(0L, h.buckets[i])
            }
            val p95 = sanitizeNonNegativeDouble(h.p95Us)
            val p99 = max(p95, sanitizeNonNegativeDouble(h.p99Us))
            return AudioLatencyHistogramSnapshot(
                sampleCount = max(0L, h.sampleCount),
                avgUs = sanitizeNonNegativeDouble(h.avgUs),
                maxUs = sanitizeNonNegativeDouble(h.maxUs),
                p95Us = p95,
                p99Us = p99,
                buckets = buckets,
            )
        }

        fun sanitizeAudioHealth(snapshot: AudioHealthSnapshot): AudioHealthSnapshot {
            val dirs = snapshot.watchdog.stalledDirections
                .filter { it == "input" || it == "output" }
                .distinct()
                .sorted()
            val w = snapshot.watchdog
            return AudioHealthSnapshot(
                watchdog = w.copy(
                    stallThresholdMs = if (w.stallThresholdMs > 0L) w.stallThresholdMs else DEFAULT_WATCHDOG_STALL_THRESHOLD_MS,
                    stalledDirections = dirs,
                    backoffAttempt = max(0, w.backoffAttempt),
                    nextRecoveryAllowedInMs = max(0L, w.nextRecoveryAllowedInMs),
                    inputMsSinceLastCallback = w.inputMsSinceLastCallback?.let { max(0L, it) },
                    outputMsSinceLastCallback = w.outputMsSinceLastCallback?.let { max(0L, it) },
                ),
                inputLatency = sanitizeLatencyHistogram(snapshot.inputLatency),
                outputLatency = sanitizeLatencyHistogram(snapshot.outputLatency),
                updatedAt = snapshot.updatedAt,
            )
        }

        private fun inferLogCategory(eventType: String): DiagnosticsLogCategory = when {
            eventType.startsWith("audio_") ||
                eventType == "transmit_mode_changed" ||
                eventType.startsWith("loopback_") ||
                eventType == "participant_audio_updated" -> DiagnosticsLogCategory.AUDIO
            eventType == "connected" ||
                eventType == "disconnected" ||
                eventType == "rpc_simulated" -> DiagnosticsLogCategory.TRANSPORT
            eventType.startsWith("mcp_") || eventType == "session_initialized" -> DiagnosticsLogCategory.MCP
            else -> DiagnosticsLogCategory.SESSION
        }

        private fun isSensitiveDiagnosticsKey(key: String): Boolean =
            SENSITIVE_DIAGNOSTICS_KEYS.contains(key.trim().lowercase().replace('-', '_'))

        private fun replaceKvSecrets(input: String, pattern: Pattern): String {
            val matcher = pattern.matcher(input)
            val sb = StringBuffer()
            while (matcher.find()) {
                val rawValue = matcher.group(3) ?: ""
                val replacementValue = when {
                    rawValue.length >= 2 && rawValue.startsWith("\"") && rawValue.endsWith("\"") -> "\"$REDACTED_VALUE\""
                    rawValue.length >= 2 && rawValue.startsWith("'") && rawValue.endsWith("'") -> "'$REDACTED_VALUE'"
                    else -> REDACTED_VALUE
                }
                val prefix = matcher.group(1) ?: ""
                val sep = matcher.group(2) ?: ""
                matcher.appendReplacement(sb, java.util.regex.Matcher.quoteReplacement("$prefix$sep$replacementValue"))
            }
            matcher.appendTail(sb)
            return sb.toString()
        }

        fun redactDiagnosticsText(input: String): String {
            if (input.isEmpty()) return input
            var out = BEARER_PATTERN.matcher(input).replaceAll("\$1 $REDACTED_VALUE")
            out = replaceKvSecrets(out, KV_SECRET_PATTERN)
            out = replaceKvSecrets(out, COLON_SECRET_PATTERN)
            out = JWT_PATTERN.matcher(out).replaceAll(REDACTED_VALUE)
            out = IPV6_PATTERN.matcher(out).replaceAll(REDACTED_IP)
            out = IPV4_PATTERN.matcher(out).replaceAll(REDACTED_IP)
            return out
        }

        fun redactDiagnosticsMetadata(metadata: Map<String, String>): Map<String, String> =
            metadata.mapValues { (key, value) ->
                if (isSensitiveDiagnosticsKey(key)) REDACTED_VALUE else redactDiagnosticsText(value)
            }

        /**
         * Clamps and sanitizes a [MediaQoSSnapshot] before storing or serving over loopback MCP.
         * Drops non-finite/negative values and trims codec strings to prevent unsafe payloads.
         */
        fun sanitizeMediaQoS(snapshot: MediaQoSSnapshot): MediaQoSSnapshot = snapshot.copy(
            rttMs = snapshot.rttMs?.takeIf { it.isFinite() && it >= 0.0 },
            jitterMs = snapshot.jitterMs?.takeIf { it.isFinite() && it >= 0.0 },
            packetLossRatio = snapshot.packetLossRatio?.takeIf { it.isFinite() }?.coerceIn(0.0, 1.0),
            bitrateKbps = snapshot.bitrateKbps?.takeIf { it.isFinite() && it >= 0.0 },
            audioCodec = snapshot.audioCodec
                ?.trim()
                ?.takeIf { it.isNotEmpty() && it.length <= 32 && it.all { ch -> ch.isLetterOrDigit() || ch == '/' || ch == '-' || ch == '_' || ch == '.' } },
        )

        fun toolDefinitions(): List<McpToolDefinition> = listOf(
            McpToolDefinition(
                name = "client_get_state",
                description = "Return a snapshot of platform, server URL, connection state, selected channel, identity, mute/deafen flags, and counts.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {}
                },
            ),
            McpToolDefinition(
                name = "client_get_channel_tree",
                description = "Return the hierarchical channel tree built from the client's cached channels.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {}
                },
            ),
            McpToolDefinition(
                name = "client_select_channel",
                description = "Select a channel in the client state by channel_id.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") { add(JsonPrimitive("channel_id")) }
                    putJsonObject("properties") {
                        putJsonObject("channel_id") {
                            put("type", "string")
                            put("minLength", 1)
                        }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_connect",
                description = "Connect the client's voice transport using explicit join token parameters.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") {
                        add(JsonPrimitive("channel_id"))
                        add(JsonPrimitive("room_name"))
                        add(JsonPrimitive("url"))
                        add(JsonPrimitive("token"))
                        add(JsonPrimitive("identity"))
                    }
                    putJsonObject("properties") {
                        putJsonObject("channel_id") { put("type", "string"); put("minLength", 1) }
                        putJsonObject("room_name") { put("type", "string"); put("minLength", 1) }
                        putJsonObject("url") { put("type", "string"); put("minLength", 1) }
                        putJsonObject("token") { put("type", "string"); put("minLength", 1) }
                        putJsonObject("identity") { put("type", "string"); put("minLength", 1) }
                        putJsonObject("display_name") { put("type", "string") }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_disconnect",
                description = "Disconnect the client's active voice transport session.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {}
                },
            ),
            McpToolDefinition(
                name = "client_set_audio_state",
                description = "Update mute and/or deafen state (enforcing deafened=true implies muted=true).",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {
                        putJsonObject("muted") { put("type", "boolean") }
                        putJsonObject("deafened") { put("type", "boolean") }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_list_participants",
                description = "List participants currently tracked by the client, optionally filtered by channel_id.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {
                        putJsonObject("channel_id") { put("type", "string") }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_list_events",
                description = "Read recent client debug events.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {
                        putJsonObject("limit") {
                            put("type", "integer")
                            put("minimum", 1)
                            put("maximum", MAX_EVENT_LOG_CAPACITY)
                            put("default", DEFAULT_EVENT_LIMIT)
                        }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_sync_channels",
                description = "Replace the client's cached channel list for offline UI and tree debugging.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") { add(JsonPrimitive("channels")) }
                    putJsonObject("properties") {
                        putJsonObject("channels") {
                            put("type", "array")
                            putJsonObject("items") {
                                put("type", "object")
                                putJsonArray("required") {
                                    add(JsonPrimitive("id"))
                                    add(JsonPrimitive("name"))
                                    add(JsonPrimitive("room_name"))
                                }
                                putJsonObject("properties") {
                                    putJsonObject("id") { put("type", "string") }
                                    putJsonObject("parent_id") {
                                        putJsonArray("type") {
                                            add(JsonPrimitive("string"))
                                            add(JsonPrimitive("null"))
                                        }
                                    }
                                    putJsonObject("name") { put("type", "string") }
                                    putJsonObject("description") { put("type", "string") }
                                    putJsonObject("position") { put("type", "integer") }
                                    putJsonObject("max_users") { put("type", "integer") }
                                    putJsonObject("room_name") { put("type", "string") }
                                    putJsonObject("created_at") { put("type", "string") }
                                }
                            }
                        }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_simulate_participant",
                description = "Upsert or remove a mock participant for offline UI, speaking indicator, and presence debugging.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") {
                        add(JsonPrimitive("action"))
                        add(JsonPrimitive("id"))
                    }
                    putJsonObject("properties") {
                        putJsonObject("action") {
                            put("type", "string")
                            putJsonArray("enum") {
                                add(JsonPrimitive("upsert"))
                                add(JsonPrimitive("remove"))
                            }
                        }
                        putJsonObject("id") {
                            put("type", "string")
                            put("minLength", 1)
                        }
                        putJsonObject("display_name") { put("type", "string") }
                        putJsonObject("channel_id") { put("type", "string") }
                        putJsonObject("is_muted") { put("type", "boolean") }
                        putJsonObject("is_deafened") { put("type", "boolean") }
                        putJsonObject("talking_state") {
                            put("type", "string")
                            putJsonArray("enum") {
                                add(JsonPrimitive("passive"))
                                add(JsonPrimitive("talking"))
                            }
                        }
                    }
                },
            ),
            McpToolDefinition(
                name = "get_media_qos",
                description = "Read the client's standardized MediaQoSSnapshot (connection quality, RTT, jitter, packet loss ratio, bitrate, audio codec, transport type, ICE state, updated_at). Read-only, loopback/debug-only, and strictly redacted: never exposes candidate IPs, TURN credentials, or room JWTs.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {}
                },
            ),
            McpToolDefinition(
                name = "get_audio_health",
                description = "Read the client's strictly redacted audio health snapshot (5s watchdog stall state, recovery backoff status, and bidirectional input/output callback latency histogram with P95/P99 microseconds). Read-only, loopback/debug-only, and strictly redacted: never exposes raw IPs, JWTs, passwords, secrets, or audio samples.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {}
                },
            ),
            McpToolDefinition(
                name = "query_diagnostics_logs",
                description = "Query the client's bounded, strictly redacted structured diagnostics log ring buffer. Supports filtering by minimum level, category, and limit (clamped 1..256, default 50). Never exposes raw IPs, JWTs, passwords, secrets, Bearer tokens, or audio samples.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {
                        putJsonObject("level") {
                            put("type", "string")
                            putJsonArray("enum") {
                                listOf("verbose", "debug", "info", "warning", "error").forEach {
                                    add(JsonPrimitive(it))
                                }
                            }
                        }
                        putJsonObject("category") {
                            put("type", "string")
                            putJsonArray("enum") {
                                listOf("session", "transport", "audio", "rack", "network", "ui", "mcp", "security").forEach {
                                    add(JsonPrimitive(it))
                                }
                            }
                        }
                        putJsonObject("limit") {
                            put("type", "integer")
                            put("minimum", 1)
                            put("maximum", MAX_EVENT_LOG_CAPACITY)
                            put("default", DEFAULT_EVENT_LIMIT)
                        }
                    }
                },
            ),
        )

        fun resourceDefinitions(): List<McpResourceDefinition> = listOf(
            McpResourceDefinition(
                uri = "mumbo-client://state",
                name = "Client Session State",
                mimeType = "application/json",
            ),
            McpResourceDefinition(
                uri = "mumbo-client://channels",
                name = "Client Channel Tree",
                mimeType = "application/json",
            ),
            McpResourceDefinition(
                uri = "mumbo-client://participants",
                name = "Client Participants",
                mimeType = "application/json",
            ),
            McpResourceDefinition(
                uri = "mumbo-client://events",
                name = "Client Debug Events",
                mimeType = "application/json",
            ),
            McpResourceDefinition(
                uri = "mumbo-client://media-qos",
                name = "Client Media QoS",
                mimeType = "application/json",
                description = "Aggregated client media QoS snapshot without candidate IPs, TURN credentials, or room JWTs.",
            ),
            McpResourceDefinition(
                uri = "mumbo-client://audio-health",
                name = "Client Audio Health",
                mimeType = "application/json",
                description = "Redacted 5s audio watchdog state and bidirectional P95/P99 callback latency histogram without raw IPs, JWTs, passwords, secrets, or audio samples.",
            ),
        )

        fun promptDefinitions(): List<McpPromptDefinition> = listOf(
            McpPromptDefinition(
                name = "diagnose_client_session",
                description = "Inspect client connection state, audio mute/deafen state, participants, and recent events.",
                arguments = emptyList(),
            ),
            McpPromptDefinition(
                name = "verify_channel_tree_ui",
                description = "Validate channel tree hierarchy, sorting, and mock participant rendering offline.",
                arguments = listOf(
                    McpPromptArgument(
                        name = "channel_id",
                        description = "Optional channel ID to focus on.",
                        required = false,
                    ),
                ),
            ),
        )
    }
}

private fun JsonObject.stringArg(key: String): String? =
    (this[key] as? JsonPrimitive)?.stringOrNullStrict()

private fun JsonObject.booleanArg(key: String): Boolean? =
    (this[key] as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull

private fun JsonObject.intArg(key: String): Int? {
    val prim = this[key] as? JsonPrimitive ?: return null
    if (prim.isString) return null
    return prim.intOrNull ?: prim.doubleOrNull?.toInt()
}
