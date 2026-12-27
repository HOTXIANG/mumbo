package com.mumbo.core.mcp

import com.mumbo.core.network.Channel
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.double
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant

class ClientMcpBridgeTest {

    private val json = Json { ignoreUnknownKeys = true }

    private fun callRpc(bridge: ClientMcpBridge, payload: String): JsonObject {
        val raw = bridge.handleJson(payload)
        assertNotNull("expected JSON-RPC response for: $payload", raw)
        return json.parseToJsonElement(raw!!).jsonObject
    }

    private fun callTool(bridge: ClientMcpBridge, id: Int, name: String, argsJson: String = "{}"): JsonObject {
        val resp = callRpc(
            bridge,
            """{"jsonrpc":"2.0","id":$id,"method":"tools/call","params":{"name":"$name","arguments":$argsJson}}""",
        )
        assertNull("unexpected RPC error: $resp", resp["error"])
        return resp["result"]!!.jsonObject
    }

    @Test
    fun `initialize ping and notifications follow MCP 2025-03-26`() {
        val bridge = ClientMcpBridge(platform = "android", initialServerUrl = "http://10.0.2.2:8080")

        val init = callRpc(
            bridge,
            """{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}""",
        )
        val initResult = init["result"]!!.jsonObject
        assertEquals(MCP_PROTOCOL_VERSION, initResult["protocolVersion"]!!.jsonPrimitive.content)
        assertEquals("mumbo-android-mcp", initResult["serverInfo"]!!.jsonObject["name"]!!.jsonPrimitive.content)
        assertNotNull(initResult["capabilities"]!!.jsonObject["tools"])
        assertNotNull(initResult["capabilities"]!!.jsonObject["resources"])
        assertNotNull(initResult["capabilities"]!!.jsonObject["prompts"])

        val ping = callRpc(bridge, """{"jsonrpc":"2.0","id":2,"method":"ping"}""")
        assertEquals(JsonObject(emptyMap()), ping["result"]!!.jsonObject)

        // Notifications return null.
        assertNull(bridge.handleJson("""{"jsonrpc":"2.0","method":"notifications/initialized"}"""))
        assertNull(bridge.handleJson("""{"jsonrpc":"2.0","method":"ping"}"""))
        // Even with an id, notifications/* returns null per canonical contract.
        assertNull(bridge.handleJson("""{"jsonrpc":"2.0","id":3,"method":"notifications/cancelled"}"""))
    }

    @Test
    fun `handles empty mixed and notification-only JSON-RPC batches`() {
        val bridge = ClientMcpBridge()

        val emptyBatch = callRpc(bridge, "[]")
        assertEquals(ERR_INVALID_REQUEST, emptyBatch["error"]!!.jsonObject["code"]!!.jsonPrimitive.int)

        val notifOnly = bridge.handleJson(
            """[{"jsonrpc":"2.0","method":"notifications/initialized"},{"jsonrpc":"2.0","method":"ping"}]""",
        )
        assertNull(notifOnly)

        val mixedRaw = bridge.handleJson(
            """[{"jsonrpc":"2.0","method":"notifications/initialized"},{"jsonrpc":"2.0","id":10,"method":"ping"},{"jsonrpc":"2.0","id":11,"method":"unknown/op"}]""",
        )
        assertNotNull(mixedRaw)
        val mixed = json.parseToJsonElement(mixedRaw!!).jsonArray
        assertEquals(2, mixed.size)
        assertEquals(10, mixed[0].jsonObject["id"]!!.jsonPrimitive.int)
        assertEquals(ERR_METHOD_NOT_FOUND, mixed[1].jsonObject["error"]!!.jsonObject["code"]!!.jsonPrimitive.int)
    }

    @Test
    fun `lists all 35 canonical v2 tools 12 resources and 2 prompts`() {
        val bridge = ClientMcpBridge()

        val tools = callRpc(bridge, """{"jsonrpc":"2.0","id":1,"method":"tools/list"}""")["result"]!!
            .jsonObject["tools"]!!.jsonArray
            .map { it.jsonObject["name"]!!.jsonPrimitive.content }
        assertEquals(
            setOf(
                // Existing 13
                "client_get_state",
                "client_get_channel_tree",
                "client_select_channel",
                "client_connect",
                "client_disconnect",
                "client_set_audio_state",
                "client_list_participants",
                "client_list_events",
                "client_sync_channels",
                "client_simulate_participant",
                "get_media_qos",
                "get_audio_health",
                "query_diagnostics_logs",
                // Part A v1 gap (8)
                "client_set_transmit_mode",
                "client_send_chat",
                "client_list_chat",
                "client_set_participant_audio",
                "client_list_audio_devices",
                "client_select_audio_device",
                "client_manage_bookmarks",
                "client_simulate_rpc",
                // Part B v2 additions (14)
                "client_send_dm",
                "client_list_dms",
                "client_edit_message",
                "client_delete_message",
                "client_toggle_reaction",
                "client_set_typing",
                "client_mark_read",
                "client_set_social_relation",
                "client_set_channel_preference",
                "client_get_voice_ai",
                "client_set_voice_ai",
                "client_set_loopback",
                "client_set_live_stage",
                "client_get_unread_summary",
            ),
            tools.toSet(),
        )
        assertEquals(35, tools.size)

        val resources = callRpc(bridge, """{"jsonrpc":"2.0","id":2,"method":"resources/list"}""")["result"]!!
            .jsonObject["resources"]!!.jsonArray
            .map { it.jsonObject["uri"]!!.jsonPrimitive.content }
        assertEquals(
            setOf(
                "mumbo-client://state",
                "mumbo-client://channels",
                "mumbo-client://participants",
                "mumbo-client://events",
                "mumbo-client://media-qos",
                "mumbo-client://chat",
                "mumbo-client://audio",
                "mumbo-client://audio-health",
                "mumbo-client://direct-messages",
                "mumbo-client://social",
                "mumbo-client://voice-ai",
                "mumbo-client://live-stage",
            ),
            resources.toSet(),
        )
        assertEquals(12, resources.size)

        val prompts = callRpc(bridge, """{"jsonrpc":"2.0","id":3,"method":"prompts/list"}""")["result"]!!
            .jsonObject["prompts"]!!.jsonArray
            .map { it.jsonObject["name"]!!.jsonPrimitive.content }
        assertEquals(setOf("diagnose_client_session", "verify_channel_tree_ui"), prompts.toSet())
        assertEquals(2, prompts.size)
    }

    @Test
    fun `tools workflow enforces deafened implies muted JWT redaction and action hooks`() {
        var connectedParams: McpConnectParams? = null
        var disconnectedCount = 0
        var lastSelected: String? = null
        var lastAudio: Pair<Boolean, Boolean>? = null
        var syncedCount = 0

        val handler = object : ClientMcpActionHandler {
            override fun onSelectChannel(channelId: String) {
                lastSelected = channelId
            }

            override fun onConnect(params: McpConnectParams) {
                connectedParams = params
            }

            override fun onDisconnect() {
                disconnectedCount++
            }

            override fun onAudioStateChanged(muted: Boolean, deafened: Boolean) {
                lastAudio = muted to deafened
            }

            override fun onChannelsSynced(channels: List<Channel>) {
                syncedCount = channels.size
            }
        }

        val bridge = ClientMcpBridge(
            platform = "android",
            initialServerUrl = "http://127.0.0.1:8080",
            actionHandler = handler,
            clock = { Instant.parse("2026-12-25T00:00:00Z") },
        )

        // 1. Sync channels (without optional created_at/description/position/max_users).
        val syncResult = callTool(
            bridge,
            1,
            "client_sync_channels",
            """{"channels":[{"id":"root","parent_id":null,"name":"Root","room_name":"mumbo-root"},{"id":"voice-1","parent_id":"root","name":"Lobby","position":1,"room_name":"mumbo-voice-1"}]}""",
        )["structuredContent"]!!.jsonObject
        assertTrue(syncResult["synced"]!!.jsonPrimitive.boolean)
        assertEquals(2, syncResult["channel_count"]!!.jsonPrimitive.int)
        assertEquals(2, syncedCount)

        // 2. Get channel tree.
        val treeResult = callTool(bridge, 2, "client_get_channel_tree")["structuredContent"]!!.jsonObject
        assertEquals(2, treeResult["channel_count"]!!.jsonPrimitive.int)
        val rootNode = treeResult["tree"]!!.jsonArray[0].jsonObject
        assertEquals("root", rootNode["channel"]!!.jsonObject["id"]!!.jsonPrimitive.content)
        assertEquals("voice-1", rootNode["children"]!!.jsonArray[0].jsonObject["channel"]!!.jsonObject["id"]!!.jsonPrimitive.content)

        // 3. Select channel.
        val selectResult = callTool(bridge, 3, "client_select_channel", """{"channel_id":"voice-1"}""")["structuredContent"]!!.jsonObject
        assertEquals("voice-1", selectResult["selected_channel_id"]!!.jsonPrimitive.content)
        assertEquals("voice-1", lastSelected)

        // 4. Connect with sensitive JWT — must never appear in responses or event logs.
        val secretJwt = "eyJhbGciOiJIUzI1NiJ9.SUPER_SECRET_PAYLOAD.SIGNATURE_XYZ"
        val connectRaw = bridge.handleJson(
            """{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"client_connect","arguments":{"channel_id":"voice-1","room_name":"mumbo-voice-1","url":"ws://127.0.0.1:7880","token":"$secretJwt","identity":"alice","display_name":"Alice"}}}""",
        )!!
        assertFalse("raw JWT leaked in connect response", connectRaw.contains(secretJwt))
        assertEquals("alice", connectedParams?.identity)
        assertFalse("raw JWT leaked in toString()", connectedParams.toString().contains(secretJwt))

        val eventsRaw = bridge.handleJson(
            """{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"client_list_events","arguments":{"limit":50}}}""",
        )!!
        assertFalse("raw JWT leaked in event ring buffer", eventsRaw.contains(secretJwt))

        // 5. Audio state: deafened=true implies muted=true.
        val audioResult = callTool(bridge, 6, "client_set_audio_state", """{"muted":false,"deafened":true}""")["structuredContent"]!!.jsonObject
        assertTrue(audioResult["is_muted"]!!.jsonPrimitive.boolean)
        assertTrue(audioResult["is_deafened"]!!.jsonPrimitive.boolean)
        assertEquals(true to true, lastAudio)

        // 6. Simulate participant upsert (also enforces deafened => muted) and remove.
        val upsertResult = callTool(
            bridge,
            7,
            "client_simulate_participant",
            """{"action":"upsert","id":"bob","display_name":"Bob","is_muted":false,"is_deafened":true,"talking_state":"talking"}""",
        )["structuredContent"]!!.jsonObject
        val bob = upsertResult["participant"]!!.jsonObject
        assertEquals("voice-1", bob["channel_id"]!!.jsonPrimitive.content)
        assertTrue(bob["is_muted"]!!.jsonPrimitive.boolean)
        assertTrue(bob["is_deafened"]!!.jsonPrimitive.boolean)
        assertEquals("talking", bob["talking_state"]!!.jsonPrimitive.content)

        val filteredList = callTool(bridge, 8, "client_list_participants", """{"channel_id":"voice-1"}""")["structuredContent"]!!.jsonObject
        assertEquals(1, filteredList["count"]!!.jsonPrimitive.int)
        val emptyList = callTool(bridge, 9, "client_list_participants", """{"channel_id":"other"}""")["structuredContent"]!!.jsonObject
        assertEquals(0, emptyList["count"]!!.jsonPrimitive.int)

        val removeResult = callTool(bridge, 10, "client_simulate_participant", """{"action":"remove","id":"bob"}""")["structuredContent"]!!.jsonObject
        assertTrue(removeResult["removed"]!!.jsonPrimitive.boolean)
        assertEquals(0, removeResult["participant_count"]!!.jsonPrimitive.int)

        // 7. Get state snapshot.
        val stateResult = callTool(bridge, 11, "client_get_state")["structuredContent"]!!.jsonObject
        assertEquals("android", stateResult["platform"]!!.jsonPrimitive.content)
        assertEquals("connected", stateResult["connection_state"]!!.jsonObject["status"]!!.jsonPrimitive.content)
        assertEquals("mumbo-voice-1", stateResult["connection_state"]!!.jsonObject["room_name"]!!.jsonPrimitive.content)

        // 8. Disconnect clears connection state and QoS.
        bridge.setMediaQoS(
            MediaQoSSnapshot(
                connectionQuality = MediaConnectionQuality.EXCELLENT,
                rttMs = 22.5,
                jitterMs = 3.1,
                packetLossRatio = 0.0,
                bitrateKbps = 48.0,
                audioCodec = "opus",
                transportType = MediaTransportType.UDP,
                iceState = MediaICEState.CONNECTED,
                updatedAt = "2026-12-25T00:00:01Z",
            ),
        )
        val disconnectResult = callTool(bridge, 12, "client_disconnect")["structuredContent"]!!.jsonObject
        assertEquals("disconnected", disconnectResult["connection_state"]!!.jsonObject["status"]!!.jsonPrimitive.content)
        assertEquals(1, disconnectedCount)
        assertNull(bridge.getMediaQoS())
    }

    @Test
    fun `get_media_qos and all 5 resources plus both prompts work properly`() {
        val bridge = ClientMcpBridge(platform = "android")

        // Empty QoS snapshot.
        val emptyQos = callTool(bridge, 1, "get_media_qos")["structuredContent"]!!.jsonObject
        assertFalse(emptyQos["available"]!!.jsonPrimitive.boolean)
        assertEquals(JsonNull, emptyQos["qos"])

        // Populated QoS snapshot.
        bridge.setMediaQoS(
            MediaQoSSnapshot(
                connectionQuality = MediaConnectionQuality.GOOD,
                rttMs = 45.2,
                jitterMs = 6.4,
                packetLossRatio = 0.01,
                bitrateKbps = 32.0,
                audioCodec = "opus",
                transportType = MediaTransportType.TURN,
                iceState = MediaICEState.CONNECTED,
                updatedAt = "2026-12-25T00:00:02Z",
            ),
        )
        val populatedQos = callTool(bridge, 2, "get_media_qos")["structuredContent"]!!.jsonObject
        assertTrue(populatedQos["available"]!!.jsonPrimitive.boolean)
        val qosObj = populatedQos["qos"]!!.jsonObject
        assertEquals("good", qosObj["connection_quality"]!!.jsonPrimitive.content)
        assertEquals(45.2, qosObj["rtt_ms"]!!.jsonPrimitive.double, 0.001)
        assertEquals("turn", qosObj["transport_type"]!!.jsonPrimitive.content)
        assertEquals("connected", qosObj["ice_state"]!!.jsonPrimitive.content)
        assertEquals("opus", qosObj["audio_codec"]!!.jsonPrimitive.content)

        // All 5 resources.
        for (uri in listOf(
            "mumbo-client://state",
            "mumbo-client://channels",
            "mumbo-client://participants",
            "mumbo-client://events",
            "mumbo-client://media-qos",
        )) {
            val res = callRpc(bridge, """{"jsonrpc":"2.0","id":10,"method":"resources/read","params":{"uri":"$uri"}}""")
            assertNull("resource $uri failed: $res", res["error"])
            val contents = res["result"]!!.jsonObject["contents"]!!.jsonArray
            assertEquals(1, contents.size)
            assertEquals(uri, contents[0].jsonObject["uri"]!!.jsonPrimitive.content)
            assertEquals("application/json", contents[0].jsonObject["mimeType"]!!.jsonPrimitive.content)
            val parsed = json.parseToJsonElement(contents[0].jsonObject["text"]!!.jsonPrimitive.content)
            assertTrue(parsed is JsonObject)
        }

        // Both prompts.
        val diag = callRpc(bridge, """{"jsonrpc":"2.0","id":20,"method":"prompts/get","params":{"name":"diagnose_client_session"}}""")
        assertTrue(diag["result"]!!.jsonObject["messages"]!!.jsonArray.isNotEmpty())

        val verify = callRpc(
            bridge,
            """{"jsonrpc":"2.0","id":21,"method":"prompts/get","params":{"name":"verify_channel_tree_ui","arguments":{"channel_id":"lobby"}}}""",
        )
        val promptText = verify["result"]!!.jsonObject["messages"]!!.jsonArray[0]
            .jsonObject["content"]!!.jsonObject["text"]!!.jsonPrimitive.content
        assertTrue(promptText.contains("lobby"))
    }

    @Test
    fun `event ring buffer caps at 256 entries FIFO`() {
        val bridge = ClientMcpBridge()
        for (i in 1..300) {
            bridge.recordEvent("tick", "event-$i")
        }

        val state = bridge.getState()
        assertEquals(MAX_EVENT_LOG_CAPACITY, state.eventCount)

        val listed = callTool(bridge, 1, "client_list_events", """{"limit":999}""")["structuredContent"]!!.jsonObject
        val events = listed["events"]!!.jsonArray
        assertEquals(MAX_EVENT_LOG_CAPACITY, listed["count"]!!.jsonPrimitive.int)
        assertEquals(MAX_EVENT_LOG_CAPACITY, events.size)
        // Oldest retained event must be event-45 (1 initial + 300 ticks = 301 total, drop first 45).
        assertEquals("event-45", events.first().jsonObject["summary"]!!.jsonPrimitive.content)
        assertEquals("event-300", events.last().jsonObject["summary"]!!.jsonPrimitive.content)
    }

    @Test
    fun `returns proper JSON-RPC errors for malformed JSON unknown method unknown tool and invalid params`() {
        val bridge = ClientMcpBridge()

        val parseErr = callRpc(bridge, "{not json")
        assertEquals(ERR_PARSE_ERROR, parseErr["error"]!!.jsonObject["code"]!!.jsonPrimitive.int)

        val emptyErr = callRpc(bridge, "   ")
        assertEquals(ERR_PARSE_ERROR, emptyErr["error"]!!.jsonObject["code"]!!.jsonPrimitive.int)

        val badReq = callRpc(bridge, """{"jsonrpc":"1.0","id":1,"method":"ping"}""")
        assertEquals(ERR_INVALID_REQUEST, badReq["error"]!!.jsonObject["code"]!!.jsonPrimitive.int)

        val unknownMethod = callRpc(bridge, """{"jsonrpc":"2.0","id":2,"method":"no/such/method"}""")
        assertEquals(ERR_METHOD_NOT_FOUND, unknownMethod["error"]!!.jsonObject["code"]!!.jsonPrimitive.int)

        val unknownTool = callRpc(
            bridge,
            """{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"does_not_exist","arguments":{}}}""",
        )
        assertEquals(ERR_METHOD_NOT_FOUND, unknownTool["error"]!!.jsonObject["code"]!!.jsonPrimitive.int)

        val unknownResource = callRpc(
            bridge,
            """{"jsonrpc":"2.0","id":4,"method":"resources/read","params":{"uri":"mumbo-client://nope"}}""",
        )
        assertEquals(ERR_INVALID_PARAMS, unknownResource["error"]!!.jsonObject["code"]!!.jsonPrimitive.int)

        val unknownPrompt = callRpc(
            bridge,
            """{"jsonrpc":"2.0","id":5,"method":"prompts/get","params":{"name":"nope"}}""",
        )
        assertEquals(ERR_INVALID_PARAMS, unknownPrompt["error"]!!.jsonObject["code"]!!.jsonPrimitive.int)

        val badToolArgs = callTool(bridge, 6, "client_select_channel", """{"channel_id":"   "}""")
        assertTrue(badToolArgs["isError"]!!.jsonPrimitive.boolean)

        val rawBatch = bridge.handleJson("[42]")
        assertNotNull(rawBatch)
        val rawArr = json.parseToJsonElement(rawBatch!!) as JsonArray
        assertEquals(ERR_INVALID_REQUEST, rawArr[0].jsonObject["error"]!!.jsonObject["code"]!!.jsonPrimitive.int)
    }

    @Test
    fun `get_media_qos and resource serve sanitized MediaQoSSnapshot without sensitive fields`() {
        val bridge = ClientMcpBridge(clock = { Instant.parse("2026-12-24T12:00:00Z") })

        val empty = callTool(bridge, 1, "get_media_qos")["structuredContent"]!!.jsonObject
        assertFalse(empty["available"]!!.jsonPrimitive.boolean)
        assertTrue(empty["qos"] is JsonNull)

        bridge.setMediaQoS(
            MediaQoSSnapshot(
                connectionQuality = MediaConnectionQuality.GOOD,
                rttMs = 34.5,
                jitterMs = -1.0, // clamped to null
                packetLossRatio = 1.5, // clamped to 1.0
                bitrateKbps = 48.0,
                audioCodec = "opus/48000",
                transportType = MediaTransportType.UDP,
                iceState = MediaICEState.CONNECTED,
                updatedAt = "2026-12-24T12:00:00Z",
            ),
        )

        val result = callTool(bridge, 2, "get_media_qos")["structuredContent"]!!.jsonObject
        assertTrue(result["available"]!!.jsonPrimitive.boolean)
        val qos = result["qos"]!!.jsonObject
        assertEquals("good", qos["connection_quality"]!!.jsonPrimitive.content)
        assertEquals(34.5, qos["rtt_ms"]!!.jsonPrimitive.double, 0.001)
        assertTrue(qos["jitter_ms"] is JsonNull)
        assertEquals(1.0, qos["packet_loss_ratio"]!!.jsonPrimitive.double, 0.001)
        assertEquals(48.0, qos["bitrate_kbps"]!!.jsonPrimitive.double, 0.001)
        assertEquals("opus/48000", qos["audio_codec"]!!.jsonPrimitive.content)
        assertEquals("udp", qos["transport_type"]!!.jsonPrimitive.content)
        assertEquals("connected", qos["ice_state"]!!.jsonPrimitive.content)

        val rawResource = callRpc(
            bridge,
            """{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"mumbo-client://media-qos"}}""",
        )["result"]!!.jsonObject["contents"]!!.jsonArray[0].jsonObject["text"]!!.jsonPrimitive.content
        assertTrue(rawResource.contains("\"opus/48000\""))
        assertFalse(rawResource.contains("candidate"))
        assertFalse(rawResource.contains("token"))
        assertFalse(rawResource.contains("turn_credential"))
    }

    @Test
    fun `get_audio_health query_diagnostics_logs and resource filter and redact secrets and IPs`() {
        val bridge = ClientMcpBridge(clock = { Instant.parse("2026-12-24T22:50:00Z") })

        val empty = callTool(bridge, 1, "get_audio_health")["structuredContent"]!!.jsonObject
        assertFalse(empty["available"]!!.jsonPrimitive.boolean)
        assertEquals(5000, empty["watchdog"]!!.jsonObject["stall_threshold_ms"]!!.jsonPrimitive.int)
        assertEquals(32, empty["latency"]!!.jsonObject["input"]!!.jsonObject["buckets"]!!.jsonArray.size)
        assertEquals(32, empty["latency"]!!.jsonObject["output"]!!.jsonObject["buckets"]!!.jsonArray.size)

        bridge.setAudioHealth(
            AudioHealthSnapshot(
                watchdog = AudioWatchdogSnapshot(
                    isActive = true,
                    isMonitoring = true,
                    stallThresholdMs = 5000L,
                    stalledDirections = listOf("output", "input", "input"),
                    backoffAttempt = 2,
                    nextRecoveryAllowedInMs = 2000L,
                    alertEmitted = true,
                    inputMsSinceLastCallback = 5400L,
                    outputMsSinceLastCallback = 5200L,
                ),
                inputLatency = AudioLatencyHistogramSnapshot(
                    sampleCount = 64L,
                    avgUs = 120.5,
                    maxUs = 900.0,
                    p95Us = 512.0,
                    p99Us = 256.0,
                    buckets = listOf(0L, 4L, 60L),
                ),
                updatedAt = "2026-12-24T22:50:00Z",
            ),
        )

        val live = callTool(bridge, 2, "get_audio_health")["structuredContent"]!!.jsonObject
        assertTrue(live["available"]!!.jsonPrimitive.boolean)
        val inputLat = live["latency"]!!.jsonObject["input"]!!.jsonObject
        assertEquals(512.0, inputLat["p95_us"]!!.jsonPrimitive.double, 0.001)
        assertEquals(512.0, inputLat["p99_us"]!!.jsonPrimitive.double, 0.001)
        assertEquals(32, inputLat["buckets"]!!.jsonArray.size)

        val resText = callRpc(
            bridge,
            """{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"mumbo-client://audio-health"}}""",
        )["result"]!!.jsonObject["contents"]!!.jsonArray[0].jsonObject["text"]!!.jsonPrimitive.content
        assertTrue(resText.contains("stalled_directions"))

        val fakeJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.secretSignatureXYZ"
        bridge.recordDiagnosticsLog(
            DiagnosticsLogLevel.WARNING,
            DiagnosticsLogCategory.AUDIO,
            "stall from ws://192.168.42.99:7880 ws://[2001:db8::1]:7880 fe80::1%en0 ::ffff:192.0.2.1 Bearer my-bearer-secret password=\"my-pass\" secret=top-secret turn_credential=turn-secret-1 audio_samples=[0.1, -0.2, 0.3] jwt=$fakeJwt",
            mapOf(
                "token" to "raw-tok-123",
                "password" to "raw-pw-456",
                "client_ip" to "203.0.113.7",
                "audio_samples" to "[0.1, -0.2]",
                "room" to "mumbo-lab",
            ),
        )
        bridge.recordDiagnosticsLog(
            DiagnosticsLogLevel.ERROR,
            DiagnosticsLogCategory.SECURITY,
            "auth failed from 10.20.30.40",
        )

        val logs = callTool(
            bridge,
            4,
            "query_diagnostics_logs",
            """{"level":"warning","category":"audio","limit":9999}""",
        )["structuredContent"]!!.jsonObject
        val rawLogs = logs.toString()
        for (leaked in listOf(
            "192.168.42.99",
            "2001:db8::1",
            "fe80::1",
            "%en0",
            "::ffff:",
            "192.0.2.1",
            "203.0.113.7",
            "10.20.30.40",
            "my-bearer-secret",
            "my-pass",
            "top-secret",
            "turn-secret-1",
            "0.1, -0.2, 0.3",
            fakeJwt,
            "raw-tok-123",
            "raw-pw-456",
            "[0.1, -0.2]",
        )) {
            assertFalse("Secret/IP leaked: $leaked", rawLogs.contains(leaked))
        }
        assertEquals(1, logs["count"]!!.jsonPrimitive.int)
        assertEquals(256, logs["filters"]!!.jsonObject["limit"]!!.jsonPrimitive.int)
        assertEquals("mumbo-lab", logs["entries"]!!.jsonArray[0].jsonObject["metadata"]!!.jsonObject["room"]!!.jsonPrimitive.content)
        assertEquals("<redacted>", logs["entries"]!!.jsonArray[0].jsonObject["metadata"]!!.jsonObject["audio_samples"]!!.jsonPrimitive.content)

        val badFilter = callTool(bridge, 5, "query_diagnostics_logs", """{"level":"fatal"}""")
        assertTrue(badFilter["isError"]!!.jsonPrimitive.boolean)

        callTool(bridge, 6, "client_disconnect")
        val afterDisc = callTool(bridge, 7, "get_audio_health")["structuredContent"]!!.jsonObject
        assertFalse(afterDisc["available"]!!.jsonPrimitive.boolean)
    }

    @Test
    fun `part A v1 tools transmit mode chat participant audio devices bookmarks and rpc prefix rules`() {
        val bridge = ClientMcpBridge(clock = { Instant.parse("2026-12-27T01:00:00Z") })

        // 1. Transmit mode.
        val badMode = callTool(bridge, 1, "client_set_transmit_mode", """{"transmit_mode":"open"}""")
        assertTrue(badMode["isError"]!!.jsonPrimitive.boolean)

        val pttOn = callTool(
            bridge,
            2,
            "client_set_transmit_mode",
            """{"transmit_mode":"ptt","transmitting":true}""",
        )["structuredContent"]!!.jsonObject
        assertEquals("ptt", pttOn["transmit_mode"]!!.jsonPrimitive.content)
        assertTrue(pttOn["is_transmitting"]!!.jsonPrimitive.boolean)

        val vadReset = callTool(bridge, 3, "client_set_transmit_mode", """{"transmit_mode":"vad"}""")["structuredContent"]!!.jsonObject
        assertEquals("vad", vadReset["transmit_mode"]!!.jsonPrimitive.content)
        assertFalse(vadReset["is_transmitting"]!!.jsonPrimitive.boolean)

        // 2. Chat send/list + secret body redaction in events.
        val secretBody = "super-secret-chat-body-987"
        val sentChat = callTool(
            bridge,
            4,
            "client_send_chat",
            """{"channel_id":"gen","text":"$secretBody","transport_mode":"text_stream","attachment_ids":["att_1"],"reply_to_id":"0"}""",
        )["structuredContent"]!!.jsonObject
        assertEquals("channel", sentChat["scope"]!!.jsonPrimitive.content)
        assertEquals("gen", sentChat["channel_id"]!!.jsonPrimitive.content)
        assertEquals(secretBody, sentChat["text"]!!.jsonPrimitive.content)
        assertEquals("att_1", sentChat["attachment_ids"]!!.jsonArray[0].jsonPrimitive.content)
        assertFalse(sentChat["deleted"]!!.jsonPrimitive.boolean)
        assertEquals(0, sentChat["reactions"]!!.jsonArray.size)

        val badChatTransport = callTool(
            bridge,
            5,
            "client_send_chat",
            """{"text":"hi","transport_mode":"carrier_pigeon"}""",
        )
        assertTrue(badChatTransport["isError"]!!.jsonPrimitive.boolean)

        val chatList = callTool(bridge, 6, "client_list_chat", """{"channel_id":"gen","limit":10}""")["structuredContent"]!!.jsonObject
        assertEquals(1, chatList["count"]!!.jsonPrimitive.int)

        val chatResText = callRpc(
            bridge,
            """{"jsonrpc":"2.0","id":7,"method":"resources/read","params":{"uri":"mumbo-client://chat"}}""",
        )["result"]!!.jsonObject["contents"]!!.jsonArray[0].jsonObject["text"]!!.jsonPrimitive.content
        assertTrue(chatResText.contains(secretBody))

        val eventsAfterChat = callTool(bridge, 8, "client_list_events")["structuredContent"]!!.toString()
        assertFalse("chat body leaked into events", eventsAfterChat.contains(secretBody))

        // 3. Per-participant audio clamping 0.0..2.0.
        val pAudioHigh = callTool(
            bridge,
            9,
            "client_set_participant_audio",
            """{"participant_id":"bob","local_muted":true,"local_volume":3.5}""",
        )["structuredContent"]!!.jsonObject
        assertTrue(pAudioHigh["local_muted"]!!.jsonPrimitive.boolean)
        assertEquals(2.0, pAudioHigh["local_volume"]!!.jsonPrimitive.double, 0.001)

        val pAudioLow = callTool(
            bridge,
            10,
            "client_set_participant_audio",
            """{"participant_id":"bob","local_volume":-0.8}""",
        )["structuredContent"]!!.jsonObject
        assertTrue(pAudioLow["local_muted"]!!.jsonPrimitive.boolean)
        assertEquals(0.0, pAudioLow["local_volume"]!!.jsonPrimitive.double, 0.001)

        // 4. Audio devices listing & selection.
        val devices = callTool(bridge, 11, "client_list_audio_devices")["structuredContent"]!!.jsonObject
        assertEquals(
            setOf("System Default Microphone", "Loopback Virtual Mic"),
            devices["input_devices"]!!.jsonArray.map { it.jsonObject["name"]!!.jsonPrimitive.content }.toSet(),
        )
        assertEquals(
            setOf("System Default Speaker", "Loopback Virtual Output"),
            devices["output_devices"]!!.jsonArray.map { it.jsonObject["name"]!!.jsonPrimitive.content }.toSet(),
        )

        val selIn = callTool(
            bridge,
            12,
            "client_select_audio_device",
            """{"kind":"input","device_id":"loopback-input"}""",
        )["structuredContent"]!!.jsonObject
        assertEquals("loopback-input", selIn["selected_device_id"]!!.jsonPrimitive.content)

        val badDev = callTool(
            bridge,
            13,
            "client_select_audio_device",
            """{"kind":"output","device_id":"does-not-exist"}""",
        )
        assertTrue(badDev["isError"]!!.jsonPrimitive.boolean)

        val audioResText = callRpc(
            bridge,
            """{"jsonrpc":"2.0","id":14,"method":"resources/read","params":{"uri":"mumbo-client://audio"}}""",
        )["result"]!!.jsonObject["contents"]!!.jsonArray[0].jsonObject["text"]!!.jsonPrimitive.content
        assertTrue(audioResText.contains("loopback-input"))

        // 5. Bookmarks add/list/remove.
        val bmAdd = callTool(
            bridge,
            15,
            "client_manage_bookmarks",
            """{"action":"add","id":"b1","name":"Dev","base_url":"http://127.0.0.1:8080","identity":"alice"}""",
        )["structuredContent"]!!.jsonObject
        assertEquals(1, bmAdd["count"]!!.jsonPrimitive.int)
        assertEquals("alice", bmAdd["bookmark"]!!.jsonObject["display_name"]!!.jsonPrimitive.content)

        val bmList = callTool(bridge, 16, "client_manage_bookmarks", """{"action":"list"}""")["structuredContent"]!!.jsonObject
        assertEquals(1, bmList["count"]!!.jsonPrimitive.int)

        val bmRm = callTool(bridge, 17, "client_manage_bookmarks", """{"action":"remove","id":"b1"}""")["structuredContent"]!!.jsonObject
        assertTrue(bmRm["removed"]!!.jsonPrimitive.boolean)
        assertEquals(0, bmRm["count"]!!.jsonPrimitive.int)

        // 6. RPC prefix enforcement.
        val rejectedLk = callTool(
            bridge,
            18,
            "client_simulate_rpc",
            """{"method":"lk.rpc.reserved","payload":"{}"}""",
        )
        assertTrue(rejectedLk["isError"]!!.jsonPrimitive.boolean)

        val rejectedOther = callTool(
            bridge,
            19,
            "client_simulate_rpc",
            """{"method":"other.foo","payload":"{}"}""",
        )
        assertTrue(rejectedOther["isError"]!!.jsonPrimitive.boolean)

        val rejectedBarePrefix = callTool(
            bridge,
            20,
            "client_simulate_rpc",
            """{"method":"mumbo.rpc.","payload":"{}"}""",
        )
        assertTrue(rejectedBarePrefix["isError"]!!.jsonPrimitive.boolean)

        val acceptedRpc = callTool(
            bridge,
            21,
            "client_simulate_rpc",
            """{"method":"mumbo.rpc.ping","payload":"{}","target_channel_id":"root"}""",
        )["structuredContent"]!!.jsonObject
        assertTrue(acceptedRpc["accepted"]!!.jsonPrimitive.boolean)
        assertEquals("root", acceptedRpc["selected_channel_id"]!!.jsonPrimitive.content)
    }

    @Test
    fun `part B v2 dm edit delete reactions typing mark read and unread summary`() {
        val bridge = ClientMcpBridge(clock = { Instant.parse("2026-12-27T02:00:00Z") })

        // Sync channels and connect as alice in lobby.
        callTool(
            bridge,
            1,
            "client_sync_channels",
            """{"channels":[{"id":"lobby","name":"Lobby","room_name":"mumbo-lobby"},{"id":"ops","name":"Ops","room_name":"mumbo-ops"}]}""",
        )
        callTool(
            bridge,
            2,
            "client_connect",
            """{"channel_id":"lobby","room_name":"mumbo-lobby","url":"ws://127.0.0.1:7880","token":"eyJhbGciOiJIUzI1NiJ9.AAA.BBB","identity":"alice"}""",
        )

        // Channel messages in non-active channel ops trigger unread & @mention counts.
        val m1 = callTool(
            bridge,
            3,
            "client_send_chat",
            """{"channel_id":"ops","sender":"bob","text":"ping alice","mention_identities":["alice"]}""",
        )["structuredContent"]!!.jsonObject
        val m1Id = m1["id"]!!.jsonPrimitive.content
        callTool(
            bridge,
            4,
            "client_send_chat",
            """{"channel_id":"ops","sender":"charlie","text":"heads up everyone","mention_all":true}""",
        )

        // DM messages from bob (secret body must not leak to events or diagnostics logs).
        val dmSecret = "TOP_SECRET_DM_TEXT_42"
        val dmSent = callTool(
            bridge,
            5,
            "client_send_dm",
            """{"peer_identity":"bob","sender":"bob","text":"$dmSecret","attachment_ids":["att_dm_1"]}""",
        )["structuredContent"]!!.jsonObject
        assertEquals(1, dmSent["dm_count"]!!.jsonPrimitive.int)
        val dmMsg = dmSent["message"]!!.jsonObject
        val dmId = dmMsg["id"]!!.jsonPrimitive.content
        assertEquals("direct", dmMsg["scope"]!!.jsonPrimitive.content)
        assertEquals("bob", dmMsg["peer_identity"]!!.jsonPrimitive.content)
        assertFalse(dmMsg["deleted"]!!.jsonPrimitive.boolean)

        val emptyDmErr = callTool(bridge, 6, "client_send_dm", """{"peer_identity":"","text":"hi"}""")
        assertTrue(emptyDmErr["isError"]!!.jsonPrimitive.boolean)

        // Unread summary reflects 2 channel unreads (2 mentions) + 1 DM unread.
        val summaryBefore = callTool(bridge, 7, "client_get_unread_summary")["structuredContent"]!!.jsonObject
        assertEquals(3, summaryBefore["total_unread_count"]!!.jsonPrimitive.int)
        assertEquals(2, summaryBefore["total_unread_mention_count"]!!.jsonPrimitive.int)
        assertEquals(2, summaryBefore["channel_unreads"]!!.jsonObject["ops"]!!.jsonObject["unread_count"]!!.jsonPrimitive.int)
        assertEquals(1, summaryBefore["dm_unreads"]!!.jsonObject["bob"]!!.jsonPrimitive.int)

        // Edit DM and channel message (accepts numeric id as integer or string).
        val editedDmSecret = "EDITED_SECRET_DM_99"
        val editedDm = callTool(
            bridge,
            8,
            "client_edit_message",
            """{"scope":"direct","peer_identity":"bob","message_id":"$dmId","text":"$editedDmSecret"}""",
        )["structuredContent"]!!.jsonObject["message"]!!.jsonObject
        assertEquals(editedDmSecret, editedDm["text"]!!.jsonPrimitive.content)
        assertNotNull(editedDm["edited_at_ms"])

        val editedChannel = callTool(
            bridge,
            9,
            "client_edit_message",
            """{"scope":"channel","channel_id":"ops","message_id":$m1Id,"text":"edited ops"}""",
        )["structuredContent"]!!.jsonObject["message"]!!.jsonObject
        assertEquals("edited ops", editedChannel["text"]!!.jsonPrimitive.content)

        // Reactions: invalid slash rejected; idempotent add/remove sorted deterministically.
        val badEmoji = callTool(
            bridge,
            10,
            "client_toggle_reaction",
            """{"scope":"channel","channel_id":"ops","message_id":"$m1Id","emoji":"bad/emoji","action":"add"}""",
        )
        assertTrue(badEmoji["isError"]!!.jsonPrimitive.boolean)

        callTool(
            bridge,
            11,
            "client_toggle_reaction",
            """{"scope":"channel","channel_id":"ops","message_id":"$m1Id","emoji":"🔥","action":"add"}""",
        )
        callTool(
            bridge,
            12,
            "client_toggle_reaction",
            """{"scope":"channel","channel_id":"ops","message_id":"$m1Id","emoji":"👍","action":"add"}""",
        )
        val reacted = callTool(
            bridge,
            13,
            "client_toggle_reaction",
            """{"scope":"channel","channel_id":"ops","message_id":"$m1Id","emoji":"👍","action":"add"}""",
        )["structuredContent"]!!.jsonObject
        val reactionsArr = reacted["reactions"]!!.jsonArray
        assertEquals(2, reactionsArr.size)
        assertEquals(listOf("👍", "🔥"), reactionsArr.map { it.jsonObject["emoji"]!!.jsonPrimitive.content }.sorted().let {
            reactionsArr.map { r -> r.jsonObject["emoji"]!!.jsonPrimitive.content }
        })
        val thumbs = reactionsArr.first { it.jsonObject["emoji"]!!.jsonPrimitive.content == "👍" }.jsonObject
        assertEquals(1, thumbs["count"]!!.jsonPrimitive.int)
        assertTrue(thumbs["reacted_by_me"]!!.jsonPrimitive.boolean)

        val afterRemove = callTool(
            bridge,
            14,
            "client_toggle_reaction",
            """{"scope":"channel","channel_id":"ops","message_id":"$m1Id","emoji":"👍","action":"remove"}""",
        )["structuredContent"]!!.jsonObject
        assertEquals(1, afterRemove["reactions"]!!.jsonArray.size)

        // Delete is idempotent tombstone; edit & react on deleted message fail.
        val deleted1 = callTool(
            bridge,
            15,
            "client_delete_message",
            """{"scope":"direct","peer_identity":"bob","message_id":"$dmId"}""",
        )["structuredContent"]!!.jsonObject
        assertTrue(deleted1["deleted"]!!.jsonPrimitive.boolean)
        val tomb = deleted1["message"]!!.jsonObject
        assertTrue(tomb["deleted"]!!.jsonPrimitive.boolean)
        assertEquals("", tomb["text"]!!.jsonPrimitive.content)
        assertEquals(0, tomb["attachment_ids"]!!.jsonArray.size)

        val deleted2 = callTool(
            bridge,
            16,
            "client_delete_message",
            """{"scope":"direct","peer_identity":"bob","message_id":"$dmId"}""",
        )["structuredContent"]!!.jsonObject
        assertTrue(deleted2["deleted"]!!.jsonPrimitive.boolean)

        assertTrue(
            callTool(
                bridge,
                17,
                "client_edit_message",
                """{"scope":"direct","peer_identity":"bob","message_id":"$dmId","text":"nope"}""",
            )["isError"]!!.jsonPrimitive.boolean,
        )
        assertTrue(
            callTool(
                bridge,
                18,
                "client_toggle_reaction",
                """{"scope":"direct","peer_identity":"bob","message_id":"$dmId","emoji":"👍","action":"add"}""",
            )["isError"]!!.jsonPrimitive.boolean,
        )

        // Typing indicators.
        val typingOn = callTool(
            bridge,
            19,
            "client_set_typing",
            """{"scope":"direct","target_id":"bob","is_typing":true,"identity":"bob"}""",
        )["structuredContent"]!!.jsonObject
        assertEquals(listOf("bob"), typingOn["active_typers"]!!.jsonArray.map { it.jsonPrimitive.content })

        // DM resource & list clamping (1..200).
        val convList = callTool(bridge, 20, "client_list_dms", """{"limit":999}""")["structuredContent"]!!.jsonObject
        assertEquals(1, convList["count"]!!.jsonPrimitive.int)
        val peerMsgs = callTool(bridge, 21, "client_list_dms", """{"peer_identity":"bob","limit":0}""")["structuredContent"]!!.jsonObject
        assertEquals(1, peerMsgs["count"]!!.jsonPrimitive.int)

        val dmResText = callRpc(
            bridge,
            """{"jsonrpc":"2.0","id":22,"method":"resources/read","params":{"uri":"mumbo-client://direct-messages"}}""",
        )["result"]!!.jsonObject["contents"]!!.jsonArray[0].jsonObject["text"]!!.jsonPrimitive.content
        val dmRes = json.parseToJsonElement(dmResText).jsonObject
        assertEquals(1, dmRes["total_dm_count"]!!.jsonPrimitive.int)
        assertTrue(dmRes["active_dm_typers"]!!.jsonObject.containsKey("bob"))

        // Mark read advances monotonically (marking m1 clears m1, leaves m2; moving back doesn't regress).
        val mark1 = callTool(
            bridge,
            23,
            "client_mark_read",
            """{"scope":"channel","target_id":"ops","last_read_message_id":"$m1Id"}""",
        )["structuredContent"]!!.jsonObject
        assertEquals(1, mark1["unread_count"]!!.jsonPrimitive.int)
        assertEquals(1, mark1["unread_mention_count"]!!.jsonPrimitive.int)

        val markDm = callTool(
            bridge,
            24,
            "client_mark_read",
            """{"scope":"direct","target_id":"bob","last_read_message_id":"$dmId"}""",
        )["structuredContent"]!!.jsonObject
        assertEquals(0, markDm["unread_count"]!!.jsonPrimitive.int)

        // Ensure DM text bodies never leaked into events or diagnostics logs.
        val allEvents = callTool(bridge, 25, "client_list_events", """{"limit":256}""")["structuredContent"]!!.toString()
        val allLogs = callTool(bridge, 26, "query_diagnostics_logs", """{"limit":256}""")["structuredContent"]!!.toString()
        for (secret in listOf(dmSecret, editedDmSecret, "edited ops", "ping alice")) {
            assertFalse("message body leaked to events: $secret", allEvents.contains(secret))
            assertFalse("message body leaked to logs: $secret", allLogs.contains(secret))
        }
    }

    @Test
    fun `part B v2 social channel preferences voice ai loopback live stage category presentation and state`() {
        val bridge = ClientMcpBridge(clock = { Instant.parse("2026-12-27T03:00:00Z") })

        // 1. Channel category/folder presentation (no is_category field) & connect rejection.
        val sync = callTool(
            bridge,
            1,
            "client_sync_channels",
            """{"channels":[
                {"id":"cat-1","parent_id":null,"name":"Gaming","room_name":"mumbo-cat-1","my_permissions":{"enter":false}},
                {"id":"sub-1","parent_id":"cat-1","name":"FPS","room_name":"mumbo-sub-1","has_password":true,"my_permissions":{"enter":true}},
                {"id":"locked-empty","parent_id":null,"name":"Staff","room_name":"mumbo-staff","my_permissions":{"enter":false}},
                {"id":"open","parent_id":null,"name":"Lobby","room_name":"mumbo-open"}
            ]}""",
        )["structuredContent"]!!.jsonObject
        val tree = sync["tree"]!!.jsonArray
        assertFalse("must not emit is_category", sync.toString().contains("is_category"))

        val nodeById = tree.associateBy { it.jsonObject["channel"]!!.jsonObject["id"]!!.jsonPrimitive.content }
        val catNode = nodeById["cat-1"]!!.jsonObject
        assertEquals("category_folder", catNode["presentation_kind"]!!.jsonPrimitive.content)
        assertFalse(catNode["is_enterable"]!!.jsonPrimitive.boolean)

        val subNode = catNode["children"]!!.jsonArray[0].jsonObject
        assertEquals("password_channel", subNode["presentation_kind"]!!.jsonPrimitive.content)
        assertTrue(subNode["is_enterable"]!!.jsonPrimitive.boolean)

        val staffNode = nodeById["locked-empty"]!!.jsonObject
        assertEquals("restricted_channel", staffNode["presentation_kind"]!!.jsonPrimitive.content)
        assertFalse(staffNode["is_enterable"]!!.jsonPrimitive.boolean)

        val openNode = nodeById["open"]!!.jsonObject
        assertEquals("channel", openNode["presentation_kind"]!!.jsonPrimitive.content)
        assertTrue(openNode["is_enterable"]!!.jsonPrimitive.boolean)

        val connectDenied = callTool(
            bridge,
            2,
            "client_connect",
            """{"channel_id":"cat-1","room_name":"mumbo-cat-1","url":"ws://127.0.0.1:7880","token":"tok","identity":"alice"}""",
        )
        assertTrue(connectDenied["isError"]!!.jsonPrimitive.boolean)
        assertTrue(connectDenied["content"]!!.jsonArray[0].jsonObject["text"]!!.jsonPrimitive.content.contains("not enterable"))

        // 2. Social relation + ignore suppression helper + alias/note clearing.
        val rel1 = callTool(
            bridge,
            3,
            "client_set_social_relation",
            """{"identity":"mallory","is_friend":false,"is_ignored":true,"alias":"Mal","note":"noisy"}""",
        )["structuredContent"]!!.jsonObject
        assertTrue(rel1["is_ignored"]!!.jsonPrimitive.boolean)
        assertEquals("Mal", rel1["alias"]!!.jsonPrimitive.content)
        assertTrue(bridge.isSenderIgnored("mallory"))

        val relCleared = callTool(
            bridge,
            4,
            "client_set_social_relation",
            """{"identity":"mallory","is_ignored":false,"alias":"","note":null}""",
        )["structuredContent"]!!.jsonObject
        assertFalse(relCleared["is_ignored"]!!.jsonPrimitive.boolean)
        assertNull(relCleared["alias"])
        assertNull(relCleared["note"])
        assertFalse(bridge.isSenderIgnored("mallory"))

        // 3. Channel preferences validation.
        assertTrue(
            callTool(bridge, 5, "client_set_channel_preference", """{"pinned":true}""")["isError"]!!.jsonPrimitive.boolean,
        )
        assertTrue(
            callTool(bridge, 6, "client_set_channel_preference", """{"channel_id":"ghost","pinned":true}""")["isError"]!!.jsonPrimitive.boolean,
        )
        val prefs = callTool(
            bridge,
            7,
            "client_set_channel_preference",
            """{"channel_id":"open","pinned":true,"hidden":false,"show_hidden_channels":true}""",
        )["structuredContent"]!!.jsonObject
        assertEquals(listOf("open"), prefs["pinned_channel_ids"]!!.jsonArray.map { it.jsonPrimitive.content })
        assertTrue(prefs["show_hidden_channels"]!!.jsonPrimitive.boolean)

        val socialRes = json.parseToJsonElement(
            callRpc(
                bridge,
                """{"jsonrpc":"2.0","id":8,"method":"resources/read","params":{"uri":"mumbo-client://social"}}""",
            )["result"]!!.jsonObject["contents"]!!.jsonArray[0].jsonObject["text"]!!.jsonPrimitive.content,
        ).jsonObject
        assertEquals(1, socialRes["relations"]!!.jsonArray.size)

        // 4. Voice AI defaults, enum validation, duck_factor clamping 0.0..1.0.
        val vaiDefault = callTool(bridge, 9, "client_get_voice_ai")["structuredContent"]!!.jsonObject
        assertEquals("off", vaiDefault["tier"]!!.jsonPrimitive.content)
        assertEquals("off", vaiDefault["bvc_level"]!!.jsonPrimitive.content)
        assertEquals("software_aec3", vaiDefault["aec_mode"]!!.jsonPrimitive.content)
        assertEquals(0.35, vaiDefault["duck_factor"]!!.jsonPrimitive.double, 0.001)
        assertFalse(vaiDefault["runtime_active"]!!.jsonPrimitive.boolean)
        assertEquals(JsonNull, vaiDefault["fallback_reason"])

        assertTrue(callTool(bridge, 10, "client_set_voice_ai", """{"tier":"turbo"}""")["isError"]!!.jsonPrimitive.boolean)

        val vaiSet = callTool(
            bridge,
            11,
            "client_set_voice_ai",
            """{"tier":"enhanced","bvc_level":"high","rnnoise_enabled":true,"priority_ducking_enabled":true,"duck_factor":2.5,"tts_enabled":true}""",
        )["structuredContent"]!!.jsonObject
        assertEquals("enhanced", vaiSet["tier"]!!.jsonPrimitive.content)
        assertEquals(1.0, vaiSet["duck_factor"]!!.jsonPrimitive.double, 0.001)
        assertTrue(vaiSet["runtime_active"]!!.jsonPrimitive.boolean)

        // 5. Loopback clamping 0.0..2.0 and output_muted reflects deafened.
        callTool(bridge, 12, "client_set_audio_state", """{"deafened":true}""")
        val lb = callTool(
            bridge,
            13,
            "client_set_loopback",
            """{"mode":"local","gain":5.0}""",
        )["structuredContent"]!!.jsonObject
        assertEquals("local", lb["mode"]!!.jsonPrimitive.content)
        assertEquals(2.0, lb["gain"]!!.jsonPrimitive.double, 0.001)
        assertTrue(lb["is_active"]!!.jsonPrimitive.boolean)
        assertTrue(lb["output_muted"]!!.jsonPrimitive.boolean)

        val voiceAiRes = json.parseToJsonElement(
            callRpc(
                bridge,
                """{"jsonrpc":"2.0","id":14,"method":"resources/read","params":{"uri":"mumbo-client://voice-ai"}}""",
            )["result"]!!.jsonObject["contents"]!!.jsonArray[0].jsonObject["text"]!!.jsonPrimitive.content,
        ).jsonObject
        assertEquals("enhanced", voiceAiRes["voice_ai"]!!.jsonObject["tier"]!!.jsonPrimitive.content)
        assertEquals("local", voiceAiRes["loopback"]!!.jsonObject["mode"]!!.jsonPrimitive.content)

        // 6. Live Stage simulation without stream keys or ingest URLs.
        assertTrue(
            callTool(bridge, 15, "client_set_live_stage", """{"layout_mode":"cinema"}""")["isError"]!!.jsonPrimitive.boolean,
        )
        assertTrue(
            callTool(
                bridge,
                16,
                "client_set_live_stage",
                """{"simulate_stream":{"action":"upsert","id":"s1","source":"rtmp"}}""",
            )["isError"]!!.jsonPrimitive.boolean,
        )
        val stage = callTool(
            bridge,
            17,
            "client_set_live_stage",
            """{"layout_mode":"spotlight","focused_stream_id":"s1","simulate_stream":{"action":"upsert","id":"s1","participant_identity":"bob","source":"whip","title":"Bob Stream","status":"live"}}""",
        )["structuredContent"]!!.jsonObject
        assertEquals("spotlight", stage["layout_mode"]!!.jsonPrimitive.content)
        assertEquals(1, stage["stream_count"]!!.jsonPrimitive.int)
        assertFalse(stage.toString().contains("stream_key"))
        assertFalse(stage.toString().contains("ingest_url"))

        val stageRes = json.parseToJsonElement(
            callRpc(
                bridge,
                """{"jsonrpc":"2.0","id":18,"method":"resources/read","params":{"uri":"mumbo-client://live-stage"}}""",
            )["result"]!!.jsonObject["contents"]!!.jsonArray[0].jsonObject["text"]!!.jsonPrimitive.content,
        ).jsonObject
        assertEquals(1, stageRes["stream_count"]!!.jsonPrimitive.int)

        // 7. Diagnostics redaction strips WHIP stream key & ingest URL.
        bridge.recordDiagnosticsLog(
            DiagnosticsLogLevel.WARNING,
            DiagnosticsLogCategory.TRANSPORT,
            "whip failed stream_key=sk_live_secret_123 ingest_url=rtmps://ingest.example/secret",
            mapOf("whip_stream_key" to "sk_meta_456", "whip_url" to "https://whip.example/abc"),
        )
        val diagRaw = callTool(bridge, 19, "query_diagnostics_logs", """{"category":"transport"}""")["structuredContent"]!!.toString()
        for (secret in listOf("sk_live_secret_123", "rtmps://ingest.example/secret", "sk_meta_456", "https://whip.example/abc")) {
            assertFalse("WHIP secret leaked: $secret", diagRaw.contains(secret))
        }

        // 8. Enriched client_get_state and mumbo-client://state.
        val state = callTool(bridge, 20, "client_get_state")["structuredContent"]!!.jsonObject
        assertEquals(0, state["dm_count"]!!.jsonPrimitive.int)
        assertEquals(0, state["total_unread_count"]!!.jsonPrimitive.int)
        assertEquals(0, state["total_unread_mention_count"]!!.jsonPrimitive.int)
        assertEquals("local", state["loopback_mode"]!!.jsonPrimitive.content)
        assertEquals("spotlight", state["stage_layout_mode"]!!.jsonPrimitive.content)
        assertEquals("enhanced", state["voice_ai_tier"]!!.jsonPrimitive.content)
    }
}
