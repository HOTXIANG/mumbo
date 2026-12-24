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
    fun `lists all 13 canonical tools 6 resources and 2 prompts`() {
        val bridge = ClientMcpBridge()

        val tools = callRpc(bridge, """{"jsonrpc":"2.0","id":1,"method":"tools/list"}""")["result"]!!
            .jsonObject["tools"]!!.jsonArray
            .map { it.jsonObject["name"]!!.jsonPrimitive.content }
        assertEquals(
            setOf(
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
            ),
            tools.toSet(),
        )
        assertEquals(13, tools.size)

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
                "mumbo-client://audio-health",
            ),
            resources.toSet(),
        )
        assertEquals(6, resources.size)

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
}
