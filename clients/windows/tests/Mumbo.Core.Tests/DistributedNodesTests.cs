using System.Net;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class DistributedNodesTests
{
    private const string FakeJwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1c2VyLTEiLCJyb29tIjoibXVtYm8tbGl2ZS1jaDEifQ.secretSignaturePart";
    private const string FakeVoiceJwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1c2VyLTEiLCJyb29tIjoibXVtYm8tY2gxIn0.voiceSignaturePart";

    [Fact]
    public void LegacySingleNodeJson_DeserializesWithBackwardCompatibleDefaults()
    {
        const string legacyChannelJson = """
        {
          "id": "ch-1",
          "parent_id": "root",
          "name": "General",
          "description": "Legacy channel",
          "position": 0,
          "max_users": 0,
          "room_name": "mumbo-ch-1",
          "created_at": "2026-01-01T00:00:00Z"
        }
        """;

        Channel? channel = JsonSerializer.Deserialize<Channel>(legacyChannelJson);
        Assert.NotNull(channel);
        Assert.Null(channel!.VoiceNodeId);
        Assert.Null(channel.StreamNodeId);
        Assert.False(channel.HasSplitStreamNode);

        const string legacyJoinJson = """
        {
          "url": "wss://voice.example.invalid:7880",
          "token": "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhIn0.sig",
          "channel_id": "ch-1",
          "room_name": "mumbo-ch-1",
          "identity": "alice",
          "display_name": "Alice",
          "expires_at": "2026-01-01T01:00:00Z"
        }
        """;

        JoinTokenResponse? joinToken = JsonSerializer.Deserialize<JoinTokenResponse>(legacyJoinJson);
        Assert.NotNull(joinToken);
        Assert.Null(joinToken!.VoiceNodeId);
        Assert.Null(joinToken.VoiceNodeRegion);
        Assert.Null(joinToken.StreamNodeId);
        Assert.Null(joinToken.StreamNodeRegion);
        Assert.False(joinToken.StreamSplit);
        Assert.Null(joinToken.LiveRoomName);

        const string legacyLiveJson = """
        {
          "channel_id": "ch-1",
          "room_name": "mumbo-ch-1",
          "e2ee_enabled": false,
          "whip_available": true,
          "max_concurrent_streams": 2,
          "active_count": 0,
          "streams": []
        }
        """;

        ChannelLiveResponse? live = JsonSerializer.Deserialize<ChannelLiveResponse>(legacyLiveJson);
        Assert.NotNull(live);
        Assert.Null(live!.VoiceNodeId);
        Assert.Null(live.StreamNodeId);
        Assert.Null(live.StreamNodeRegion);
        Assert.False(live.StreamSplit);
        Assert.Null(live.SplitBadgeLabel);
    }

    [Fact]
    public void MultiNodeModels_RoundTripAndEmitEmptyStringsOnClear()
    {
        var create = new CreateChannelRequest(
            ParentId: "root",
            Name: "Stage",
            VoiceNodeId: "node-us",
            StreamNodeId: "node-eu");
        string createJson = JsonSerializer.Serialize(create);
        Assert.Contains("\"voice_node_id\":\"node-us\"", createJson, StringComparison.Ordinal);
        Assert.Contains("\"stream_node_id\":\"node-eu\"", createJson, StringComparison.Ordinal);

        var clearUpdate = new UpdateChannelRequest(
            VoiceNodeId: "",
            StreamNodeId: null);
        string clearJson = JsonSerializer.Serialize(clearUpdate);
        Assert.Contains("\"voice_node_id\":\"\"", clearJson, StringComparison.Ordinal);
        Assert.DoesNotContain("\"stream_node_id\"", clearJson, StringComparison.Ordinal);

        var channel = new Channel(
            Id: "ch-stage",
            ParentId: "root",
            Name: "Stage",
            Description: "",
            Position: 1,
            MaxUsers: 0,
            RoomName: "mumbo-ch-stage",
            CreatedAt: "2026-01-01T00:00:00Z",
            VoiceNodeId: "node-us",
            StreamNodeId: "node-eu");
        Assert.True(channel.HasSplitStreamNode);

        var sameNode = channel with { StreamNodeId = "node-us" };
        Assert.False(sameNode.HasSplitStreamNode);
    }

    [Fact]
    public void ToString_StrictlyRedactsJwtsPasswordsAndUrlQueries()
    {
        var join = new JoinTokenResponse(
            Url: "wss://user:pass@voice.example.invalid:7880/rtc?access_token=" + FakeVoiceJwt,
            Token: FakeVoiceJwt,
            ChannelId: "ch-1",
            RoomName: "mumbo-ch-1",
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2026-01-01T01:00:00Z",
            VoiceNodeId: "node-us",
            VoiceNodeRegion: "us-west",
            StreamNodeId: "node-eu",
            StreamNodeRegion: "eu-central",
            StreamSplit: true,
            LiveRoomName: "mumbo-live-ch-1");
        string joinStr = join.ToString();
        Assert.DoesNotContain(FakeVoiceJwt, joinStr, StringComparison.Ordinal);
        Assert.DoesNotContain("access_token=", joinStr, StringComparison.Ordinal);
        Assert.DoesNotContain("user:pass@", joinStr, StringComparison.Ordinal);
        Assert.Contains("Token=[REDACTED]", joinStr, StringComparison.Ordinal);

        var live = new LiveTokenResponse(
            Url: "wss://stream.example.invalid:7880/rtc?token=" + FakeJwt,
            Token: FakeJwt,
            ChannelId: "ch-1",
            RoomName: "mumbo-live-ch-1",
            StreamNodeId: "node-eu",
            Role: "viewer",
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2026-01-01T01:00:00Z",
            TokenTtlSeconds: 300,
            ServerTime: "2026-01-01T00:55:00Z",
            StreamNodeRegion: "eu-central");
        string liveStr = live.ToString();
        Assert.DoesNotContain(FakeJwt, liveStr, StringComparison.Ordinal);
        Assert.DoesNotContain("token=", liveStr, StringComparison.Ordinal);
        Assert.Contains("Token=[REDACTED]", liveStr, StringComparison.Ordinal);

        var joinParams = StreamRoomJoinParams.FromLiveTokenResponse(live);
        string paramsStr = joinParams.ToString();
        Assert.DoesNotContain(FakeJwt, paramsStr, StringComparison.Ordinal);
        Assert.Contains("Token=[REDACTED]", paramsStr, StringComparison.Ordinal);

        var update = new UpdateChannelRequest(Name: "New", Password: "SuperSecretPassword!", StreamNodeId: "node-eu");
        string updateStr = update.ToString();
        Assert.DoesNotContain("SuperSecretPassword!", updateStr, StringComparison.Ordinal);
        Assert.Contains("Password=[REDACTED]", updateStr, StringComparison.Ordinal);

        var node = new MediaNode(
            Id: "node-eu",
            Name: "EU Central Egress",
            WsUrl: "wss://stream.example.invalid:7880?secret=topsecret",
            HasApiKey: true,
            HasApiSecret: true,
            Capabilities: ["stream"],
            Enabled: true,
            IsDefault: false,
            Priority: 10,
            MaxRooms: 50,
            HealthStatus: "healthy",
            HealthLatencyMs: 22,
            CreatedAt: "2026-01-01T00:00:00Z",
            UpdatedAt: "2026-01-01T00:00:00Z",
            Region: "eu-central",
            ApiKeyHint: "AP****99");
        string nodeStr = node.ToString();
        Assert.DoesNotContain("topsecret", nodeStr, StringComparison.Ordinal);
        Assert.Equal("EU Central Egress · eu-central", node.DisplayLabel);
        Assert.True(node.SupportsStream);
        Assert.False(node.SupportsVoice);
    }

    [Fact]
    public void StreamRoomStatusSnapshot_ParsesRustStateShapesAndRedactsErrors()
    {
        const string connectedJson = """
        {
          "state": "Connected",
          "stream_split": true,
          "stream_node_id": "node-eu",
          "stream_node_region": "eu-central",
          "room_name": "mumbo-live-ch-1",
          "last_error": null
        }
        """;
        Assert.True(StreamRoomStatusSnapshot.TryParseJson(connectedJson, out StreamRoomStatusSnapshot? connected));
        Assert.NotNull(connected);
        Assert.True(connected!.IsConnected);
        Assert.Equal("Stream · eu-central", connected.SplitBadgeLabel);
        Assert.Null(connected.LastError);

        const string reconnectingJson = """
        {
          "state": { "Reconnecting": { "attempt": 2, "delay_ms": 500 } },
          "stream_split": true,
          "stream_node_id": "node-eu"
        }
        """;
        Assert.True(StreamRoomStatusSnapshot.TryParseJson(reconnectingJson, out StreamRoomStatusSnapshot? reconnecting));
        Assert.Equal(StreamRoomConnectionPhase.Reconnecting, reconnecting!.Phase);
        Assert.Equal("Stream · node-eu", reconnecting.SplitBadgeLabel);

        string failedJson = $$"""
        {
          "state": { "Failed": { "reason": "dial wss://user:pass@stream.example.invalid/rtc?token={{FakeJwt}} Bearer {{FakeJwt}}" } },
          "stream_split": true,
          "stream_node_id": "node-eu",
          "stream_node_region": "eu-central",
          "room_name": "mumbo-live-ch-1",
          "last_error": null
        }
        """;
        Assert.True(StreamRoomStatusSnapshot.TryParseJson(failedJson, out StreamRoomStatusSnapshot? failed));
        Assert.NotNull(failed);
        Assert.True(failed!.IsFailed);
        Assert.NotNull(failed.LastError);
        Assert.DoesNotContain(FakeJwt, failed.LastError!, StringComparison.Ordinal);
        Assert.DoesNotContain("user:pass@", failed.LastError!, StringComparison.Ordinal);
        Assert.DoesNotContain("token=", failed.LastError!, StringComparison.Ordinal);
    }

    [Fact]
    public async Task MumboApiClient_LiveTokenAdminNodesAndUpdateChannel_FollowContractAndRedactErrors()
    {
        var requests = new List<(HttpMethod Method, string Path, string? Auth, bool NoStore, string? Body)>();
        var handler = new StubHttpMessageHandler(async (req, ct) =>
        {
            string? body = req.Content is null ? null : await req.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            requests.Add((
                req.Method,
                req.RequestUri!.AbsolutePath,
                req.Headers.Authorization?.ToString(),
                req.Headers.CacheControl?.NoStore == true,
                body));

            if (req.Method == HttpMethod.Post && req.RequestUri.AbsolutePath == "/api/v1/channels/ch-1/live/token")
            {
                return JsonResponse(HttpStatusCode.OK, $$"""
                {
                  "url": "wss://stream.example.invalid:7880",
                  "token": "{{FakeJwt}}",
                  "channel_id": "ch-1",
                  "room_name": "mumbo-live-ch-1",
                  "stream_node_id": "node-eu",
                  "stream_node_region": "eu-central",
                  "role": "broadcaster",
                  "identity": "alice",
                  "display_name": "Alice",
                  "expires_at": "2026-01-01T01:00:00Z",
                  "token_ttl_seconds": 300,
                  "server_time": "2026-01-01T00:55:00Z"
                }
                """);
            }

            if (req.Method == HttpMethod.Post && req.RequestUri.AbsolutePath == "/api/v1/channels/ch-unsplit/live/token")
            {
                return JsonResponse(HttpStatusCode.Conflict, $$"""
                { "error": { "code": "stream_not_split", "message": "not split {{FakeJwt}}" } }
                """);
            }

            if (req.Method == HttpMethod.Post && req.RequestUri.AbsolutePath == "/api/v1/channels/ch-e2ee/live/token")
            {
                return JsonResponse(HttpStatusCode.Conflict, """
                { "error": { "code": "e2ee_live_split_forbidden", "message": "E2EE split forbidden" } }
                """);
            }

            if (req.Method == HttpMethod.Get && req.RequestUri.AbsolutePath == "/api/v1/admin/nodes")
            {
                return JsonResponse(HttpStatusCode.OK, """
                {
                  "items": [
                    {
                      "id": "node-us",
                      "name": "US West Voice",
                      "region": "us-west",
                      "ws_url": "wss://voice.example.invalid:7880",
                      "has_api_key": true,
                      "api_key_hint": "AP****01",
                      "has_api_secret": true,
                      "capabilities": ["voice"],
                      "enabled": true,
                      "is_default": true,
                      "priority": 1,
                      "max_rooms": 100,
                      "health_status": "healthy",
                      "health_latency_ms": 14,
                      "created_at": "2026-01-01T00:00:00Z",
                      "updated_at": "2026-01-01T00:00:00Z"
                    }
                  ]
                }
                """);
            }

            if (req.Method == HttpMethod.Patch && req.RequestUri.AbsolutePath == "/api/v1/admin/channels/ch-1")
            {
                return JsonResponse(HttpStatusCode.OK, """
                {
                  "id": "ch-1",
                  "parent_id": "root",
                  "name": "Stage",
                  "description": "",
                  "position": 0,
                  "max_users": 0,
                  "room_name": "mumbo-ch-1",
                  "created_at": "2026-01-01T00:00:00Z",
                  "voice_node_id": "node-us",
                  "stream_node_id": ""
                }
                """);
            }

            return JsonResponse(HttpStatusCode.NotFound, """{ "error": { "code": "not_found", "message": "not found" } }""");
        });

        using var http = new HttpClient(handler);
        var client = new MumboApiClient("https://control.example.invalid", http);

        LiveTokenResponse live = await client.RequestLiveJoinTokenAsync(
            "ch-1", FakeVoiceJwt, LiveStreamTokenRole.Broadcaster);
        Assert.Equal("mumbo-live-ch-1", live.RoomName);
        Assert.Equal(LiveStreamTokenRole.Broadcaster, live.RoleKind);
        Assert.Equal("eu-central", live.StreamNodeRegion);

        MumboApiException unsplitEx = await Assert.ThrowsAsync<MumboApiException>(
            () => client.RequestLiveJoinTokenAsync("ch-unsplit", FakeVoiceJwt));
        Assert.True(unsplitEx.IsStreamNotSplit);
        Assert.DoesNotContain(FakeJwt, unsplitEx.Message, StringComparison.Ordinal);

        MumboApiException e2eeEx = await Assert.ThrowsAsync<MumboApiException>(
            () => client.RequestLiveJoinTokenAsync("ch-e2ee", FakeVoiceJwt, LiveStreamTokenRole.Broadcaster));
        Assert.True(e2eeEx.IsE2eeLiveSplitForbidden);

        MediaNodeListResponse nodes = await client.AdminListMediaNodesAsync("admin-token-123");
        Assert.Single(nodes.Items);
        Assert.Equal("node-us", nodes.Items[0].Id);
        Assert.True(nodes.Items[0].SupportsVoice);

        Channel patched = await client.AdminUpdateChannelAsync(
            "ch-1",
            new UpdateChannelRequest(StreamNodeId: ""),
            "admin-token-123");
        Assert.Equal("", patched.StreamNodeId);

        Assert.All(requests, r => Assert.True(r.NoStore));
        Assert.Contains(requests, r => r.Path == "/api/v1/channels/ch-1/live/token" && r.Body!.Contains("\"broadcaster\"", StringComparison.Ordinal));
        Assert.Contains(requests, r => r.Path == "/api/v1/admin/nodes" && r.Auth == "Bearer admin-token-123");
        Assert.Contains(requests, r => r.Path == "/api/v1/admin/channels/ch-1" && r.Body == "{\"stream_node_id\":\"\"}");
    }

    [Fact]
    public void MumboVoiceNative_StreamRoomWrappers_HandleZeroHandleAndMissingLibraryGracefully()
    {
        Assert.Equal(MumboVoiceNative.ErrNull, MumboVoiceNative.ConnectStreamRoom(nint.Zero, "{}"));
        Assert.Equal(MumboVoiceNative.ErrInvalidArg, MumboVoiceNative.ConnectStreamRoom(new nint(1), " "));
        Assert.Equal(MumboVoiceNative.ErrNull, MumboVoiceNative.DisconnectStreamRoom(nint.Zero));
        Assert.Null(MumboVoiceNative.GetStreamRoomStatusJson(nint.Zero));
    }

    [Fact]
    public async Task NativeVoiceTransport_ConnectsSecondaryRoomZeroMic_ColdSwitchesCrossOrigin_AndTearsDown()
    {
        string? capturedVoiceJoinJson = null;
        string? capturedStreamJoinJson = null;
        int primaryDisconnects = 0;
        int streamDisconnects = 0;
        int switchConnects = 0;
        bool failStreamConnect = false;
        bool streamConnected = false;

        using var transport = new NativeVoiceTransport(
            handle: new nint(42),
            connectNative: (_, json) =>
            {
                capturedVoiceJoinJson = json;
                return MumboVoiceNative.StatusOk;
            },
            disconnectNative: _ =>
            {
                primaryDisconnects++;
                return MumboVoiceNative.StatusOk;
            },
            destroyNative: _ => { },
            switchBeginNative: (_, _, _, _) => 7UL,
            switchConnectNative: (_, _, _) =>
            {
                switchConnects++;
                return MumboVoiceNative.StatusOk;
            },
            switchCancelNative: (_, _) => MumboVoiceNative.StatusOk,
            connectStreamRoomNative: (_, json) =>
            {
                capturedStreamJoinJson = json;
                if (failStreamConnect)
                {
                    streamConnected = false;
                    return MumboVoiceNative.ErrTransport;
                }

                streamConnected = true;
                return MumboVoiceNative.StatusOk;
            },
            disconnectStreamRoomNative: _ =>
            {
                streamDisconnects++;
                streamConnected = false;
                return MumboVoiceNative.StatusOk;
            },
            streamRoomStatusJsonNative: _ => streamConnected
                ? """{"state":"Connected","stream_split":true,"stream_node_id":"node-eu","stream_node_region":"eu-central","room_name":"mumbo-live-ch-1","last_error":null}"""
                : $"{{\"state\":{{\"Failed\":{{\"reason\":\"connect wss://stream.example.invalid?token={FakeJwt}\"}}}},\"stream_split\":true,\"stream_node_id\":\"node-eu\",\"stream_node_region\":\"eu-central\",\"room_name\":\"mumbo-live-ch-1\"}}");

        var nodeAToken = new JoinTokenResponse(
            Url: "wss://voice-a.example.invalid:7880",
            Token: FakeVoiceJwt,
            ChannelId: "ch-1",
            RoomName: "mumbo-ch-1",
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2026-01-01T01:00:00Z",
            VoiceNodeId: "node-a",
            VoiceNodeRegion: "us-west",
            StreamNodeId: "node-eu",
            StreamNodeRegion: "eu-central",
            StreamSplit: true,
            LiveRoomName: "mumbo-live-ch-1");

        await transport.ConnectAsync(nodeAToken);
        Assert.NotNull(capturedVoiceJoinJson);
        Assert.Contains("\"stream_split\":true", capturedVoiceJoinJson!, StringComparison.Ordinal);
        Assert.Contains("\"live_room_name\":\"mumbo-live-ch-1\"", capturedVoiceJoinJson!, StringComparison.Ordinal);
        Assert.False(transport.IsTransmitting);

        var streamParams = new StreamRoomJoinParams(
            Url: "wss://stream.example.invalid:7880",
            Token: FakeJwt,
            RoomName: "mumbo-live-ch-1",
            ChannelId: "ch-1",
            StreamNodeId: "node-eu",
            StreamNodeRegion: "eu-central",
            Identity: "alice",
            DisplayName: "Alice",
            Role: "viewer");

        Assert.Equal(MumboVoiceNative.StatusOk, await transport.ConnectStreamRoomAsync(streamParams));
        Assert.NotNull(capturedStreamJoinJson);
        Assert.Contains("\"room_name\":\"mumbo-live-ch-1\"", capturedStreamJoinJson!, StringComparison.Ordinal);
        Assert.True(transport.StreamRoomStatus.IsConnected);
        Assert.Equal("wss://stream.example.invalid:7880", transport.ActiveStreamServerUrl);
        Assert.False(transport.IsTransmitting); // Zero microphone capture on secondary stream room.

        // Node B failure preserves primary Voice connection and redacts JWT.
        failStreamConnect = true;
        Assert.Equal(MumboVoiceNative.ErrTransport, await transport.ConnectStreamRoomAsync(streamParams));
        Assert.Equal(VoiceConnectionState.Connected, transport.ConnectionState);
        Assert.Equal("ch-1", transport.ActiveChannelId);
        Assert.True(transport.StreamRoomStatus.IsFailed);
        Assert.DoesNotContain(FakeJwt, transport.StreamRoomStatus.LastError ?? string.Empty, StringComparison.Ordinal);

        // Cross-origin channel switch MUST perform cold teardown instead of warm switch.
        ulong gen = await transport.BeginChannelSwitchAsync("ch-2", "mumbo-ch-2", "wss://voice-b.example.invalid:7880");
        Assert.Equal(7UL, gen);
        var nodeBToken = nodeAToken with
        {
            Url = "wss://voice-b.example.invalid:7880",
            ChannelId = "ch-2",
            RoomName = "mumbo-ch-2",
            StreamSplit = false,
            LiveRoomName = null,
        };
        bool committed = await transport.ConnectChannelSwitchAsync(gen, nodeBToken);
        Assert.True(committed);
        Assert.Equal(0, switchConnects);
        Assert.Equal(1, primaryDisconnects);
        Assert.True(streamDisconnects >= 1);
        Assert.Equal("wss://voice-b.example.invalid:7880", transport.ActiveVoiceServerUrl);

        await transport.DisconnectAsync();
        Assert.True(streamDisconnects >= 2);
        Assert.Null(transport.ActiveStreamServerUrl);
    }

    [Fact]
    public async Task NativeVoiceTransport_HandlesMissingNativeExportsGracefully()
    {
        using var transport = new NativeVoiceTransport(
            handle: new nint(99),
            connectNative: (_, _) => MumboVoiceNative.StatusOk,
            disconnectNative: _ => MumboVoiceNative.StatusOk,
            destroyNative: _ => { },
            connectStreamRoomNative: (_, _) => throw new EntryPointNotFoundException("missing"),
            disconnectStreamRoomNative: _ => throw new DllNotFoundException("missing"),
            streamRoomStatusJsonNative: _ => throw new EntryPointNotFoundException("missing"));

        int code = await transport.ConnectStreamRoomAsync(new StreamRoomJoinParams(
            Url: "wss://stream.example.invalid:7880",
            Token: FakeJwt,
            RoomName: "mumbo-live-ch-1"));
        Assert.Equal(MumboVoiceNative.ErrTransport, code);
        Assert.True(transport.StreamRoomStatus.IsFailed);
        Assert.Equal(MumboVoiceNative.StatusOk, await transport.DisconnectStreamRoomAsync());
    }

    [Fact]
    public async Task SessionStore_SplitLifecycle_NodeBFailureIsolation_Retry_BroadcasterUpgrade_AndTeardown()
    {
        bool returnNotSplitOnBroadcaster = false;
        bool returnE2eeForbidden = false;
        var requestedRoles = new List<string>();

        var handler = new StubHttpMessageHandler(async (req, ct) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/api/v1/health")
            {
                return JsonResponse(HttpStatusCode.OK, """{"status":"ok"}""");
            }

            if (path == "/api/v1/server")
            {
                return JsonResponse(HttpStatusCode.OK, """
                {"name":"Test","livekit_url":"wss://voice-a.example.invalid:7880","version":"1.0"}
                """);
            }

            if (path == "/api/v1/channels")
            {
                return JsonResponse(HttpStatusCode.OK, """
                {
                  "channels": [
                    {
                      "id": "ch-split",
                      "parent_id": "root",
                      "name": "Stage",
                      "description": "",
                      "position": 0,
                      "max_users": 0,
                      "room_name": "mumbo-ch-split",
                      "created_at": "2026-01-01T00:00:00Z",
                      "allow_screen_share": true,
                      "voice_node_id": "node-us",
                      "stream_node_id": "node-eu"
                    },
                    {
                      "id": "ch-node-b",
                      "parent_id": "root",
                      "name": "EU Room",
                      "description": "",
                      "position": 1,
                      "max_users": 0,
                      "room_name": "mumbo-ch-node-b",
                      "created_at": "2026-01-01T00:00:00Z",
                      "voice_node_id": "node-eu"
                    }
                  ]
                }
                """);
            }

            if (path == "/api/v1/presence")
            {
                return JsonResponse(HttpStatusCode.OK, """{"participants":[]}""");
            }

            if (path == "/api/v1/channels/ch-split/token")
            {
                return JsonResponse(HttpStatusCode.OK, $$"""
                {
                  "url": "wss://voice-a.example.invalid:7880",
                  "token": "{{FakeVoiceJwt}}",
                  "channel_id": "ch-split",
                  "room_name": "mumbo-ch-split",
                  "identity": "alice",
                  "display_name": "Alice",
                  "expires_at": "2026-01-01T01:00:00Z",
                  "allow_screen_share": true,
                  "voice_node_id": "node-us",
                  "voice_node_region": "us-west",
                  "stream_node_id": "node-eu",
                  "stream_node_region": "eu-central",
                  "stream_split": true,
                  "live_room_name": "mumbo-live-ch-split"
                }
                """);
            }

            if (path == "/api/v1/channels/ch-node-b/token")
            {
                return JsonResponse(HttpStatusCode.OK, $$"""
                {
                  "url": "wss://voice-b.example.invalid:7880",
                  "token": "{{FakeVoiceJwt}}",
                  "channel_id": "ch-node-b",
                  "room_name": "mumbo-ch-node-b",
                  "identity": "alice",
                  "display_name": "Alice",
                  "expires_at": "2026-01-01T01:00:00Z",
                  "voice_node_id": "node-eu",
                  "voice_node_region": "eu-central",
                  "stream_split": false
                }
                """);
            }

            if (path == "/api/v1/channels/ch-split/live/token")
            {
                string body = req.Content is null ? "" : await req.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
                string role = body.Contains("broadcaster", StringComparison.OrdinalIgnoreCase) ? "broadcaster" : "viewer";
                requestedRoles.Add(role);

                if (role == "broadcaster" && returnNotSplitOnBroadcaster)
                {
                    return JsonResponse(HttpStatusCode.Conflict, """{"error":{"code":"stream_not_split","message":"unsplit"}}""");
                }

                if (role == "broadcaster" && returnE2eeForbidden)
                {
                    return JsonResponse(HttpStatusCode.Conflict, """{"error":{"code":"e2ee_live_split_forbidden","message":"forbidden"}}""");
                }

                return JsonResponse(HttpStatusCode.OK, $$"""
                {
                  "url": "wss://stream-eu.example.invalid:7880",
                  "token": "{{FakeJwt}}",
                  "channel_id": "ch-split",
                  "room_name": "mumbo-live-ch-split",
                  "stream_node_id": "node-eu",
                  "stream_node_region": "eu-central",
                  "role": "{{role}}",
                  "identity": "alice",
                  "display_name": "Alice",
                  "expires_at": "2026-01-01T01:00:00Z",
                  "token_ttl_seconds": 300,
                  "server_time": "2026-01-01T00:55:00Z"
                }
                """);
            }

            if (path == "/api/v1/channels/ch-split/live" || path == "/api/v1/channels/ch-node-b/live")
            {
                return JsonResponse(HttpStatusCode.OK, """
                {
                  "channel_id": "ch-split",
                  "room_name": "mumbo-ch-split",
                  "e2ee_enabled": false,
                  "whip_available": true,
                  "max_concurrent_streams": 2,
                  "active_count": 0,
                  "streams": []
                }
                """);
            }

            if (path == "/api/v1/admin/nodes")
            {
                return JsonResponse(HttpStatusCode.OK, """
                {
                  "items": [
                    {
                      "id": "node-eu",
                      "name": "EU Egress",
                      "region": "eu-central",
                      "ws_url": "wss://stream-eu.example.invalid:7880",
                      "has_api_key": true,
                      "has_api_secret": true,
                      "capabilities": ["stream"],
                      "enabled": true,
                      "is_default": false,
                      "priority": 10,
                      "max_rooms": 50,
                      "health_status": "healthy",
                      "health_latency_ms": 20,
                      "created_at": "2026-01-01T00:00:00Z",
                      "updated_at": "2026-01-01T00:00:00Z"
                    }
                  ]
                }
                """);
            }

            return JsonResponse(HttpStatusCode.OK, """{"messages":[],"has_more":false,"read_cursors":[]}""");
        });

        using var http = new HttpClient(handler);
        var transport = new MockVoiceTransport
        {
            SimulateStreamRoomFailure = true,
            StreamRoomFailureMessage = "dial failed wss://stream-eu.example.invalid?token=" + FakeJwt,
        };
        using var store = new MumboSessionStore(transport, clientFactory: baseUrl => new MumboApiClient(baseUrl, http));
        await store.ConnectAsync(new ServerBookmark("srv-1", "Test", "https://control.example.invalid", "alice", "Alice"));
        store.SetModeratorSession("admin-secret");
        IReadOnlyList<MediaNode> mediaNodes = await store.RefreshMediaNodesAsync();
        Assert.Single(mediaNodes);
        Assert.True(store.IsAdminAuthenticated);

        // Join split channel while Node B fails -> primary Voice remains connected with non-destructive banner.
        await store.JoinChannelAsync("ch-split");
        await WaitUntilAsync(() => store.SplitStreamError is not null);
        Assert.Equal(VoiceConnectionState.Connected, store.VoiceState);
        Assert.Equal("ch-split", store.ActiveChannelId);
        Assert.Equal("Stream · eu-central", store.SplitNodeBadgeLabel);
        Assert.Equal("Voice · us-west", store.ActiveVoiceNodeBadgeLabel);
        Assert.DoesNotContain(FakeJwt, store.SplitStreamError!, StringComparison.Ordinal);
        Assert.False(transport.StreamRoomMicrophoneCaptured);

        // Recover Node B via Retry.
        transport.SimulateStreamRoomFailure = false;
        await store.RetrySplitStreamConnectionAsync();
        Assert.Null(store.SplitStreamError);
        Assert.True(store.SplitStreamStatus.IsConnected);
        Assert.Equal(LiveStreamTokenRole.Viewer, store.ActiveLiveTokenRole);

        // E2EE split forbidden error keeps primary Voice connected.
        returnE2eeForbidden = true;
        Assert.False(await store.SetScreenShareEnabledAsync(true));
        Assert.Equal(VoiceConnectionState.Connected, store.VoiceState);
        Assert.NotNull(store.SplitStreamError);
        returnE2eeForbidden = false;

        // Broadcaster upgrade succeeds and stopping screen share when idle tears down Node B cleanly.
        Assert.True(await store.SetScreenShareEnabledAsync(true));
        Assert.Equal(LiveStreamTokenRole.Broadcaster, store.ActiveLiveTokenRole);
        Assert.Contains("broadcaster", requestedRoles);
        int disconnectsBeforeStop = transport.StreamRoomDisconnectCount;
        Assert.False(await store.SetScreenShareEnabledAsync(false));
        Assert.True(transport.StreamRoomDisconnectCount > disconnectsBeforeStop);

        // WatchStreamAsync reconnects Node B on demand; StopWatchingStreamAsync tears it down when idle.
        Assert.True(await store.WatchStreamAsync("TR_video_1"));
        Assert.True(store.SplitStreamStatus.IsConnected);
        disconnectsBeforeStop = transport.StreamRoomDisconnectCount;
        await store.StopWatchingStreamAsync("TR_video_1");
        Assert.True(transport.StreamRoomDisconnectCount > disconnectsBeforeStop);

        // 409 stream_not_split on broadcaster upgrade falls back cleanly without error banner.
        await store.RetrySplitStreamConnectionAsync();
        returnNotSplitOnBroadcaster = true;
        Assert.True(await store.SetScreenShareEnabledAsync(true));
        Assert.False(store.IsActiveChannelStreamSplit);
        Assert.Null(store.SplitStreamError);
        Assert.Null(store.SplitNodeBadgeLabel);

        // Cross-origin switch forces cold teardown.
        int coldDisconnectsBefore = transport.DisconnectCount;
        await store.JoinChannelAsync("ch-node-b");
        Assert.True(transport.DisconnectCount > coldDisconnectsBefore);
        Assert.Equal("ch-node-b", store.ActiveChannelId);
        Assert.Equal("Voice · eu-central", store.ActiveVoiceNodeBadgeLabel);

        await store.LeaveChannelAsync();
        Assert.Null(store.ActiveVoiceNodeId);
        Assert.Null(store.ActiveStreamNodeId);
        Assert.False(store.IsActiveChannelStreamSplit);
    }

    [Fact]
    public async Task ConnectStreamRoomAsync_InvalidParams_PreservesActiveConnectedStreamRoom()
    {
        var mock = new MockVoiceTransport();
        var validParams = new StreamRoomJoinParams(
            Url: "wss://stream.example.invalid:7880",
            Token: FakeJwt,
            RoomName: "mumbo-live-ch-1",
            StreamNodeId: "node-eu",
            StreamNodeRegion: "eu-central");
        Assert.Equal(MumboVoiceNative.StatusOk, await mock.ConnectStreamRoomAsync(validParams));
        Assert.True(mock.StreamRoomStatus.IsConnected);

        var invalidParams = validParams with { Url = "https://invalid.example.invalid" };
        Assert.Equal(MumboVoiceNative.ErrInvalidArg, await mock.ConnectStreamRoomAsync(invalidParams));
        Assert.True(mock.StreamRoomStatus.IsConnected);
        Assert.Equal("wss://stream.example.invalid:7880", mock.ActiveStreamServerUrl);

        bool streamConnected = false;
        using var native = new NativeVoiceTransport(
            handle: new nint(123),
            connectNative: (_, _) => MumboVoiceNative.StatusOk,
            disconnectNative: _ => MumboVoiceNative.StatusOk,
            destroyNative: _ => { },
            connectStreamRoomNative: (_, _) =>
            {
                streamConnected = true;
                return MumboVoiceNative.StatusOk;
            },
            disconnectStreamRoomNative: _ =>
            {
                streamConnected = false;
                return MumboVoiceNative.StatusOk;
            },
            streamRoomStatusJsonNative: _ => streamConnected
                ? """{"state":"Connected","stream_split":true,"stream_node_id":"node-eu","stream_node_region":"eu-central","room_name":"mumbo-live-ch-1"}"""
                : """{"state":"Disconnected","stream_split":false}""");

        Assert.Equal(MumboVoiceNative.StatusOk, await native.ConnectStreamRoomAsync(validParams));
        Assert.True(native.StreamRoomStatus.IsConnected);
        Assert.Equal(MumboVoiceNative.ErrInvalidArg, await native.ConnectStreamRoomAsync(validParams with { Token = "" }));
        Assert.True(native.StreamRoomStatus.IsConnected);
        Assert.Equal("wss://stream.example.invalid:7880", native.ActiveStreamServerUrl);
    }

    [Fact]
    public async Task SetScreenShareEnabledAsync_SupersededBroadcasterUpgrade_DoesNotTearDownNewChannelStreamRoom()
    {
        var broadcasterTokenStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseBroadcasterToken = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int broadcasterCalls = 0;
        int screenShareEnableCalls = 0;

        var handler = new StubHttpMessageHandler(async (req, ct) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/api/v1/health")
            {
                return JsonResponse(HttpStatusCode.OK, """{"status":"ok"}""");
            }

            if (path == "/api/v1/server")
            {
                return JsonResponse(HttpStatusCode.OK, """{"name":"Test","livekit_url":"wss://voice-a.example.invalid:7880","version":"1.0"}""");
            }

            if (path == "/api/v1/channels")
            {
                return JsonResponse(HttpStatusCode.OK, """
                {
                  "channels": [
                    {
                      "id": "ch-a",
                      "parent_id": "root",
                      "name": "Stage A",
                      "description": "",
                      "position": 0,
                      "max_users": 0,
                      "room_name": "mumbo-ch-a",
                      "created_at": "2026-01-01T00:00:00Z",
                      "allow_screen_share": true,
                      "voice_node_id": "node-us",
                      "stream_node_id": "node-eu"
                    },
                    {
                      "id": "ch-b",
                      "parent_id": "root",
                      "name": "Stage B",
                      "description": "",
                      "position": 1,
                      "max_users": 0,
                      "room_name": "mumbo-ch-b",
                      "created_at": "2026-01-01T00:00:00Z",
                      "allow_screen_share": true,
                      "voice_node_id": "node-us",
                      "stream_node_id": "node-ap"
                    }
                  ]
                }
                """);
            }

            if (path == "/api/v1/presence")
            {
                return JsonResponse(HttpStatusCode.OK, """{"participants":[]}""");
            }

            if (path == "/api/v1/channels/ch-a/token")
            {
                return JsonResponse(HttpStatusCode.OK, $$"""
                {
                  "url": "wss://voice-a.example.invalid:7880",
                  "token": "{{FakeVoiceJwt}}",
                  "channel_id": "ch-a",
                  "room_name": "mumbo-ch-a",
                  "identity": "alice",
                  "display_name": "Alice",
                  "expires_at": "2026-01-01T01:00:00Z",
                  "allow_screen_share": true,
                  "voice_node_id": "node-us",
                  "voice_node_region": "us-west",
                  "stream_node_id": "node-eu",
                  "stream_node_region": "eu-central",
                  "stream_split": true,
                  "live_room_name": "mumbo-live-ch-a"
                }
                """);
            }

            if (path == "/api/v1/channels/ch-b/token")
            {
                return JsonResponse(HttpStatusCode.OK, $$"""
                {
                  "url": "wss://voice-a.example.invalid:7880",
                  "token": "{{FakeVoiceJwt}}",
                  "channel_id": "ch-b",
                  "room_name": "mumbo-ch-b",
                  "identity": "alice",
                  "display_name": "Alice",
                  "expires_at": "2026-01-01T01:00:00Z",
                  "allow_screen_share": true,
                  "voice_node_id": "node-us",
                  "voice_node_region": "us-west",
                  "stream_node_id": "node-ap",
                  "stream_node_region": "ap-east",
                  "stream_split": true,
                  "live_room_name": "mumbo-live-ch-b"
                }
                """);
            }

            if (path == "/api/v1/channels/ch-a/live/token")
            {
                string body = req.Content is null ? "" : await req.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
                bool isBroadcaster = body.Contains("broadcaster", StringComparison.OrdinalIgnoreCase);
                if (isBroadcaster)
                {
                    broadcasterCalls++;
                    broadcasterTokenStarted.TrySetResult();
                    await releaseBroadcasterToken.Task.ConfigureAwait(false);
                }

                return JsonResponse(HttpStatusCode.OK, $$"""
                {
                  "url": "wss://stream-eu.example.invalid:7880",
                  "token": "{{FakeJwt}}",
                  "channel_id": "ch-a",
                  "room_name": "mumbo-live-ch-a",
                  "stream_node_id": "node-eu",
                  "stream_node_region": "eu-central",
                  "role": "{{(isBroadcaster ? "broadcaster" : "viewer")}}",
                  "identity": "alice",
                  "display_name": "Alice",
                  "expires_at": "2026-01-01T01:00:00Z",
                  "token_ttl_seconds": 300,
                  "server_time": "2026-01-01T00:55:00Z"
                }
                """);
            }

            if (path == "/api/v1/channels/ch-b/live/token")
            {
                return JsonResponse(HttpStatusCode.OK, $$"""
                {
                  "url": "wss://stream-ap.example.invalid:7880",
                  "token": "{{FakeJwt}}",
                  "channel_id": "ch-b",
                  "room_name": "mumbo-live-ch-b",
                  "stream_node_id": "node-ap",
                  "stream_node_region": "ap-east",
                  "role": "viewer",
                  "identity": "alice",
                  "display_name": "Alice",
                  "expires_at": "2026-01-01T01:00:00Z",
                  "token_ttl_seconds": 300,
                  "server_time": "2026-01-01T00:55:00Z"
                }
                """);
            }

            if (path.EndsWith("/live", StringComparison.Ordinal))
            {
                return JsonResponse(HttpStatusCode.OK, """
                {
                  "channel_id": "ch-a",
                  "room_name": "mumbo-ch-a",
                  "e2ee_enabled": false,
                  "whip_available": true,
                  "max_concurrent_streams": 2,
                  "active_count": 0,
                  "streams": []
                }
                """);
            }

            return JsonResponse(HttpStatusCode.OK, """{"messages":[],"has_more":false,"read_cursors":[]}""");
        });

        using var http = new HttpClient(handler);
        var transport = new TrackingScreenShareMockTransport(() => screenShareEnableCalls++);
        using var store = new MumboSessionStore(transport, clientFactory: baseUrl => new MumboApiClient(baseUrl, http));
        await store.ConnectAsync(new ServerBookmark("srv-1", "Test", "https://control.example.invalid", "alice", "Alice"));

        await store.JoinChannelAsync("ch-a");
        await WaitUntilAsync(() => store.SplitStreamStatus.IsConnected && store.ActiveStreamNodeId == "node-eu");

        Task<bool> staleShareTask = store.SetScreenShareEnabledAsync(true);
        await broadcasterTokenStarted.Task;
        Assert.Equal(1, broadcasterCalls);

        // Switch to ch-b (Node AP) while ch-a broadcaster token request is still in flight.
        await store.JoinChannelAsync("ch-b");
        await WaitUntilAsync(() => store.SplitStreamStatus.IsConnected && store.ActiveStreamNodeId == "node-ap");
        int connectsBeforeRelease = transport.StreamRoomConnectCount;
        int disconnectsBeforeRelease = transport.StreamRoomDisconnectCount;

        releaseBroadcasterToken.SetResult();
        Assert.False(await staleShareTask);

        // Superseded upgrade must NOT connect stale ch-a room, tear down ch-b, or publish screen share.
        Assert.Equal(connectsBeforeRelease, transport.StreamRoomConnectCount);
        Assert.Equal(disconnectsBeforeRelease, transport.StreamRoomDisconnectCount);
        Assert.Equal(0, screenShareEnableCalls);
        Assert.True(store.IsActiveChannelStreamSplit);
        Assert.Equal("node-ap", store.ActiveStreamNodeId);
        Assert.Equal("mumbo-live-ch-b", store.ActiveLiveRoomName);
        Assert.True(store.SplitStreamStatus.IsConnected);
        Assert.Null(store.SplitStreamError);
    }

    private sealed class TrackingScreenShareMockTransport(Action onEnable) : IVoiceTransport
    {
        private readonly MockVoiceTransport _inner = new();

        public VoiceConnectionState ConnectionState => _inner.ConnectionState;
        public string? ActiveChannelId => _inner.ActiveChannelId;
        public string? ActiveRoomName => _inner.ActiveRoomName;
        public bool IsMuted => _inner.IsMuted;
        public bool IsDeafened => _inner.IsDeafened;
        public bool IsTransmitting => _inner.IsTransmitting;
        public IReadOnlyList<ParticipantState> Participants => _inner.Participants;
        public string? ActiveVoiceServerUrl => _inner.ActiveVoiceServerUrl;
        public string? ActiveStreamServerUrl => _inner.ActiveStreamServerUrl;
        public StreamRoomStatusSnapshot StreamRoomStatus => _inner.StreamRoomStatus;
        public int StreamRoomConnectCount => _inner.StreamRoomConnectCount;
        public int StreamRoomDisconnectCount => _inner.StreamRoomDisconnectCount;

        public event EventHandler? StateChanged
        {
            add => _inner.StateChanged += value;
            remove => _inner.StateChanged -= value;
        }

        public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default) =>
            _inner.ConnectAsync(token, cancellationToken);

        public Task DisconnectAsync(CancellationToken cancellationToken = default) =>
            _inner.DisconnectAsync(cancellationToken);

        public Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default) =>
            _inner.SetMutedAsync(muted, cancellationToken);

        public Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default) =>
            _inner.SetDeafenedAsync(deafened, cancellationToken);

        public Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default) =>
            _inner.SetTransmittingAsync(transmitting, cancellationToken);

        public Task<int> ConnectStreamRoomAsync(StreamRoomJoinParams joinParams, CancellationToken cancellationToken = default) =>
            _inner.ConnectStreamRoomAsync(joinParams, cancellationToken);

        public Task<int> DisconnectStreamRoomAsync(CancellationToken cancellationToken = default) =>
            _inner.DisconnectStreamRoomAsync(cancellationToken);

        public StreamRoomStatusSnapshot GetStreamRoomStatus() => _inner.GetStreamRoomStatus();

        public Task<int> SetScreenShareEnabledAsync(bool enabled, ScreenSharePresetOptions? options = null, CancellationToken cancellationToken = default)
        {
            if (enabled)
            {
                onEnable();
            }

            return _inner.SetScreenShareEnabledAsync(enabled, options, cancellationToken);
        }
    }

    private static async Task WaitUntilAsync(Func<bool> predicate, int timeoutMs = 3000)
    {
        var sw = System.Diagnostics.Stopwatch.StartNew();
        while (!predicate())
        {
            if (sw.ElapsedMilliseconds >= timeoutMs)
            {
                Assert.Fail("Timed out waiting for async split-stream transition.");
            }

            await Task.Delay(15).ConfigureAwait(false);
        }
    }

    private static HttpResponseMessage JsonResponse(HttpStatusCode statusCode, string json) =>
        new(statusCode)
        {
            Content = new StringContent(json, Encoding.UTF8, "application/json"),
        };

    private sealed class StubHttpMessageHandler(
        Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken) =>
            handler(request, cancellationToken);
    }
}
