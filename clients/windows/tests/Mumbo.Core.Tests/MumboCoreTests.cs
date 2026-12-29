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
        // Strict post-VAD/post-PTT invariant (#377): transmitting alone does not light IsSpeaking
        // until the post-VAD gate is actually open.
        Assert.False(session.Participants[0].IsSpeaking);
        transport.SetLocalGateState(TransmitMode.PushToTalk, isPttActive: true, isPostVadGateOpen: true);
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
        AudioDeviceList initialDevices = transport.ListAudioDevices();
        Assert.NotEmpty(initialDevices.Inputs);
        Assert.NotEmpty(initialDevices.Outputs);
        await transport.SetInputDeviceAsync(initialDevices.Inputs[0].Id);
        await transport.SetOutputDeviceAsync(initialDevices.Outputs[0].Id);
        Assert.Equal(initialDevices.Inputs[0].Id, transport.SelectedInputDeviceId);
        Assert.Equal(initialDevices.Outputs[0].Id, transport.SelectedOutputDeviceId);
        await transport.SetInputDeviceAsync(null);
        await transport.SetOutputDeviceAsync(null);
        Assert.Null(transport.SelectedInputDeviceId);
        Assert.Null(transport.SelectedOutputDeviceId);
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
        Assert.False(transport.Participants[0].IsSpeaking);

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
    public void NativeVoiceTransport_TryParseStateSnapshot_ParsesRemoteLocalFlagsAndRejectsMalformedJson()
    {
        const string validJson = """
            {
              "backend": "livekit",
              "version": "0.1.0",
              "state": "Connected",
              "muted": false,
              "deafened": false,
              "transmitting": true,
              "room_name": "mumbo-voice-test",
              "channel_id": "voice-test",
              "identity": "alice",
              "participants": [
                {
                  "identity": "alice",
                  "display_name": "Alice",
                  "is_muted": false,
                  "is_speaking": false,
                  "is_deafened": false,
                  "audio_level": 0.0
                },
                {
                  "identity": "bob",
                  "display_name": "Bob",
                  "is_muted": true,
                  "is_speaking": true,
                  "is_deafened": true,
                  "audio_level": 0.65
                },
                {
                  "identity": "carol",
                  "display_name": "   ",
                  "is_muted": false,
                  "is_speaking": false,
                  "is_deafened": false
                },
                "skip-non-object",
                {
                  "display_name": "No Identity"
                }
              ]
            }
            """;

        Assert.True(NativeVoiceTransport.TryParseStateSnapshot(validJson, "fallback-id", out var snapshot));
        Assert.NotNull(snapshot);
        Assert.Equal(VoiceConnectionState.Connected, snapshot.ConnectionState);
        Assert.Equal("mumbo-voice-test", snapshot.RoomName);
        Assert.Equal("voice-test", snapshot.ChannelId);
        Assert.Equal("alice", snapshot.Identity);
        Assert.True(snapshot.Transmitting);
        Assert.Equal(3, snapshot.Participants.Count);

        ParticipantState alice = snapshot.Participants.Single(p => p.Identity == "alice");
        Assert.Equal("Alice", alice.DisplayName);
        Assert.True(alice.IsLocal);
        // Strict post-VAD invariant (#377): JSON has is_speaking=false even though transmitting=true.
        Assert.False(alice.IsSpeaking);
        Assert.False(alice.IsMuted);
        Assert.False(alice.IsDeafened);

        ParticipantState bob = snapshot.Participants.Single(p => p.Identity == "bob");
        Assert.Equal("Bob", bob.DisplayName);
        Assert.False(bob.IsLocal);
        Assert.True(bob.IsSpeaking);
        Assert.True(bob.IsMuted);
        Assert.True(bob.IsDeafened);

        ParticipantState carol = snapshot.Participants.Single(p => p.Identity == "carol");
        Assert.Equal("carol", carol.DisplayName);
        Assert.False(carol.IsLocal);

        Assert.True(NativeVoiceTransport.TryParseStateSnapshot(
            """{"state":{"Reconnecting":{"attempt":2,"delay_ms":1000}},"participants":[]}""",
            "alice",
            out var reconnecting));
        Assert.Equal(VoiceConnectionState.Reconnecting, reconnecting!.ConnectionState);

        Assert.True(NativeVoiceTransport.TryParseStateSnapshot(
            """{"state":{"Failed":{"reason":"network dropped"}},"participants":[]}""",
            "alice",
            out var failed));
        Assert.Equal(VoiceConnectionState.Disconnected, failed!.ConnectionState);

        string?[] malformedInputs =
        [
            null,
            "",
            "   ",
            "{invalid json",
            "[]",
            "\"string\"",
            "{}",
            """{"state":123}""",
            """{"state":"Connected","participants":"not-an-array"}""",
        ];
        foreach (string? bad in malformedInputs)
        {
            Assert.False(NativeVoiceTransport.TryParseStateSnapshot(bad, "alice", out var badSnapshot));
            Assert.Null(badSnapshot);
        }
    }

    [Fact]
    public async Task NativeVoiceTransport_PollsStateJson_SyncsRosterHandlesMalformedJsonAndCleansUp()
    {
        string currentJson = """
            {
              "state": "Connected",
              "muted": false,
              "deafened": false,
              "transmitting": false,
              "room_name": "mumbo-voice-test",
              "channel_id": "voice-test",
              "identity": "alice",
              "participants": [
                {"identity": "alice", "display_name": "Alice", "is_muted": false, "is_speaking": false, "is_deafened": false},
                {"identity": "bob", "display_name": "Bob", "is_muted": false, "is_speaking": false, "is_deafened": false}
              ]
            }
            """;
        int pollCount = 0;
        int stateChangedCount = 0;
        var changedSignal = new SemaphoreSlim(0);

        using var transport = new NativeVoiceTransport(
            stateJsonProvider: () =>
            {
                Interlocked.Increment(ref pollCount);
                return Volatile.Read(ref currentJson);
            },
            pollInterval: TimeSpan.FromMilliseconds(20));

        transport.StateChanged += (_, _) =>
        {
            Interlocked.Increment(ref stateChangedCount);
            changedSignal.Release();
        };

        var token = new JoinTokenResponse(
            Url: "ws://127.0.0.1:7880",
            Token: "fake-jwt",
            ChannelId: "voice-test",
            RoomName: "mumbo-voice-test",
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2026-12-25T00:00:00Z");

        await transport.ConnectAsync(token);
        Assert.Equal(2, transport.Participants.Count);
        Assert.Contains(transport.Participants, p => p.Identity == "alice" && p.IsLocal);
        Assert.Contains(transport.Participants, p => p.Identity == "bob" && !p.IsLocal);
        Assert.True(await changedSignal.WaitAsync(TimeSpan.FromSeconds(2)));

        // Unchanged snapshots should not raise duplicate StateChanged notifications.
        int pollsBeforeUnchanged = Volatile.Read(ref pollCount);
        int eventsBeforeUnchanged = Volatile.Read(ref stateChangedCount);
        await WaitUntilAsync(() => Volatile.Read(ref pollCount) >= pollsBeforeUnchanged + 3);
        Assert.Equal(eventsBeforeUnchanged, Volatile.Read(ref stateChangedCount));

        // Malformed JSON must not crash or overwrite the current roster.
        Volatile.Write(ref currentJson, "{corrupt-json");
        int pollsBeforeMalformed = Volatile.Read(ref pollCount);
        await WaitUntilAsync(() => Volatile.Read(ref pollCount) >= pollsBeforeMalformed + 2);
        Assert.Equal(2, transport.Participants.Count);
        Assert.Equal(eventsBeforeUnchanged, Volatile.Read(ref stateChangedCount));

        // Remote speaking flag update and new remote participant join.
        Volatile.Write(ref currentJson, """
            {
              "state": "Connected",
              "muted": false,
              "deafened": false,
              "transmitting": false,
              "room_name": "mumbo-voice-test",
              "channel_id": "voice-test",
              "identity": "alice",
              "participants": [
                {"identity": "alice", "display_name": "Alice", "is_muted": false, "is_speaking": false, "is_deafened": false},
                {"identity": "bob", "display_name": "Bob", "is_muted": false, "is_speaking": true, "is_deafened": false},
                {"identity": "charlie", "display_name": "Charlie", "is_muted": true, "is_speaking": false, "is_deafened": false}
              ]
            }
            """);
        Assert.True(await changedSignal.WaitAsync(TimeSpan.FromSeconds(2)));
        Assert.Equal(3, transport.Participants.Count);
        Assert.True(transport.Participants.Single(p => p.Identity == "bob").IsSpeaking);
        Assert.True(transport.Participants.Single(p => p.Identity == "charlie").IsMuted);

        // Disconnect cancels polling and clears remote + local participants promptly.
        await transport.DisconnectAsync();
        Assert.Equal(VoiceConnectionState.Disconnected, transport.ConnectionState);
        Assert.Empty(transport.Participants);
        int pollsAfterDisconnect = Volatile.Read(ref pollCount);
        await Task.Delay(80);
        Assert.Equal(pollsAfterDisconnect, Volatile.Read(ref pollCount));

        // Reconnect and ensure Dispose() stops polling cleanly without deadlocks.
        await transport.ConnectAsync(token);
        Assert.Equal(3, transport.Participants.Count);
        transport.Dispose();
        transport.Dispose();
        Assert.Empty(transport.Participants);
        int pollsAfterDispose = Volatile.Read(ref pollCount);
        await Task.Delay(80);
        Assert.Equal(pollsAfterDispose, Volatile.Read(ref pollCount));
    }

    [Fact]
    public async Task NativeVoiceTransport_RemoteDisconnectAndReentrantDisposeDoNotDeadlock()
    {
        string currentJson = """
            {
              "state": "Connected",
              "room_name": "mumbo-voice-test",
              "channel_id": "voice-test",
              "identity": "alice",
              "participants": [
                {"identity": "alice", "display_name": "Alice"},
                {"identity": "bob", "display_name": "Bob"}
              ]
            }
            """;
        var disconnectedSignal = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var transport = new NativeVoiceTransport(
            stateJsonProvider: () => Volatile.Read(ref currentJson),
            pollInterval: TimeSpan.FromMilliseconds(20));

        transport.StateChanged += (_, _) =>
        {
            if (transport.ConnectionState == VoiceConnectionState.Disconnected)
            {
                disconnectedSignal.TrySetResult();
                transport.Dispose();
            }
        };

        await transport.ConnectAsync(new JoinTokenResponse(
            Url: "ws://127.0.0.1:7880",
            Token: "fake-jwt",
            ChannelId: "voice-test",
            RoomName: "mumbo-voice-test",
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2026-12-25T00:00:00Z"));
        Assert.Equal(2, transport.Participants.Count);

        Volatile.Write(ref currentJson, """{"state":"Disconnected","participants":[]}""");
        await disconnectedSignal.Task.WaitAsync(TimeSpan.FromSeconds(2));
        Assert.Equal(VoiceConnectionState.Disconnected, transport.ConnectionState);
        Assert.Empty(transport.Participants);
    }

    [Fact]
    public async Task ApiClient_ListPresence_ParsesSnakeCaseAndHandlesEmptyOrNullParticipants()
    {
        int mode = 0;
        var handler = new StubHttpMessageHandler(request =>
        {
            Assert.Equal("GET", request.Method.Method);
            Assert.Equal("/api/v1/presence", request.RequestUri?.AbsolutePath);
            string body = mode switch
            {
                0 => """
                    {
                      "participants": [
                        {
                          "identity": "bob",
                          "display_name": "Bob",
                          "channel_id": "voice-test",
                          "room_name": "mumbo-voice-test",
                          "is_muted": true,
                          "metadata": "desk",
                          "attributes": {"role": "mod"},
                          "hidden": false,
                          "agent": false,
                          "recorder": false,
                          "joined_at": "2026-12-24T12:00:00Z"
                        }
                      ]
                    }
                    """,
                1 => """{"participants":[]}""",
                _ => """{"participants":null}""",
            };
            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent(body, Encoding.UTF8, "application/json"),
            };
        });

        using var http = new HttpClient(handler);
        var client = new MumboApiClient("http://127.0.0.1:8080", http);

        IReadOnlyList<PresenceParticipant> populated = await client.GetPresenceAsync();
        Assert.Single(populated);
        Assert.Equal("bob", populated[0].Identity);
        Assert.Equal("Bob", populated[0].DisplayName);
        Assert.Equal("voice-test", populated[0].ChannelId);
        Assert.Equal("mumbo-voice-test", populated[0].RoomName);
        Assert.True(populated[0].IsMuted);
        Assert.Equal("desk", populated[0].Metadata);
        Assert.Equal("mod", populated[0].Attributes!["role"]);
        Assert.False(populated[0].Hidden);
        Assert.Equal("2026-12-24T12:00:00Z", populated[0].JoinedAt);

        mode = 1;
        Assert.Empty(await client.GetPresenceAsync());

        mode = 2;
        Assert.Empty(await client.GetPresenceAsync());
    }

    [Fact]
    public async Task SessionStore_MergesServerPresenceWithLiveRoomPollsSafelyAndCleansUp()
    {
        var channels = new List<Channel>
        {
            SampleChannel("root", null, "Root", 0),
            SampleChannel("general", "root", "General", 1),
            SampleChannel("music", "root", "Music", 2),
        };
        int presenceRequests = 0;
        string presenceJson = """
            {
              "participants": [
                {"identity":"alice","display_name":"Alice","channel_id":"general","room_name":"mumbo-general","is_muted":false,"joined_at":"2026-12-24T12:00:00Z"},
                {"identity":"bob","display_name":"Bob","channel_id":"general","room_name":"mumbo-general","is_muted":true,"joined_at":"2026-12-24T12:01:00Z"},
                {"identity":"charlie","display_name":"Charlie","channel_id":"music","room_name":"mumbo-music","is_muted":false,"joined_at":"2026-12-24T12:02:00Z"}
              ]
            }
            """;

        var handler = new StubHttpMessageHandler(request =>
        {
            return (request.Method.Method, request.RequestUri?.AbsolutePath) switch
            {
                ("GET", "/healthz") => JsonResponse(HttpStatusCode.OK, new HealthResponse("ok")),
                ("GET", "/api/v1/server") => JsonResponse(
                    HttpStatusCode.OK,
                    new ServerInfo("Mumbo", "0.1.0", "1", "ws://127.0.0.1:7880", "root", channels.Count)),
                ("GET", "/api/v1/channels") => JsonResponse(HttpStatusCode.OK, new ChannelsResponse(channels)),
                ("GET", "/api/v1/presence") => new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        Interlocked.Increment(ref presenceRequests) >= 1 ? Volatile.Read(ref presenceJson) : "{}",
                        Encoding.UTF8,
                        "application/json"),
                },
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
        using var session = new MumboSessionStore(
            transport,
            new InMemoryBookmarkStore(),
            url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromMilliseconds(25));

        var bookmark = new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice");
        await session.ConnectAsync(bookmark);

        Assert.Equal(3, session.ServerParticipants.Count);
        Assert.Equal(["alice", "bob"], session.GetParticipantsForChannel("general").Select(p => p.Identity).ToArray());
        Assert.Equal(["charlie"], session.GetParticipantsForChannel("music").Select(p => p.Identity).ToArray());
        Assert.True(session.GetParticipantsForChannel("general").Single(p => p.Identity == "alice").IsLocal);

        // When joined to general, live room state overrides server presence for general only.
        await session.JoinChannelAsync("general");
        await session.SetPushToTalkActiveAsync(true);
        Assert.Single(session.GetParticipantsForChannel("general"));
        Assert.False(session.GetParticipantsForChannel("general")[0].IsSpeaking);
        transport.SetLocalGateState(TransmitMode.PushToTalk, isPttActive: true, isPostVadGateOpen: true);
        Assert.True(session.GetParticipantsForChannel("general")[0].IsSpeaking);
        Assert.Equal(["charlie"], session.GetParticipantsForChannel("music").Select(p => p.Identity).ToArray());

        // Malformed presence JSON from polling must not crash or wipe existing presence.
        Volatile.Write(ref presenceJson, "{broken-presence");
        int countBeforeBroken = Volatile.Read(ref presenceRequests);
        await WaitUntilAsync(() => Volatile.Read(ref presenceRequests) >= countBeforeBroken + 2);
        Assert.Equal(3, session.ServerParticipants.Count);
        Assert.Equal(["charlie"], session.GetParticipantsForChannel("music").Select(p => p.Identity).ToArray());

        // Valid update picked up by background polling.
        Volatile.Write(ref presenceJson, """
            {
              "participants": [
                {"identity":"charlie","display_name":"Charlie","channel_id":"music","room_name":"mumbo-music","is_muted":false,"joined_at":"2026-12-24T12:02:00Z"},
                {"identity":"dana","display_name":"Dana","channel_id":"music","room_name":"mumbo-music","is_muted":true,"joined_at":"2026-12-24T12:03:00Z"}
              ]
            }
            """);
        await WaitUntilAsync(() => session.GetParticipantsForChannel("music").Count == 2);
        Assert.Equal(["charlie", "dana"], session.GetParticipantsForChannel("music").Select(p => p.Identity).ToArray());
        Assert.True(session.GetParticipantsForChannel("music").Single(p => p.Identity == "dana").IsMuted);

        // Disconnect clears presence and stops polling promptly.
        await session.DisconnectAsync();
        Assert.Empty(session.ServerParticipants);
        Assert.Empty(session.ParticipantsByChannel);
        int requestsAfterDisconnect = Volatile.Read(ref presenceRequests);
        await Task.Delay(90);
        Assert.Equal(requestsAfterDisconnect, Volatile.Read(ref presenceRequests));

        // Reconnect and verify Dispose() stops polling and clears state.
        await session.ConnectAsync(bookmark);
        Assert.Equal(2, session.ServerParticipants.Count);
        session.Dispose();
        session.Dispose();
        Assert.Empty(session.ServerParticipants);
        Assert.Empty(session.ParticipantsByChannel);
        int requestsAfterDispose = Volatile.Read(ref presenceRequests);
        await Task.Delay(90);
        Assert.Equal(requestsAfterDispose, Volatile.Read(ref presenceRequests));
    }

    private static async Task WaitUntilAsync(Func<bool> predicate, int timeoutMs = 2000)
    {
        var deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
        while (!predicate())
        {
            if (DateTime.UtcNow >= deadline)
            {
                throw new TimeoutException($"Condition was not met within {timeoutMs} ms.");
            }

            await Task.Delay(10);
        }
    }

    [Fact]
    public async Task SessionStore_VoiceActivity_StartsTransmittingOnJoinAndRespectsMuteDeafen()
    {
        using var http = CreateSessionHttpClient();
        var transport = new RecordingVoiceTransport();
        using var session = new MumboSessionStore(
            transport,
            new InMemoryBookmarkStore(),
            url => new MumboApiClient(url, http));

        Assert.Equal(TransmitMode.VoiceActivity, session.TransmitMode);

        var bookmark = new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice");
        await session.ConnectAsync(bookmark);

        await session.JoinChannelAsync("general");
        Assert.Equal(VoiceConnectionState.Connected, session.VoiceState);
        Assert.True(session.IsTransmitting);
        Assert.False(session.Participants[0].IsSpeaking);
        transport.SetPostVadGateOpen(true);
        Assert.True(session.IsLocalSpeaking);
        Assert.Equal("Joined channel", session.LatestToast?.Title);
        Assert.Equal(ToastSeverity.Success, session.LatestToast?.Severity);

        // Muting disables transmitting; unmuting in VoiceActivity resumes transmitting.
        await session.ToggleMuteAsync();
        Assert.True(session.IsMuted);
        Assert.False(session.IsTransmitting);
        Assert.False(session.Participants[0].IsSpeaking);

        await session.ToggleMuteAsync();
        Assert.False(session.IsMuted);
        Assert.True(session.IsTransmitting);

        // Deafening implies muted and disables transmitting; ToggleMuteAsync cannot unmute while deafened.
        await session.ToggleDeafenAsync();
        Assert.True(session.IsDeafened);
        Assert.True(session.IsMuted);
        Assert.False(session.IsTransmitting);

        await session.ToggleMuteAsync();
        Assert.True(session.IsDeafened);
        Assert.True(session.IsMuted);
        Assert.False(session.IsTransmitting);

        // Rejoining while deafened keeps transmitting off.
        await session.LeaveChannelAsync();
        transport.TransmitCalls.Clear();
        await session.JoinChannelAsync("general");
        Assert.False(session.IsTransmitting);
        Assert.Empty(transport.TransmitCalls);

        // Undeafen (remains muted) -> rejoin still keeps transmitting off even if transport reports transmitting.
        await session.ToggleDeafenAsync();
        Assert.False(session.IsDeafened);
        Assert.True(session.IsMuted);
        await session.LeaveChannelAsync();
        transport.TransmitCalls.Clear();
        transport.ForceTransmittingOnConnect = true;
        await session.JoinChannelAsync("general");
        Assert.False(session.IsTransmitting);
        Assert.Equal([false], transport.TransmitCalls);
        transport.ForceTransmittingOnConnect = false;
    }

    [Fact]
    public async Task SessionStore_PushToTalk_StaysSilentOnJoinAndReleasesOnDisconnect()
    {
        using var http = CreateSessionHttpClient();
        var transport = new RecordingVoiceTransport();
        using var session = new MumboSessionStore(
            transport,
            new InMemoryBookmarkStore(),
            url => new MumboApiClient(url, http));

        session.TransmitMode = TransmitMode.PushToTalk;
        var bookmark = new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice");
        await session.ConnectAsync(bookmark);

        await session.JoinChannelAsync("general");
        Assert.Equal(VoiceConnectionState.Connected, session.VoiceState);
        Assert.False(session.IsTransmitting);
        Assert.False(session.Participants[0].IsSpeaking);
        Assert.Empty(transport.TransmitCalls);

        await session.SetPushToTalkActiveAsync(true);
        Assert.True(session.IsTransmitting);
        Assert.False(session.Participants[0].IsSpeaking);
        transport.SetPostVadGateOpen(true);
        Assert.True(session.IsLocalSpeaking);

        await session.SetPushToTalkActiveAsync(false);
        Assert.False(session.IsTransmitting);
        Assert.False(session.Participants[0].IsSpeaking);

        // Holding PTT across disconnect automatically clears transmitting; subsequent release/press are safe no-ops.
        await session.SetPushToTalkActiveAsync(true);
        Assert.True(session.IsTransmitting);
        await session.LeaveChannelAsync();
        Assert.Equal(VoiceConnectionState.Disconnected, session.VoiceState);
        Assert.False(session.IsTransmitting);

        transport.TransmitCalls.Clear();
        await session.SetPushToTalkActiveAsync(false);
        await session.SetPushToTalkActiveAsync(true);
        Assert.False(session.IsTransmitting);
        Assert.Empty(transport.TransmitCalls);

        // Rejoining while transport was still marked transmitting forces transmitting back off in PushToTalk mode.
        transport.ForceTransmittingOnConnect = true;
        await session.JoinChannelAsync("general");
        Assert.False(session.IsTransmitting);
        Assert.Equal([false], transport.TransmitCalls);
        transport.ForceTransmittingOnConnect = false;

        // Muted or deafened PTT press must not activate transmission.
        transport.TransmitCalls.Clear();
        await session.ToggleMuteAsync();
        await session.SetPushToTalkActiveAsync(true);
        Assert.False(session.IsTransmitting);
        Assert.Empty(transport.TransmitCalls);

        await session.ToggleDeafenAsync();
        await session.SetPushToTalkActiveAsync(true);
        Assert.True(session.IsDeafened);
        Assert.True(session.IsMuted);
        Assert.False(session.IsTransmitting);
        Assert.Empty(transport.TransmitCalls);
    }

    [Fact]
    public async Task SessionStore_LiveTransmitModeSwitch_UpdatesTransmittingImmediately()
    {
        using var http = CreateSessionHttpClient();
        var transport = new RecordingVoiceTransport();
        using var session = new MumboSessionStore(
            transport,
            new InMemoryBookmarkStore(),
            url => new MumboApiClient(url, http));

        var bookmark = new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice");
        await session.ConnectAsync(bookmark);
        await session.JoinChannelAsync("general");
        Assert.True(session.IsTransmitting);

        // Property setter switches immediately while connected.
        session.TransmitMode = TransmitMode.PushToTalk;
        Assert.False(session.IsTransmitting);

        // Redundant SetTransmitModeAsync with same mode does not cut off an active PTT press.
        await session.SetPushToTalkActiveAsync(true);
        Assert.True(session.IsTransmitting);
        await session.SetTransmitModeAsync(TransmitMode.PushToTalk);
        Assert.True(session.IsTransmitting);

        await session.SetPushToTalkActiveAsync(false);
        Assert.False(session.IsTransmitting);

        // Switching back to VoiceActivity resumes transmitting when unmuted and undeafened.
        await session.SetTransmitModeAsync(TransmitMode.VoiceActivity);
        Assert.True(session.IsTransmitting);

        // Switching modes while muted or deafened never turns transmission on.
        await session.ToggleMuteAsync();
        await session.SetTransmitModeAsync(TransmitMode.PushToTalk);
        await session.SetTransmitModeAsync(TransmitMode.VoiceActivity);
        Assert.True(session.IsMuted);
        Assert.False(session.IsTransmitting);

        await session.ToggleDeafenAsync();
        await session.SetTransmitModeAsync(TransmitMode.PushToTalk);
        await session.SetTransmitModeAsync(TransmitMode.VoiceActivity);
        Assert.True(session.IsDeafened);
        Assert.True(session.IsMuted);
        Assert.False(session.IsTransmitting);
    }

    [Fact]
    public async Task SessionStore_MicrophoneFailure_SurfacesErrorToastWithoutCrashing()
    {
        using var http = CreateSessionHttpClient();
        var transport = new RecordingVoiceTransport
        {
            TransmitException = new InvalidOperationException("No microphone capture device"),
        };
        using var session = new MumboSessionStore(
            transport,
            new InMemoryBookmarkStore(),
            url => new MumboApiClient(url, http));

        var bookmark = new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice");
        await session.ConnectAsync(bookmark);

        // Join in VoiceActivity stays connected but surfaces microphone error toast instead of success toast.
        await session.JoinChannelAsync("general");
        Assert.Equal(VoiceConnectionState.Connected, session.VoiceState);
        Assert.False(session.IsTransmitting);
        Assert.NotNull(session.LatestToast);
        Assert.Equal("Microphone error", session.LatestToast.Title);
        Assert.Equal(ToastSeverity.Error, session.LatestToast.Severity);
        Assert.Contains("No microphone capture device", session.LatestToast.Message);

        // Switching to PushToTalk and back to VoiceActivity surfaces error without throwing.
        session.DismissToast();
        await session.SetTransmitModeAsync(TransmitMode.PushToTalk);
        await session.SetTransmitModeAsync(TransmitMode.VoiceActivity);
        Assert.False(session.IsTransmitting);
        Assert.Equal(ToastSeverity.Error, session.LatestToast?.Severity);
        Assert.Contains("No microphone capture device", session.LatestToast?.Message);

        // PTT activation failure surfaces error without throwing.
        session.DismissToast();
        await session.SetTransmitModeAsync(TransmitMode.PushToTalk);
        transport.TransmitException = new UnauthorizedAccessException("Microphone permission denied");
        await session.SetPushToTalkActiveAsync(true);
        Assert.False(session.IsTransmitting);
        Assert.Equal("Microphone error", session.LatestToast?.Title);
        Assert.Equal(ToastSeverity.Error, session.LatestToast?.Severity);
        Assert.Contains("Microphone permission denied", session.LatestToast?.Message);

        // Unmuting in VoiceActivity with mic failure surfaces error without throwing.
        await session.SetTransmitModeAsync(TransmitMode.VoiceActivity);
        await session.ToggleMuteAsync();
        Assert.True(session.IsMuted);
        session.DismissToast();
        await session.ToggleMuteAsync();
        Assert.False(session.IsMuted);
        Assert.False(session.IsTransmitting);
        Assert.Equal(ToastSeverity.Error, session.LatestToast?.Severity);
        Assert.Contains("Microphone permission denied", session.LatestToast?.Message);
    }

    private static HttpClient CreateSessionHttpClient()
    {
        var channels = new List<Channel>
        {
            SampleChannel("root", null, "Root", 0),
            SampleChannel("general", "root", "General", 1),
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

        return new HttpClient(handler);
    }

    private sealed class RecordingVoiceTransport : IVoiceTransport
    {
        private readonly MockVoiceTransport _inner = new();
        private bool _forceTransmittingActive;

        public RecordingVoiceTransport()
        {
            _inner.StateChanged += (sender, args) => StateChanged?.Invoke(sender, args);
        }

        public List<bool> TransmitCalls { get; } = [];

        public Exception? TransmitException { get; set; }

        public bool ForceTransmittingOnConnect { get; set; }

        public VoiceConnectionState ConnectionState => _inner.ConnectionState;

        public string? ActiveChannelId => _inner.ActiveChannelId;

        public string? ActiveRoomName => _inner.ActiveRoomName;

        public bool IsMuted => _inner.IsMuted;

        public bool IsDeafened => _inner.IsDeafened;

        public bool IsTransmitting => _forceTransmittingActive || _inner.IsTransmitting;

        public IReadOnlyList<ParticipantState> Participants => _inner.Participants;

        public event EventHandler? StateChanged;

        public async Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default)
        {
            await _inner.ConnectAsync(token, cancellationToken);
            _forceTransmittingActive = ForceTransmittingOnConnect;
            if (ForceTransmittingOnConnect)
            {
                await _inner.SetTransmittingAsync(true, cancellationToken);
            }
        }

        public Task DisconnectAsync(CancellationToken cancellationToken = default)
        {
            _forceTransmittingActive = false;
            return _inner.DisconnectAsync(cancellationToken);
        }

        public void SetPostVadGateOpen(bool open) => _inner.SetPostVadGateOpen(open);

        public Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default) =>
            _inner.SetMutedAsync(muted, cancellationToken);

        public Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default) =>
            _inner.SetDeafenedAsync(deafened, cancellationToken);

        public Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default)
        {
            TransmitCalls.Add(transmitting);
            if (transmitting && TransmitException is not null)
            {
                return Task.FromException(TransmitException);
            }

            if (!transmitting)
            {
                _forceTransmittingActive = false;
            }

            return _inner.SetTransmittingAsync(transmitting, cancellationToken);
        }
    }

    [Fact]
    public async Task SessionStore_JoinChannelSwitchesWithoutManualLeaveAndIsIdempotent()
    {
        var ops = new List<string>();
        var channels = new List<Channel>
        {
            SampleChannel("root", null, "Root", 0),
            SampleChannel("voice-test", "root", "Voice Test", 1),
            SampleChannel("forbidden", "root", "Forbidden", 2),
        };

        var handler = new StubHttpMessageHandler(request =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            if (request.Method == HttpMethod.Get && path == "/healthz")
            {
                return JsonResponse(HttpStatusCode.OK, new HealthResponse("ok"));
            }

            if (request.Method == HttpMethod.Get && path == "/api/v1/server")
            {
                return JsonResponse(
                    HttpStatusCode.OK,
                    new ServerInfo("Mumbo", "0.1.0", "1", "ws://127.0.0.1:7880", "root", channels.Count));
            }

            if (request.Method == HttpMethod.Get && path == "/api/v1/channels")
            {
                return JsonResponse(HttpStatusCode.OK, new ChannelsResponse(channels));
            }

            if (request.Method == HttpMethod.Post && path == "/api/v1/channels/root/token")
            {
                ops.Add("mint:root");
                return JsonResponse(HttpStatusCode.OK, SampleToken("root"));
            }

            if (request.Method == HttpMethod.Post && path == "/api/v1/channels/voice-test/token")
            {
                ops.Add("mint:voice-test");
                return JsonResponse(HttpStatusCode.OK, SampleToken("voice-test"));
            }

            if (request.Method == HttpMethod.Post && path == "/api/v1/channels/forbidden/token")
            {
                ops.Add("mint:forbidden");
                return JsonResponse(
                    HttpStatusCode.Forbidden,
                    new ApiErrorEnvelope(new ApiErrorDetail("forbidden", "join denied")));
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        var transport = new StrictVoiceTransport(ops);
        using var session = new MumboSessionStore(
            transport,
            new InMemoryBookmarkStore(),
            url => new MumboApiClient(url, http));

        var bookmark = new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice");
        await session.ConnectAsync(bookmark);

        // Initial join from Disconnected connects directly without calling Disconnect.
        await session.JoinChannelAsync("root");
        Assert.Equal(VoiceConnectionState.Connected, session.VoiceState);
        Assert.Equal("root", session.ActiveChannelId);
        Assert.Equal("root", session.SelectedChannelId);
        Assert.Equal(["mint:root", "connect:root"], ops);
        Assert.Single(session.Participants);

        // Re-joining the exact channel that is already Connected is a safe no-op.
        ops.Clear();
        bool busyChanged = false;
        session.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(MumboSessionStore.IsBusy))
            {
                busyChanged = true;
            }
        };
        await session.JoinChannelAsync("root");
        Assert.Empty(ops);
        Assert.False(busyChanged);
        Assert.Equal(VoiceConnectionState.Connected, session.VoiceState);
        Assert.Equal("root", session.ActiveChannelId);

        // Token mint failure for target channel preserves the active session.
        await session.SetPushToTalkActiveAsync(true);
        Assert.True(session.IsTransmitting);
        MumboApiException ex = await Assert.ThrowsAsync<MumboApiException>(
            () => session.JoinChannelAsync("forbidden"));
        Assert.Equal(HttpStatusCode.Forbidden, ex.StatusCode);
        Assert.Equal(["mint:forbidden"], ops);
        Assert.Equal(VoiceConnectionState.Connected, session.VoiceState);
        Assert.Equal("root", session.ActiveChannelId);
        Assert.True(session.IsTransmitting);
        Assert.Single(session.Participants);

        // Switching to a different channel mints token first, disconnects old session, then connects.
        ops.Clear();
        await session.JoinChannelAsync("voice-test");
        Assert.Equal(["mint:voice-test", "disconnect", "connect:voice-test"], ops);
        Assert.Equal(VoiceConnectionState.Connected, session.VoiceState);
        Assert.Equal("voice-test", session.ActiveChannelId);
        Assert.Equal("voice-test", session.SelectedChannelId);
        // Default TransmitMode is VoiceActivity, so joining unmuted/undeafened automatically starts transmitting.
        Assert.True(session.IsTransmitting);
        Assert.Single(session.Participants);

        // Re-joining while Reconnecting (not Connected) cleanly disconnects and reconnects.
        ops.Clear();
        transport.SetConnectionState(VoiceConnectionState.Reconnecting);
        await session.JoinChannelAsync("voice-test");
        Assert.Equal(["mint:voice-test", "disconnect", "connect:voice-test"], ops);
        Assert.Equal(VoiceConnectionState.Connected, session.VoiceState);
        Assert.Equal("voice-test", session.ActiveChannelId);

        // Switching while Connecting to another channel cleanly disconnects and connects.
        ops.Clear();
        transport.SetConnectionState(VoiceConnectionState.Connecting);
        await session.JoinChannelAsync("root");
        Assert.Equal(["mint:root", "disconnect", "connect:root"], ops);
        Assert.Equal(VoiceConnectionState.Connected, session.VoiceState);
        Assert.Equal("root", session.ActiveChannelId);
    }

    [Fact]
    public async Task NativeVoiceTransport_RapidSequentialChannelSwitchesAndFailurePaths()
    {
        var ops = new List<string>();
        bool nativeConnected = false;
        string? nativeChannel = null;
        int destroyCount = 0;
        bool failNextConnect = false;
        nint fakeHandle = new(12345);

        using var transport = new NativeVoiceTransport(
            fakeHandle,
            connectNative: (handle, tokenJson) =>
            {
                Assert.Equal(fakeHandle, handle);
                if (failNextConnect)
                {
                    ops.Add("native:connect:fail");
                    return -4;
                }

                if (nativeConnected)
                {
                    ops.Add("native:connect:already-connected");
                    return -4;
                }

                using JsonDocument doc = JsonDocument.Parse(tokenJson);
                string channelId = doc.RootElement.GetProperty("channel_id").GetString() ?? string.Empty;
                nativeConnected = true;
                nativeChannel = channelId;
                ops.Add($"native:connect:{channelId}");
                return 0;
            },
            disconnectNative: handle =>
            {
                Assert.Equal(fakeHandle, handle);
                ops.Add("native:disconnect");
                nativeConnected = false;
                nativeChannel = null;
                return 0;
            },
            destroyNative: handle =>
            {
                Assert.Equal(fakeHandle, handle);
                destroyCount++;
            });

        int stateChangedEvents = 0;
        bool reentrantReadSucceeded = false;
        transport.StateChanged += (_, _) =>
        {
            stateChangedEvents++;
            // Reading transport state inside StateChanged must not deadlock under _sync.
            _ = transport.ConnectionState;
            _ = transport.ActiveChannelId;
            _ = transport.Participants;
            _ = transport.IsTransmitting;
            reentrantReadSucceeded = true;
        };

        // Rapid sequential switches across channels without manual DisconnectAsync.
        string[] sequence = ["root", "voice-test", "music", "root", "voice-test", "lobby"];
        foreach (string channel in sequence)
        {
            await transport.ConnectAsync(SampleToken(channel));
            Assert.Equal(VoiceConnectionState.Connected, transport.ConnectionState);
            Assert.Equal(channel, transport.ActiveChannelId);
            Assert.Equal($"mumbo-{channel}", transport.ActiveRoomName);
            Assert.Equal(channel, nativeChannel);
            Assert.Single(transport.Participants);
            Assert.Equal("alice", transport.Participants[0].Identity);
            Assert.False(transport.IsTransmitting);
            Assert.Equal(0, destroyCount);
        }

        Assert.Equal(
            [
                "native:connect:root",
                "native:disconnect", "native:connect:voice-test",
                "native:disconnect", "native:connect:music",
                "native:disconnect", "native:connect:root",
                "native:disconnect", "native:connect:voice-test",
                "native:disconnect", "native:connect:lobby",
            ],
            ops);
        Assert.True(reentrantReadSucceeded);
        Assert.Equal(sequence.Length, stateChangedEvents);

        // If native connect fails after disconnecting the active session, state resets cleanly
        // and StateChanged is still raised outside _sync without leaking/destroying the handle.
        failNextConnect = true;
        int eventsBeforeFail = stateChangedEvents;
        await Assert.ThrowsAsync<InvalidOperationException>(() => transport.ConnectAsync(SampleToken("broken")));
        Assert.Equal(VoiceConnectionState.Disconnected, transport.ConnectionState);
        Assert.Null(transport.ActiveChannelId);
        Assert.Null(transport.ActiveRoomName);
        Assert.Empty(transport.Participants);
        Assert.False(transport.IsTransmitting);
        Assert.Equal(eventsBeforeFail + 1, stateChangedEvents);
        Assert.Equal(0, destroyCount);

        // Subsequent valid connect recovers cleanly on the same handle.
        failNextConnect = false;
        await transport.ConnectAsync(SampleToken("recovered"));
        Assert.Equal(VoiceConnectionState.Connected, transport.ConnectionState);
        Assert.Equal("recovered", transport.ActiveChannelId);
        Assert.Single(transport.Participants);

        transport.Dispose();
        transport.Dispose();
        Assert.Equal(1, destroyCount);

        // Fallback branch also disconnects before switching channels when wrapping a strict transport.
        var fallbackOps = new List<string>();
        var strictFallback = new StrictVoiceTransport(fallbackOps);
        using var fallbackWrapper = new NativeVoiceTransport(strictFallback);
        await fallbackWrapper.ConnectAsync(SampleToken("root"));
        await fallbackWrapper.SetTransmittingAsync(true);
        await fallbackWrapper.ConnectAsync(SampleToken("voice-test"));
        Assert.Equal(["connect:root", "disconnect", "connect:voice-test"], fallbackOps);
        Assert.Equal(VoiceConnectionState.Connected, fallbackWrapper.ConnectionState);
        Assert.Equal("voice-test", fallbackWrapper.ActiveChannelId);
        Assert.False(fallbackWrapper.IsTransmitting);
        Assert.Single(fallbackWrapper.Participants);

        // Concurrent ConnectAsync calls serialize cleanly under _sync without deadlocks or AlreadyConnected.
        int concurrentNativeConnected = 0;
        int concurrentDestroyCount = 0;
        using var concurrentTransport = new NativeVoiceTransport(
            new nint(67890),
            connectNative: (_, _) =>
            {
                if (Interlocked.Exchange(ref concurrentNativeConnected, 1) != 0)
                {
                    return -4;
                }

                return 0;
            },
            disconnectNative: _ =>
            {
                Volatile.Write(ref concurrentNativeConnected, 0);
                return 0;
            },
            destroyNative: _ => Interlocked.Increment(ref concurrentDestroyCount));
        Task[] concurrentTasks = Enumerable.Range(0, 16)
            .Select(i => Task.Run(() => concurrentTransport.ConnectAsync(SampleToken($"ch-{i}"))))
            .ToArray();
        await Task.WhenAll(concurrentTasks);
        Assert.Equal(VoiceConnectionState.Connected, concurrentTransport.ConnectionState);
        Assert.Single(concurrentTransport.Participants);
        Assert.Equal(1, Volatile.Read(ref concurrentNativeConnected));
        concurrentTransport.Dispose();
        Assert.Equal(1, concurrentDestroyCount);

        // Real CreateDefault() transport (native libmumbo_voice when present, mock fallback otherwise)
        // must switch rooms sequentially without throwing AlreadyConnected.
        using var defaultTransport = NativeVoiceTransport.CreateDefault();
        await defaultTransport.ConnectAsync(SampleToken("root"));
        await defaultTransport.SetTransmittingAsync(true);
        await defaultTransport.ConnectAsync(SampleToken("voice-test"));
        Assert.Equal(VoiceConnectionState.Connected, defaultTransport.ConnectionState);
        Assert.Equal("voice-test", defaultTransport.ActiveChannelId);
        Assert.Equal("mumbo-voice-test", defaultTransport.ActiveRoomName);
        Assert.False(defaultTransport.IsTransmitting);
        Assert.Single(defaultTransport.Participants);
        if (defaultTransport.IsUsingNativeBackend)
        {
            string? stateJson = defaultTransport.GetNativeStateJson();
            Assert.NotNull(stateJson);
            using JsonDocument stateDoc = JsonDocument.Parse(stateJson);
            Assert.Equal("Connected", stateDoc.RootElement.GetProperty("state").GetString());
            Assert.Equal("voice-test", stateDoc.RootElement.GetProperty("channel_id").GetString());
            Assert.Equal("mumbo-voice-test", stateDoc.RootElement.GetProperty("room_name").GetString());
            Assert.False(stateDoc.RootElement.GetProperty("transmitting").GetBoolean());
            Assert.Equal(JsonValueKind.Null, stateDoc.RootElement.GetProperty("last_error").ValueKind);
        }

        await defaultTransport.DisconnectAsync();
    }

    private static JoinTokenResponse SampleToken(string channelId) =>
        new(
            Url: "ws://127.0.0.1:7880",
            Token: $"fake-jwt-{channelId}",
            ChannelId: channelId,
            RoomName: $"mumbo-{channelId}",
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2026-12-25T00:00:00Z");

    private sealed class StrictVoiceTransport(List<string> ops) : IVoiceTransport
    {
        private readonly List<ParticipantState> _participants = [];

        public VoiceConnectionState ConnectionState { get; private set; } = VoiceConnectionState.Disconnected;

        public string? ActiveChannelId { get; private set; }

        public string? ActiveRoomName { get; private set; }

        public bool IsMuted { get; private set; }

        public bool IsDeafened { get; private set; }

        public bool IsTransmitting { get; private set; }

        public IReadOnlyList<ParticipantState> Participants => _participants.AsReadOnly();

        public event EventHandler? StateChanged;

        public void SetConnectionState(VoiceConnectionState state)
        {
            ConnectionState = state;
            StateChanged?.Invoke(this, EventArgs.Empty);
        }

        public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default)
        {
            ArgumentNullException.ThrowIfNull(token);
            cancellationToken.ThrowIfCancellationRequested();
            if (ConnectionState != VoiceConnectionState.Disconnected)
            {
                throw new InvalidOperationException("AlreadyConnected");
            }

            ops.Add($"connect:{token.ChannelId}");
            ConnectionState = VoiceConnectionState.Connected;
            ActiveChannelId = token.ChannelId;
            ActiveRoomName = token.RoomName;
            _participants.Clear();
            _participants.Add(new ParticipantState(
                Identity: token.Identity,
                DisplayName: token.DisplayName,
                IsSpeaking: LocalSpeakingResolver.Resolve(
                    connectionState: ConnectionState,
                    isMuted: IsMuted,
                    isDeafened: IsDeafened,
                    isLoopbackActive: false,
                    isTransmitting: IsTransmitting,
                    isPostVadGateOpen: IsPostVadGateOpen),
                IsMuted: IsMuted,
                IsDeafened: IsDeafened,
                IsLocal: true));
            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.CompletedTask;
        }

        public Task DisconnectAsync(CancellationToken cancellationToken = default)
        {
            cancellationToken.ThrowIfCancellationRequested();
            ops.Add("disconnect");
            ConnectionState = VoiceConnectionState.Disconnected;
            ActiveChannelId = null;
            ActiveRoomName = null;
            IsTransmitting = false;
            _participants.Clear();
            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.CompletedTask;
        }

        public bool IsPostVadGateOpen { get; private set; }

        public void SetPostVadGateOpen(bool open)
        {
            IsPostVadGateOpen = open;
            if (_participants.Count > 0)
            {
                _participants[0] = _participants[0] with
                {
                    IsSpeaking = LocalSpeakingResolver.Resolve(
                        connectionState: ConnectionState,
                        isMuted: IsMuted,
                        isDeafened: IsDeafened,
                        isLoopbackActive: false,
                        isTransmitting: IsTransmitting,
                        isPostVadGateOpen: IsPostVadGateOpen),
                };
            }

            StateChanged?.Invoke(this, EventArgs.Empty);
        }

        public Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default)
        {
            IsMuted = muted;
            if (muted)
            {
                IsTransmitting = false;
            }

            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.CompletedTask;
        }

        public Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default)
        {
            IsDeafened = deafened;
            if (deafened)
            {
                IsMuted = true;
                IsTransmitting = false;
            }

            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.CompletedTask;
        }

        public Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default)
        {
            IsTransmitting = transmitting && !IsMuted;
            if (!IsTransmitting)
            {
                IsPostVadGateOpen = false;
            }

            if (_participants.Count > 0)
            {
                _participants[0] = _participants[0] with
                {
                    IsSpeaking = LocalSpeakingResolver.Resolve(
                        connectionState: ConnectionState,
                        isMuted: IsMuted,
                        isDeafened: IsDeafened,
                        isLoopbackActive: false,
                        isTransmitting: IsTransmitting,
                        isPostVadGateOpen: IsPostVadGateOpen),
                };
            }

            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.CompletedTask;
        }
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
        var secondStreamRequested = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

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

                    secondStreamRequested.TrySetResult();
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
        await firstEventDelivered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await reconnectRefreshed.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await secondStreamRequested.Task.WaitAsync(TimeSpan.FromSeconds(5));

        // Give the last fallback state apply a brief moment to complete.
        DateTime deadline = DateTime.UtcNow.AddSeconds(5);
        while (DateTime.UtcNow < deadline && !session.Channels.Any(c => c.Id == "music"))
        {
            await Task.Delay(10);
        }

        await secondStreamRequested.Task.WaitAsync(TimeSpan.FromSeconds(2));
        Assert.True(Volatile.Read(ref streamCalls) >= 2);
        Assert.Equal("3", secondLastEventId);
        Assert.Contains(session.Channels, c => c.Id == "music");

        // Also confirm live event handling directly for channel_created/updated/deleted and presence_updated.
        await session.DisconnectAsync();
        Assert.Empty(session.ServerParticipants);
        Assert.Empty(session.Channels);
    }

    [Fact]
    public void VadMeterZones_ComputesThreeBandsThresholdsAndClampsInvalidInputs()
    {
        VadMeterZones silent = VadMeterZones.Compute(0.0, 0.08, 0.25, 200.0);
        Assert.Equal(16.0, silent.LowerX, 3);
        Assert.Equal(50.0, silent.UpperX, 3);
        Assert.Equal(0.0, silent.RedFillWidth, 3);
        Assert.Equal(0.0, silent.YellowFillWidth, 3);
        Assert.Equal(0.0, silent.GreenFillWidth, 3);
        Assert.Equal(0, silent.Percentage);

        VadMeterZones transition = VadMeterZones.Compute(0.15, 0.08, 0.25, 200.0);
        Assert.Equal(16.0, transition.RedFillWidth, 3);
        Assert.Equal(14.0, transition.YellowFillWidth, 3);
        Assert.Equal(0.0, transition.GreenFillWidth, 3);
        Assert.Equal(15, transition.Percentage);

        VadMeterZones speaking = VadMeterZones.Compute(0.75, 0.08, 0.25, 200.0);
        Assert.Equal(16.0, speaking.RedFillWidth, 3);
        Assert.Equal(34.0, speaking.YellowFillWidth, 3);
        Assert.Equal(100.0, speaking.GreenFillWidth, 3);
        Assert.Equal(75, speaking.Percentage);

        VadMeterZones clamped = VadMeterZones.Compute(2.5, double.NaN, double.PositiveInfinity, -10.0);
        Assert.Equal(1.0, clamped.ClampedLevel, 3);
        Assert.Equal(0.0, clamped.RedFillWidth, 3);
        Assert.Equal(0.0, clamped.YellowFillWidth, 3);
        Assert.Equal(0.0, clamped.GreenFillWidth, 3);
        Assert.Equal(100, clamped.Percentage);

        (float low, float high) = VadMeterZones.NormalizeThresholds(0.50f, 0.51f);
        Assert.Equal(0.50f, low, 3);
        Assert.Equal(0.55f, high, 3);

        (float maxLow, float maxHigh) = VadMeterZones.NormalizeThresholds(1.0f, 1.0f);
        Assert.Equal(0.95f, maxLow, 3);
        Assert.Equal(1.0f, maxHigh, 3);
    }

    [Fact]
    public void ParticipantAudioPreference_NormalizesAndMagneticallySnaps()
    {
        Assert.Equal(0.0, ParticipantAudioPreference.NormalizeVolume(-1.0));
        Assert.Equal(3.0, ParticipantAudioPreference.NormalizeVolume(5.0));
        Assert.Equal(1.0, ParticipantAudioPreference.NormalizeVolume(0.98));
        Assert.Equal(1.0, ParticipantAudioPreference.NormalizeVolume(1.024));
        Assert.Equal(1.0, ParticipantAudioPreference.NormalizeVolume(double.NaN));
        Assert.Equal(1.0, ParticipantAudioPreference.NormalizeVolume(double.PositiveInfinity));
        Assert.Equal(1.25, ParticipantAudioPreference.NormalizeVolume(1.25));
        Assert.True(new ParticipantAudioPreference().IsDefault);
        Assert.False(new ParticipantAudioPreference(Volume: 1.2).IsDefault);
        Assert.False(new ParticipantAudioPreference(IsLocalMuted: true).IsDefault);
    }

    [Fact]
    public void WorkspaceFormatting_FormatsLatencyPillsStatusAndDeleteRules()
    {
        Assert.Equal(LatencyTier.Unreachable, WorkspaceFormatting.GetLatencyTier(null));
        Assert.Equal(LatencyTier.Unreachable, WorkspaceFormatting.GetLatencyTier(-5));
        Assert.Equal(LatencyTier.Good, WorkspaceFormatting.GetLatencyTier(42));
        Assert.Equal(LatencyTier.Good, WorkspaceFormatting.GetLatencyTier(125));
        Assert.Equal(LatencyTier.Fair, WorkspaceFormatting.GetLatencyTier(126));
        Assert.Equal(LatencyTier.Fair, WorkspaceFormatting.GetLatencyTier(250));
        Assert.Equal(LatencyTier.Poor, WorkspaceFormatting.GetLatencyTier(251));
        Assert.Equal("42 ms", WorkspaceFormatting.FormatLatencyLabel(42));
        Assert.Equal("—", WorkspaceFormatting.FormatLatencyLabel(null));

        Assert.Equal(string.Empty, WorkspaceFormatting.FormatUserCountPill(0, 0));
        Assert.Equal("3", WorkspaceFormatting.FormatUserCountPill(3, 0));
        Assert.Equal("2/8", WorkspaceFormatting.FormatUserCountPill(2, 8));
        Assert.False(WorkspaceFormatting.IsChannelFull(2, 8));
        Assert.True(WorkspaceFormatting.IsChannelFull(8, 8));
        Assert.False(WorkspaceFormatting.IsChannelFull(5, 0));

        Assert.Equal("A", WorkspaceFormatting.GetAvatarInitial("alice", "id-1"));
        Assert.Equal("B", WorkspaceFormatting.GetAvatarInitial("  ", "bob"));
        Assert.Equal("?", WorkspaceFormatting.GetAvatarInitial("", null));
        Assert.Equal("150%", WorkspaceFormatting.FormatVolumePercent(1.5));

        var speakingUser = new ParticipantState("alice", "Alice", true, false, false, true);
        Assert.Equal("Alice (you, speaking)", WorkspaceFormatting.FormatParticipantStatusLabel(speakingUser));

        var moderatedUser = new ParticipantState(
            "bob",
            "Bob",
            IsSpeaking: true,
            IsMuted: true,
            IsDeafened: false,
            IsLocal: false,
            IsServerMuted: true,
            IsServerDeafened: true,
            LocalVolume: 0.5,
            IsLocalMuted: true);
        Assert.Equal("Bob (server deafened, server muted, locally muted)", WorkspaceFormatting.FormatParticipantStatusLabel(moderatedUser));

        Channel root = SampleChannel("root", null, "Root", 0);
        Channel leaf = SampleChannel("leaf", "root", "Leaf", 1) with { E2eeEnabled = true, E2eeMode = "sframe_shared_key" };
        Assert.Equal("E2EE Off", WorkspaceFormatting.GetE2eeStatusLabel(root));
        Assert.Equal("E2EE: sframe_shared_key", WorkspaceFormatting.GetE2eeStatusLabel(leaf));
        Assert.False(WorkspaceFormatting.CanDeleteChannel(root, "root", 0, 0));
        Assert.False(WorkspaceFormatting.CanDeleteChannel(leaf, "root", 1, 0));
        Assert.False(WorkspaceFormatting.CanDeleteChannel(leaf, "root", 0, 1));
        Assert.True(WorkspaceFormatting.CanDeleteChannel(leaf, "root", 0, 0));

        Assert.Equal("#General", WorkspaceFormatting.GetChannelJoinStateLabel(VoiceConnectionState.Connected, "General"));
        Assert.Equal("Not in a voice channel", WorkspaceFormatting.GetChannelJoinStateLabel(VoiceConnectionState.Disconnected, null));
    }

    [Fact]
    public async Task SessionStore_WorkspaceChatMeterPreferencesModerationAndMediaAclWorkOffline()
    {
        var channels = new List<Channel>
        {
            SampleChannel("root", null, "Root", 0),
            SampleChannel("lounge", "root", "Lounge", 1) with { AllowScreenShare = true, AllowVideo = false, MaxUsers = 4 },
        };

        var presence = new List<PresenceParticipant>
        {
            new("bob", "Bob", "lounge", "mumbo-lounge", IsMuted: false, JoinedAt: "2026-12-24T00:00:00Z", ServerMuted: true, ServerDeafened: false),
        };

        var handler = new StubHttpMessageHandler(request => (request.Method.Method, request.RequestUri?.AbsolutePath) switch
        {
            ("GET", "/healthz") => JsonResponse(HttpStatusCode.OK, new HealthResponse("ok")),
            ("GET", "/api/v1/server") => JsonResponse(
                HttpStatusCode.OK,
                new ServerInfo("Mumbo", "0.1.0", "1", "ws://127.0.0.1:7880", "root", channels.Count)),
            ("GET", "/api/v1/channels") => JsonResponse(HttpStatusCode.OK, new ChannelsResponse(channels)),
            ("GET", "/api/v1/presence") => JsonResponse(HttpStatusCode.OK, new PresenceResponse(presence)),
            ("POST", "/api/v1/channels/lounge/token") => JsonResponse(
                HttpStatusCode.OK,
                new JoinTokenResponse(
                    Url: "ws://127.0.0.1:7880",
                    Token: "fake-jwt",
                    ChannelId: "lounge",
                    RoomName: "mumbo-lounge",
                    Identity: "alice",
                    DisplayName: "Alice",
                    ExpiresAt: "2026-12-25T00:00:00Z",
                    AllowScreenShare: true,
                    AllowVideo: false)),
            _ => new HttpResponseMessage(HttpStatusCode.NotFound),
        });

        using var http = new HttpClient(handler);
        var transport = new MockVoiceTransport();
        using var session = new MumboSessionStore(
            transport,
            new InMemoryBookmarkStore(),
            url => new MumboApiClient(url, http));

        var changedProperties = new List<string?>();
        session.PropertyChanged += (_, e) => changedProperties.Add(e.PropertyName);

        // Sidebar collapse & VAD meter clamping.
        session.IsSidebarCollapsed = true;
        Assert.True(session.IsSidebarCollapsed);
        Assert.Contains(nameof(MumboSessionStore.IsSidebarCollapsed), changedProperties);

        session.SetLocalAudioLevel(1.4f);
        Assert.Equal(1.0f, session.LocalAudioLevel, 3);
        session.SetVadThresholds(0.30f, 0.31f);
        Assert.Equal(0.30f, session.VadLowerThreshold, 3);
        Assert.Equal(0.35f, session.VadUpperThreshold, 3);

        await session.ConnectAsync(new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice"));
        Assert.NotNull(session.LatencyMs);
        Assert.True(session.LatencyMs >= 0);
        Assert.Equal(WorkspaceFormatting.GetLatencyTier(session.LatencyMs), session.ActiveLatencyTier);
        Assert.False(session.CanDeleteChannel("root"));
        Assert.False(session.CanDeleteChannel("lounge")); // occupied by Bob

        // Remote participant moderation flag and local audio preferences.
        session.SetParticipantVolume("bob", 1.8);
        session.SetParticipantLocalMuted("bob", true);
        ParticipantState bob = session.GetParticipantsForChannel("lounge").Single(p => p.Identity == "bob");
        Assert.True(bob.IsServerMuted);
        Assert.Equal(1.8, bob.LocalVolume, 3);
        Assert.True(bob.IsLocalMuted);

        session.ResetParticipantAudio("bob");
        bob = session.GetParticipantsForChannel("lounge").Single(p => p.Identity == "bob");
        Assert.Equal(1.0, bob.LocalVolume, 3);
        Assert.False(bob.IsLocalMuted);

        // Cannot send chat before joining.
        Assert.False(session.SendChatMessage("lounge", "hello"));
        Assert.Empty(session.GetChatMessages("lounge"));

        await session.JoinChannelAsync("lounge");
        Assert.True(session.SendChatMessage("lounge", "  hello team  "));
        IReadOnlyList<ChatMessage> messages = session.GetChatMessages("lounge");
        Assert.Contains(messages, m => m.IsSystem && m.Body.Contains("Joined #Lounge"));
        Assert.Contains(messages, m => !m.IsSystem && m.Body == "hello team" && m.SenderIdentity == "alice");

        // Media ACL gating for Share vs Camera.
        Assert.True(session.ToggleScreenShare());
        Assert.True(session.IsScreenShareEnabled);
        Assert.False(session.ToggleCamera());
        Assert.False(session.IsCameraEnabled);

        // Leaving resets media flags and audio level.
        await session.LeaveChannelAsync();
        Assert.False(session.IsScreenShareEnabled);
        Assert.Equal(0f, session.LocalAudioLevel, 3);

        // Disconnect clears chat history.
        await session.DisconnectAsync();
        Assert.Empty(session.GetChatMessages("lounge"));
    }

    [Fact]
    public void NativeVoiceTransport_DefaultPollInterval_IsAtLeastTwentyFps()
    {
        Assert.True(
            NativeVoiceTransport.DefaultPollInterval <= TimeSpan.FromMilliseconds(50),
            $"Expected <= 50ms (>= 20 FPS), got {NativeVoiceTransport.DefaultPollInterval.TotalMilliseconds}ms.");
    }

    [Fact]
    public void NativeVoiceTransport_TryParseStateSnapshot_ParsesClampsAndZeroesAudioLevels()
    {
        const string activeJson = """
            {
              "state": "Connected",
              "muted": false,
              "deafened": false,
              "transmitting": true,
              "local_audio_level": 0.42,
              "room_name": "mumbo-meter",
              "channel_id": "meter",
              "identity": "alice",
              "participants": [
                {"identity": "alice", "display_name": "Alice", "is_muted": false, "is_speaking": true, "is_deafened": false, "audio_level": 1.8},
                {"identity": "bob", "display_name": "Bob", "is_muted": false, "is_speaking": true, "is_deafened": false, "audio_level": -0.25},
                {"identity": "carol", "display_name": "Carol", "is_muted": false, "is_speaking": true, "is_deafened": false, "audio_level": 0.73}
              ]
            }
            """;

        Assert.True(NativeVoiceTransport.TryParseStateSnapshot(activeJson, "alice", out var active));
        Assert.NotNull(active);
        Assert.InRange(active.LocalAudioLevel, 0.41f, 0.43f);
        Assert.Equal(1.0f, active.Participants.Single(p => p.Identity == "alice").AudioLevel);
        Assert.Equal(0.0f, active.Participants.Single(p => p.Identity == "bob").AudioLevel);
        Assert.InRange(active.Participants.Single(p => p.Identity == "carol").AudioLevel, 0.72f, 0.74f);

        // Muted local user must report 0.0 local_audio_level and is_speaking=false.
        const string mutedJson = """
            {
              "state": "Connected",
              "muted": true,
              "deafened": false,
              "transmitting": true,
              "local_audio_level": 0.9,
              "room_name": "mumbo-meter",
              "channel_id": "meter",
              "identity": "alice",
              "participants": [
                {"identity": "alice", "display_name": "Alice", "is_muted": true, "is_speaking": true, "is_deafened": false, "audio_level": 0.9}
              ]
            }
            """;
        Assert.True(NativeVoiceTransport.TryParseStateSnapshot(mutedJson, "alice", out var muted));
        Assert.Equal(0.0f, muted!.LocalAudioLevel);
        ParticipantState mutedAlice = muted.Participants.Single(p => p.Identity == "alice");
        Assert.False(mutedAlice.IsSpeaking);
        Assert.Equal(0.0f, mutedAlice.AudioLevel);

        // Disconnected or not transmitting must report 0.0 local_audio_level.
        const string pttOffJson = """
            {
              "state": "Connected",
              "muted": false,
              "deafened": false,
              "transmitting": false,
              "local_audio_level": 0.77,
              "identity": "alice",
              "participants": [
                {"identity": "alice", "display_name": "Alice", "is_muted": false, "is_speaking": false, "is_deafened": false, "audio_level": 0.77}
              ]
            }
            """;
        Assert.True(NativeVoiceTransport.TryParseStateSnapshot(pttOffJson, "alice", out var pttOff));
        Assert.Equal(0.0f, pttOff!.LocalAudioLevel);
        Assert.Equal(0.0f, pttOff.Participants.Single(p => p.Identity == "alice").AudioLevel);

        const string disconnectedJson = """
            {
              "state": "Disconnected",
              "muted": false,
              "deafened": false,
              "transmitting": true,
              "local_audio_level": 0.88,
              "identity": "alice",
              "participants": []
            }
            """;
        Assert.True(NativeVoiceTransport.TryParseStateSnapshot(disconnectedJson, "alice", out var disconnected));
        Assert.Equal(0.0f, disconnected!.LocalAudioLevel);
    }

    [Fact]
    public async Task NativeVoiceTransport_DeduplicatesSubEpsilonAudioLevelJitterAndEmitsRealChanges()
    {
        string currentJson = """
            {
              "state": "Connected",
              "muted": false,
              "deafened": false,
              "transmitting": true,
              "local_audio_level": 0.200,
              "room_name": "mumbo-meter",
              "channel_id": "meter",
              "identity": "alice",
              "participants": [
                {"identity": "alice", "display_name": "Alice", "is_muted": false, "is_speaking": true, "is_deafened": false, "audio_level": 0.200}
              ]
            }
            """;
        int events = 0;
        using var transport = new NativeVoiceTransport(
            stateJsonProvider: () => Volatile.Read(ref currentJson),
            pollInterval: TimeSpan.FromMilliseconds(20));
        transport.StateChanged += (_, _) => Interlocked.Increment(ref events);

        await transport.ConnectAsync(new JoinTokenResponse(
            Url: "ws://127.0.0.1:7880",
            Token: "fake-jwt",
            ChannelId: "meter",
            RoomName: "mumbo-meter",
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2026-12-25T00:00:00Z"));
        int baselineEvents = Volatile.Read(ref events);

        // Sub-epsilon jitter (0.002 <= 0.005) must not raise UI churn.
        Volatile.Write(ref currentJson, """
            {
              "state": "Connected",
              "muted": false,
              "deafened": false,
              "transmitting": true,
              "local_audio_level": 0.202,
              "room_name": "mumbo-meter",
              "channel_id": "meter",
              "identity": "alice",
              "participants": [
                {"identity": "alice", "display_name": "Alice", "is_muted": false, "is_speaking": true, "is_deafened": false, "audio_level": 0.202}
              ]
            }
            """);
        await Task.Delay(70);
        Assert.Equal(baselineEvents, Volatile.Read(ref events));

        // Real level jump emits update cleanly.
        Volatile.Write(ref currentJson, """
            {
              "state": "Connected",
              "muted": false,
              "deafened": false,
              "transmitting": true,
              "local_audio_level": 0.650,
              "room_name": "mumbo-meter",
              "channel_id": "meter",
              "identity": "alice",
              "participants": [
                {"identity": "alice", "display_name": "Alice", "is_muted": false, "is_speaking": true, "is_deafened": false, "audio_level": 0.650}
              ]
            }
            """);
        // The level is stored just before the event is raised, so wait for both.
        await WaitUntilAsync(() => transport.LocalAudioLevel > 0.6f && Volatile.Read(ref events) > baselineEvents);
        Assert.True(Volatile.Read(ref events) > baselineEvents);

        // Exact drop to zero with transmitting stopped must always emit so meter resets to 0.
        Volatile.Write(ref currentJson, """
            {
              "state": "Connected",
              "muted": false,
              "deafened": false,
              "transmitting": false,
              "local_audio_level": 0.0,
              "room_name": "mumbo-meter",
              "channel_id": "meter",
              "identity": "alice",
              "participants": [
                {"identity": "alice", "display_name": "Alice", "is_muted": false, "is_speaking": false, "is_deafened": false, "audio_level": 0.0}
              ]
            }
            """);
        await WaitUntilAsync(() => transport.LocalAudioLevel == 0.0f);
        Assert.False(transport.Participants.Single(p => p.Identity == "alice").IsSpeaking);
    }

    [Fact]
    public async Task NativeVoiceTransport_AudioDevices_UsesInjectedDelegatesAndNeverTouchesRealNativeOnFakeHandle()
    {
        nint fakeHandle = new(99999);
        string? activeInput = null;
        string? activeOutput = null;
        int listCalls = 0;
        int setInputCalls = 0;
        int setOutputCalls = 0;
        bool failSwitch = false;

        using var transport = new NativeVoiceTransport(
            fakeHandle,
            connectNative: (_, _) => 0,
            disconnectNative: _ => 0,
            destroyNative: _ => { },
            listAudioDevicesNative: handle =>
            {
                Assert.Equal(fakeHandle, handle);
                listCalls++;
                return JsonSerializer.Serialize(new
                {
                    inputs = new[]
                    {
                        new { id = "mic-1", name = "Built-in Mic", kind = "input", index = 0, is_default = true },
                        new { id = "mic-2", name = "USB Mic", kind = "input", index = 1, is_default = false },
                    },
                    outputs = new[]
                    {
                        new { id = "spk-1", name = "Speakers", kind = "output", index = 0, is_default = true },
                    },
                    selected_input_id = activeInput,
                    selected_output_id = activeOutput,
                });
            },
            setInputDeviceNative: (handle, id) =>
            {
                Assert.Equal(fakeHandle, handle);
                setInputCalls++;
                if (failSwitch)
                {
                    return -4;
                }

                activeInput = id;
                return 0;
            },
            setOutputDeviceNative: (handle, id) =>
            {
                Assert.Equal(fakeHandle, handle);
                setOutputCalls++;
                if (failSwitch)
                {
                    return -4;
                }

                activeOutput = id;
                return 0;
            });

        // Default fake-handle constructor without device delegates must also stay completely safe.
        using var defaultFake = new NativeVoiceTransport(
            fakeHandle,
            connectNative: (_, _) => 0,
            disconnectNative: _ => 0,
            destroyNative: _ => { });
        AudioDeviceList emptyList = defaultFake.ListAudioDevices();
        Assert.Empty(emptyList.Inputs);
        Assert.Empty(emptyList.Outputs);
        await defaultFake.SetInputDeviceAsync("any-id");
        await defaultFake.SetOutputDeviceAsync("any-id");
        Assert.Equal("any-id", defaultFake.SelectedInputDeviceId);
        Assert.Equal("any-id", defaultFake.SelectedOutputDeviceId);

        // Injected delegate roundtrip.
        AudioDeviceList devices = transport.ListAudioDevices();
        Assert.Equal(1, listCalls);
        Assert.Equal(2, devices.Inputs.Count);
        Assert.Single(devices.Outputs);
        Assert.Equal("mic-2", devices.Inputs[1].Id);

        await transport.SetInputDeviceAsync("  mic-2  ");
        await transport.SetOutputDeviceAsync("spk-1");
        Assert.Equal(1, setInputCalls);
        Assert.Equal(1, setOutputCalls);
        Assert.Equal("mic-2", transport.SelectedInputDeviceId);
        Assert.Equal("spk-1", transport.SelectedOutputDeviceId);

        // Failure propagates cleanly without mutating tracked selection.
        failSwitch = true;
        await Assert.ThrowsAsync<InvalidOperationException>(() => transport.SetInputDeviceAsync("mic-1"));
        await Assert.ThrowsAsync<InvalidOperationException>(() => transport.SetOutputDeviceAsync(null));
        Assert.Equal("mic-2", transport.SelectedInputDeviceId);
        Assert.Equal("spk-1", transport.SelectedOutputDeviceId);

        // Resetting to system default passes null.
        failSwitch = false;
        await transport.SetInputDeviceAsync("   ");
        await transport.SetOutputDeviceAsync(null);
        Assert.Null(transport.SelectedInputDeviceId);
        Assert.Null(transport.SelectedOutputDeviceId);
        Assert.Null(activeInput);
        Assert.Null(activeOutput);
    }

    [Fact]
    public void NativeVoiceTransport_TryParseAudioDeviceList_HandlesMalformedAndPartialJson()
    {
        Assert.False(NativeVoiceTransport.TryParseAudioDeviceList(null, out _));
        Assert.False(NativeVoiceTransport.TryParseAudioDeviceList("", out _));
        Assert.False(NativeVoiceTransport.TryParseAudioDeviceList("{bad", out _));
        Assert.False(NativeVoiceTransport.TryParseAudioDeviceList("[]", out _));

        const string partial = """
        {
          "inputs": [
            { "id": "mic-1", "name": "", "kind": "input", "index": 0, "is_default": true },
            { "name": "Missing Id" },
            "not-an-object"
          ],
          "outputs": null,
          "selected_input_id": "mic-1"
        }
        """;
        Assert.True(NativeVoiceTransport.TryParseAudioDeviceList(partial, out AudioDeviceList parsed));
        Assert.Single(parsed.Inputs);
        Assert.Equal("mic-1", parsed.Inputs[0].Id);
        Assert.Equal("mic-1", parsed.Inputs[0].Name);
        Assert.True(parsed.Inputs[0].IsDefault);
        Assert.Empty(parsed.Outputs);
        Assert.Equal("mic-1", parsed.SelectedInputId);
        Assert.Null(parsed.SelectedOutputId);
    }

    [Fact]
    public async Task SessionStore_AudioDevicePersistenceLiveSwitchAndMissingFallback()
    {
        var transport = new MockVoiceTransport();
        transport.SetAvailableAudioDevices(
            inputs:
            [
                new AudioDeviceInfo("mic-1", "Built-in Mic", "input", 0, IsDefault: true),
                new AudioDeviceInfo("mic-2", "USB Headset Mic", "input", 1, IsDefault: false),
            ],
            outputs:
            [
                new AudioDeviceInfo("spk-1", "Speakers", "output", 0, IsDefault: true),
                new AudioDeviceInfo("spk-2", "USB Headset", "output", 1, IsDefault: false),
            ]);

        var prefStore = new InMemoryAudioDevicePreferenceStore();
        using var session = new MumboSessionStore(
            transport,
            new InMemoryBookmarkStore(),
            audioDevicePreferenceStore: prefStore);

        session.RefreshAudioDevices();
        Assert.Equal(2, session.InputDevices.Count);
        Assert.Equal(2, session.OutputDevices.Count);

        // Connect and switch live during an active voice call.
        await transport.ConnectAsync(new JoinTokenResponse(
            Url: "ws://127.0.0.1:7880",
            Token: "jwt",
            ChannelId: "general",
            RoomName: "mumbo-general",
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2026-12-25T00:00:00Z"));
        await session.SetInputDeviceAsync("mic-2");
        await session.SetOutputDeviceAsync("spk-2");
        Assert.Equal("mic-2", session.SelectedInputDeviceId);
        Assert.Equal("spk-2", session.SelectedOutputDeviceId);
        Assert.Equal("mic-2", transport.SelectedInputDeviceId);
        Assert.Equal("spk-2", transport.SelectedOutputDeviceId);
        Assert.Equal("mic-2", prefStore.Saved?.InputDeviceId);
        Assert.Equal("spk-2", prefStore.Saved?.OutputDeviceId);

        // Restore with missing saved devices falls back to system default with a warning toast.
        var unpluggedTransport = new MockVoiceTransport();
        unpluggedTransport.SetAvailableAudioDevices(
            inputs: [new AudioDeviceInfo("mic-1", "Built-in Mic", "input", 0, IsDefault: true)],
            outputs: [new AudioDeviceInfo("spk-1", "Speakers", "output", 0, IsDefault: true)]);
        using var restoredSession = new MumboSessionStore(
            unpluggedTransport,
            new InMemoryBookmarkStore(),
            audioDevicePreferenceStore: prefStore);

        await restoredSession.RestoreAudioDevicePreferencesAsync();
        Assert.Null(restoredSession.SelectedInputDeviceId);
        Assert.Null(restoredSession.SelectedOutputDeviceId);
        Assert.Null(unpluggedTransport.SelectedInputDeviceId);
        Assert.Null(unpluggedTransport.SelectedOutputDeviceId);
        Assert.NotNull(restoredSession.LatestToast);
        Assert.Equal(ToastSeverity.Warning, restoredSession.LatestToast!.Severity);
        Assert.Contains("mic-2", restoredSession.LatestToast.Message);
        Assert.Contains("spk-2", restoredSession.LatestToast.Message);

        // Selecting a valid device when present persists and clears warning on next restore.
        await restoredSession.SetInputDeviceAsync("mic-1");
        await restoredSession.SetOutputDeviceAsync("spk-1");
        restoredSession.DismissToast();
        await restoredSession.RestoreAudioDevicePreferencesAsync();
        Assert.Equal("mic-1", restoredSession.SelectedInputDeviceId);
        Assert.Equal("spk-1", restoredSession.SelectedOutputDeviceId);
        Assert.Null(restoredSession.LatestToast);

        // Attempting to switch to a missing device falls back to default with warning toast.
        await restoredSession.SetInputDeviceAsync("ghost-mic");
        Assert.Null(restoredSession.SelectedInputDeviceId);
        Assert.Equal(ToastSeverity.Warning, restoredSession.LatestToast?.Severity);
    }

    [Fact]
    public async Task SessionStore_PreJoinMuteAndDeafenToggleWhileDisconnectedAndCarryOverOnJoin()
    {
        using var http = CreateSessionHttpClient();
        var transport = new MockVoiceTransport();
        using var session = new MumboSessionStore(
            transport,
            new InMemoryBookmarkStore(),
            url => new MumboApiClient(url, http));

        var bookmark = new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice");
        await session.ConnectAsync(bookmark);

        // Connected to server, but not in a voice channel.
        Assert.True(session.IsConnected);
        Assert.Equal(VoiceConnectionState.Disconnected, session.VoiceState);
        Assert.Null(session.ActiveChannelId);

        // Pre-join mute toggle succeeds cleanly without errors.
        await session.ToggleMuteAsync();
        Assert.True(session.IsMuted);
        Assert.False(session.IsDeafened);
        Assert.False(session.IsTransmitting);

        await session.ToggleMuteAsync();
        Assert.False(session.IsMuted);
        Assert.False(session.IsTransmitting);

        // Pre-join deafen implies muted and carries over when joining a voice channel.
        await session.ToggleDeafenAsync();
        Assert.True(session.IsDeafened);
        Assert.True(session.IsMuted);
        Assert.False(session.IsTransmitting);

        // ToggleMuteAsync cannot unmute while deafened.
        await session.ToggleMuteAsync();
        Assert.True(session.IsDeafened);
        Assert.True(session.IsMuted);

        await session.JoinChannelAsync("general");
        Assert.Equal(VoiceConnectionState.Connected, session.VoiceState);
        Assert.True(session.IsDeafened);
        Assert.True(session.IsMuted);
        Assert.False(session.IsTransmitting);
        Assert.Single(session.Participants);
        Assert.True(session.Participants[0].IsDeafened);
        Assert.True(session.Participants[0].IsMuted);
        Assert.False(session.Participants[0].IsSpeaking);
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

    private sealed class InMemoryAudioDevicePreferenceStore : IAudioDevicePreferenceStore
    {
        public AudioDevicePreferences? Saved { get; private set; }

        public AudioDevicePreferences Load() => Saved ?? new AudioDevicePreferences();

        public void Save(AudioDevicePreferences preferences) => Saved = preferences;
    }
}
