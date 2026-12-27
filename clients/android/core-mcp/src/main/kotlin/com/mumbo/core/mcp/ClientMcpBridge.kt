package com.mumbo.core.mcp

import com.mumbo.core.network.Channel
import com.mumbo.core.network.ChannelNode
import com.mumbo.core.network.EffectivePermissions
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
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import java.time.Instant
import java.util.TreeMap
import java.util.TreeSet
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
 * Implements all 35 canonical v2 tools, 12 canonical resources, and 2 canonical prompts with:
 * - 256-entry FIFO diagnostic event ring buffer
 * - `deafened = true` implies `muted = true`
 * - Strict JWT, WHIP stream key, ingest URL, and message body redaction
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
    private var transmitMode: String = "vad"
    private var isTransmitting: Boolean = false
    private var channels: List<Channel> = emptyList()
    private val participants: MutableList<McpParticipant> = mutableListOf()
    private val chatMessages: MutableList<CachedMessage> = mutableListOf()
    private val dmMessagesByPeer: MutableMap<String, MutableList<CachedMessage>> = TreeMap()
    private val participantAudio: MutableMap<String, ParticipantAudioOverride> = TreeMap()
    private val inputDevices: List<AudioDeviceEntry> = listOf(
        AudioDeviceEntry(id = "default-input", name = "System Default Microphone", kind = "input"),
        AudioDeviceEntry(id = "loopback-input", name = "Loopback Virtual Mic", kind = "input"),
    )
    private val outputDevices: List<AudioDeviceEntry> = listOf(
        AudioDeviceEntry(id = "default-output", name = "System Default Speaker", kind = "output"),
        AudioDeviceEntry(id = "loopback-output", name = "Loopback Virtual Output", kind = "output"),
    )
    private var selectedInputDeviceId: String? = "default-input"
    private var selectedOutputDeviceId: String? = "default-output"
    private val bookmarks: MutableList<BookmarkEntry> = mutableListOf()
    private val rpcHistory: ArrayDeque<SimulatedRpcEntry> = ArrayDeque(MAX_EVENT_LOG_CAPACITY)
    private val channelTypers: MutableMap<String, MutableSet<String>> = TreeMap()
    private val dmTypers: MutableMap<String, MutableSet<String>> = TreeMap()
    private val channelReadCursors: MutableMap<String, String> = TreeMap()
    private val dmReadCursors: MutableMap<String, String> = TreeMap()
    private val channelUnreadCounts: MutableMap<String, Int> = TreeMap()
    private val channelUnreadMentionCounts: MutableMap<String, Int> = TreeMap()
    private val dmUnreadCounts: MutableMap<String, Int> = TreeMap()
    private var pendingNotificationDestination: String? = null
    private val socialRelations: MutableMap<String, SocialRelationEntry> = TreeMap()
    private val ignoredIdentities: MutableSet<String> = TreeSet()
    private val pinnedChannelIds: MutableSet<String> = TreeSet()
    private val hiddenChannelIds: MutableSet<String> = TreeSet()
    private var showHiddenChannels: Boolean = false
    private var voiceAi: VoiceAiState = VoiceAiState()
    private var loopback: LoopbackState = LoopbackState()
    private var stageLayoutMode: String = "hidden"
    private var focusedStreamId: String? = null
    private val liveStreams: MutableMap<String, LiveStageStreamEntry> = TreeMap()
    private val events: ArrayDeque<McpDebugEvent> = ArrayDeque(MAX_EVENT_LOG_CAPACITY)
    private val diagnosticsLogs: ArrayDeque<DiagnosticsLogEntry> = ArrayDeque(MAX_DIAGNOSTICS_LOG_CAPACITY)
    private var mediaQoS: MediaQoSSnapshot? = null
    private var audioHealth: AudioHealthSnapshot? = null
    private var nextEventId: Long = 1L
    private var nextDiagnosticsLogId: Long = 1L
    private var nextChatId: Long = 1L
    private var nextDmId: Long = 1L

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

    /** Returns `true` when [targetIdentity] is marked ignored in local social preferences. */
    fun isSenderIgnored(targetIdentity: String): Boolean = synchronized(lock) {
        ignoredIdentities.contains(targetIdentity.trim())
    }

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

    private fun stateSnapshotJsonLocked(): JsonObject {
        val base = json.encodeToJsonElement(stateSnapshotLocked()) as JsonObject
        val totalDmCount = totalDmCountLocked()
        val totalUnread = channelUnreadCounts.values.sum() + dmUnreadCounts.values.sum()
        val totalUnreadMentions = channelUnreadMentionCounts.values.sum()
        return buildJsonObject {
            base.forEach { (key, value) -> put(key, value) }
            put("transmit_mode", transmitMode)
            put("is_transmitting", isTransmitting)
            put("chat_count", chatMessages.size)
            put("bookmark_count", bookmarks.size)
            put("dm_count", totalDmCount)
            put("total_unread_count", totalUnread)
            put("total_unread_mention_count", totalUnreadMentions)
            put("loopback_mode", loopback.mode)
            put("stage_layout_mode", stageLayoutMode)
            put("voice_ai_tier", voiceAi.tier)
        }
    }

    private fun totalDmCountLocked(): Int = dmMessagesByPeer.values.sumOf { it.size }

    private fun currentActorIdentityLocked(): String =
        identity?.takeIf { it.isNotEmpty() } ?: "local"

    private fun isSelfSenderLocked(sender: String): Boolean {
        val current = identity?.takeIf { it.isNotEmpty() }
        return if (current != null) sender == current else (sender == "local-user" || sender == "local")
    }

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
        "client_get_state" -> toolJsonResult(stateSnapshotJsonLocked())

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
            val targetChannel = channels.firstOrNull { it.id == channelId }
            if (targetChannel != null && !isChannelEnterable(targetChannel)) {
                return toolErrorResult("channel is not enterable")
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
            toolJsonResult(stateSnapshotJsonLocked())
        }

        "client_disconnect" -> {
            connectionState = McpConnectionState.Disconnected
            mediaQoS = null
            audioHealth = null
            actionHandler.onDisconnect()
            recordEventLocked("disconnected", "voice transport disconnected")
            toolJsonResult(stateSnapshotJsonLocked())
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
                val hasPassword = when (val hp = obj["has_password"]) {
                    null, JsonNull -> false
                    is JsonPrimitive -> hp.takeIf { !it.isString }?.booleanOrNull
                        ?: return toolErrorResult("channel has_password must be a boolean")
                    else -> return toolErrorResult("channel has_password must be a boolean")
                }
                val myPermissions = when (val mp = obj["my_permissions"]) {
                    null, JsonNull -> null
                    is JsonObject -> parseEffectivePermissions(mp)
                        ?: return toolErrorResult("channel my_permissions contains invalid field type")
                    else -> return toolErrorResult("channel my_permissions must be an object or null")
                }
                normalized.add(
                    Channel(
                        id = id,
                        parentId = parentId,
                        name = chName,
                        description = obj.stringArg("description") ?: "",
                        position = obj.intArg("position") ?: 0,
                        maxUsers = obj.intArg("max_users") ?: 0,
                        hasPassword = hasPassword,
                        roomName = roomName,
                        createdAt = obj.stringArg("created_at") ?: "",
                        myPermissions = myPermissions,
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

        "client_set_transmit_mode" -> {
            val mode = args.stringArg("transmit_mode")?.trim().orEmpty()
            if (mode != "vad" && mode != "ptt") {
                return toolErrorResult("transmit_mode must be 'vad' or 'ptt'")
            }
            val txArg = args.booleanArg("transmitting")
            transmitMode = mode
            if (txArg != null) {
                isTransmitting = txArg
            } else if (mode == "vad") {
                isTransmitting = false
            }
            recordEventLocked(
                type = "transmit_mode_changed",
                summary = transmitMode,
                data = buildJsonObject {
                    put("transmit_mode", transmitMode)
                    put("is_transmitting", isTransmitting)
                },
            )
            toolJsonResult(
                buildJsonObject {
                    put("transmit_mode", transmitMode)
                    put("is_transmitting", isTransmitting)
                },
            )
        }

        "client_send_chat" -> {
            val text = args.stringArg("text")?.trim().orEmpty()
            if (text.isEmpty()) {
                return toolErrorResult("text is required")
            }
            val channelId = args.stringArg("channel_id")?.trim()?.takeIf { it.isNotEmpty() }
                ?: selectedChannelId
                ?: "root"
            val sender = args.stringArg("sender")?.trim()?.takeIf { it.isNotEmpty() }
                ?: identity
                ?: "local-user"
            val transportMode = args.stringArg("transport_mode")?.trim()?.takeIf { it.isNotEmpty() }
                ?: "text_stream"
            if (transportMode != "text_stream" && transportMode != "legacy") {
                return toolErrorResult("transport_mode must be 'text_stream' or 'legacy'")
            }
            val replyToId = args.optionalTrimmedStringArg("reply_to_id")
            val (attachmentIds, attOk) = args.stringListArg("attachment_ids")
            if (!attOk) {
                return toolErrorResult("attachment_ids must be an array of strings")
            }
            val mentionAll = args.booleanArg("mention_all") ?: false
            val (mentionIdentities, mentionOk) = args.stringListArg("mention_identities")
            if (!mentionOk) {
                return toolErrorResult("mention_identities must be an array of strings")
            }
            val currentId = identity?.takeIf { it.isNotEmpty() }
            val mentionedMe = mentionAll || (currentId != null && mentionIdentities.orEmpty().contains(currentId))
            val msg = CachedMessage(
                id = (nextChatId++).toString(),
                numericId = nextChatId - 1L,
                scope = "channel",
                channelId = channelId,
                peerIdentity = null,
                sender = sender,
                text = text,
                transportMode = transportMode,
                replyToId = replyToId,
                attachmentIds = attachmentIds.orEmpty().toMutableList(),
                mentionedMe = mentionedMe,
                timestampMs = clock().toEpochMilli(),
            )
            if (chatMessages.size >= MAX_CHAT_HISTORY) {
                chatMessages.removeAt(0)
            }
            chatMessages.add(msg)

            val selfSender = isSelfSenderLocked(sender)
            if (!selfSender && channelId != selectedChannelId) {
                channelUnreadCounts[channelId] = (channelUnreadCounts[channelId] ?: 0) + 1
                if (mentionedMe) {
                    channelUnreadMentionCounts[channelId] = (channelUnreadMentionCounts[channelId] ?: 0) + 1
                }
            }
            // Security invariant: never store message text body in events or diagnostics logs.
            recordEventLocked(
                type = "chat_sent",
                summary = channelId,
                data = buildJsonObject {
                    put("channel_id", channelId)
                    put("transport_mode", transportMode)
                    put("message_id", msg.numericId ?: msg.id.toLongOrNull() ?: 0L)
                },
            )
            toolJsonResult(messageToJsonLocked(msg))
        }

        "client_list_chat" -> {
            val channelFilter = args.stringArg("channel_id")?.trim()?.takeIf { it.isNotEmpty() }
            val limit = (args.intArg("limit") ?: DEFAULT_EVENT_LIMIT).coerceIn(1, MAX_CHAT_HISTORY)
            val filtered = if (channelFilter != null) {
                chatMessages.filter { it.channelId == channelFilter }
            } else {
                chatMessages.toList()
            }
            val items = if (filtered.size <= limit) filtered else filtered.takeLast(limit)
            toolJsonResult(
                buildJsonObject {
                    put("count", items.size)
                    put("messages", buildJsonArray { items.forEach { add(messageToJsonLocked(it)) } })
                },
            )
        }

        "client_set_participant_audio" -> {
            val participantId = args.stringArg("participant_id")?.trim().orEmpty()
            if (participantId.isEmpty()) {
                return toolErrorResult("participant_id is required")
            }
            val current = participantAudio[participantId] ?: ParticipantAudioOverride()
            val updatedMuted = args.booleanArg("local_muted") ?: current.localMuted
            val volumeArg = args.doubleArg("local_volume")
            val updatedVolume = if (volumeArg != null) volumeArg.coerceIn(0.0, 2.0) else current.localVolume
            val updated = ParticipantAudioOverride(localMuted = updatedMuted, localVolume = updatedVolume)
            participantAudio[participantId] = updated
            recordEventLocked(
                type = "participant_audio_updated",
                summary = participantId,
                data = buildJsonObject {
                    put("participant_id", participantId)
                    put("local_muted", updated.localMuted)
                    put("local_volume", updated.localVolume)
                },
            )
            toolJsonResult(
                buildJsonObject {
                    put("participant_id", participantId)
                    put("local_muted", updated.localMuted)
                    put("local_volume", updated.localVolume)
                },
            )
        }

        "client_list_audio_devices" -> toolJsonResult(
            buildJsonObject {
                put("input_devices", buildJsonArray { inputDevices.forEach { add(audioDeviceToJson(it)) } })
                put("output_devices", buildJsonArray { outputDevices.forEach { add(audioDeviceToJson(it)) } })
                put("selected_input_device_id", selectedInputDeviceId?.let(::JsonPrimitive) ?: JsonNull)
                put("selected_output_device_id", selectedOutputDeviceId?.let(::JsonPrimitive) ?: JsonNull)
            },
        )

        "client_select_audio_device" -> {
            val kind = args.stringArg("kind")?.trim().orEmpty()
            val deviceId = args.stringArg("device_id")?.trim().orEmpty()
            if (deviceId.isEmpty()) {
                return toolErrorResult("device_id is required")
            }
            when (kind) {
                "input" -> {
                    if (inputDevices.none { it.id == deviceId }) {
                        return toolErrorResult("unknown input device_id")
                    }
                    selectedInputDeviceId = deviceId
                }
                "output" -> {
                    if (outputDevices.none { it.id == deviceId }) {
                        return toolErrorResult("unknown output device_id")
                    }
                    selectedOutputDeviceId = deviceId
                }
                else -> return toolErrorResult("kind must be 'input' or 'output'")
            }
            recordEventLocked(
                type = "audio_device_selected",
                summary = deviceId,
                data = buildJsonObject {
                    put("kind", kind)
                    put("device_id", deviceId)
                },
            )
            toolJsonResult(
                buildJsonObject {
                    put("kind", kind)
                    put("selected_device_id", deviceId)
                },
            )
        }

        "client_manage_bookmarks" -> {
            when (args.stringArg("action")?.trim().orEmpty()) {
                "list" -> toolJsonResult(
                    buildJsonObject {
                        put("count", bookmarks.size)
                        put("bookmarks", buildJsonArray { bookmarks.forEach { add(bookmarkToJson(it)) } })
                    },
                )
                "add" -> {
                    val baseUrl = args.stringArg("base_url")?.trim().orEmpty()
                    val ident = args.stringArg("identity")?.trim().orEmpty()
                    if (baseUrl.isEmpty() || ident.isEmpty()) {
                        return toolErrorResult("base_url and identity are required for action='add'")
                    }
                    val id = args.stringArg("id")?.trim()?.takeIf { it.isNotEmpty() }
                        ?: "bm-${bookmarks.size + 1}"
                    val bmName = args.stringArg("name")?.trim()?.takeIf { it.isNotEmpty() } ?: baseUrl
                    val displayName = args.stringArg("display_name")?.trim()?.takeIf { it.isNotEmpty() } ?: ident
                    val bm = BookmarkEntry(
                        id = id,
                        name = bmName,
                        baseUrl = baseUrl,
                        identity = ident,
                        displayName = displayName,
                    )
                    val existingIdx = bookmarks.indexOfFirst { it.id == id }
                    if (existingIdx >= 0) {
                        bookmarks[existingIdx] = bm
                    } else {
                        bookmarks.add(bm)
                    }
                    toolJsonResult(
                        buildJsonObject {
                            put("bookmark", bookmarkToJson(bm))
                            put("count", bookmarks.size)
                        },
                    )
                }
                "remove" -> {
                    val id = args.stringArg("id")?.trim().orEmpty()
                    if (id.isEmpty()) {
                        return toolErrorResult("id is required for action='remove'")
                    }
                    val removed = bookmarks.removeAll { it.id == id }
                    toolJsonResult(
                        buildJsonObject {
                            put("removed", removed)
                            put("id", id)
                            put("count", bookmarks.size)
                        },
                    )
                }
                else -> toolErrorResult("action must be 'list', 'add', or 'remove'")
            }
        }

        "client_simulate_rpc" -> {
            val rpcMethod = args.stringArg("method")?.trim().orEmpty()
            val payload = args.stringArg("payload") ?: ""
            if (rpcMethod.startsWith(RESERVED_LK_RPC_PREFIX)) {
                return toolErrorResult("reserved lk.rpc prefix is forbidden")
            }
            if (!rpcMethod.startsWith(MUMBO_RPC_PREFIX) || rpcMethod.length <= MUMBO_RPC_PREFIX.length) {
                return toolErrorResult("method must start with 'mumbo.rpc.'")
            }
            val sourceIdentity = args.stringArg("source_identity")?.trim()?.takeIf { it.isNotEmpty() } ?: "server"
            val targetChannelId = args.stringArg("target_channel_id")?.trim()?.takeIf { it.isNotEmpty() }
            if (targetChannelId != null) {
                selectedChannelId = targetChannelId
            }
            val entry = SimulatedRpcEntry(
                method = rpcMethod,
                payload = payload,
                sourceIdentity = sourceIdentity,
                targetChannelId = targetChannelId,
                timestampMs = clock().toEpochMilli(),
            )
            if (rpcHistory.size >= MAX_EVENT_LOG_CAPACITY) {
                rpcHistory.removeFirst()
            }
            rpcHistory.addLast(entry)
            recordEventLocked(
                type = "rpc_simulated",
                summary = rpcMethod,
                data = buildJsonObject {
                    put("method", rpcMethod)
                    put("source_identity", sourceIdentity)
                },
            )
            toolJsonResult(
                buildJsonObject {
                    put("accepted", true)
                    put("method", entry.method)
                    put("selected_channel_id", selectedChannelId?.let(::JsonPrimitive) ?: JsonNull)
                },
            )
        }

        "client_send_dm" -> {
            val peerIdentity = args.stringArg("peer_identity")?.trim().orEmpty()
            val text = args.stringArg("text")?.trim().orEmpty()
            if (peerIdentity.isEmpty() || text.isEmpty()) {
                return toolErrorResult("peer_identity and text are required")
            }
            val sender = args.stringArg("sender")?.trim()?.takeIf { it.isNotEmpty() }
                ?: currentActorIdentityLocked()
            val replyToId = args.optionalTrimmedStringArg("reply_to_id")
            val (attachmentIds, attOk) = args.stringListArg("attachment_ids")
            if (!attOk) {
                return toolErrorResult("attachment_ids must be an array of strings")
            }
            val msg = CachedMessage(
                id = "dm-${nextDmId++}",
                numericId = null,
                scope = "direct",
                channelId = null,
                peerIdentity = peerIdentity,
                sender = sender,
                text = text,
                transportMode = null,
                replyToId = replyToId,
                attachmentIds = attachmentIds.orEmpty().toMutableList(),
                timestampMs = clock().toEpochMilli(),
            )
            val list = dmMessagesByPeer.getOrPut(peerIdentity) { mutableListOf() }
            if (list.size >= MAX_CHAT_HISTORY) {
                list.removeAt(0)
            }
            list.add(msg)
            if (!isSelfSenderLocked(sender)) {
                dmUnreadCounts[peerIdentity] = (dmUnreadCounts[peerIdentity] ?: 0) + 1
            }
            // Security invariant: never store DM text body or peer identity in events or diagnostics logs.
            recordEventLocked(
                type = "dm_sent",
                summary = "direct message sent",
                data = buildJsonObject {
                    put("message_id", msg.id)
                    put("scope", "direct")
                },
            )
            toolJsonResult(
                buildJsonObject {
                    put("message", messageToJsonLocked(msg))
                    put("dm_count", totalDmCountLocked())
                },
            )
        }

        "client_list_dms" -> {
            val peerFilter = args.stringArg("peer_identity")?.trim()?.takeIf { it.isNotEmpty() }
            val limit = (args.intArg("limit") ?: DEFAULT_EVENT_LIMIT).coerceIn(1, MAX_DM_LIST_LIMIT)
            if (peerFilter == null) {
                val conversations = dmConversationsJsonLocked()
                toolJsonResult(
                    buildJsonObject {
                        put("conversations", conversations)
                        put("count", conversations.size)
                    },
                )
            } else {
                val allMsgs = dmMessagesByPeer[peerFilter].orEmpty()
                val slice = if (allMsgs.size <= limit) allMsgs else allMsgs.takeLast(limit)
                val unread = dmUnreadCounts[peerFilter] ?: 0
                val peerLastRead = dmReadCursors[peerFilter]
                toolJsonResult(
                    buildJsonObject {
                        put("peer_identity", peerFilter)
                        put("messages", buildJsonArray { slice.forEach { add(messageToJsonLocked(it)) } })
                        put("count", slice.size)
                        put("unread_count", unread)
                        if (peerLastRead != null) put("peer_last_read_id", peerLastRead)
                    },
                )
            }
        }

        "client_edit_message" -> {
            val scope = args.stringArg("scope")?.trim().orEmpty()
            val messageId = args.messageIdArg("message_id")
            val text = args.stringArg("text")?.trim().orEmpty()
            if (messageId.isNullOrEmpty() || text.isEmpty()) {
                return toolErrorResult("message_id and non-empty text are required")
            }
            val target = findMessageLocked(scope, messageId, args)
                ?: return toolErrorResult(targetMessageError(scope, args))
            if (target.deleted) {
                return toolErrorResult("cannot edit a deleted message")
            }
            target.text = text
            target.editedAtMs = clock().toEpochMilli()
            // Security invariant: never log message text body.
            recordEventLocked(
                type = "message_edited",
                summary = "message edited",
                data = buildJsonObject {
                    put("scope", scope)
                    put("message_id", target.id)
                    if (scope == "channel" && target.channelId != null) {
                        put("channel_id", target.channelId)
                    }
                },
            )
            toolJsonResult(buildJsonObject { put("message", messageToJsonLocked(target)) })
        }

        "client_delete_message" -> {
            val scope = args.stringArg("scope")?.trim().orEmpty()
            val messageId = args.messageIdArg("message_id")
            if (messageId.isNullOrEmpty()) {
                return toolErrorResult("message_id is required")
            }
            val target = findMessageLocked(scope, messageId, args)
                ?: return toolErrorResult(targetMessageError(scope, args))
            if (!target.deleted) {
                target.deleted = true
                target.deletedAtMs = clock().toEpochMilli()
                target.text = ""
                target.attachmentIds.clear()
                target.reactions.clear()
            }
            recordEventLocked(
                type = "message_deleted",
                summary = "message deleted",
                data = buildJsonObject {
                    put("scope", scope)
                    put("message_id", target.id)
                    if (scope == "channel" && target.channelId != null) {
                        put("channel_id", target.channelId)
                    }
                },
            )
            toolJsonResult(
                buildJsonObject {
                    put("message", messageToJsonLocked(target))
                    put("deleted", true)
                },
            )
        }

        "client_toggle_reaction" -> {
            val scope = args.stringArg("scope")?.trim().orEmpty()
            val messageId = args.messageIdArg("message_id")
            val emoji = args.stringArg("emoji")?.trim().orEmpty()
            val action = args.stringArg("action")?.trim().orEmpty()
            if (messageId.isNullOrEmpty()) {
                return toolErrorResult("message_id is required")
            }
            if (emoji.isEmpty() || emoji.contains('/') || emoji.contains('\\')) {
                return toolErrorResult("emoji must be non-empty and must not contain '/' or '\\'")
            }
            if (action != "add" && action != "remove") {
                return toolErrorResult("action must be 'add' or 'remove'")
            }
            val actor = args.stringArg("actor")?.trim()?.takeIf { it.isNotEmpty() }
                ?: currentActorIdentityLocked()
            val target = findMessageLocked(scope, messageId, args)
                ?: return toolErrorResult(targetMessageError(scope, args))
            if (target.deleted) {
                return toolErrorResult("cannot react to a deleted message")
            }
            when (action) {
                "add" -> {
                    target.reactions.getOrPut(emoji) { TreeSet() }.add(actor)
                }
                "remove" -> {
                    val actors = target.reactions[emoji]
                    if (actors != null) {
                        actors.remove(actor)
                        if (actors.isEmpty()) {
                            target.reactions.remove(emoji)
                        }
                    }
                }
            }
            val reactionsJson = reactionsToJsonLocked(target.reactions)
            toolJsonResult(
                buildJsonObject {
                    put("message_id", target.id)
                    put("scope", scope)
                    put("emoji", emoji)
                    put("action", action)
                    put("reactions", reactionsJson)
                },
            )
        }

        "client_set_typing" -> {
            val scope = args.stringArg("scope")?.trim().orEmpty()
            val targetId = args.stringArg("target_id")?.trim().orEmpty()
            val isTyping = args.booleanArg("is_typing")
            if (scope != "channel" && scope != "direct") {
                return toolErrorResult("scope must be 'channel' or 'direct'")
            }
            if (targetId.isEmpty() || isTyping == null) {
                return toolErrorResult("target_id and is_typing are required")
            }
            val typerId = args.stringArg("identity")?.trim()?.takeIf { it.isNotEmpty() }
                ?: currentActorIdentityLocked()
            val map = if (scope == "channel") channelTypers else dmTypers
            if (isTyping) {
                map.getOrPut(targetId) { TreeSet() }.add(typerId)
            } else {
                val set = map[targetId]
                if (set != null) {
                    set.remove(typerId)
                    if (set.isEmpty()) {
                        map.remove(targetId)
                    }
                }
            }
            val activeTypers = map[targetId]?.toList().orEmpty()
            toolJsonResult(
                buildJsonObject {
                    put("scope", scope)
                    put("target_id", targetId)
                    put("identity", typerId)
                    put("is_typing", isTyping)
                    put("active_typers", buildJsonArray { activeTypers.forEach { add(JsonPrimitive(it)) } })
                },
            )
        }

        "client_mark_read" -> {
            val scope = args.stringArg("scope")?.trim().orEmpty()
            val targetId = args.stringArg("target_id")?.trim().orEmpty()
            val lastReadId = args.stringArg("last_read_message_id")?.trim().orEmpty()
            if (scope != "channel" && scope != "direct") {
                return toolErrorResult("scope must be 'channel' or 'direct'")
            }
            if (targetId.isEmpty() || lastReadId.isEmpty()) {
                return toolErrorResult("target_id and last_read_message_id are required")
            }
            val resultCursor: String
            val unreadCount: Int
            val unreadMentionCount: Int
            if (scope == "channel") {
                val msgs = chatMessages.filter { it.channelId == targetId }
                resultCursor = advanceReadCursor(channelReadCursors[targetId], lastReadId, msgs)
                channelReadCursors[targetId] = resultCursor
                val cursorIdx = msgs.indexOfFirst { it.id == resultCursor || it.numericId?.toString() == resultCursor }
                if (cursorIdx >= 0) {
                    val after = msgs.subList(cursorIdx + 1, msgs.size).filter { !isSelfSenderLocked(it.sender) }
                    unreadCount = after.size
                    unreadMentionCount = after.count { it.mentionedMe }
                } else {
                    unreadCount = 0
                    unreadMentionCount = 0
                }
                if (unreadCount == 0) {
                    channelUnreadCounts.remove(targetId)
                    channelUnreadMentionCounts.remove(targetId)
                } else {
                    channelUnreadCounts[targetId] = unreadCount
                    if (unreadMentionCount == 0) {
                        channelUnreadMentionCounts.remove(targetId)
                    } else {
                        channelUnreadMentionCounts[targetId] = unreadMentionCount
                    }
                }
            } else {
                val msgs = dmMessagesByPeer[targetId].orEmpty()
                resultCursor = advanceReadCursor(dmReadCursors[targetId], lastReadId, msgs)
                dmReadCursors[targetId] = resultCursor
                val cursorIdx = msgs.indexOfFirst { it.id == resultCursor }
                unreadCount = if (cursorIdx >= 0) {
                    msgs.subList(cursorIdx + 1, msgs.size).count { !isSelfSenderLocked(it.sender) }
                } else {
                    0
                }
                unreadMentionCount = 0
                if (unreadCount == 0) {
                    dmUnreadCounts.remove(targetId)
                } else {
                    dmUnreadCounts[targetId] = unreadCount
                }
            }
            toolJsonResult(
                buildJsonObject {
                    put("scope", scope)
                    put("target_id", targetId)
                    put("last_read_message_id", resultCursor)
                    put("unread_count", unreadCount)
                    put("unread_mention_count", unreadMentionCount)
                },
            )
        }

        "client_set_social_relation" -> {
            val targetIdentity = args.stringArg("identity")?.trim().orEmpty()
            if (targetIdentity.isEmpty()) {
                return toolErrorResult("identity is required")
            }
            val current = socialRelations[targetIdentity] ?: SocialRelationEntry(identity = targetIdentity)
            val isFriend = args.booleanArg("is_friend") ?: current.isFriend
            val isIgnored = args.booleanArg("is_ignored") ?: current.isIgnored
            val alias = if (args.containsKey("alias")) {
                when (val raw = args["alias"]) {
                    null, JsonNull -> null
                    is JsonPrimitive -> raw.stringOrNullStrict()?.trim()?.takeIf { it.isNotEmpty() }
                    else -> return toolErrorResult("alias must be a string or null")
                }
            } else {
                current.alias
            }
            val note = if (args.containsKey("note")) {
                when (val raw = args["note"]) {
                    null, JsonNull -> null
                    is JsonPrimitive -> raw.stringOrNullStrict()?.trim()?.takeIf { it.isNotEmpty() }
                    else -> return toolErrorResult("note must be a string or null")
                }
            } else {
                current.note
            }
            val updated = SocialRelationEntry(
                identity = targetIdentity,
                isFriend = isFriend,
                isIgnored = isIgnored,
                alias = alias,
                note = note,
            )
            socialRelations[targetIdentity] = updated
            if (updated.isIgnored) {
                ignoredIdentities.add(targetIdentity)
            } else {
                ignoredIdentities.remove(targetIdentity)
            }
            toolJsonResult(socialRelationToJson(updated))
        }

        "client_set_channel_preference" -> {
            val pinnedArg = args.booleanArg("pinned")
            val hiddenArg = args.booleanArg("hidden")
            val showHiddenArg = args.booleanArg("show_hidden_channels")
            val channelId = args.stringArg("channel_id")?.trim()?.takeIf { it.isNotEmpty() }
            if ((pinnedArg != null || hiddenArg != null) && channelId == null) {
                return toolErrorResult("channel_id is required when setting pinned or hidden")
            }
            if (channelId != null && channels.none { it.id == channelId }) {
                return toolErrorResult("unknown channel_id")
            }
            if (channelId != null && pinnedArg != null) {
                if (pinnedArg) pinnedChannelIds.add(channelId) else pinnedChannelIds.remove(channelId)
            }
            if (channelId != null && hiddenArg != null) {
                if (hiddenArg) hiddenChannelIds.add(channelId) else hiddenChannelIds.remove(channelId)
            }
            if (showHiddenArg != null) {
                showHiddenChannels = showHiddenArg
            }
            toolJsonResult(channelPreferencesToJsonLocked())
        }

        "client_get_voice_ai" -> toolJsonResult(voiceAiToJsonLocked())

        "client_set_voice_ai" -> {
            val newTier = args.stringArg("tier")?.trim()
            if (newTier != null && newTier !in VOICE_AI_TIERS) {
                return toolErrorResult("tier must be one of: off, standard, enhanced, ultra")
            }
            val newBvc = args.stringArg("bvc_level")?.trim()
            if (newBvc != null && newBvc !in VOICE_AI_BVC_LEVELS) {
                return toolErrorResult("bvc_level must be one of: off, low, medium, high")
            }
            val newAec = args.stringArg("aec_mode")?.trim()
            if (newAec != null && newAec !in VOICE_AI_AEC_MODES) {
                return toolErrorResult("aec_mode must be one of: software_aec3, system, off")
            }
            val tier = newTier ?: voiceAi.tier
            val bvcLevel = newBvc ?: voiceAi.bvcLevel
            val aecMode = newAec ?: voiceAi.aecMode
            val rnnoiseEnabled = args.booleanArg("rnnoise_enabled") ?: voiceAi.rnnoiseEnabled
            val priorityDuckingEnabled = args.booleanArg("priority_ducking_enabled") ?: voiceAi.priorityDuckingEnabled
            val duckFactor = args.doubleArg("duck_factor")?.coerceIn(0.0, 1.0) ?: voiceAi.duckFactor
            val ttsEnabled = args.booleanArg("tts_enabled") ?: voiceAi.ttsEnabled
            val runtimeActive = tier != "off" || rnnoiseEnabled
            voiceAi = VoiceAiState(
                tier = tier,
                bvcLevel = bvcLevel,
                aecMode = aecMode,
                rnnoiseEnabled = rnnoiseEnabled,
                priorityDuckingEnabled = priorityDuckingEnabled,
                duckFactor = duckFactor,
                ttsEnabled = ttsEnabled,
                runtimeActive = runtimeActive,
                fallbackReason = voiceAi.fallbackReason,
            )
            recordEventLocked(
                type = "voice_ai_updated",
                summary = "voice ai updated",
                data = buildJsonObject {
                    put("tier", voiceAi.tier)
                    put("bvc_level", voiceAi.bvcLevel)
                    put("aec_mode", voiceAi.aecMode)
                    put("rnnoise_enabled", voiceAi.rnnoiseEnabled)
                    put("runtime_active", voiceAi.runtimeActive)
                },
            )
            toolJsonResult(voiceAiToJsonLocked())
        }

        "client_set_loopback" -> {
            val mode = args.stringArg("mode")?.trim().orEmpty()
            if (mode !in LOOPBACK_MODES) {
                return toolErrorResult("mode must be one of: off, local, server")
            }
            val gain = args.doubleArg("gain")?.coerceIn(0.0, 2.0) ?: loopback.gain
            loopback = LoopbackState(
                mode = mode,
                gain = gain,
                latencyMs = loopback.latencyMs,
            )
            val isActive = mode != "off"
            val outputMuted = isDeafened
            recordEventLocked(
                type = "loopback_updated",
                summary = mode,
                data = buildJsonObject {
                    put("mode", mode)
                    put("gain", gain)
                    put("is_active", isActive)
                    put("output_muted", outputMuted)
                },
            )
            toolJsonResult(loopbackToJsonLocked())
        }

        "client_set_live_stage" -> {
            var nextLayout = stageLayoutMode
            if (args.containsKey("layout_mode")) {
                val layoutArg = args.stringArg("layout_mode")?.trim().orEmpty()
                if (layoutArg !in STAGE_LAYOUT_MODES) {
                    return toolErrorResult("layout_mode must be one of: hidden, grid, spotlight")
                }
                nextLayout = layoutArg
            }
            var nextFocused = focusedStreamId
            if (args.containsKey("focused_stream_id")) {
                nextFocused = when (val raw = args["focused_stream_id"]) {
                    null, JsonNull -> null
                    is JsonPrimitive -> raw.stringOrNullStrict()?.trim()?.takeIf { it.isNotEmpty() }
                    else -> return toolErrorResult("focused_stream_id must be a string or null")
                }
            }
            var streamOp: (() -> Unit)? = null
            if (args.containsKey("simulate_stream") && args["simulate_stream"] != JsonNull) {
                val sim = args["simulate_stream"] as? JsonObject
                    ?: return toolErrorResult("simulate_stream must be an object")
                val action = sim.stringArg("action")?.trim().orEmpty()
                val streamId = sim.stringArg("id")?.trim().orEmpty()
                if (streamId.isEmpty()) {
                    return toolErrorResult("simulate_stream.id is required")
                }
                when (action) {
                    "remove" -> {
                        streamOp = {
                            liveStreams.remove(streamId)
                            if (focusedStreamId == streamId) {
                                focusedStreamId = null
                            }
                        }
                    }
                    "upsert" -> {
                        val existing = liveStreams[streamId]
                        val source = sim.stringArg("source")?.trim() ?: existing?.source ?: "screen_share"
                        if (source !in LIVE_STAGE_SOURCES) {
                            return toolErrorResult("simulate_stream.source must be 'screen_share' or 'whip'")
                        }
                        val status = sim.stringArg("status")?.trim() ?: existing?.status ?: "live"
                        if (status !in LIVE_STAGE_STATUSES) {
                            return toolErrorResult("simulate_stream.status must be 'live', 'pending', or 'ended'")
                        }
                        val participantIdentity = sim.stringArg("participant_identity")?.trim()?.takeIf { it.isNotEmpty() }
                            ?: existing?.participantIdentity
                            ?: currentActorIdentityLocked()
                        val title = sim.stringArg("title")?.trim()?.takeIf { it.isNotEmpty() }
                            ?: existing?.title
                            ?: streamId
                        // Security invariant: never store or return WHIP stream keys or ingest URLs.
                        val entry = LiveStageStreamEntry(
                            id = streamId,
                            participantIdentity = participantIdentity,
                            source = source,
                            title = title,
                            status = status,
                        )
                        streamOp = {
                            liveStreams[streamId] = entry
                        }
                    }
                    else -> return toolErrorResult("simulate_stream.action must be 'upsert' or 'remove'")
                }
            }
            stageLayoutMode = nextLayout
            focusedStreamId = nextFocused
            streamOp?.invoke()
            recordEventLocked(
                type = "live_stage_updated",
                summary = stageLayoutMode,
                data = buildJsonObject {
                    put("layout_mode", stageLayoutMode)
                    put("stream_count", liveStreams.size)
                },
            )
            toolJsonResult(liveStageToJsonLocked())
        }

        "client_get_unread_summary" -> toolJsonResult(unreadSummaryToJsonLocked())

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
            "mumbo-client://state" -> stateSnapshotJsonLocked()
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
            "mumbo-client://chat" -> buildJsonObject {
                put("count", chatMessages.size)
                put("messages", buildJsonArray { chatMessages.forEach { add(messageToJsonLocked(it)) } })
            }
            "mumbo-client://audio" -> buildJsonObject {
                put("transmit_mode", transmitMode)
                put("is_transmitting", isTransmitting)
                put("input_devices", buildJsonArray { inputDevices.forEach { add(audioDeviceToJson(it)) } })
                put("output_devices", buildJsonArray { outputDevices.forEach { add(audioDeviceToJson(it)) } })
                put("selected_input_device_id", selectedInputDeviceId?.let(::JsonPrimitive) ?: JsonNull)
                put("selected_output_device_id", selectedOutputDeviceId?.let(::JsonPrimitive) ?: JsonNull)
                putJsonObject("participant_audio") {
                    participantAudio.forEach { (pid, ov) ->
                        putJsonObject(pid) {
                            put("local_muted", ov.localMuted)
                            put("local_volume", ov.localVolume)
                        }
                    }
                }
            }
            "mumbo-client://audio-health" -> audioHealthPayloadLocked()
            "mumbo-client://direct-messages" -> buildJsonObject {
                put("conversations", dmConversationsJsonLocked())
                putJsonObject("messages_by_peer") {
                    dmMessagesByPeer.forEach { (peer, msgs) ->
                        put(peer, buildJsonArray { msgs.forEach { add(messageToJsonLocked(it)) } })
                    }
                }
                putJsonObject("active_dm_typers") {
                    dmTypers.forEach { (peer, typers) ->
                        put(peer, buildJsonArray { typers.forEach { add(JsonPrimitive(it)) } })
                    }
                }
                put("total_dm_count", totalDmCountLocked())
            }
            "mumbo-client://social" -> buildJsonObject {
                put("relations", buildJsonArray { socialRelations.values.forEach { add(socialRelationToJson(it)) } })
                put("pinned_channel_ids", buildJsonArray { pinnedChannelIds.forEach { add(JsonPrimitive(it)) } })
                put("hidden_channel_ids", buildJsonArray { hiddenChannelIds.forEach { add(JsonPrimitive(it)) } })
                put("show_hidden_channels", showHiddenChannels)
            }
            "mumbo-client://voice-ai" -> buildJsonObject {
                put("voice_ai", voiceAiToJsonLocked())
                put("loopback", loopbackToJsonLocked())
            }
            "mumbo-client://live-stage" -> liveStageToJsonLocked()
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
        put("has_password", channel.hasPassword)
        put("room_name", channel.roomName)
        put("created_at", channel.createdAt)
        channel.myPermissions?.let { perms ->
            put("my_permissions", json.encodeToJsonElement(EffectivePermissions.serializer(), perms))
        }
    }

    private fun channelNodeToJson(node: ChannelNode): JsonObject {
        val enterable = isChannelEnterable(node.channel)
        val presentationKind = when {
            !enterable && node.children.isNotEmpty() -> "category_folder"
            !enterable -> "restricted_channel"
            node.channel.hasPassword -> "password_channel"
            else -> "channel"
        }
        return buildJsonObject {
            put("channel", channelToJson(node.channel))
            put("presentation_kind", presentationKind)
            put("is_enterable", enterable)
            putJsonArray("children") {
                node.children.forEach { add(channelNodeToJson(it)) }
            }
        }
    }

    private fun isChannelEnterable(channel: Channel): Boolean = channel.myPermissions?.enter != false

    private fun parseEffectivePermissions(obj: JsonObject): EffectivePermissions? {
        fun optBool(key: String, default: Boolean): Boolean? = when (val raw = obj[key]) {
            null, JsonNull -> default
            is JsonPrimitive -> raw.takeIf { !it.isString }?.booleanOrNull
            else -> null
        }
        return EffectivePermissions(
            traverse = optBool("traverse", true) ?: return null,
            enter = optBool("enter", true) ?: return null,
            speak = optBool("speak", true) ?: return null,
            textMessage = optBool("text_message", true) ?: return null,
            screenShare = optBool("screen_share", false) ?: return null,
            screenShareAudio = optBool("screen_share_audio", false) ?: return null,
            camera = optBool("camera", false) ?: return null,
            writeAcl = optBool("write_acl", false) ?: return null,
            move = optBool("move", false) ?: return null,
            createInvite = optBool("create_invite", false) ?: return null,
        )
    }

    private fun audioDeviceToJson(device: AudioDeviceEntry): JsonObject = buildJsonObject {
        put("id", device.id)
        put("name", device.name)
        put("kind", device.kind)
    }

    private fun bookmarkToJson(bm: BookmarkEntry): JsonObject = buildJsonObject {
        put("id", bm.id)
        put("name", bm.name)
        put("base_url", bm.baseUrl)
        put("identity", bm.identity)
        put("display_name", bm.displayName)
    }

    private fun reactionsToJsonLocked(reactions: Map<String, Set<String>>): JsonArray {
        val me = currentActorIdentityLocked()
        return buildJsonArray {
            reactions.entries.sortedBy { it.key }.forEach { (emoji, actors) ->
                if (actors.isNotEmpty()) {
                    add(
                        buildJsonObject {
                            put("emoji", emoji)
                            put("count", actors.size)
                            put("reacted_by_me", actors.contains(me))
                        },
                    )
                }
            }
        }
    }

    private fun messageToJsonLocked(msg: CachedMessage): JsonObject = buildJsonObject {
        if (msg.numericId != null) put("id", msg.numericId) else put("id", msg.id)
        put("scope", msg.scope)
        msg.channelId?.let { put("channel_id", it) }
        msg.peerIdentity?.let { put("peer_identity", it) }
        put("sender", msg.sender)
        put("text", msg.text)
        msg.transportMode?.let { put("transport_mode", it) }
        msg.replyToId?.let { put("reply_to_id", it) }
        put("attachment_ids", buildJsonArray { msg.attachmentIds.forEach { add(JsonPrimitive(it)) } })
        put("reactions", reactionsToJsonLocked(msg.reactions))
        msg.editedAtMs?.let { put("edited_at_ms", it) }
        put("deleted", msg.deleted)
        msg.deletedAtMs?.let { put("deleted_at_ms", it) }
        put("timestamp_ms", msg.timestampMs)
    }

    private fun dmConversationsJsonLocked(): JsonArray {
        val entries = dmMessagesByPeer.entries.sortedWith(
            compareByDescending<Map.Entry<String, MutableList<CachedMessage>>> {
                it.value.lastOrNull()?.timestampMs ?: Long.MIN_VALUE
            }.thenBy { it.key },
        )
        return buildJsonArray {
            entries.forEach { (peer, msgs) ->
                val last = msgs.lastOrNull()
                val unread = dmUnreadCounts[peer] ?: 0
                val lastRead = dmReadCursors[peer]
                add(
                    buildJsonObject {
                        put("peer_identity", peer)
                        put("message_count", msgs.size)
                        put("unread_count", unread)
                        last?.let {
                            put("last_message_id", it.id)
                            put("last_timestamp_ms", it.timestampMs)
                        }
                        lastRead?.let { put("peer_last_read_id", it) }
                    },
                )
            }
        }
    }

    private fun findMessageLocked(scope: String, messageId: String, args: JsonObject): CachedMessage? = when (scope) {
        "channel" -> {
            val channelId = args.stringArg("channel_id")?.trim()?.takeIf { it.isNotEmpty() } ?: return null
            chatMessages.firstOrNull {
                it.channelId == channelId && (it.id == messageId || it.numericId?.toString() == messageId)
            }
        }
        "direct" -> {
            val peerIdentity = args.stringArg("peer_identity")?.trim()?.takeIf { it.isNotEmpty() } ?: return null
            dmMessagesByPeer[peerIdentity]?.firstOrNull { it.id == messageId }
        }
        else -> null
    }

    private fun targetMessageError(scope: String, args: JsonObject): String = when {
        scope != "channel" && scope != "direct" -> "scope must be 'channel' or 'direct'"
        scope == "channel" && args.stringArg("channel_id")?.trim().isNullOrEmpty() ->
            "channel_id is required when scope is 'channel'"
        scope == "direct" && args.stringArg("peer_identity")?.trim().isNullOrEmpty() ->
            "peer_identity is required when scope is 'direct'"
        else -> "message not found"
    }

    private fun advanceReadCursor(
        existing: String?,
        candidate: String,
        messages: List<CachedMessage>,
    ): String {
        if (existing == null || existing == candidate) return candidate
        val existingIdx = messages.indexOfFirst { it.id == existing || it.numericId?.toString() == existing }
        val candidateIdx = messages.indexOfFirst { it.id == candidate || it.numericId?.toString() == candidate }
        return if (existingIdx >= 0 && candidateIdx in 0 until existingIdx) existing else candidate
    }

    private fun socialRelationToJson(rel: SocialRelationEntry): JsonObject = buildJsonObject {
        put("identity", rel.identity)
        put("is_friend", rel.isFriend)
        put("is_ignored", rel.isIgnored)
        rel.alias?.let { put("alias", it) }
        rel.note?.let { put("note", it) }
    }

    private fun channelPreferencesToJsonLocked(): JsonObject = buildJsonObject {
        put("pinned_channel_ids", buildJsonArray { pinnedChannelIds.forEach { add(JsonPrimitive(it)) } })
        put("hidden_channel_ids", buildJsonArray { hiddenChannelIds.forEach { add(JsonPrimitive(it)) } })
        put("show_hidden_channels", showHiddenChannels)
    }

    private fun voiceAiToJsonLocked(): JsonObject = buildJsonObject {
        put("tier", voiceAi.tier)
        put("bvc_level", voiceAi.bvcLevel)
        put("aec_mode", voiceAi.aecMode)
        put("rnnoise_enabled", voiceAi.rnnoiseEnabled)
        put("priority_ducking_enabled", voiceAi.priorityDuckingEnabled)
        put("duck_factor", voiceAi.duckFactor)
        put("tts_enabled", voiceAi.ttsEnabled)
        put("runtime_active", voiceAi.runtimeActive)
        put("fallback_reason", voiceAi.fallbackReason?.let(::JsonPrimitive) ?: JsonNull)
    }

    private fun loopbackToJsonLocked(): JsonObject = buildJsonObject {
        put("mode", loopback.mode)
        put("gain", loopback.gain)
        put("is_active", loopback.mode != "off")
        put("output_muted", isDeafened)
        loopback.latencyMs?.let { put("latency_ms", it) }
    }

    private fun liveStageToJsonLocked(): JsonObject = buildJsonObject {
        put("layout_mode", stageLayoutMode)
        put("focused_stream_id", focusedStreamId?.let(::JsonPrimitive) ?: JsonNull)
        putJsonArray("streams") {
            liveStreams.values.forEach { s ->
                add(
                    buildJsonObject {
                        put("id", s.id)
                        put("participant_identity", s.participantIdentity)
                        put("source", s.source)
                        put("title", s.title)
                        put("status", s.status)
                    },
                )
            }
        }
        put("stream_count", liveStreams.size)
    }

    private fun unreadSummaryToJsonLocked(): JsonObject {
        val channelUnreads = channelUnreadCounts.keys.union(channelUnreadMentionCounts.keys).sorted()
        val dmUnreadEntries = dmUnreadCounts.entries.filter { it.value > 0 }.sortedBy { it.key }
        val totalUnread = channelUnreadCounts.values.sum() + dmUnreadEntries.sumOf { it.value }
        val totalMentions = channelUnreadMentionCounts.values.sum()
        return buildJsonObject {
            put("total_unread_count", totalUnread)
            put("total_unread_mention_count", totalMentions)
            putJsonObject("channel_unreads") {
                channelUnreads.forEach { cid ->
                    val uc = channelUnreadCounts[cid] ?: 0
                    val mc = channelUnreadMentionCounts[cid] ?: 0
                    if (uc > 0 || mc > 0) {
                        putJsonObject(cid) {
                            put("unread_count", uc)
                            put("unread_mention_count", mc)
                        }
                    }
                }
            }
            putJsonObject("dm_unreads") {
                dmUnreadEntries.forEach { (peer, count) -> put(peer, count) }
            }
            pendingNotificationDestination?.let { put("pending_notification_destination", it) }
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

    private data class CachedMessage(
        val id: String,
        val numericId: Long?,
        val scope: String,
        val channelId: String?,
        val peerIdentity: String?,
        val sender: String,
        var text: String,
        val transportMode: String?,
        val replyToId: String?,
        val attachmentIds: MutableList<String> = mutableListOf(),
        val reactions: MutableMap<String, MutableSet<String>> = TreeMap(),
        val mentionedMe: Boolean = false,
        var editedAtMs: Long? = null,
        var deleted: Boolean = false,
        var deletedAtMs: Long? = null,
        val timestampMs: Long,
    ) {
        override fun toString(): String = "CachedMessage(id=$id, scope=$scope, deleted=$deleted, <redacted>)"
    }

    private data class ParticipantAudioOverride(
        val localMuted: Boolean = false,
        val localVolume: Double = 1.0,
    )

    private data class AudioDeviceEntry(
        val id: String,
        val name: String,
        val kind: String,
    )

    private data class BookmarkEntry(
        val id: String,
        val name: String,
        val baseUrl: String,
        val identity: String,
        val displayName: String,
    )

    private data class SimulatedRpcEntry(
        val method: String,
        val payload: String,
        val sourceIdentity: String,
        val targetChannelId: String?,
        val timestampMs: Long,
    )

    private data class SocialRelationEntry(
        val identity: String,
        val isFriend: Boolean = false,
        val isIgnored: Boolean = false,
        val alias: String? = null,
        val note: String? = null,
    )

    private data class VoiceAiState(
        val tier: String = "off",
        val bvcLevel: String = "off",
        val aecMode: String = "software_aec3",
        val rnnoiseEnabled: Boolean = false,
        val priorityDuckingEnabled: Boolean = false,
        val duckFactor: Double = 0.35,
        val ttsEnabled: Boolean = false,
        val runtimeActive: Boolean = false,
        val fallbackReason: String? = null,
    )

    private data class LoopbackState(
        val mode: String = "off",
        val gain: Double = 1.0,
        val latencyMs: Double? = null,
    )

    private data class LiveStageStreamEntry(
        val id: String,
        val participantIdentity: String,
        val source: String,
        val title: String,
        val status: String,
    )

    private class RpcDispatchException(val code: Int, message: String) : RuntimeException(message)

    companion object {
        private const val REDACTED_VALUE = "<redacted>"
        private const val REDACTED_IP = "<redacted-ip>"
        private const val MAX_CHAT_HISTORY = 256
        private const val MAX_DM_LIST_LIMIT = 200
        private const val MUMBO_RPC_PREFIX = "mumbo.rpc."
        private const val RESERVED_LK_RPC_PREFIX = "lk.rpc"
        private val VOICE_AI_TIERS = setOf("off", "standard", "enhanced", "ultra")
        private val VOICE_AI_BVC_LEVELS = setOf("off", "low", "medium", "high")
        private val VOICE_AI_AEC_MODES = setOf("software_aec3", "system", "off")
        private val LOOPBACK_MODES = setOf("off", "local", "server")
        private val STAGE_LAYOUT_MODES = setOf("hidden", "grid", "spotlight")
        private val LIVE_STAGE_SOURCES = setOf("screen_share", "whip")
        private val LIVE_STAGE_STATUSES = setOf("live", "pending", "ended")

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
            "stream_key",
            "whip_stream_key",
            "whip_url",
            "ingest_url",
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
            "(?i)(?<![A-Za-z0-9_])(livekit[_-]api[_-]secret|mumbo[_-]mcp[_-]auth[_-]token|access[_-]token|refresh[_-]token|turn[_-]credential|whip[_-]stream[_-]key|stream[_-]key|whip[_-]url|ingest[_-]url|audio[_-]samples|raw[_-]audio|api[_-]?key|password|secret|token|jwt|pcm)(\\s*=\\s*)(\"[^\"]*\"|'[^']*'|\\[[^\\]]*\\]|[^\\s&,;\"'<>\\])]+)",
        )
        private val COLON_SECRET_PATTERN: Pattern = Pattern.compile(
            "(?i)(?<![A-Za-z0-9_])([\"']?(?:livekit[_-]api[_-]secret|mumbo[_-]mcp[_-]auth[_-]token|access[_-]token|refresh[_-]token|turn[_-]credential|whip[_-]stream[_-]key|stream[_-]key|whip[_-]url|ingest[_-]url|audio[_-]samples|raw[_-]audio|api[_-]?key|password|secret|token|jwt|pcm)[\"']?)(\\s*:\\s*)(\"[^\"]*\"|'[^']*'|\\[[^\\]]*\\]|[^\\s&,;\"'<>\\])]+)",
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
                eventType.startsWith("voice_ai_") ||
                eventType == "participant_audio_updated" -> DiagnosticsLogCategory.AUDIO
            eventType == "connected" ||
                eventType == "disconnected" ||
                eventType == "rpc_simulated" -> DiagnosticsLogCategory.TRANSPORT
            eventType.startsWith("mcp_") || eventType == "session_initialized" -> DiagnosticsLogCategory.MCP
            eventType.startsWith("live_stage_") -> DiagnosticsLogCategory.UI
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
                                    putJsonObject("has_password") { put("type", "boolean") }
                                    putJsonObject("my_permissions") {
                                        put("type", "object")
                                        putJsonObject("properties") {
                                            listOf(
                                                "traverse",
                                                "enter",
                                                "speak",
                                                "text_message",
                                                "screen_share",
                                                "screen_share_audio",
                                                "camera",
                                                "write_acl",
                                                "move",
                                                "create_invite",
                                            ).forEach { key ->
                                                putJsonObject(key) { put("type", "boolean") }
                                            }
                                        }
                                    }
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
                name = "client_set_transmit_mode",
                description = "Set transmit mode ('vad' or 'ptt') and optional PTT transmitting state.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") { add(JsonPrimitive("transmit_mode")) }
                    putJsonObject("properties") {
                        putJsonObject("transmit_mode") {
                            put("type", "string")
                            putJsonArray("enum") { add(JsonPrimitive("vad")); add(JsonPrimitive("ptt")) }
                        }
                        putJsonObject("transmitting") { put("type", "boolean") }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_send_chat",
                description = "Send a text chat message over mumbo.text.chat or legacy transport mode with optional reply, attachments, and mention metadata.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") { add(JsonPrimitive("text")) }
                    putJsonObject("properties") {
                        putJsonObject("channel_id") { put("type", "string") }
                        putJsonObject("text") { put("type", "string"); put("minLength", 1) }
                        putJsonObject("sender") { put("type", "string") }
                        putJsonObject("transport_mode") {
                            put("type", "string")
                            putJsonArray("enum") { add(JsonPrimitive("text_stream")); add(JsonPrimitive("legacy")) }
                        }
                        putJsonObject("reply_to_id") { put("type", "string") }
                        putJsonObject("attachment_ids") {
                            put("type", "array")
                            putJsonObject("items") { put("type", "string") }
                        }
                        putJsonObject("mention_all") { put("type", "boolean") }
                        putJsonObject("mention_identities") {
                            put("type", "array")
                            putJsonObject("items") { put("type", "string") }
                        }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_list_chat",
                description = "List cached chat messages optionally filtered by channel_id and limit.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {
                        putJsonObject("channel_id") { put("type", "string") }
                        putJsonObject("limit") { put("type", "integer"); put("minimum", 1); put("maximum", MAX_CHAT_HISTORY) }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_set_participant_audio",
                description = "Configure local mute and/or local volume (clamped 0.0..2.0) for a participant.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") { add(JsonPrimitive("participant_id")) }
                    putJsonObject("properties") {
                        putJsonObject("participant_id") { put("type", "string"); put("minLength", 1) }
                        putJsonObject("local_muted") { put("type", "boolean") }
                        putJsonObject("local_volume") { put("type", "number"); put("minimum", 0.0); put("maximum", 2.0) }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_list_audio_devices",
                description = "List available audio input/output devices and currently selected device IDs.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {}
                },
            ),
            McpToolDefinition(
                name = "client_select_audio_device",
                description = "Select active input or output audio device by device_id.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") { add(JsonPrimitive("kind")); add(JsonPrimitive("device_id")) }
                    putJsonObject("properties") {
                        putJsonObject("kind") {
                            put("type", "string")
                            putJsonArray("enum") { add(JsonPrimitive("input")); add(JsonPrimitive("output")) }
                        }
                        putJsonObject("device_id") { put("type", "string"); put("minLength", 1) }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_manage_bookmarks",
                description = "List, add, or remove saved server bookmarks.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") { add(JsonPrimitive("action")) }
                    putJsonObject("properties") {
                        putJsonObject("action") {
                            put("type", "string")
                            putJsonArray("enum") {
                                add(JsonPrimitive("list"))
                                add(JsonPrimitive("add"))
                                add(JsonPrimitive("remove"))
                            }
                        }
                        putJsonObject("id") { put("type", "string") }
                        putJsonObject("name") { put("type", "string") }
                        putJsonObject("base_url") { put("type", "string") }
                        putJsonObject("identity") { put("type", "string") }
                        putJsonObject("display_name") { put("type", "string") }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_simulate_rpc",
                description = "Simulate a participant RPC call (requires mumbo.rpc.* prefix; rejects reserved lk.rpc* prefix).",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") { add(JsonPrimitive("method")); add(JsonPrimitive("payload")) }
                    putJsonObject("properties") {
                        putJsonObject("method") { put("type", "string"); put("minLength", 1) }
                        putJsonObject("payload") { put("type", "string") }
                        putJsonObject("source_identity") { put("type", "string") }
                        putJsonObject("target_channel_id") { put("type", "string") }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_send_dm",
                description = "Send a cached 1:1 direct message to a peer without logging message text in events or diagnostics logs.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") { add(JsonPrimitive("peer_identity")); add(JsonPrimitive("text")) }
                    putJsonObject("properties") {
                        putJsonObject("peer_identity") { put("type", "string"); put("minLength", 1) }
                        putJsonObject("text") { put("type", "string"); put("minLength", 1) }
                        putJsonObject("sender") { put("type", "string") }
                        putJsonObject("reply_to_id") { put("type", "string") }
                        putJsonObject("attachment_ids") {
                            put("type", "array")
                            putJsonObject("items") { put("type", "string") }
                        }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_list_dms",
                description = "List direct message conversation summaries or messages for a specific peer_identity.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {
                        putJsonObject("peer_identity") { put("type", "string") }
                        putJsonObject("limit") {
                            put("type", "integer")
                            put("minimum", 1)
                            put("maximum", MAX_DM_LIST_LIMIT)
                            put("default", DEFAULT_EVENT_LIMIT)
                        }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_edit_message",
                description = "Edit a cached channel or direct message text without logging message body.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") {
                        add(JsonPrimitive("scope"))
                        add(JsonPrimitive("message_id"))
                        add(JsonPrimitive("text"))
                    }
                    putJsonObject("properties") {
                        putJsonObject("scope") {
                            put("type", "string")
                            putJsonArray("enum") { add(JsonPrimitive("channel")); add(JsonPrimitive("direct")) }
                        }
                        putJsonObject("message_id") {
                            putJsonArray("type") { add(JsonPrimitive("string")); add(JsonPrimitive("integer")) }
                        }
                        putJsonObject("text") { put("type", "string"); put("minLength", 1) }
                        putJsonObject("channel_id") { put("type", "string") }
                        putJsonObject("peer_identity") { put("type", "string") }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_delete_message",
                description = "Idempotently tombstone a cached channel or direct message.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") { add(JsonPrimitive("scope")); add(JsonPrimitive("message_id")) }
                    putJsonObject("properties") {
                        putJsonObject("scope") {
                            put("type", "string")
                            putJsonArray("enum") { add(JsonPrimitive("channel")); add(JsonPrimitive("direct")) }
                        }
                        putJsonObject("message_id") {
                            putJsonArray("type") { add(JsonPrimitive("string")); add(JsonPrimitive("integer")) }
                        }
                        putJsonObject("channel_id") { put("type", "string") }
                        putJsonObject("peer_identity") { put("type", "string") }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_toggle_reaction",
                description = "Idempotently add or remove an emoji reaction on a non-deleted cached message.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") {
                        add(JsonPrimitive("scope"))
                        add(JsonPrimitive("message_id"))
                        add(JsonPrimitive("emoji"))
                        add(JsonPrimitive("action"))
                    }
                    putJsonObject("properties") {
                        putJsonObject("scope") {
                            put("type", "string")
                            putJsonArray("enum") { add(JsonPrimitive("channel")); add(JsonPrimitive("direct")) }
                        }
                        putJsonObject("message_id") {
                            putJsonArray("type") { add(JsonPrimitive("string")); add(JsonPrimitive("integer")) }
                        }
                        putJsonObject("emoji") { put("type", "string"); put("minLength", 1) }
                        putJsonObject("action") {
                            put("type", "string")
                            putJsonArray("enum") { add(JsonPrimitive("add")); add(JsonPrimitive("remove")) }
                        }
                        putJsonObject("actor") { put("type", "string") }
                        putJsonObject("channel_id") { put("type", "string") }
                        putJsonObject("peer_identity") { put("type", "string") }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_set_typing",
                description = "Update active typing indicator state for a channel or direct conversation.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") {
                        add(JsonPrimitive("scope"))
                        add(JsonPrimitive("target_id"))
                        add(JsonPrimitive("is_typing"))
                    }
                    putJsonObject("properties") {
                        putJsonObject("scope") {
                            put("type", "string")
                            putJsonArray("enum") { add(JsonPrimitive("channel")); add(JsonPrimitive("direct")) }
                        }
                        putJsonObject("target_id") { put("type", "string"); put("minLength", 1) }
                        putJsonObject("is_typing") { put("type", "boolean") }
                        putJsonObject("identity") { put("type", "string") }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_mark_read",
                description = "Advance the read cursor monotonically for a channel or direct conversation and update unread counters.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") {
                        add(JsonPrimitive("scope"))
                        add(JsonPrimitive("target_id"))
                        add(JsonPrimitive("last_read_message_id"))
                    }
                    putJsonObject("properties") {
                        putJsonObject("scope") {
                            put("type", "string")
                            putJsonArray("enum") { add(JsonPrimitive("channel")); add(JsonPrimitive("direct")) }
                        }
                        putJsonObject("target_id") { put("type", "string"); put("minLength", 1) }
                        putJsonObject("last_read_message_id") { put("type", "string"); put("minLength", 1) }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_set_social_relation",
                description = "Upsert local social preferences (friend, ignore, alias, note) for a user identity.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") { add(JsonPrimitive("identity")) }
                    putJsonObject("properties") {
                        putJsonObject("identity") { put("type", "string"); put("minLength", 1) }
                        putJsonObject("is_friend") { put("type", "boolean") }
                        putJsonObject("is_ignored") { put("type", "boolean") }
                        putJsonObject("note") {
                            putJsonArray("type") { add(JsonPrimitive("string")); add(JsonPrimitive("null")) }
                        }
                        putJsonObject("alias") {
                            putJsonArray("type") { add(JsonPrimitive("string")); add(JsonPrimitive("null")) }
                        }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_set_channel_preference",
                description = "Update pinned/hidden channel preferences and show_hidden_channels flag.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {
                        putJsonObject("channel_id") { put("type", "string") }
                        putJsonObject("pinned") { put("type", "boolean") }
                        putJsonObject("hidden") { put("type", "boolean") }
                        putJsonObject("show_hidden_channels") { put("type", "boolean") }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_get_voice_ai",
                description = "Return the current Voice AI settings and runtime state snapshot.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {}
                },
            ),
            McpToolDefinition(
                name = "client_set_voice_ai",
                description = "Update Voice AI settings (tier, bvc_level, aec_mode, rnnoise, priority ducking, duck_factor clamped 0.0..1.0, tts).",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {
                        putJsonObject("tier") {
                            put("type", "string")
                            putJsonArray("enum") { VOICE_AI_TIERS.sorted().forEach { add(JsonPrimitive(it)) } }
                        }
                        putJsonObject("bvc_level") {
                            put("type", "string")
                            putJsonArray("enum") { VOICE_AI_BVC_LEVELS.sorted().forEach { add(JsonPrimitive(it)) } }
                        }
                        putJsonObject("aec_mode") {
                            put("type", "string")
                            putJsonArray("enum") { VOICE_AI_AEC_MODES.sorted().forEach { add(JsonPrimitive(it)) } }
                        }
                        putJsonObject("rnnoise_enabled") { put("type", "boolean") }
                        putJsonObject("priority_ducking_enabled") { put("type", "boolean") }
                        putJsonObject("duck_factor") { put("type", "number"); put("minimum", 0.0); put("maximum", 1.0) }
                        putJsonObject("tts_enabled") { put("type", "boolean") }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_set_loopback",
                description = "Update local/server audio loopback mode and gain (clamped 0.0..2.0).",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonArray("required") { add(JsonPrimitive("mode")) }
                    putJsonObject("properties") {
                        putJsonObject("mode") {
                            put("type", "string")
                            putJsonArray("enum") { LOOPBACK_MODES.sorted().forEach { add(JsonPrimitive(it)) } }
                        }
                        putJsonObject("gain") { put("type", "number"); put("minimum", 0.0); put("maximum", 2.0) }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_set_live_stage",
                description = "Update Live Stage layout mode, focused stream, or simulated streams (never stores or returns WHIP stream keys or ingest URLs).",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {
                        putJsonObject("layout_mode") {
                            put("type", "string")
                            putJsonArray("enum") { STAGE_LAYOUT_MODES.sorted().forEach { add(JsonPrimitive(it)) } }
                        }
                        putJsonObject("focused_stream_id") {
                            putJsonArray("type") { add(JsonPrimitive("string")); add(JsonPrimitive("null")) }
                        }
                        putJsonObject("simulate_stream") {
                            put("type", "object")
                            put("additionalProperties", false)
                            putJsonArray("required") { add(JsonPrimitive("action")); add(JsonPrimitive("id")) }
                            putJsonObject("properties") {
                                putJsonObject("action") {
                                    put("type", "string")
                                    putJsonArray("enum") { add(JsonPrimitive("upsert")); add(JsonPrimitive("remove")) }
                                }
                                putJsonObject("id") { put("type", "string"); put("minLength", 1) }
                                putJsonObject("participant_identity") { put("type", "string") }
                                putJsonObject("source") {
                                    put("type", "string")
                                    putJsonArray("enum") { add(JsonPrimitive("screen_share")); add(JsonPrimitive("whip")) }
                                }
                                putJsonObject("title") { put("type", "string") }
                                putJsonObject("status") {
                                    put("type", "string")
                                    putJsonArray("enum") {
                                        add(JsonPrimitive("live"))
                                        add(JsonPrimitive("pending"))
                                        add(JsonPrimitive("ended"))
                                    }
                                }
                            }
                        }
                    }
                },
            ),
            McpToolDefinition(
                name = "client_get_unread_summary",
                description = "Return aggregated unread message and @mention counts across channels and direct conversations.",
                inputSchema = buildJsonObject {
                    put("type", "object")
                    put("additionalProperties", false)
                    putJsonObject("properties") {}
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
                uri = "mumbo-client://chat",
                name = "Client Chat Messages",
                mimeType = "application/json",
            ),
            McpResourceDefinition(
                uri = "mumbo-client://audio",
                name = "Client Audio Devices & Mode",
                mimeType = "application/json",
            ),
            McpResourceDefinition(
                uri = "mumbo-client://audio-health",
                name = "Client Audio Health",
                mimeType = "application/json",
                description = "Redacted 5s audio watchdog state and bidirectional P95/P99 callback latency histogram without raw IPs, JWTs, passwords, secrets, or audio samples.",
            ),
            McpResourceDefinition(
                uri = "mumbo-client://direct-messages",
                name = "Client Direct Messages",
                mimeType = "application/json",
            ),
            McpResourceDefinition(
                uri = "mumbo-client://social",
                name = "Client Social Preferences",
                mimeType = "application/json",
            ),
            McpResourceDefinition(
                uri = "mumbo-client://voice-ai",
                name = "Client Voice AI & Loopback",
                mimeType = "application/json",
            ),
            McpResourceDefinition(
                uri = "mumbo-client://live-stage",
                name = "Client Live Stage",
                mimeType = "application/json",
                description = "Sanitized Live Stage layout and active stream metadata without WHIP stream keys or ingest URLs.",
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

private fun JsonObject.doubleArg(key: String): Double? {
    val prim = this[key] as? JsonPrimitive ?: return null
    if (prim.isString) return null
    val v = prim.doubleOrNull ?: return null
    return v.takeIf { it.isFinite() }
}

private fun JsonObject.optionalTrimmedStringArg(key: String): String? =
    stringArg(key)?.trim()?.takeIf { it.isNotEmpty() }

private fun JsonObject.messageIdArg(key: String): String? {
    val prim = this[key] as? JsonPrimitive ?: return null
    return if (prim.isString) {
        prim.content.trim().takeIf { it.isNotEmpty() }
    } else if (prim.booleanOrNull != null) {
        null
    } else {
        prim.longOrNull?.toString()
    }
}

private fun JsonObject.stringListArg(key: String): Pair<List<String>?, Boolean> {
    val raw = this[key] ?: return null to true
    if (raw is JsonNull) return null to true
    val arr = raw as? JsonArray ?: return null to false
    val out = ArrayList<String>(arr.size)
    for (el in arr) {
        val prim = el as? JsonPrimitive ?: return null to false
        val str = prim.stringOrNullStrict() ?: return null to false
        out.add(str)
    }
    return out to true
}
