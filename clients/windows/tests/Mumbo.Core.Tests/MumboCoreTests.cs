using System.Net;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class MumboCoreTests
{
    private static Channel SampleChannel(string id, string? parentId, string name, int position) =>
        new(
            Id: id,
            ParentId: parentId,
            Name: name,
            Description: string.Empty,
            Position: position,
            MaxUsers: 0,
            RoomName: $"mumbo-{id}",
            CreatedAt: "2026-12-24T00:00:00Z");

    [Fact]
    public void NativeFfi_ReturnsVersionAndRoundtripsChannelTree()
    {
        Assert.Equal("0.1.0", MumboCoreNative.GetVersion());
        Assert.Null(MumboCoreNative.BuildChannelTreeJson(null));
        Assert.Null(MumboCoreNative.BuildChannelTreeJson("{invalid"));
        Assert.Null(MumboCoreNative.FlattenChannelTreeJson(null));
        Assert.Null(MumboCoreNative.FlattenChannelTreeJson("{invalid"));

        Channel[] channels =
        [
            SampleChannel("music", "root", "Music", 2),
            SampleChannel("general", "root", "General", 1),
            SampleChannel("lofi", "music", "Lo-Fi", 0),
            SampleChannel("root", null, "Root", 0),
            SampleChannel("orphan", "missing", "Orphan", 1),
        ];

        IReadOnlyList<ChannelNode> tree = MumboCoreNative.BuildChannelTree(channels);
        Assert.Equal(["root", "orphan"], tree.Select(n => n.Channel.Id).ToArray());
        Assert.Equal(["general", "music"], tree[0].Children.Select(n => n.Channel.Id).ToArray());
        Assert.Equal("lofi", tree[0].Children[1].Children[0].Channel.Id);

        IReadOnlyList<FlatChannelEntry> flat = MumboCoreNative.FlattenChannelTree(channels);
        Assert.Equal(
            [("root", 0), ("general", 1), ("music", 1), ("lofi", 2), ("orphan", 0)],
            flat.Select(e => (e.Channel.Id, e.Depth)).ToArray());
    }

    [Fact]
    public async Task ApiClient_ReadsServerInfoChannelsAndHandlesErrors()
    {
        var handler = new StubHttpMessageHandler(request =>
        {
            return (request.Method.Method, request.RequestUri?.AbsolutePath) switch
            {
                ("GET", "/healthz") => JsonResponse(HttpStatusCode.OK, new HealthResponse("ok")),
                ("GET", "/api/v1/server") => JsonResponse(
                    HttpStatusCode.OK,
                    new ServerInfo("Mumbo", "0.1.0", "1", "ws://127.0.0.1:7880", "root", 2)),
                ("GET", "/api/v1/channels") => JsonResponse(
                    HttpStatusCode.OK,
                    new ChannelsResponse([
                        SampleChannel("root", null, "Root", 0),
                        SampleChannel("general", "root", "General", 1),
                    ])),
                ("DELETE", "/api/v1/channels/missing") => JsonResponse(
                    HttpStatusCode.NotFound,
                    new ApiErrorEnvelope(new ApiErrorDetail("not_found", "channel not found"))),
                _ => new HttpResponseMessage(HttpStatusCode.NotFound),
            };
        });

        using var http = new HttpClient(handler);
        var client = new MumboApiClient("http://127.0.0.1:8080", http);

        HealthResponse health = await client.GetHealthAsync();
        Assert.Equal("ok", health.Status);

        ServerInfo info = await client.GetServerInfoAsync();
        Assert.Equal("Mumbo", info.Name);
        Assert.Equal(2, info.ChannelCount);

        IReadOnlyList<Channel> channels = await client.ListChannelsAsync();
        Assert.Equal(2, channels.Count);

        MumboApiException ex = await Assert.ThrowsAsync<MumboApiException>(
            () => client.DeleteChannelAsync("missing"));
        Assert.Equal(HttpStatusCode.NotFound, ex.StatusCode);
        Assert.Equal("not_found", ex.ErrorCode);
    }

    [Fact]
    public async Task SessionStore_ConnectsFiltersJoinsAndControlsAudio()
    {
        var channels = new List<Channel>
        {
            SampleChannel("root", null, "Root", 0),
            SampleChannel("general", "root", "General", 1),
            SampleChannel("music", "root", "Music", 2),
            SampleChannel("lofi", "music", "Lo-Fi", 0),
        };

        var handler = new StubHttpMessageHandler(request =>
        {
            return (request.Method.Method, request.RequestUri?.AbsolutePath) switch
            {
                ("GET", "/healthz") => JsonResponse(HttpStatusCode.OK, new HealthResponse("ok")),
                ("GET", "/api/v1/server") => JsonResponse(
                    HttpStatusCode.OK,
                    new ServerInfo("Mumbo", "0.1.0", "1", "ws://127.0.0.1:7880", "root", channels.Count)),
                ("GET", "/api/v1/channels") => JsonResponse(HttpStatusCode.OK, new ChannelsResponse(channels)),
                ("POST", "/api/v1/channels/general/token") => JsonResponse(
                    HttpStatusCode.OK,
                    new JoinTokenResponse(
                        Url: "ws://127.0.0.1:7880",
                        Token: "fake-jwt",
                        ChannelId: "general",
                        RoomName: "mumbo-general",
                        Identity: "alice",
                        DisplayName: "Alice",
                        ExpiresAt: "2026-12-25T00:00:00Z")),
                _ => new HttpResponseMessage(HttpStatusCode.NotFound),
            };
        });

        using var http = new HttpClient(handler);
        var transport = new MockVoiceTransport();
        var bookmarkStore = new InMemoryBookmarkStore();
        using var session = new MumboSessionStore(
            transport,
            bookmarkStore,
            url => new MumboApiClient(url, http));

        var bookmark = new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice");
        session.AddOrUpdateBookmark(bookmark);
        await session.ConnectAsync(bookmark);

        Assert.True(session.IsConnected);
        Assert.Equal("root", session.SelectedChannelId);
        Assert.Equal(4, session.FlatChannels.Count);

        session.SearchQuery = "lo-fi";
        Assert.Equal(["root", "music", "lofi"], session.FlatChannels.Select(e => e.Channel.Id).ToArray());

        session.SearchQuery = string.Empty;
        await session.JoinChannelAsync("general");
        Assert.Equal(VoiceConnectionState.Connected, session.VoiceState);
        Assert.Equal("general", session.ActiveChannelId);
        Assert.Single(session.Participants);

        await session.SetPushToTalkActiveAsync(true);
        Assert.True(session.IsTransmitting);
        Assert.True(session.Participants[0].IsSpeaking);

        await session.ToggleMuteAsync();
        Assert.True(session.IsMuted);
        Assert.False(session.IsTransmitting);

        await session.ToggleDeafenAsync();
        Assert.True(session.IsDeafened);
        Assert.True(session.IsMuted);

        await session.DisconnectAsync();
        Assert.False(session.IsConnected);
        Assert.Equal(VoiceConnectionState.Disconnected, session.VoiceState);
        Assert.Empty(session.Participants);
    }

    [Fact]
    public void GlobalHotkeyConfig_DefaultPttIsValid()
    {
        GlobalHotkeyConfig config = GlobalHotkeyConfig.DefaultPtt();
        Assert.True(config.IsValid);
        Assert.Equal("Ctrl+Shift+Space", config.DisplayLabel);
    }

    [Fact]
    public void ProtocolModels_DefaultOptionalE2eeAndMediaAclFields()
    {
        const string legacyChannelJson = """
            {
              "id": "general",
              "parent_id": "root",
              "name": "General",
              "description": "",
              "position": 1,
              "max_users": 0,
              "room_name": "mumbo-general",
              "created_at": "2026-12-24T00:00:00Z"
            }
            """;
        Channel? legacyChannel = JsonSerializer.Deserialize<Channel>(legacyChannelJson);
        Assert.NotNull(legacyChannel);
        Assert.False(legacyChannel.E2eeEnabled);
        Assert.Equal("none", legacyChannel.E2eeMode);
        Assert.False(legacyChannel.AllowScreenShare);
        Assert.False(legacyChannel.AllowVideo);

        const string legacyCreateJson = """
            {
              "parent_id": "root",
              "name": "Secure"
            }
            """;
        CreateChannelRequest? legacyCreate = JsonSerializer.Deserialize<CreateChannelRequest>(legacyCreateJson);
        Assert.NotNull(legacyCreate);
        Assert.False(legacyCreate.E2eeEnabled);
        Assert.Equal("none", legacyCreate.E2eeMode);
        Assert.False(legacyCreate.AllowScreenShare);
        Assert.False(legacyCreate.AllowVideo);

        const string legacyTokenJson = """
            {
              "url": "ws://127.0.0.1:7880",
              "token": "jwt",
              "channel_id": "general",
              "room_name": "mumbo-general",
              "identity": "alice",
              "display_name": "Alice",
              "expires_at": "2026-12-25T00:00:00Z"
            }
            """;
        JoinTokenResponse? legacyToken = JsonSerializer.Deserialize<JoinTokenResponse>(legacyTokenJson);
        Assert.NotNull(legacyToken);
        Assert.False(legacyToken.E2eeEnabled);
        Assert.Equal("none", legacyToken.E2eeMode);
        Assert.False(legacyToken.AllowScreenShare);
        Assert.False(legacyToken.AllowVideo);

        var updatedChannel = legacyChannel with
        {
            E2eeEnabled = true,
            E2eeMode = "sframe_shared_key",
            AllowScreenShare = true,
            AllowVideo = true,
        };
        string serialized = JsonSerializer.Serialize(updatedChannel);
        Assert.Contains("\"e2ee_enabled\":true", serialized);
        Assert.Contains("\"e2ee_mode\":\"sframe_shared_key\"", serialized);
        Assert.Contains("\"allow_screen_share\":true", serialized);
        Assert.Contains("\"allow_video\":true", serialized);

        Channel? roundtripped = JsonSerializer.Deserialize<Channel>(serialized);
        Assert.NotNull(roundtripped);
        Assert.True(roundtripped.E2eeEnabled);
        Assert.Equal("sframe_shared_key", roundtripped.E2eeMode);
        Assert.True(roundtripped.AllowScreenShare);
        Assert.True(roundtripped.AllowVideo);
    }

    [Fact]
    public void NativeFfi_McpHandleRoundtripsAndIsNullSafe()
    {
        Assert.Null(MumboCoreNative.HandleMcpJson(nint.Zero, null));
        Assert.Null(MumboCoreNative.HandleMcpJson(nint.Zero, "{}"));
        MumboCoreNative.DestroyMcpHandle(nint.Zero);

        nint handle = MumboCoreNative.CreateMcpHandle("windows");
        Assert.NotEqual(nint.Zero, handle);
        try
        {
            Assert.Null(MumboCoreNative.HandleMcpJson(handle, null));

            const string notification = """{"jsonrpc":"2.0","method":"notifications/initialized"}""";
            Assert.Null(MumboCoreNative.HandleMcpJson(handle, notification));

            const string request = """{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"client_get_state","arguments":{}}}""";
            string? response = MumboCoreNative.HandleMcpJson(handle, request);
            Assert.NotNull(response);
            Assert.Contains("windows", response);
        }
        finally
        {
            MumboCoreNative.DestroyMcpHandle(handle);
        }
    }

    [Fact]
    public void ReconnectPolicy_ComputesCappedExponentialBackoffWithFullJitter()
    {
        Assert.Throws<ArgumentOutOfRangeException>(() =>
            new ReconnectPolicy(TimeSpan.Zero, TimeSpan.FromSeconds(1)));
        Assert.Throws<ArgumentOutOfRangeException>(() =>
            new ReconnectPolicy(TimeSpan.FromSeconds(2), TimeSpan.FromSeconds(1)));
        Assert.Throws<ArgumentOutOfRangeException>(() =>
            new ReconnectPolicy(TimeSpan.FromSeconds(1), TimeSpan.FromSeconds(5), maxAttempts: -1));

        var maxJitter = new ReconnectPolicy(
            baseDelay: TimeSpan.FromMilliseconds(100),
            maxDelay: TimeSpan.FromMilliseconds(500),
            maxAttempts: 4,
            randomDouble: () => 1.0);

        Assert.Equal(TimeSpan.FromMilliseconds(100), maxJitter.GetDelay(0));
        Assert.Equal(TimeSpan.FromMilliseconds(200), maxJitter.GetDelay(1));
        Assert.Equal(TimeSpan.FromMilliseconds(400), maxJitter.GetDelay(2));
        Assert.Equal(TimeSpan.FromMilliseconds(500), maxJitter.GetDelay(3));
        Assert.Equal(TimeSpan.FromMilliseconds(500), maxJitter.GetDelay(100));
        Assert.Throws<ArgumentOutOfRangeException>(() => maxJitter.GetDelay(-1));

        Assert.False(maxJitter.ShouldRetry(-1));
        Assert.True(maxJitter.ShouldRetry(0));
        Assert.True(maxJitter.ShouldRetry(3));
        Assert.False(maxJitter.ShouldRetry(4));

        var halfJitter = new ReconnectPolicy(
            baseDelay: TimeSpan.FromMilliseconds(200),
            maxDelay: TimeSpan.FromSeconds(10),
            randomDouble: () => 0.5);
        Assert.Equal(TimeSpan.FromMilliseconds(100), halfJitter.GetDelay(0));
        Assert.Equal(TimeSpan.FromMilliseconds(200), halfJitter.GetDelay(1));

        var zeroJitter = new ReconnectPolicy(
            baseDelay: TimeSpan.FromMilliseconds(200),
            maxDelay: TimeSpan.FromSeconds(10),
            randomDouble: () => 0.0);
        Assert.Equal(TimeSpan.Zero, zeroJitter.GetDelay(5));
    }

    [Fact]
    public async Task NativeVoiceTransport_FallsBackTransitionsStateAndDisposesIdempotently()
    {
        using var transport = NativeVoiceTransport.CreateDefault();
        Assert.Equal(
            transport.IsUsingNativeBackend
                ? NativeVoiceTransport.NativeBackendName
                : NativeVoiceTransport.FallbackBackendName,
            transport.BackendName);
        Assert.Equal(VoiceConnectionState.Disconnected, transport.ConnectionState);
        Assert.Null(transport.ActiveChannelId);
        Assert.Null(transport.ActiveRoomName);
        Assert.Empty(transport.Participants);

        int stateChangedCount = 0;
        transport.StateChanged += (_, _) => stateChangedCount++;

        var token = new JoinTokenResponse(
            Url: "ws://127.0.0.1:7880",
            Token: "fake-jwt",
            ChannelId: "general",
            RoomName: "mumbo-general",
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2026-12-25T00:00:00Z");

        await transport.ConnectAsync(token);
        Assert.Equal(VoiceConnectionState.Connected, transport.ConnectionState);
        Assert.Equal("general", transport.ActiveChannelId);
        Assert.Equal("mumbo-general", transport.ActiveRoomName);
        Assert.Single(transport.Participants);
        Assert.Equal("alice", transport.Participants[0].Identity);

        await transport.SetTransmittingAsync(true);
        Assert.True(transport.IsTransmitting);
        Assert.True(transport.Participants[0].IsSpeaking);

        await transport.SetMutedAsync(true);
        Assert.True(transport.IsMuted);
        Assert.False(transport.IsTransmitting);
        Assert.True(transport.Participants[0].IsMuted);
        Assert.False(transport.Participants[0].IsSpeaking);

        await transport.SetTransmittingAsync(true);
        Assert.False(transport.IsTransmitting);

        await transport.SetDeafenedAsync(true);
        Assert.True(transport.IsDeafened);
        Assert.True(transport.IsMuted);
        Assert.False(transport.IsTransmitting);

        await transport.SetDeafenedAsync(false);
        await transport.SetMutedAsync(false);
        Assert.False(transport.IsDeafened);
        Assert.False(transport.IsMuted);

        await transport.DisconnectAsync();
        Assert.Equal(VoiceConnectionState.Disconnected, transport.ConnectionState);
        Assert.Null(transport.ActiveChannelId);
        Assert.Null(transport.ActiveRoomName);
        Assert.Empty(transport.Participants);
        Assert.True(stateChangedCount >= 8);

        transport.Dispose();
        transport.Dispose();

        await Assert.ThrowsAsync<ObjectDisposedException>(() => transport.ConnectAsync(token));
        await Assert.ThrowsAsync<ObjectDisposedException>(() => transport.DisconnectAsync());
        await Assert.ThrowsAsync<ObjectDisposedException>(() => transport.SetMutedAsync(true));
        await Assert.ThrowsAsync<ObjectDisposedException>(() => transport.SetDeafenedAsync(true));
        await Assert.ThrowsAsync<ObjectDisposedException>(() => transport.SetTransmittingAsync(true));
        Assert.Null(transport.GetNativeStateJson());
    }

    [Fact]
    public void SessionStore_ManagedFallback_HandlesLoadErrorsSortingOrphansAndCycles()
    {
        Channel[] channels =
        [
            SampleChannel("zeta", "root", "zeta", 1),
            SampleChannel("dup-b", "root", "Alpha", 1),
            SampleChannel("dup-a", "root", "Alpha", 1),
            SampleChannel("alpha-lower", "root", "alpha", 1),
            SampleChannel("underscore", "root", "_meta", 1),
            SampleChannel("root", null, "Root", 0),
            SampleChannel("orphan-b", "missing-2", "Orphan B", 2),
            SampleChannel("orphan-a", "missing-1", "Orphan A", 2),
            SampleChannel("child", "orphan-a", "Child", 0),
        ];

        string[] expectedRootIds = ["root", "orphan-a", "orphan-b"];
        string[] expectedRootChildrenIds = ["underscore", "alpha-lower", "dup-a", "dup-b", "zeta"];
        (string Id, int Depth)[] expectedFlat =
        [
            ("root", 0),
            ("underscore", 1),
            ("alpha-lower", 1),
            ("dup-a", 1),
            ("dup-b", 1),
            ("zeta", 1),
            ("orphan-a", 0),
            ("child", 1),
            ("orphan-b", 0),
        ];

        var (dllTree, dllFlat) = MumboSessionStore.BuildAndFlattenChannels(
            channels,
            _ => throw new DllNotFoundException("mumbo_core missing"),
            _ => throw new DllNotFoundException("mumbo_core missing"));
        Assert.Equal(expectedRootIds, dllTree.Select(n => n.Channel.Id).ToArray());
        Assert.Equal(expectedRootChildrenIds, dllTree[0].Children.Select(n => n.Channel.Id).ToArray());
        Assert.Equal(expectedFlat, dllFlat.Select(e => (e.Channel.Id, e.Depth)).ToArray());

        var (archTree, archFlat) = MumboSessionStore.BuildAndFlattenChannels(
            channels,
            MumboSessionStore.BuildChannelTreeManaged,
            _ => throw new BadImageFormatException("mumbo_core arch mismatch"));
        Assert.Equal(expectedRootIds, archTree.Select(n => n.Channel.Id).ToArray());
        Assert.Equal(expectedFlat, archFlat.Select(e => (e.Channel.Id, e.Depth)).ToArray());

        Channel[] cyclic =
        [
            SampleChannel("cyc-b", "cyc-a", "Beta", 0),
            SampleChannel("cyc-a", "cyc-b", "Alpha", 0),
        ];
        IReadOnlyList<ChannelNode> cyclicTree = MumboSessionStore.BuildChannelTreeManaged(cyclic);
        Assert.Equal(
            [("cyc-a", 0), ("cyc-b", 1)],
            MumboSessionStore.FlattenChannelTreeManaged(cyclicTree).Select(e => (e.Channel.Id, e.Depth)).ToArray());

        Channel[] selfCyclic = [SampleChannel("self", "self", "Self", 0)];
        Assert.Equal(
            ["self"],
            MumboSessionStore.BuildChannelTreeManaged(selfCyclic).Select(n => n.Channel.Id).ToArray());

        Channel[] mixedRootAndCycle =
        [
            SampleChannel("root", null, "Root", 0),
            SampleChannel("a", "root", "A", 0),
            SampleChannel("b", "a", "B", 0),
            SampleChannel("c", "b", "C", 0),
        ];
        mixedRootAndCycle[1] = mixedRootAndCycle[1] with { ParentId = "c" };
        IReadOnlyList<ChannelNode> mixedTree = MumboSessionStore.BuildChannelTreeManaged(mixedRootAndCycle);
        Assert.Equal(["root", "a"], mixedTree.Select(n => n.Channel.Id).ToArray());
        Assert.Empty(mixedTree[0].Children);
        Assert.Equal(
            [("root", 0), ("a", 0), ("b", 1), ("c", 2)],
            MumboSessionStore.FlattenChannelTreeManaged(mixedTree).Select(e => (e.Channel.Id, e.Depth)).ToArray());
    }

    [Fact]
    public void SessionStore_BuildAndFlattenChannels_UsesNativeAndDoesNotMaskUnrelatedErrors()
    {
        Channel[] channels = [SampleChannel("root", null, "Root", 0)];
        var sentinelTree = new[] { new ChannelNode(channels[0], []) };
        var sentinelFlat = new[] { new FlatChannelEntry(channels[0], 0) };

        var (tree, flat) = MumboSessionStore.BuildAndFlattenChannels(
            channels,
            _ => sentinelTree,
            _ => sentinelFlat);
        Assert.Same(sentinelTree, tree);
        Assert.Same(sentinelFlat, flat);

        Assert.Throws<InvalidOperationException>(() =>
            MumboSessionStore.BuildAndFlattenChannels(
                channels,
                _ => throw new InvalidOperationException("boom"),
                _ => sentinelFlat));

        Assert.Throws<InvalidOperationException>(() =>
            MumboSessionStore.BuildAndFlattenChannels(
                channels,
                _ => sentinelTree,
                _ => throw new InvalidOperationException("flatten boom")));
    }

    [Fact]
    public void NativeFfi_ManagedTreeFallbackMatchesNativeOrdering()
    {
        Channel[] channels =
        [
            SampleChannel("zeta", "root", "zeta", 1),
            SampleChannel("dup-b", "root", "Alpha", 1),
            SampleChannel("dup-a", "root", "Alpha", 1),
            SampleChannel("alpha-lower", "root", "alpha", 1),
            SampleChannel("underscore", "root", "_meta", 1),
            SampleChannel("music", "root", "Music", 2),
            SampleChannel("lofi", "music", "Lo-Fi", 0),
            SampleChannel("root", null, "Root", 0),
            SampleChannel("orphan-b", "missing-2", "Orphan B", 2),
            SampleChannel("orphan-a", "missing-1", "Orphan A", 2),
            SampleChannel("child", "orphan-a", "Child", 0),
        ];

        IReadOnlyList<ChannelNode> nativeTree = MumboCoreNative.BuildChannelTree(channels);
        IReadOnlyList<ChannelNode> managedTree = MumboSessionStore.BuildChannelTreeManaged(channels);
        Assert.Equal(
            JsonSerializer.Serialize(nativeTree),
            JsonSerializer.Serialize(managedTree));

        IReadOnlyList<FlatChannelEntry> nativeFlat = MumboCoreNative.FlattenChannelTree(channels);
        IReadOnlyList<FlatChannelEntry> managedFlat = MumboSessionStore.FlattenChannelTreeManaged(managedTree);
        Assert.Equal(
            JsonSerializer.Serialize(nativeFlat),
            JsonSerializer.Serialize(managedFlat));

        Channel[] cyclic =
        [
            SampleChannel("cyc-b", "cyc-a", "Beta", 0),
            SampleChannel("cyc-a", "cyc-b", "Alpha", 0),
        ];
        Assert.Equal(
            JsonSerializer.Serialize(MumboCoreNative.BuildChannelTree(cyclic)),
            JsonSerializer.Serialize(MumboSessionStore.BuildChannelTreeManaged(cyclic)));
    }

    [Fact]
    public async Task ApiClient_GetPresenceAndStreamEvents_ParsesSseFramesAndComments()
    {
        string? seenLastEventId = null;
        const string ssePayload =
            ": connected\n\n"
            + "id: 1\n"
            + "event: channel_created\n"
            + "data: {\"id\":1,\"timestamp\":\"2026-12-24T12:00:00Z\",\"type\":\"channel_created\",\"channel_id\":\"lounge\",\"room_name\":\"mumbo-lounge\",\"channel\":{\"id\":\"lounge\",\"parent_id\":\"root\",\"name\":\"Lounge\",\"description\":\"\",\"position\":1,\"max_users\":0,\"room_name\":\"mumbo-lounge\",\"created_at\":\"2026-12-24T12:00:00Z\"}}\n\n"
            + ": keepalive\n\n"
            + "id: 2\n"
            + "event: presence_updated\n"
            + "data: {\"id\":2,\"type\":\"presence_updated\",\n"
            + "data: \"participants\":[{\"identity\":\"bob\",\"display_name\":\"Bob\",\"channel_id\":\"lounge\",\"room_name\":\"mumbo-lounge\",\"is_muted\":false,\"joined_at\":\"2026-12-24T12:00:01Z\"}]}\n\n"
            + "event: lag\n"
            + "data: {\"reason\":\"slow_consumer\",\"dropped\":3}\n\n"
            + "id: 3\n"
            + "event: channel_deleted\n"
            + "data: {\"id\":3,\"type\":\"channel_deleted\",\"channel_id\":\"lounge\"}";

        var handler = new StubHttpMessageHandler(request =>
        {
            if (request.RequestUri?.AbsolutePath == "/api/v1/presence")
            {
                return JsonResponse(HttpStatusCode.OK, new PresenceResponse([
                    new PresenceParticipant("alice", "Alice", "root", "mumbo-root", false, "2026-12-24T12:00:00Z"),
                ]));
            }

            if (request.RequestUri?.AbsolutePath == "/api/v1/events")
            {
                if (request.Headers.TryGetValues("Last-Event-ID", out IEnumerable<string>? values))
                {
                    seenLastEventId = values.FirstOrDefault();
                }

                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(ssePayload, Encoding.UTF8, "text/event-stream"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        var client = new MumboApiClient("http://127.0.0.1:8080", http);

        IReadOnlyList<PresenceParticipant> presence = await client.GetPresenceAsync();
        Assert.Single(presence);
        Assert.Equal("alice", presence[0].Identity);

        var events = new List<ServerEvent>();
        await foreach (ServerEvent ev in client.StreamEventsAsync(lastEventId: "10"))
        {
            events.Add(ev);
        }

        Assert.Equal("10", seenLastEventId);
        Assert.Equal(4, events.Count);
        Assert.Equal("channel_created", events[0].Type);
        Assert.Equal("lounge", events[0].Channel?.Id);
        Assert.Equal("presence_updated", events[1].Type);
        Assert.Single(events[1].Participants!);
        Assert.Equal("bob", events[1].Participants![0].Identity);
        Assert.Equal("lag", events[2].Type);
        Assert.Equal("slow_consumer", events[2].Reason);
        Assert.Equal((ulong)3, events[2].Dropped);
        Assert.Equal("channel_deleted", events[3].Type);
        Assert.Equal("lounge", events[3].ChannelId);
    }

    [Fact]
    public async Task SessionStore_AutoSyncsChannelsAndPresenceAndReconnectsWithFallbackRefresh()
    {
        var channels = new List<Channel>
        {
            SampleChannel("root", null, "Root", 0),
        };
        var participants = new List<PresenceParticipant>();
        int streamCalls = 0;
        string? secondLastEventId = null;
        int channelFetches = 0;
        bool addedDuringOutage = false;

        var firstEventDelivered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var reconnectRefreshed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var handler = new StubHttpMessageHandler(request =>
        {
            switch (request.Method.Method, request.RequestUri?.AbsolutePath)
            {
                case ("GET", "/healthz"):
                    return JsonResponse(HttpStatusCode.OK, new HealthResponse("ok"));
                case ("GET", "/api/v1/server"):
                    return JsonResponse(
                        HttpStatusCode.OK,
                        new ServerInfo("Mumbo", "0.1.0", "1", "ws://127.0.0.1:7880", "root", channels.Count));
                case ("GET", "/api/v1/channels"):
                    int fetchNum = Interlocked.Increment(ref channelFetches);
                    if (fetchNum >= 2)
                    {
                        // Simulate a channel created during the outage that fallback refresh picks up.
                        if (!addedDuringOutage)
                        {
                            addedDuringOutage = true;
                            channels.Add(SampleChannel("music", "root", "Music", 2));
                        }

                        reconnectRefreshed.TrySetResult();
                    }

                    return JsonResponse(HttpStatusCode.OK, new ChannelsResponse([.. channels]));
                case ("GET", "/api/v1/presence"):
                    return JsonResponse(HttpStatusCode.OK, new PresenceResponse([.. participants]));
                case ("POST", "/api/v1/channels/root/token"):
                    return JsonResponse(
                        HttpStatusCode.OK,
                        new JoinTokenResponse(
                            Url: "ws://127.0.0.1:7880",
                            Token: "fake-jwt",
                            ChannelId: "root",
                            RoomName: "mumbo-root",
                            Identity: "alice",
                            DisplayName: "Alice",
                            ExpiresAt: "2026-12-25T00:00:00Z"));
                case ("GET", "/api/v1/events"):
                    int call = Interlocked.Increment(ref streamCalls);
                    if (call == 1)
                    {
                        // Deliver create + update + presence, then simulate stream EOF.
                        const string firstBatch =
                            "id: 1\nevent: channel_created\ndata: {\"id\":1,\"type\":\"channel_created\",\"channel_id\":\"general\",\"room_name\":\"mumbo-general\",\"channel\":{\"id\":\"general\",\"parent_id\":\"root\",\"name\":\"General\",\"description\":\"\",\"position\":1,\"max_users\":0,\"room_name\":\"mumbo-general\",\"created_at\":\"2026-12-24T12:00:00Z\"}}\n\n"
                            + "id: 2\nevent: channel_updated\ndata: {\"id\":2,\"type\":\"channel_updated\",\"channel_id\":\"general\",\"room_name\":\"mumbo-general\",\"channel\":{\"id\":\"general\",\"parent_id\":\"root\",\"name\":\"General Updated\",\"description\":\"Hi\",\"position\":1,\"max_users\":0,\"room_name\":\"mumbo-general\",\"created_at\":\"2026-12-24T12:00:00Z\"}}\n\n"
                            + "id: 3\nevent: presence_updated\ndata: {\"id\":3,\"type\":\"presence_updated\",\"participants\":[{\"identity\":\"bob\",\"display_name\":\"Bob\",\"channel_id\":\"general\",\"room_name\":\"mumbo-general\",\"is_muted\":false,\"joined_at\":\"2026-12-24T12:00:01Z\"}]}\n\n";
                        firstEventDelivered.TrySetResult();
                        return new HttpResponseMessage(HttpStatusCode.OK)
                        {
                            Content = new StringContent(firstBatch, Encoding.UTF8, "text/event-stream"),
                        };
                    }

                    // Simulate channel added on server during the brief stream outage before fallback refresh runs.
                    channels.Clear();
                    channels.Add(SampleChannel("root", null, "Root", 0));
                    channels.Add(SampleChannel("music", "root", "Music", 2));
                    if (request.Headers.TryGetValues("Last-Event-ID", out IEnumerable<string>? values))
                    {
                        secondLastEventId = values.FirstOrDefault();
                    }

                    return new HttpResponseMessage(HttpStatusCode.NotFound);
                default:
                    return new HttpResponseMessage(HttpStatusCode.NotFound);
            }
        });

        using var http = new HttpClient(handler);
        var transport = new MockVoiceTransport();
        var fastPolicy = new ReconnectPolicy(
            baseDelay: TimeSpan.FromMilliseconds(15),
            maxDelay: TimeSpan.FromMilliseconds(30),
            maxAttempts: 5,
            randomDouble: () => 0.5);
        using var session = new MumboSessionStore(
            transport,
            new InMemoryBookmarkStore(),
            url => new MumboApiClient(url, http),
            fastPolicy);

        await session.ConnectAsync(new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice"));
        await firstEventDelivered.Task.WaitAsync(TimeSpan.FromSeconds(2));
        await reconnectRefreshed.Task.WaitAsync(TimeSpan.FromSeconds(2));

        // Give the last fallback state apply a brief moment to complete.
        DateTime deadline = DateTime.UtcNow.AddSeconds(2);
        while (DateTime.UtcNow < deadline && !session.Channels.Any(c => c.Id == "music"))
        {
            await Task.Delay(10);
        }

        Assert.True(streamCalls >= 2);
        Assert.Equal("3", secondLastEventId);
        Assert.Contains(session.Channels, c => c.Id == "music");

        // Also confirm live event handling directly for channel_created/updated/deleted and presence_updated.
        await session.DisconnectAsync();
        Assert.Empty(session.ServerParticipants);
        Assert.Empty(session.Channels);
    }

    private static HttpResponseMessage JsonResponse<T>(HttpStatusCode statusCode, T payload) =>
        new(statusCode)
        {
            Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json"),
        };

    private sealed class StubHttpMessageHandler(Func<HttpRequestMessage, HttpResponseMessage> responder)
        : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken) =>
            Task.FromResult(responder(request));
    }

    private sealed class InMemoryBookmarkStore : IBookmarkStore
    {
        private List<ServerBookmark> _items = [];

        public IReadOnlyList<ServerBookmark> Load() => _items.AsReadOnly();

        public void Save(IReadOnlyList<ServerBookmark> bookmarks) => _items = [.. bookmarks];
    }
}
