using System.Net;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Core.VoiceAi;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class MumboClientMcpBridgeTests
{
    private static readonly string[] ExpectedCanonicalTools =
    [
        // v1 canonical tools (21)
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
        "client_set_transmit_mode",
        "client_send_chat",
        "client_list_chat",
        "client_set_participant_audio",
        "client_list_audio_devices",
        "client_select_audio_device",
        "client_manage_bookmarks",
        "client_simulate_rpc",
        "get_audio_health",
        "query_diagnostics_logs",
        // v2 canonical tools (14)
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
    ];

    private static readonly string[] ExpectedCanonicalResources =
    [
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
    ];

    private static string RpcRequest(int id, string method, object? @params = null)
    {
        var payload = new Dictionary<string, object?>
        {
            ["jsonrpc"] = "2.0",
            ["id"] = id,
            ["method"] = method,
        };
        if (@params is not null)
        {
            payload["params"] = @params;
        }

        return JsonSerializer.Serialize(payload);
    }

    private static JsonDocument Call(MumboClientMcpBridge bridge, int id, string method, object? @params = null)
    {
        string? raw = bridge.HandleJson(RpcRequest(id, method, @params));
        Assert.NotNull(raw);
        return JsonDocument.Parse(raw);
    }

    private static (JsonDocument Envelope, bool IsError, JsonElement Payload) CallTool(
        MumboClientMcpBridge bridge,
        int id,
        string name,
        object? arguments = null)
    {
        JsonDocument doc = Call(bridge, id, "tools/call", new
        {
            name,
            arguments = arguments ?? new { },
        });
        Assert.False(doc.RootElement.TryGetProperty("error", out _), $"Unexpected JSON-RPC error for tool {name}: {doc.RootElement}");
        JsonElement result = doc.RootElement.GetProperty("result");
        bool isError = result.TryGetProperty("isError", out JsonElement errProp) && errProp.GetBoolean();
        string text = result.GetProperty("content")[0].GetProperty("text").GetString() ?? string.Empty;
        if (isError)
        {
            return (doc, true, JsonDocument.Parse(JsonSerializer.Serialize(new { error = text })).RootElement.Clone());
        }

        using JsonDocument parsed = JsonDocument.Parse(text);
        return (doc, false, parsed.RootElement.Clone());
    }

    private static JsonElement ReadResourceJson(MumboClientMcpBridge bridge, int id, string uri)
    {
        using JsonDocument doc = Call(bridge, id, "resources/read", new { uri });
        Assert.False(doc.RootElement.TryGetProperty("error", out _), $"Unexpected JSON-RPC error reading {uri}: {doc.RootElement}");
        string text = doc.RootElement.GetProperty("result").GetProperty("contents")[0].GetProperty("text").GetString() ?? string.Empty;
        using JsonDocument parsed = JsonDocument.Parse(text);
        return parsed.RootElement.Clone();
    }

    [Fact]
    public void Initialize_AndToolsList_ExposeExact35CanonicalTools()
    {
        using var bridge = new MumboClientMcpBridge("windows");
        Assert.Equal("windows", bridge.Platform);

        using JsonDocument init = Call(bridge, 1, "initialize", new
        {
            protocolVersion = "2025-03-26",
            capabilities = new { },
            clientInfo = new { name = "mumbo-windows-tests", version = "1.0.0" },
        });
        Assert.Equal("2025-03-26", init.RootElement.GetProperty("result").GetProperty("protocolVersion").GetString());

        string? notifResponse = bridge.HandleJson(JsonSerializer.Serialize(new
        {
            jsonrpc = "2.0",
            method = "notifications/initialized",
        }));
        Assert.Null(notifResponse);

        using JsonDocument list = Call(bridge, 2, "tools/list");
        JsonElement tools = list.RootElement.GetProperty("result").GetProperty("tools");
        string[] names = tools.EnumerateArray()
            .Select(t => t.GetProperty("name").GetString() ?? string.Empty)
            .ToArray();

        Assert.Equal(35, names.Length);
        Assert.Equal(
            ExpectedCanonicalTools.OrderBy(n => n, StringComparer.Ordinal).ToArray(),
            names.OrderBy(n => n, StringComparer.Ordinal).ToArray());
    }

    [Fact]
    public void ResourcesList_ExposesExact12CanonicalResources_AndAllAreReadable()
    {
        using var bridge = new MumboClientMcpBridge("windows");
        using JsonDocument list = Call(bridge, 1, "resources/list");
        string[] uris = list.RootElement.GetProperty("result").GetProperty("resources")
            .EnumerateArray()
            .Select(r => r.GetProperty("uri").GetString() ?? string.Empty)
            .ToArray();

        Assert.Equal(12, uris.Length);
        Assert.Equal(
            ExpectedCanonicalResources.OrderBy(u => u, StringComparer.Ordinal).ToArray(),
            uris.OrderBy(u => u, StringComparer.Ordinal).ToArray());

        int id = 2;
        foreach (string uri in ExpectedCanonicalResources)
        {
            JsonElement payload = ReadResourceJson(bridge, id++, uri);
            Assert.Equal(JsonValueKind.Object, payload.ValueKind);
        }
    }

    [Fact]
    public void ClientGetState_ExposesCanonicalV2FieldsWithSafeDefaults()
    {
        using var bridge = new MumboClientMcpBridge("windows");
        var (doc, isError, state) = CallTool(bridge, 1, "client_get_state");
        using (doc)
        {
            Assert.False(isError);
            Assert.Equal("windows", state.GetProperty("platform").GetString());
            Assert.Equal(0, state.GetProperty("dm_count").GetInt32());
            Assert.Equal(0, state.GetProperty("total_unread_count").GetInt32());
            Assert.Equal(0, state.GetProperty("total_unread_mention_count").GetInt32());
            Assert.Equal("off", state.GetProperty("loopback_mode").GetString());
            Assert.Equal("hidden", state.GetProperty("stage_layout_mode").GetString());
            Assert.Equal("off", state.GetProperty("voice_ai_tier").GetString());
        }
    }

    [Fact]
    public void SetAudioState_AndSimulateParticipant_EnforceDeafenedImpliesMuted()
    {
        using var bridge = new MumboClientMcpBridge("windows");

        var (d1, e1, p1) = CallTool(bridge, 1, "client_set_audio_state", new { deafened = true, muted = false });
        using (d1)
        {
            Assert.False(e1);
            Assert.True(p1.GetProperty("is_deafened").GetBoolean());
            Assert.True(p1.GetProperty("is_muted").GetBoolean());
        }

        // Attempting to unmute while deafened keeps is_muted=true.
        var (d2, e2, p2) = CallTool(bridge, 2, "client_set_audio_state", new { muted = false });
        using (d2)
        {
            Assert.False(e2);
            Assert.True(p2.GetProperty("is_deafened").GetBoolean());
            Assert.True(p2.GetProperty("is_muted").GetBoolean());
        }

        var (d3, e3, p3) = CallTool(bridge, 3, "client_set_audio_state", new { deafened = false, muted = false });
        using (d3)
        {
            Assert.False(e3);
            Assert.False(p3.GetProperty("is_deafened").GetBoolean());
            Assert.False(p3.GetProperty("is_muted").GetBoolean());
        }

        var (d4, e4, p4) = CallTool(bridge, 4, "client_simulate_participant", new
        {
            action = "upsert",
            id = "alice",
            display_name = "Alice",
            channel_id = "general",
            is_muted = false,
            is_deafened = true,
            talking_state = "passive",
        });
        using (d4)
        {
            Assert.False(e4);
            JsonElement participant = p4.GetProperty("participant");
            Assert.True(participant.GetProperty("is_deafened").GetBoolean());
            Assert.True(participant.GetProperty("is_muted").GetBoolean());
        }
    }

    [Fact]
    public void SimulateRpc_RejectsReservedLkRpcPrefix_AndAcceptsMumboRpc()
    {
        using var bridge = new MumboClientMcpBridge("windows");

        foreach (string forbidden in new[] { "lk.rpc", "lk.rpc.secret", "lk.rpc_internal" })
        {
            var (doc, isError, _) = CallTool(bridge, 1, "client_simulate_rpc", new
            {
                method = forbidden,
                payload = "{}",
            });
            using (doc)
            {
                Assert.True(isError, $"Expected lk.rpc* method '{forbidden}' to be rejected.");
            }
        }

        var (nonMumboDoc, nonMumboErr, _) = CallTool(bridge, 2, "client_simulate_rpc", new
        {
            method = "custom.rpc.ping",
            payload = "{}",
        });
        using (nonMumboDoc)
        {
            Assert.True(nonMumboErr);
        }

        var (okDoc, okErr, _) = CallTool(bridge, 3, "client_simulate_rpc", new
        {
            method = "mumbo.rpc.ping",
            payload = "{\"ok\":true}",
            source_identity = "server",
        });
        using (okDoc)
        {
            Assert.False(okErr);
        }
    }

    [Fact]
    public void ClampingBounds_AreEnforcedAcrossParticipantVolumeVoiceAiLoopbackAndLimits()
    {
        using var bridge = new MumboClientMcpBridge("windows");

        // local_volume clamped 0.0..=2.0
        var (vLowDoc, vLowErr, vLow) = CallTool(bridge, 1, "client_set_participant_audio", new
        {
            participant_id = "bob",
            local_volume = -1.5,
        });
        using (vLowDoc)
        {
            Assert.False(vLowErr);
            Assert.Equal(0.0, vLow.GetProperty("local_volume").GetDouble(), precision: 6);
        }

        var (vHighDoc, vHighErr, vHigh) = CallTool(bridge, 2, "client_set_participant_audio", new
        {
            participant_id = "bob",
            local_volume = 9.5,
        });
        using (vHighDoc)
        {
            Assert.False(vHighErr);
            Assert.Equal(2.0, vHigh.GetProperty("local_volume").GetDouble(), precision: 6);
        }

        // duck_factor clamped 0.0..=1.0
        var (dLowDoc, dLowErr, dLow) = CallTool(bridge, 3, "client_set_voice_ai", new
        {
            tier = "enhanced",
            duck_factor = -0.25,
        });
        using (dLowDoc)
        {
            Assert.False(dLowErr);
            Assert.Equal(0.0, dLow.GetProperty("duck_factor").GetDouble(), precision: 6);
        }

        var (dHighDoc, dHighErr, dHigh) = CallTool(bridge, 4, "client_set_voice_ai", new
        {
            tier = "ultra",
            duck_factor = 4.2,
        });
        using (dHighDoc)
        {
            Assert.False(dHighErr);
            Assert.Equal(1.0, dHigh.GetProperty("duck_factor").GetDouble(), precision: 6);
        }

        // loopback gain clamped 0.0..=2.0
        var (gLowDoc, gLowErr, gLow) = CallTool(bridge, 5, "client_set_loopback", new
        {
            mode = "local",
            gain = -3.0,
        });
        using (gLowDoc)
        {
            Assert.False(gLowErr);
            Assert.Equal(0.0, gLow.GetProperty("gain").GetDouble(), precision: 6);
        }

        var (gHighDoc, gHighErr, gHigh) = CallTool(bridge, 6, "client_set_loopback", new
        {
            mode = "server",
            gain = 7.5,
        });
        using (gHighDoc)
        {
            Assert.False(gHighErr);
            Assert.Equal(2.0, gHigh.GetProperty("gain").GetDouble(), precision: 6);
        }

        // client_list_dms limit clamped 1..=200
        for (int i = 0; i < 3; i++)
        {
            var (dmDoc, dmErr, _) = CallTool(bridge, 10 + i, "client_send_dm", new
            {
                peer_identity = "carol",
                text = $"dm-{i}",
            });
            using (dmDoc)
            {
                Assert.False(dmErr);
            }
        }

        var (limZeroDoc, limZeroErr, limZero) = CallTool(bridge, 20, "client_list_dms", new
        {
            peer_identity = "carol",
            limit = 0,
        });
        using (limZeroDoc)
        {
            Assert.False(limZeroErr);
            Assert.Equal(1, limZero.GetProperty("count").GetInt32());
        }

        var (limMaxDoc, limMaxErr, limMax) = CallTool(bridge, 21, "client_list_dms", new
        {
            peer_identity = "carol",
            limit = 999,
        });
        using (limMaxDoc)
        {
            Assert.False(limMaxErr);
            Assert.Equal(3, limMax.GetProperty("count").GetInt32());
        }

        // client_list_events limit clamped 1..=256
        var (evZeroDoc, evZeroErr, evZero) = CallTool(bridge, 22, "client_list_events", new { limit = 0 });
        using (evZeroDoc)
        {
            Assert.False(evZeroErr);
            Assert.Equal(1, evZero.GetProperty("events").GetArrayLength());
        }

        var (evMaxDoc, evMaxErr, evMax) = CallTool(bridge, 23, "client_list_events", new { limit = 9999 });
        using (evMaxDoc)
        {
            Assert.False(evMaxErr);
            Assert.True(evMax.GetProperty("events").GetArrayLength() >= 3);
        }
    }

    [Fact]
    public void ClientConnect_RejectsNonEnterableChannel_AndRedactsJwtToken()
    {
        const string fakeJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0ZXN0In0.SUPER_SECRET_SIG_98765";
        using var bridge = new MumboClientMcpBridge("windows");

        var (syncDoc, syncErr, _) = CallTool(bridge, 1, "client_sync_channels", new
        {
            channels = new object[]
            {
                new
                {
                    id = "category-locked",
                    parent_id = (string?)null,
                    name = "Locked Category",
                    room_name = "mumbo-locked",
                    position = 0,
                    my_permissions = new { traverse = true, enter = false },
                },
                new
                {
                    id = "general",
                    parent_id = "category-locked",
                    name = "General",
                    room_name = "mumbo-general",
                    position = 1,
                    my_permissions = new { traverse = true, enter = true, speak = true, text_message = true },
                },
            },
        });
        using (syncDoc)
        {
            Assert.False(syncErr);
        }

        var (denyDoc, denyErr, _) = CallTool(bridge, 2, "client_connect", new
        {
            channel_id = "category-locked",
            room_name = "mumbo-locked",
            url = "ws://127.0.0.1:7880",
            token = fakeJwt,
            identity = "tester",
        });
        using (denyDoc)
        {
            Assert.True(denyErr);
        }

        JsonElement afterDenyState = ReadResourceJson(bridge, 3, "mumbo-client://state");
        Assert.Equal("disconnected", afterDenyState.GetProperty("connection_state").GetProperty("status").GetString());

        var (okDoc, okErr, _) = CallTool(bridge, 4, "client_connect", new
        {
            channel_id = "general",
            room_name = "mumbo-general",
            url = "ws://127.0.0.1:7880",
            token = fakeJwt,
            identity = "tester",
            display_name = "Tester",
        });
        using (okDoc)
        {
            Assert.False(okErr);
        }

        string stateRaw = ReadResourceJson(bridge, 5, "mumbo-client://state").GetRawText();
        string eventsRaw = ReadResourceJson(bridge, 6, "mumbo-client://events").GetRawText();
        var (diagDoc, diagErr, diagPayload) = CallTool(bridge, 7, "query_diagnostics_logs", new { limit = 256 });
        using (diagDoc)
        {
            Assert.False(diagErr);
            string diagRaw = diagPayload.GetRawText();
            foreach (string surface in new[] { stateRaw, eventsRaw, diagRaw })
            {
                Assert.DoesNotContain(fakeJwt, surface, StringComparison.Ordinal);
                Assert.DoesNotContain("SUPER_SECRET_SIG_98765", surface, StringComparison.Ordinal);
            }
        }
    }

    [Fact]
    public void V2MessagingAndLiveStage_RedactBodiesPeerIdentitiesAndWhipSecrets()
    {
        const string dmSecretBody = "DM_SECRET_BODY_9911";
        const string dmSecretPeer = "secret-peer-alice-4422";
        const string editedSecretBody = "EDITED_SECRET_BODY_7722";
        const string chatSecretBody = "CHANNEL_SECRET_BODY_5544";
        const string whipSecretKey = "WHIP_STREAM_KEY_SECRET_6633";
        const string whipIngestUrl = "https://ingest.example.invalid/whip/SECRET_PATH";

        using var bridge = new MumboClientMcpBridge("windows");

        var (dmDoc, dmErr, dmRes) = CallTool(bridge, 1, "client_send_dm", new
        {
            peer_identity = dmSecretPeer,
            text = dmSecretBody,
        });
        string? dmId;
        using (dmDoc)
        {
            Assert.False(dmErr);
            JsonElement idProp = dmRes.GetProperty("message").GetProperty("id");
            dmId = idProp.ValueKind == JsonValueKind.String ? idProp.GetString() : idProp.GetInt64().ToString();
        }

        var (editDmDoc, editDmErr, _) = CallTool(bridge, 2, "client_edit_message", new
        {
            scope = "direct",
            message_id = dmId,
            peer_identity = dmSecretPeer,
            text = editedSecretBody,
        });
        using (editDmDoc)
        {
            Assert.False(editDmErr);
        }

        var (chatDoc, chatErr, _) = CallTool(bridge, 3, "client_send_chat", new
        {
            channel_id = "general",
            text = chatSecretBody,
            sender = "alice",
        });
        using (chatDoc)
        {
            Assert.False(chatErr);
        }

        var (stageDoc, stageErr, _) = CallTool(bridge, 4, "client_set_live_stage", new
        {
            layout_mode = "spotlight",
            focused_stream_id = "stream-whip-1",
            simulate_stream = new
            {
                action = "upsert",
                id = "stream-whip-1",
                participant_identity = "broadcaster",
                source = "whip",
                title = "Live Stream",
                status = "live",
                stream_key = whipSecretKey,
                ingest_url = whipIngestUrl,
            },
        });
        using (stageDoc)
        {
            Assert.False(stageErr);
        }

        string stateRaw = ReadResourceJson(bridge, 5, "mumbo-client://state").GetRawText();
        string eventsRaw = ReadResourceJson(bridge, 6, "mumbo-client://events").GetRawText();
        string stageRaw = ReadResourceJson(bridge, 7, "mumbo-client://live-stage").GetRawText();
        var (diagDoc, diagErr, diagPayload) = CallTool(bridge, 8, "query_diagnostics_logs", new { limit = 256 });
        using (diagDoc)
        {
            Assert.False(diagErr);
            string diagRaw = diagPayload.GetRawText();
            foreach (string surface in new[] { stateRaw, eventsRaw, stageRaw, diagRaw })
            {
                Assert.DoesNotContain(dmSecretBody, surface, StringComparison.Ordinal);
                Assert.DoesNotContain(dmSecretPeer, surface, StringComparison.Ordinal);
                Assert.DoesNotContain(editedSecretBody, surface, StringComparison.Ordinal);
                Assert.DoesNotContain(chatSecretBody, surface, StringComparison.Ordinal);
                Assert.DoesNotContain(whipSecretKey, surface, StringComparison.Ordinal);
                Assert.DoesNotContain(whipIngestUrl, surface, StringComparison.Ordinal);
                Assert.DoesNotContain("stream_key", surface, StringComparison.OrdinalIgnoreCase);
                Assert.DoesNotContain("ingest_url", surface, StringComparison.OrdinalIgnoreCase);
            }
        }
    }

    [Fact]
    public void All35CanonicalTools_RoundtripThroughBridge()
    {
        using var bridge = new MumboClientMcpBridge("windows");
        int nextId = 1;

        void AssertOk(string toolName, object? args = null)
        {
            var (doc, isError, _) = CallTool(bridge, nextId++, toolName, args);
            using (doc)
            {
                Assert.False(isError, $"Expected tool '{toolName}' to succeed.");
            }
        }

        AssertOk("client_sync_channels", new
        {
            channels = new object[]
            {
                new
                {
                    id = "general",
                    parent_id = (string?)null,
                    name = "General",
                    room_name = "mumbo-general",
                    position = 0,
                },
            },
        });
        AssertOk("client_get_state");
        AssertOk("client_get_channel_tree");
        AssertOk("client_select_channel", new { channel_id = "general" });
        AssertOk("client_connect", new
        {
            channel_id = "general",
            room_name = "mumbo-general",
            url = "ws://127.0.0.1:7880",
            token = "synthetic-jwt-token",
            identity = "alice",
        });
        AssertOk("client_set_audio_state", new { muted = false, deafened = false });
        AssertOk("client_simulate_participant", new
        {
            action = "upsert",
            id = "bob",
            display_name = "Bob",
            channel_id = "general",
        });
        AssertOk("client_list_participants", new { channel_id = "general" });
        AssertOk("client_list_events", new { limit = 20 });
        AssertOk("get_media_qos");
        AssertOk("client_set_transmit_mode", new { transmit_mode = "ptt", transmitting = true });
        AssertOk("client_send_chat", new
        {
            channel_id = "general",
            text = "hello",
            sender = "alice",
            mention_identities = new[] { "bob" },
        });
        AssertOk("client_list_chat", new { channel_id = "general", limit = 10 });
        AssertOk("client_set_participant_audio", new { participant_id = "bob", local_muted = false, local_volume = 1.2 });
        AssertOk("client_list_audio_devices");

        var (devDoc, devErr, devPayload) = CallTool(bridge, nextId++, "client_list_audio_devices");
        using (devDoc)
        {
            Assert.False(devErr);
            string inputId = devPayload.GetProperty("input_devices")[0].GetProperty("id").GetString() ?? "default";
            AssertOk("client_select_audio_device", new { kind = "input", device_id = inputId });
        }

        AssertOk("client_manage_bookmarks", new { action = "list" });
        AssertOk("client_simulate_rpc", new { method = "mumbo.rpc.ping", payload = "{}" });
        AssertOk("get_audio_health");
        AssertOk("query_diagnostics_logs", new { limit = 10 });
        AssertOk("client_send_dm", new { peer_identity = "bob", text = "hi", sender = "alice" });
        AssertOk("client_list_dms", new { peer_identity = "bob", limit = 10 });
        AssertOk("client_edit_message", new { scope = "channel", message_id = 1, channel_id = "general", text = "hello-edited" });
        AssertOk("client_toggle_reaction", new { scope = "channel", message_id = 1, channel_id = "general", emoji = "👍", action = "add" });
        AssertOk("client_set_typing", new { scope = "channel", target_id = "general", is_typing = true });
        AssertOk("client_mark_read", new { scope = "channel", target_id = "general", last_read_message_id = 1 });
        AssertOk("client_set_social_relation", new { identity = "bob", is_friend = true, alias = "Bobby" });
        AssertOk("client_set_channel_preference", new { channel_id = "general", pinned = true });
        AssertOk("client_get_voice_ai");
        AssertOk("client_set_voice_ai", new { tier = "standard", rnnoise_enabled = true, duck_factor = 0.5 });
        AssertOk("client_set_loopback", new { mode = "local", gain = 1.0 });
        AssertOk("client_set_live_stage", new { layout_mode = "grid" });
        AssertOk("client_get_unread_summary");
        AssertOk("client_delete_message", new { scope = "channel", message_id = 1, channel_id = "general" });
        AssertOk("client_disconnect");
    }

    [Fact]
    public async Task BuildSanitizedSnapshotJson_ReflectsSessionStoreV2State_AndRedactsAllSecrets()
    {
        const string joinTokenSecret = "SUPER_SECRET_JOIN_TOKEN_XYZ";
        const string urlPasswordSecret = "hunter2-secret-pw";
        const string queryTokenSecret = "QUERY_TOKEN_SECRET_999";
        const string chatBodySecret = "CHAT_BODY_SECRET_ABC";
        const string dmBodySecret = "DM_BODY_SECRET_DEF";
        const string dmPreviewSecret = "DM_PREVIEW_SECRET_GHI";
        const string whipKeySecret = "WHIP_STREAM_KEY_SECRET_JKL";
        const string whipIngestSecret = "https://whip.ingest.invalid/live/SECRET";

        var bookmark = new ServerBookmark(
            Id: "b1",
            Name: "Test",
            BaseUrl: $"https://admin:{urlPasswordSecret}@mumbo.local:8443/prefix?token={queryTokenSecret}#frag",
            Identity: "alice",
            DisplayName: "Alice");

        var channels = new List<Channel>
        {
            new("root", null, "Root", string.Empty, 0, 0, "mumbo-root", "2026-12-27T00:00:00Z"),
            new("general", "root", "General", string.Empty, 1, 0, "mumbo-general", "2026-12-27T00:00:00Z"),
        };

        var handler = new StubHttpMessageHandler(request =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            if (path.EndsWith("/healthz", StringComparison.Ordinal))
            {
                return JsonResponse(HttpStatusCode.OK, new HealthResponse("ok"));
            }

            if (path.EndsWith("/api/v1/server", StringComparison.Ordinal))
            {
                return JsonResponse(
                    HttpStatusCode.OK,
                    new ServerInfo("Mumbo", "0.1.0", "1", "ws://127.0.0.1:7880", "root", channels.Count));
            }

            if (path.EndsWith("/api/v1/channels", StringComparison.Ordinal))
            {
                return JsonResponse(HttpStatusCode.OK, new ChannelsResponse(channels));
            }

            if (path.EndsWith("/api/v1/channels/general/token", StringComparison.Ordinal))
            {
                return JsonResponse(
                    HttpStatusCode.OK,
                    new JoinTokenResponse(
                        Url: "ws://127.0.0.1:7880",
                        Token: joinTokenSecret,
                        ChannelId: "general",
                        RoomName: "mumbo-general",
                        Identity: "alice",
                        DisplayName: "Alice",
                        ExpiresAt: "2026-12-28T00:00:00Z"));
            }

            if (path.EndsWith("/api/v1/direct-messages", StringComparison.Ordinal) && request.Method == HttpMethod.Get)
            {
                return JsonResponse(
                    HttpStatusCode.OK,
                    new DirectConversationListResponse([
                        new DirectConversation(
                            PeerIdentity: "bob",
                            LastMessageId: "dm-1",
                            LastMessageSeq: 1,
                            LastMessagePreview: dmPreviewSecret,
                            LastMessageSenderIdentity: "bob",
                            LastMessageAt: "2026-12-27T00:00:00Z",
                            UnreadCount: 2),
                    ]));
            }

            if (path.EndsWith("/api/v1/direct-messages/bob", StringComparison.Ordinal) && request.Method == HttpMethod.Get)
            {
                return JsonResponse(
                    HttpStatusCode.OK,
                    new DirectMessageListResponse(
                        Messages:
                        [
                            new MessageDto(
                                Id: "dm-1",
                                Seq: 1,
                                ClientMsgId: "client-dm-1",
                                Scope: "direct",
                                SenderIdentity: "bob",
                                Body: dmBodySecret,
                                Format: "plain",
                                CreatedAt: "2026-12-27T00:00:00Z",
                                ChannelId: "bob",
                                SenderDisplayName: "Bob",
                                RecipientIdentity: "alice"),
                        ],
                        HasMore: false));
            }

            if (path.EndsWith("/api/v1/channels/general/live", StringComparison.Ordinal) && request.Method == HttpMethod.Get)
            {
                return JsonResponse(
                    HttpStatusCode.OK,
                    new ChannelLiveResponse(
                        ChannelId: "general",
                        RoomName: "mumbo-general",
                        E2eeEnabled: false,
                        WhipAvailable: true,
                        MaxConcurrentStreams: 4,
                        ActiveCount: 1,
                        Streams:
                        [
                            new LiveStream(
                                StreamId: "stream-1",
                                ChannelId: "general",
                                RoomName: "mumbo-general",
                                Source: "whip",
                                ParticipantIdentity: "bob",
                                Status: "live",
                                HasAudio: true,
                                HasVideo: true,
                                Title: "Bob Live"),
                        ]));
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        var transport = new MockVoiceTransport();
        using var store = new MumboSessionStore(
            transport,
            bookmarkStore: new InMemoryBookmarkStore([bookmark]),
            clientFactory: baseUrl => new MumboApiClient(baseUrl, http));

        await store.ConnectAsync(bookmark, autoJoinChannelId: null);
        await store.JoinChannelAsync("general");
        Assert.True(store.SendChatMessage("general", chatBodySecret));
        Assert.True(await store.LoadDirectConversationsAsync());
        Assert.True(await store.LoadDirectMessagesAsync("bob"));
        await store.RefreshChannelLiveStreamsAsync("general");
        await store.SetLoopbackModeAsync(LoopbackMode.Local);

        // Enforce deafened => muted even if underlying state reports muted=false.
        await transport.SetDeafenedAsync(true);
        await transport.SetMutedAsync(false);

        using var bridge = new MumboClientMcpBridge("windows");
        string gridJson = bridge.BuildSanitizedSnapshotJson(store, VoiceEnhancementTier.StudioAi, eventCount: 4);
        using (JsonDocument gridDoc = JsonDocument.Parse(gridJson))
        {
            JsonElement root = gridDoc.RootElement;
            Assert.Equal("windows", root.GetProperty("platform").GetString());
            Assert.Equal("https://mumbo.local:8443/prefix", root.GetProperty("server_url").GetString());
            Assert.Equal("connected", root.GetProperty("connection_state").GetProperty("status").GetString());
            Assert.Equal("mumbo-general", root.GetProperty("connection_state").GetProperty("room_name").GetString());
            Assert.Equal("general", root.GetProperty("selected_channel_id").GetString());
            Assert.Equal("alice", root.GetProperty("identity").GetString());
            Assert.True(root.GetProperty("is_deafened").GetBoolean());
            Assert.True(root.GetProperty("is_muted").GetBoolean());
            Assert.Equal(2, root.GetProperty("channel_count").GetInt32());
            int expectedChatCount = store.GetChatMessages("general").Count;
            Assert.True(expectedChatCount >= 1);
            Assert.Equal(expectedChatCount, root.GetProperty("chat_count").GetInt32());
            Assert.Equal(1, root.GetProperty("bookmark_count").GetInt32());
            Assert.Equal(4, root.GetProperty("event_count").GetInt32());
            Assert.Equal(1, root.GetProperty("dm_count").GetInt32());
            Assert.Equal(2, root.GetProperty("total_unread_count").GetInt32());
            Assert.Equal("local", root.GetProperty("loopback_mode").GetString());
            Assert.Equal("grid", root.GetProperty("stage_layout_mode").GetString());
            Assert.Equal("enhanced", root.GetProperty("voice_ai_tier").GetString());
        }

        Assert.True(await store.WatchStreamAsync("stream-1"));
        store.FocusWatchedStream("stream-1");
        string spotlightJson = bridge.BuildSanitizedSnapshotJson(store, VoiceEnhancementTier.VoiceLockBvc);
        using (JsonDocument spotDoc = JsonDocument.Parse(spotlightJson))
        {
            Assert.Equal("spotlight", spotDoc.RootElement.GetProperty("stage_layout_mode").GetString());
            Assert.Equal("ultra", spotDoc.RootElement.GetProperty("voice_ai_tier").GetString());
        }

        foreach (string forbidden in new[]
        {
            joinTokenSecret,
            urlPasswordSecret,
            queryTokenSecret,
            chatBodySecret,
            dmBodySecret,
            dmPreviewSecret,
            whipKeySecret,
            whipIngestSecret,
            "stream_key",
            "ingest_url",
            "password",
            "token",
        })
        {
            Assert.DoesNotContain(forbidden, gridJson, StringComparison.OrdinalIgnoreCase);
            Assert.DoesNotContain(forbidden, spotlightJson, StringComparison.OrdinalIgnoreCase);
        }
    }

    [Fact]
    public void Dispose_IsIdempotent_AndThrowsOnSubsequentCalls()
    {
        var bridge = new MumboClientMcpBridge("windows");
        using var store = new MumboSessionStore(new MockVoiceTransport());

        bridge.Dispose();
        bridge.Dispose();

        Assert.Throws<ObjectDisposedException>(() => bridge.HandleJson(RpcRequest(1, "tools/list")));
        Assert.Throws<ObjectDisposedException>(() => bridge.BuildSanitizedSnapshot(store));
        Assert.Throws<ObjectDisposedException>(() => bridge.BuildSanitizedSnapshotJson(store));
    }

    [Fact]
    public void MumboCoreNative_McpPInvoke_PreservesNullAndZeroSafety()
    {
        Assert.Null(MumboCoreNative.HandleMcpJson(nint.Zero, RpcRequest(1, "tools/list")));
        MumboCoreNative.DestroyMcpHandle(nint.Zero);

        nint handle = MumboCoreNative.CreateMcpHandle("windows");
        Assert.NotEqual(nint.Zero, handle);
        try
        {
            Assert.Null(MumboCoreNative.HandleMcpJson(handle, null));
            string? response = MumboCoreNative.HandleMcpJson(handle, RpcRequest(1, "ping"));
            Assert.NotNull(response);
            using JsonDocument doc = JsonDocument.Parse(response);
            Assert.Equal("2.0", doc.RootElement.GetProperty("jsonrpc").GetString());
        }
        finally
        {
            MumboCoreNative.DestroyMcpHandle(handle);
        }
    }

    private sealed class InMemoryBookmarkStore(IReadOnlyList<ServerBookmark> initial) : IBookmarkStore
    {
        private List<ServerBookmark> _items = [.. initial];

        public IReadOnlyList<ServerBookmark> Load() => _items.AsReadOnly();

        public void Save(IReadOnlyList<ServerBookmark> bookmarks) => _items = [.. bookmarks];
    }

    private sealed class StubHttpMessageHandler(Func<HttpRequestMessage, HttpResponseMessage> responder)
        : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken) =>
            Task.FromResult(responder(request));
    }

    private static HttpResponseMessage JsonResponse<T>(HttpStatusCode status, T body) =>
        new(status)
        {
            Content = new StringContent(JsonSerializer.Serialize(body), Encoding.UTF8, "application/json"),
        };
}
