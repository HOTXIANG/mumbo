using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class ChannelSwitchUxTests
{
    private const string BaseUrl = "http://127.0.0.1:8080";
    private const string LiveKitUrl = "ws://127.0.0.1:7880";
    private const string FakeJwtA = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJhIiwiY2giOiJjaC1hIn0.sig_channel_a_secret";
    private const string FakeJwtB = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJiIiwiY2giOiJjaC1iIn0.sig_channel_b_secret";
    private const string FakeJwtC = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJjIiwiY2giOiJjaC1jIn0.sig_channel_c_secret";

    [Fact]
    public async Task RapidChannelSwitches_A_B_C_LatestWinsAndDiscardsStaleTokens()
    {
        var tokenGateA = new TaskCompletionSource<JoinTokenResponse>(TaskCreationOptions.RunContinuationsAsynchronously);
        var tokenGateB = new TaskCompletionSource<JoinTokenResponse>(TaskCreationOptions.RunContinuationsAsynchronously);
        var tokenGateC = new TaskCompletionSource<JoinTokenResponse>(TaskCreationOptions.RunContinuationsAsynchronously);
        var tokenStartedA = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var tokenStartedB = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var tokenStartedC = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

        var transport = new WarmSpyVoiceTransport();
        var handler = new DelegateHttpMessageHandler(async (request, _) =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            if (path == "/healthz")
            {
                return JsonOk(new HealthResponse("ok"));
            }

            if (path == "/api/v1/server")
            {
                return JsonOk(DefaultServerInfo());
            }

            if (path == "/api/v1/channels")
            {
                return JsonOk(new ChannelsResponse(DefaultChannels()));
            }

            if (path == "/api/v1/presence")
            {
                return JsonOk(new PresenceResponse([]));
            }

            if (path == "/api/v1/channels/ch-a/token")
            {
                tokenStartedA.TrySetResult(true);
                return JsonOk(await tokenGateA.Task);
            }

            if (path == "/api/v1/channels/ch-b/token")
            {
                tokenStartedB.TrySetResult(true);
                return JsonOk(await tokenGateB.Task);
            }

            if (path == "/api/v1/channels/ch-c/token")
            {
                tokenStartedC.TrySetResult(true);
                return JsonOk(await tokenGateC.Task);
            }

            if (path == "/api/v1/events")
            {
                return new HttpResponseMessage(HttpStatusCode.NotFound);
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var session = CreateSession(handler, transport);
        await session.ConnectAsync(DefaultBookmark());

        // Start on Lobby first so activeChannelID continuity is verified across switches.
        tokenGateA.SetResult(MakeToken("ch-a", "mumbo-lobby", FakeJwtA));
        await session.JoinChannelAsync("ch-a");
        Assert.Equal("ch-a", session.ActiveChannelId);
        transport.Ops.Clear();

        // Reset gate A for a rapid A -> B -> C burst while A is connected.
        tokenGateA = new TaskCompletionSource<JoinTokenResponse>(TaskCreationOptions.RunContinuationsAsynchronously);
        tokenStartedA = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

        bool busyChangedDuringSwitch = false;
        session.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(MumboSessionStore.IsBusy))
            {
                busyChangedDuringSwitch = true;
            }
        };

        // Fire B then immediately supersede with C (and intentionally resolve B late, ignoring CancellationToken).
        Task switchB = session.JoinChannelAsync("ch-b");
        await tokenStartedB.Task;
        Assert.Equal("ch-b", session.SwitchingChannelId);
        Assert.Equal(ChannelSwitchPhase.RequestingToken, session.SwitchPhase);
        Assert.Equal("ch-a", session.ActiveChannelId); // Continuity preserved until destination commits.

        Task switchC = session.JoinChannelAsync("ch-c");
        await tokenStartedC.Task;
        Assert.Equal("ch-c", session.SwitchingChannelId);
        Assert.Equal("ch-a", session.ActiveChannelId);

        // Stale B returns late; must be completely discarded.
        tokenGateB.SetResult(MakeToken("ch-b", "mumbo-studio-b", FakeJwtB));
        await switchB;
        Assert.Equal("ch-a", session.ActiveChannelId);
        Assert.Equal("ch-c", session.SwitchingChannelId);

        // Now C completes and commits.
        tokenGateC.SetResult(MakeToken("ch-c", "mumbo-studio-c", FakeJwtC));
        await switchC;

        Assert.False(busyChangedDuringSwitch);
        Assert.False(session.IsChannelSwitching);
        Assert.Equal(ChannelSwitchPhase.Idle, session.SwitchPhase);
        Assert.Equal("ch-c", session.ActiveChannelId);
        Assert.Equal("ch-c", session.SelectedChannelId);
        Assert.Equal("Joined Studio C.", session.LatestToast?.Message);
        Assert.DoesNotContain("mumbo-studio-c", session.LatestToast?.Message ?? string.Empty);
        Assert.Contains(session.GetChatMessages("ch-c"), m => m.IsSystem && m.Body == "Joined #Studio C.");
        Assert.Empty(session.GetChatMessages("ch-b"));
        Assert.DoesNotContain("disconnect", transport.Ops);
        Assert.Contains(transport.Ops, op => op.StartsWith("warm-connect:ch-c", StringComparison.Ordinal));
        Assert.DoesNotContain(transport.Ops, op => op.StartsWith("warm-connect:ch-b", StringComparison.Ordinal));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task SwitchProgress_GlidesWhileMediaConnectsAndStopsWhenItEnds(bool connectFails)
    {
        var connectGate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var glided = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var transport = new WarmSpyVoiceTransport { OnConnectAsync = () => connectGate.Task };
        var handler = new DelegateHttpMessageHandler((request, _) =>
            Task.FromResult((request.RequestUri?.AbsolutePath ?? string.Empty) switch
            {
                "/healthz" => JsonOk(new HealthResponse("ok")),
                "/api/v1/server" => JsonOk(DefaultServerInfo()),
                "/api/v1/channels" => JsonOk(new ChannelsResponse(DefaultChannels())),
                "/api/v1/presence" => JsonOk(new PresenceResponse([])),
                "/api/v1/channels/ch-a/token" => JsonOk(MakeToken("ch-a", "mumbo-lobby", FakeJwtA)),
                _ => new HttpResponseMessage(HttpStatusCode.NotFound),
            }));

        using var session = CreateSession(handler, transport);
        await session.ConnectAsync(DefaultBookmark());

        var seen = new List<(ChannelSwitchPhase Phase, float Progress)>();
        var nonLeafDuringGlide = new List<string>();
        bool connectingPhaseNotified = false;
        session.PropertyChanged += (_, e) =>
        {
            string? prop = e.PropertyName;
            if (prop == nameof(MumboSessionStore.ChannelSwitchStatus))
            {
                lock (seen)
                {
                    ChannelSwitchStatus status = session.ChannelSwitchStatus;
                    seen.Add((status.Phase, status.Progress));
                    if (status.Phase != ChannelSwitchPhase.ConnectingMedia)
                    {
                        connectingPhaseNotified = false;
                    }

                    if (status.Progress >= 0.80f)
                    {
                        glided.TrySetResult();
                    }
                }

                return;
            }

            if (prop is nameof(MumboSessionStore.SwitchPhase)
                or nameof(MumboSessionStore.IsChannelSwitching)
                or nameof(MumboSessionStore.SwitchingChannelId))
            {
                lock (seen)
                {
                    if (prop == nameof(MumboSessionStore.SwitchPhase)
                        && session.SwitchPhase == ChannelSwitchPhase.ConnectingMedia
                        && !connectingPhaseNotified)
                    {
                        connectingPhaseNotified = true;
                        return;
                    }

                    if (connectingPhaseNotified && session.SwitchPhase == ChannelSwitchPhase.ConnectingMedia)
                    {
                        nonLeafDuringGlide.Add(prop);
                    }
                }
            }
        };

        Task join = session.JoinChannelAsync("ch-a");
        await glided.Task.WaitAsync(TimeSpan.FromSeconds(10));
        Assert.Equal(ChannelSwitchPhase.ConnectingMedia, session.SwitchPhase);

        if (connectFails)
        {
            connectGate.SetException(new InvalidOperationException("media failed"));
            await Assert.ThrowsAsync<InvalidOperationException>(() => join);
        }
        else
        {
            connectGate.SetResult();
            await join;
        }

        ChannelSwitchPhase endPhase = connectFails ? ChannelSwitchPhase.Failed : ChannelSwitchPhase.Idle;
        ChannelSwitchStatus end = session.ChannelSwitchStatus;
        Assert.Equal(endPhase, end.Phase);

        // No timed step may arrive after the switch has ended.
        await Task.Delay(ChannelSwitchPhaseExtensions.ConnectingMilestoneInterval * 2);
        Assert.Equal(end, session.ChannelSwitchStatus);

        lock (seen)
        {
            Assert.Empty(nonLeafDuringGlide);
            Assert.InRange(ChannelSwitchPhaseExtensions.ConnectingMilestones.Count, 1, 4);
            Assert.True(ChannelSwitchPhaseExtensions.ConnectingMilestoneInterval >= TimeSpan.FromMilliseconds(200));
            float[] inFlight = seen.Where(s => s.Phase.IsInFlight()).Select(s => s.Progress).ToArray();
            Assert.Equal(inFlight.Order(), inFlight);
            float[] expected = [0.15f, 0.28f, 0.40f, 0.50f, 0.64f, 0.80f];
            Assert.Equal(expected, inFlight.Distinct().Take(expected.Length));
            Assert.Equal(!connectFails, inFlight.Contains(ChannelSwitchPhaseExtensions.FinalizingProgress));
        }
    }

    [Fact]
    public async Task RefreshChannelsAsync_DoesNotToggleGlobalIsBusy()
    {
        var listGate = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var listStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        int listCalls = 0;

        var transport = new WarmSpyVoiceTransport();
        var handler = new DelegateHttpMessageHandler(async (request, _) =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            if (path == "/healthz") return JsonOk(new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonOk(DefaultServerInfo());
            if (path == "/api/v1/channels")
            {
                if (Interlocked.Increment(ref listCalls) == 2)
                {
                    listStarted.TrySetResult(true);
                    await listGate.Task;
                }

                return JsonOk(new ChannelsResponse(DefaultChannels()));
            }

            if (path == "/api/v1/presence") return JsonOk(new PresenceResponse([]));
            if (path == "/api/v1/channels/ch-b/token") return JsonOk(MakeToken("ch-b", "mumbo-studio-b", FakeJwtB));
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var session = CreateSession(handler, transport);
        await session.ConnectAsync(DefaultBookmark());

        var busyTransitions = new List<bool>();
        session.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(MumboSessionStore.IsBusy))
            {
                busyTransitions.Add(session.IsBusy);
            }
        };

        Task refreshTask = session.RefreshChannelsAsync();
        await listStarted.Task;
        Assert.False(session.IsBusy);

        // Channel switch remains completely unblocked during background refresh.
        await session.JoinChannelAsync("ch-b");
        Assert.Equal("ch-b", session.ActiveChannelId);

        listGate.SetResult(true);
        await refreshTask;
        Assert.Empty(busyTransitions);
    }

    [Fact]
    public async Task NativeVoiceTransport_SameServerWarmSwitch_SkipsPreDisconnectAndRejectsStaleGeneration()
    {
        var calls = new List<string>();
        ulong nextGen = 0;
        ulong activeGen = 0;
        string? currentJson = JsonSerializer.Serialize(new
        {
            phase = "idle",
            switch_generation = 0UL,
            progress = 0.0f,
            warm_audio_retained = false,
            same_server = false,
            updated_at_ms = 0UL,
        });

        using var transport = new NativeVoiceTransport(
            handle: new nint(42),
            connectNative: (_, tokenJson) =>
            {
                calls.Add("legacy-connect");
                return 0;
            },
            disconnectNative: _ =>
            {
                calls.Add("disconnect");
                return 0;
            },
            destroyNative: _ => calls.Add("destroy"),
            switchBeginNative: (_, channelId, roomName, serverUrl) =>
            {
                ulong gen = ++nextGen;
                activeGen = gen;
                calls.Add($"switch-begin:{gen}:{channelId}");
                currentJson = JsonSerializer.Serialize(new
                {
                    phase = "requesting_token",
                    switch_generation = gen,
                    progress = 0.15f,
                    target_channel_id = channelId,
                    target_room_name = roomName,
                    warm_audio_retained = false,
                    same_server = true,
                    updated_at_ms = 123UL,
                });
                return gen;
            },
            switchConnectNative: (_, gen, tokenJson) =>
            {
                calls.Add($"switch-connect:{gen}");
                if (gen != activeGen)
                {
                    return 0;
                }

                currentJson = JsonSerializer.Serialize(new
                {
                    phase = "ready",
                    switch_generation = gen,
                    progress = 1.0f,
                    target_channel_id = "ch-b",
                    target_room_name = "mumbo-studio-b",
                    warm_audio_retained = true,
                    same_server = true,
                    updated_at_ms = 456UL,
                });
                return 0;
            },
            switchCancelNative: (_, gen) =>
            {
                calls.Add($"switch-cancel:{gen}");
                if (gen == 0 || gen == activeGen)
                {
                    activeGen = 0;
                    currentJson = JsonSerializer.Serialize(new
                    {
                        phase = "idle",
                        switch_generation = nextGen,
                        progress = 0.0f,
                        warm_audio_retained = false,
                        same_server = false,
                        updated_at_ms = 789UL,
                    });
                }

                return 0;
            },
            switchStatusJsonNative: _ => currentJson);

        await transport.ConnectAsync(MakeToken("ch-a", "mumbo-lobby", FakeJwtA));
        calls.Clear();

        ulong gen1 = await transport.BeginChannelSwitchAsync("ch-b", "mumbo-studio-b", LiveKitUrl);
        ulong gen2 = await transport.BeginChannelSwitchAsync("ch-c", "mumbo-studio-c", LiveKitUrl);
        Assert.True(gen2 > gen1);

        // Stale gen1 returns false as safe no-op without calling switch-connect or disconnect.
        bool staleCommitted = await transport.ConnectChannelSwitchAsync(gen1, MakeToken("ch-b", "mumbo-studio-b", FakeJwtB));
        Assert.False(staleCommitted);
        Assert.Equal("ch-a", transport.ActiveChannelId);
        Assert.DoesNotContain("disconnect", calls);

        // Latest gen2 commits cleanly without calling disconnect.
        bool latestCommitted = await transport.ConnectChannelSwitchAsync(gen2, MakeToken("ch-c", "mumbo-studio-c", FakeJwtC));
        Assert.True(latestCommitted);
        Assert.Equal("ch-c", transport.ActiveChannelId);
        Assert.Equal(ChannelSwitchPhase.Ready, transport.ChannelSwitchStatus.Phase);
        Assert.True(transport.ChannelSwitchStatus.WarmAudioRetained);
        Assert.DoesNotContain("disconnect", calls);
    }

    [Fact]
    public async Task NativeVoiceTransport_EntryPointNotFound_FallsBackToLegacyConnect()
    {
        var calls = new List<string>();
        using var transport = new NativeVoiceTransport(
            handle: new nint(99),
            connectNative: (_, _) =>
            {
                calls.Add("legacy-connect");
                return 0;
            },
            disconnectNative: _ =>
            {
                calls.Add("disconnect");
                return 0;
            },
            destroyNative: _ => calls.Add("destroy"),
            switchBeginNative: (_, _, _, _) => throw new EntryPointNotFoundException("mumbo_voice_switch_begin"),
            switchConnectNative: (_, _, _) => throw new EntryPointNotFoundException("mumbo_voice_switch_connect"));

        await transport.ConnectAsync(MakeToken("ch-a", "mumbo-lobby", FakeJwtA));
        calls.Clear();

        ulong gen = await transport.BeginChannelSwitchAsync("ch-b", "mumbo-studio-b", LiveKitUrl);
        Assert.Equal(0UL, gen);

        bool committed = await transport.ConnectChannelSwitchAsync(gen, MakeToken("ch-b", "mumbo-studio-b", FakeJwtB));
        Assert.True(committed);
        Assert.Equal(["disconnect", "legacy-connect"], calls);
        Assert.Equal("ch-b", transport.ActiveChannelId);
    }

    [Fact]
    public async Task NativeVoiceTransport_WarmSwitchFailure_PreservesSourceRoomAndSanitizesError()
    {
        string rawSecretError = $"connect failed wss://user:pass@sfu.example.com/rtc?access_token={FakeJwtB} Bearer {FakeJwtC}";
        using var transport = new NativeVoiceTransport(
            handle: new nint(100),
            connectNative: (_, _) => 0,
            disconnectNative: _ => 0,
            destroyNative: _ => { },
            stateJsonProvider: () => JsonSerializer.Serialize(new { last_error = rawSecretError }),
            switchBeginNative: (_, _, _, _) => 1UL,
            switchConnectNative: (_, _, _) => 2,
            switchCancelNative: (_, _) => 0,
            switchStatusJsonNative: _ => null);

        await transport.ConnectAsync(MakeToken("ch-a", "mumbo-lobby", FakeJwtA));
        ulong gen = await transport.BeginChannelSwitchAsync("ch-b", "mumbo-studio-b", LiveKitUrl);

        var ex = await Assert.ThrowsAsync<InvalidOperationException>(
            () => transport.ConnectChannelSwitchAsync(gen, MakeToken("ch-b", "mumbo-studio-b", FakeJwtB)));

        Assert.Equal("ch-a", transport.ActiveChannelId);
        Assert.DoesNotContain(FakeJwtB, ex.Message);
        Assert.DoesNotContain(FakeJwtC, ex.Message);
        Assert.DoesNotContain("user:pass", ex.Message);
        Assert.DoesNotContain("access_token=", ex.Message);
        Assert.Equal(ChannelSwitchPhase.Failed, transport.ChannelSwitchStatus.Phase);
        Assert.DoesNotContain(FakeJwtB, transport.ChannelSwitchStatus.Error ?? string.Empty);
    }

    [Fact]
    public async Task LeaveDisconnectAndDeleteActiveChannel_CancelInFlightSwitchAndClearTokens()
    {
        var tokenGate = new TaskCompletionSource<JoinTokenResponse>(TaskCreationOptions.RunContinuationsAsynchronously);
        var tokenStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

        var transport = new WarmSpyVoiceTransport();
        var handler = new DelegateHttpMessageHandler(async (request, _) =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            if (path == "/healthz") return JsonOk(new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonOk(DefaultServerInfo());
            if (path == "/api/v1/channels" && request.Method == HttpMethod.Get) return JsonOk(new ChannelsResponse(DefaultChannels()));
            if (path == "/api/v1/presence") return JsonOk(new PresenceResponse([]));
            if (path == "/api/v1/channels/ch-a/token") return JsonOk(MakeToken("ch-a", "mumbo-lobby", FakeJwtA));
            if (path == "/api/v1/channels/ch-b/token")
            {
                tokenStarted.TrySetResult(true);
                return JsonOk(await tokenGate.Task);
            }

            if (path == "/api/v1/channels/ch-a" && request.Method == HttpMethod.Delete)
            {
                return new HttpResponseMessage(HttpStatusCode.NoContent);
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var session = CreateSession(handler, transport);
        await session.ConnectAsync(DefaultBookmark());
        await session.JoinChannelAsync("ch-a");
        Assert.True(session.HasActiveJoinToken);

        // 1. LeaveChannelAsync cancels in-flight switch and clears join token + disconnects transport.
        Task pendingJoin = session.JoinChannelAsync("ch-b");
        await tokenStarted.Task;
        Assert.True(session.IsChannelSwitching);

        await session.LeaveChannelAsync();
        tokenGate.SetResult(MakeToken("ch-b", "mumbo-studio-b", FakeJwtB));
        await pendingJoin;

        Assert.False(session.IsChannelSwitching);
        Assert.False(session.HasActiveJoinToken);
        Assert.Null(session.ActiveChannelId);
        Assert.Contains("disconnect", transport.Ops);

        // 2. DeleteChannelAsync on active channel clears token and calls DisconnectAsync.
        await session.JoinChannelAsync("ch-a");
        Assert.True(session.HasActiveJoinToken);
        transport.Ops.Clear();

        await session.DeleteChannelAsync("ch-a");
        Assert.False(session.HasActiveJoinToken);
        Assert.Null(session.ActiveChannelId);
        Assert.Contains("disconnect", transport.Ops);

        // 3. DisconnectAsync clears token and calls DisconnectAsync.
        await session.JoinChannelAsync("ch-a");
        transport.Ops.Clear();
        await session.DisconnectAsync();
        Assert.False(session.HasActiveJoinToken);
        Assert.False(session.IsConnected);
        Assert.Contains("disconnect", transport.Ops);
    }

    [Fact]
    public async Task CrossServerSwitch_PerformsFullDisconnectBeforeConnect()
    {
        var transport = new WarmSpyVoiceTransport();
        var handler = new DelegateHttpMessageHandler((request, _) =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            if (path == "/healthz") return Task.FromResult(JsonOk(new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonOk(DefaultServerInfo()));
            if (path == "/api/v1/channels") return Task.FromResult(JsonOk(new ChannelsResponse(DefaultChannels())));
            if (path == "/api/v1/presence") return Task.FromResult(JsonOk(new PresenceResponse([])));
            if (path == "/api/v1/channels/ch-a/token")
                return Task.FromResult(JsonOk(MakeToken("ch-a", "mumbo-lobby", FakeJwtA, LiveKitUrl)));
            if (path == "/api/v1/channels/ch-b/token")
                return Task.FromResult(JsonOk(MakeToken("ch-b", "mumbo-studio-b", FakeJwtB, "wss://other-sfu.example.com:7881")));
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        });

        using var session = CreateSession(handler, transport);
        await session.ConnectAsync(DefaultBookmark());
        await session.JoinChannelAsync("ch-a");
        transport.Ops.Clear();

        await session.JoinChannelAsync("ch-b");
        Assert.Equal("ch-b", session.ActiveChannelId);
        Assert.Contains("disconnect", transport.Ops);
        Assert.Contains("connect:ch-b", transport.Ops);
        Assert.DoesNotContain(transport.Ops, op => op.StartsWith("warm-connect:", StringComparison.Ordinal));
    }

    [Fact]
    public void ChannelSwitchStatus_SanitizesSecrets_AndMatchesRustSnapshotJsonSchema()
    {
        string json = $$"""
            {
              "phase": "connecting_media",
              "switch_generation": 7,
              "progress": 0.55,
              "target_channel_id": "ch-b",
              "target_room_name": "mumbo-studio-b",
              "warm_audio_retained": true,
              "same_server": true,
              "error": "SFU error wss://alice:s3cr3t@sfu.example.com/rtc?token={{FakeJwtA}}#frag Bearer {{FakeJwtB}} password=hunter2",
              "updated_at_ms": 1700000000000
            }
            """;

        Assert.True(ChannelSwitchStatus.TryParseJson(json, out ChannelSwitchStatus? parsed));
        Assert.NotNull(parsed);
        Assert.Equal(ChannelSwitchPhase.ConnectingMedia, parsed!.Phase);
        Assert.Equal(7UL, parsed.SwitchGeneration);
        Assert.Equal(0.55f, parsed.Progress, 3);
        Assert.Equal("ch-b", parsed.TargetChannelId);
        Assert.Equal("mumbo-studio-b", parsed.TargetRoomName);
        Assert.True(parsed.WarmAudioRetained);
        Assert.True(parsed.SameServer);

        Assert.DoesNotContain(FakeJwtA, parsed.Error!);
        Assert.DoesNotContain(FakeJwtB, parsed.Error!);
        Assert.DoesNotContain("s3cr3t", parsed.Error!);
        Assert.DoesNotContain("hunter2", parsed.Error!);
        Assert.DoesNotContain("?token=", parsed.Error!);
        Assert.DoesNotContain("#frag", parsed.Error!);

        // ToString() must never echo error text or room slug.
        string summary = parsed.ToString();
        Assert.DoesNotContain("mumbo-studio-b", summary);
        Assert.DoesNotContain("SFU error", summary);
        Assert.Contains("connecting_media", summary);

        // Origin comparison matches Rust strict rules.
        Assert.True(ChannelSwitchStatus.IsSameServerOrigin("ws://example.com:80/rtc?a=1", "WS://EXAMPLE.COM/other"));
        Assert.True(ChannelSwitchStatus.IsSameServerOrigin("wss://sfu.example.com:443", "wss://sfu.example.com/path"));
        Assert.False(ChannelSwitchStatus.IsSameServerOrigin("ws://sfu.example.com", "wss://sfu.example.com"));
        Assert.False(ChannelSwitchStatus.IsSameServerOrigin("wss://user@sfu.example.com", "wss://sfu.example.com"));
        Assert.False(ChannelSwitchStatus.IsSameServerOrigin("wss://sfu.example.com:0", "wss://sfu.example.com:0"));
        Assert.False(ChannelSwitchStatus.IsSameServerOrigin("https://sfu.example.com", "https://sfu.example.com"));
        Assert.False(ChannelSwitchStatus.IsSameServerOrigin("ws://sfu.example.com\\evil", "ws://sfu.example.com"));

        // Phase labels match Apple benchmark.
        Assert.Equal("Preparing…", ChannelSwitchPhase.RequestingToken.GetStatusLabel());
        Assert.Equal("Connecting…", ChannelSwitchPhase.ConnectingMedia.GetStatusLabel());
        Assert.Equal("Finalizing…", ChannelSwitchPhase.Finalizing.GetStatusLabel());
        Assert.Equal(0.15f, ChannelSwitchPhase.RequestingToken.GetDefaultProgress(), 3);
        Assert.Equal(0.55f, ChannelSwitchPhase.ConnectingMedia.GetDefaultProgress(), 3);
        Assert.Equal(0.90f, ChannelSwitchPhase.Finalizing.GetDefaultProgress(), 3);
    }

    [Fact]
    public async Task FailedSwitch_ExposesRedactedFailure_AndSupportsRetryAndDismiss()
    {
        bool failNext = true;
        var transport = new WarmSpyVoiceTransport();
        var handler = new DelegateHttpMessageHandler((request, _) =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            if (path == "/healthz") return Task.FromResult(JsonOk(new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonOk(DefaultServerInfo()));
            if (path == "/api/v1/channels") return Task.FromResult(JsonOk(new ChannelsResponse(DefaultChannels())));
            if (path == "/api/v1/presence") return Task.FromResult(JsonOk(new PresenceResponse([])));
            if (path == "/api/v1/channels/ch-c/token")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.ServiceUnavailable)
                {
                    Content = new StringContent(
                        JsonSerializer.Serialize(new
                        {
                            error = new
                            {
                                code = "sfu_down",
                                message = $"SFU unreachable token={FakeJwtC}",
                            },
                        }),
                        Encoding.UTF8,
                        "application/json"),
                });
            }

            if (path == "/api/v1/channels/ch-b/token")
            {
                if (failNext)
                {
                    failNext = false;
                    return Task.FromResult(new HttpResponseMessage(HttpStatusCode.ServiceUnavailable)
                    {
                        Content = new StringContent(
                            JsonSerializer.Serialize(new
                            {
                                error = new
                                {
                                    code = "sfu_down",
                                    message = $"SFU unreachable token={FakeJwtB}",
                                },
                            }),
                            Encoding.UTF8,
                            "application/json"),
                    });
                }

                return Task.FromResult(JsonOk(MakeToken("ch-b", "mumbo-studio-b", FakeJwtB)));
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        });

        using var session = CreateSession(handler, transport);
        await session.ConnectAsync(DefaultBookmark());

        await Assert.ThrowsAsync<MumboApiException>(() => session.JoinChannelAsync("ch-b"));
        Assert.Equal(ChannelSwitchPhase.Failed, session.SwitchPhase);
        Assert.Equal("Studio B", session.ChannelSwitchStatus.DisplayChannelName);
        Assert.DoesNotContain(FakeJwtB, session.ChannelSwitchStatus.Error ?? string.Empty);
        Assert.DoesNotContain(FakeJwtB, session.LatestToast?.Message ?? string.Empty);

        // Retry succeeds and clears failure capsule.
        await session.RetryLastChannelSwitchAsync();
        Assert.Equal(ChannelSwitchPhase.Idle, session.SwitchPhase);
        Assert.Equal("ch-b", session.ActiveChannelId);

        // Dismiss clears failed status on a different target while keeping source room active.
        await Assert.ThrowsAsync<MumboApiException>(() => session.JoinChannelAsync("ch-c"));
        Assert.Equal(ChannelSwitchPhase.Failed, session.SwitchPhase);
        Assert.Equal("ch-b", session.ActiveChannelId);
        Assert.DoesNotContain(FakeJwtC, session.ChannelSwitchStatus.Error ?? string.Empty);
        session.DismissChannelSwitchError();
        Assert.Equal(ChannelSwitchPhase.Idle, session.SwitchPhase);
        Assert.Equal("ch-b", session.ActiveChannelId);
    }

    [Fact]
    public async Task SupersededSwitch_BeforeBeginAssignsGeneration_NeverCallsWildcardCancelZero()
    {
        var beginStartedB = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var beginGateB = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var transport = new WarmSpyVoiceTransport
        {
            OnBeginAsync = async (channelId, ct) =>
            {
                if (channelId == "ch-b")
                {
                    beginStartedB.TrySetResult(true);
                    await beginGateB.Task;
                    ct.ThrowIfCancellationRequested();
                }
            },
        };

        var handler = new DelegateHttpMessageHandler((request, _) =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            if (path == "/healthz") return Task.FromResult(JsonOk(new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonOk(DefaultServerInfo()));
            if (path == "/api/v1/channels") return Task.FromResult(JsonOk(new ChannelsResponse(DefaultChannels())));
            if (path == "/api/v1/presence") return Task.FromResult(JsonOk(new PresenceResponse([])));
            if (path == "/api/v1/channels/ch-a/token") return Task.FromResult(JsonOk(MakeToken("ch-a", "mumbo-lobby", FakeJwtA)));
            if (path == "/api/v1/channels/ch-b/token") return Task.FromResult(JsonOk(MakeToken("ch-b", "mumbo-studio-b", FakeJwtB)));
            if (path == "/api/v1/channels/ch-c/token") return Task.FromResult(JsonOk(MakeToken("ch-c", "mumbo-studio-c", FakeJwtC)));
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        });

        using var session = CreateSession(handler, transport);
        await session.ConnectAsync(DefaultBookmark());
        await session.JoinChannelAsync("ch-a");
        transport.Ops.Clear();

        // Start switch B and pause inside BeginChannelSwitchAsync so B's transportGen is still 0.
        Task switchB = session.JoinChannelAsync("ch-b");
        await beginStartedB.Task;

        // Supersede B with C; C completes and commits while B is still waiting in begin.
        await session.JoinChannelAsync("ch-c");
        Assert.Equal("ch-c", session.ActiveChannelId);

        // Release B so it observes cancellation with transportGen == 0.
        beginGateB.SetResult(true);
        await switchB;

        // Critical: stale B must NEVER emit wildcard cancel(0) against C.
        Assert.DoesNotContain("cancel:0", transport.Ops);
        Assert.Equal("ch-c", session.ActiveChannelId);
    }

    [Fact]
    public async Task NativeVoiceTransport_CancelledNativeNoOp_IdleSameGeneration_DoesNotCommitOrOverwriteActiveRoom()
    {
        string? currentJson = null;
        using var transport = new NativeVoiceTransport(
            handle: new nint(77),
            connectNative: (_, _) => 0,
            disconnectNative: _ => 0,
            destroyNative: _ => { },
            switchBeginNative: (_, channelId, roomName, _) =>
            {
                currentJson = JsonSerializer.Serialize(new
                {
                    phase = "requesting_token",
                    switch_generation = 1UL,
                    progress = 0.15f,
                    target_channel_id = channelId,
                    target_room_name = roomName,
                    warm_audio_retained = false,
                    same_server = true,
                    updated_at_ms = 10UL,
                });
                return 1UL;
            },
            switchConnectNative: (_, gen, _) =>
            {
                // Simulate Rust reset_to_idle() no-op: returns OK (0), phase=idle, switch_generation stays equal to gen.
                currentJson = JsonSerializer.Serialize(new
                {
                    phase = "idle",
                    switch_generation = gen,
                    progress = 0.0f,
                    warm_audio_retained = false,
                    same_server = false,
                    updated_at_ms = 20UL,
                });
                return 0;
            },
            switchCancelNative: (_, _) => 0,
            switchStatusJsonNative: _ => currentJson);

        await transport.ConnectAsync(MakeToken("ch-a", "mumbo-lobby", FakeJwtA));
        ulong gen = await transport.BeginChannelSwitchAsync("ch-b", "mumbo-studio-b", LiveKitUrl);
        Assert.Equal(1UL, gen);

        bool committed = await transport.ConnectChannelSwitchAsync(gen, MakeToken("ch-b", "mumbo-studio-b", FakeJwtB));
        Assert.False(committed);
        Assert.Equal(VoiceConnectionState.Connected, transport.ConnectionState);
        Assert.Equal("ch-a", transport.ActiveChannelId);
        Assert.Equal("mumbo-lobby", transport.ActiveRoomName);
        Assert.Equal(ChannelSwitchPhase.Idle, transport.ChannelSwitchStatus.Phase);
        Assert.NotEqual(ChannelSwitchPhase.Ready, transport.ChannelSwitchStatus.Phase);
    }

    [Fact]
    public async Task ProgressOnlyTicks_EmitOnlyLeafChannelSwitchStatus_AndSkipNoOpWrites()
    {
        var connectGate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var transport = new WarmSpyVoiceTransport { OnConnectAsync = () => connectGate.Task };
        var tokenGate = new TaskCompletionSource<JoinTokenResponse>(TaskCreationOptions.RunContinuationsAsynchronously);
        var tokenStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var events = new List<string?>();

        var handler = new DelegateHttpMessageHandler(async (request, _) =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            if (path == "/healthz") return JsonOk(new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonOk(DefaultServerInfo());
            if (path == "/api/v1/channels") return JsonOk(new ChannelsResponse(DefaultChannels()));
            if (path == "/api/v1/presence") return JsonOk(new PresenceResponse([]));
            if (path == "/api/v1/channels/ch-a/token")
            {
                tokenStarted.TrySetResult();
                return JsonOk(await tokenGate.Task);
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var session = CreateSession(handler, transport);
        await session.ConnectAsync(DefaultBookmark());
        session.PropertyChanged += (_, e) =>
        {
            lock (events)
            {
                events.Add(e.PropertyName);
            }
        };

        Task join = session.JoinChannelAsync("ch-a");
        await tokenStarted.Task;
        lock (events)
        {
            // Initial transition emits status + structural switch properties.
            Assert.Contains(nameof(MumboSessionStore.ChannelSwitchStatus), events);
            Assert.Contains(nameof(MumboSessionStore.SwitchPhase), events);
            Assert.Contains(nameof(MumboSessionStore.IsChannelSwitching), events);
            Assert.Contains(nameof(MumboSessionStore.SwitchingChannelId), events);
            events.Clear();
        }

        // Complete token issuance so AdvanceChannelSwitchProgress runs within RequestingToken (0.15 -> 0.28 -> 0.40)
        // before phase transitions to ConnectingMedia.
        tokenGate.SetResult(MakeToken("ch-a", "mumbo-lobby", FakeJwtA));
        await Task.Delay(ChannelSwitchPhaseExtensions.ConnectingMilestoneInterval + TimeSpan.FromMilliseconds(120));

        // Every progress-only event emitted while staying in the same phase MUST be leaf-only.
        Assert.Equal(SessionPropertyRoute.SwitchTransitionLeafOnly, SessionPropertyRouter.Classify(nameof(MumboSessionStore.ChannelSwitchStatus)));
        Assert.True(SessionPropertyRouter.IsLeafOnlyProperty(nameof(MumboSessionStore.ChannelSwitchStatus)));

        // AdvanceChannelSwitchProgress no-op checks via reflection to confirm duplicate/sub-1% ticks emit 0 events.
        System.Reflection.MethodInfo? advanceMethod = typeof(MumboSessionStore).GetMethod(
            "AdvanceChannelSwitchProgress",
            System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic);
        Assert.NotNull(advanceMethod);
        ulong gen = session.ChannelSwitchStatus.SwitchGeneration;
        ChannelSwitchPhase currentPhase = session.SwitchPhase;
        float currentProgress = session.ChannelSwitchStatus.Progress;
        lock (events)
        {
            events.Clear();
        }

        Assert.True((bool)advanceMethod!.Invoke(session, [gen, currentPhase, currentProgress])!);
        Assert.True((bool)advanceMethod.Invoke(session, [gen, currentPhase, currentProgress + 0.001f])!);
        lock (events)
        {
            Assert.Empty(events);
        }

        // Advancing by >= 1% within the same phase emits ChannelSwitchStatus ONLY (zero SwitchPhase/IsChannelSwitching/SwitchingChannelId/FullUi).
        float nextStep = Math.Min(0.95f, currentProgress + 0.05f);
        if (nextStep > currentProgress + 0.01f)
        {
            Assert.True((bool)advanceMethod.Invoke(session, [gen, currentPhase, nextStep])!);
            lock (events)
            {
                Assert.Equal([nameof(MumboSessionStore.ChannelSwitchStatus)], events);
            }
        }

        connectGate.SetResult();
        await join;
    }

    [Fact]
    public async Task UnchangedSilentRefreshWrites_EmitZeroNotifications()
    {
        var transport = new WarmSpyVoiceTransport();
        var liveResponse = new ChannelLiveResponse(
            ChannelId: "ch-a",
            RoomName: "mumbo-lobby",
            E2eeEnabled: false,
            WhipAvailable: true,
            MaxConcurrentStreams: 4,
            ActiveCount: 1,
            Streams:
            [
                new LiveStream("s1", "ch-a", "mumbo-lobby", "screen_share", "bob", "live", true, true, Title: "Demo"),
            ]);
        IReadOnlyList<Channel> channelsWithUnread = DefaultChannels()
            .Select(c => c.Id == "ch-a" ? c with { UnreadCount = 0 } : c)
            .ToList();
        IReadOnlyList<PresenceParticipant> presence =
        [
            new("bob", "Bob", "ch-a", "mumbo-lobby", false, "2026-01-01T00:00:00Z"),
        ];

        var handler = new DelegateHttpMessageHandler((request, _) =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            return Task.FromResult(path switch
            {
                "/healthz" => JsonOk(new HealthResponse("ok")),
                "/api/v1/server" => JsonOk(DefaultServerInfo()),
                "/api/v1/channels" => JsonOk(new ChannelsResponse(channelsWithUnread)),
                "/api/v1/presence" => JsonOk(new PresenceResponse(presence)),
                "/api/v1/channels/ch-a/token" => JsonOk(MakeToken("ch-a", "mumbo-lobby", FakeJwtA)),
                "/api/v1/channels/ch-a/live" => JsonOk(liveResponse),
                _ => new HttpResponseMessage(HttpStatusCode.NotFound),
            });
        });

        var releaseDelay = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var session = new MumboSessionStore(
            transport,
            bookmarkStore: null,
            clientFactory: baseUrl => new MumboApiClient(baseUrl, new HttpClient(handler, disposeHandler: false)),
            postJoinRefreshDelay: TimeSpan.FromMilliseconds(275),
            postJoinRefreshDelayScheduler: (_, _) => releaseDelay.Task);

        await session.ConnectAsync(DefaultBookmark());
        await session.RefreshChannelLiveStreamsAsync("ch-a");
        await session.RefreshChannelsAsync();

        var notifications = new List<string?>();
        session.PropertyChanged += (_, e) =>
        {
            lock (notifications)
            {
                notifications.Add(e.PropertyName);
            }
        };

        // Re-applying identical live response emits 0 notifications.
        await session.RefreshChannelLiveStreamsAsync("ch-a");
        lock (notifications)
        {
            Assert.Empty(notifications);
        }

        // Re-applying identical channels/presence/unread counts via silent refresh emits 0 notifications.
        System.Reflection.MethodInfo? silentRefresh = typeof(MumboSessionStore).GetMethod(
            "RefreshChannelsSilentAsync",
            System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic);
        Assert.NotNull(silentRefresh);
        System.Reflection.FieldInfo? clientField = typeof(MumboSessionStore).GetField(
            "_apiClient",
            System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic);
        object? client = clientField?.GetValue(session);
        Assert.NotNull(client);

        releaseDelay.SetResult();
        await (Task)silentRefresh!.Invoke(session, [client!, 0UL, 0UL, CancellationToken.None])!;
        lock (notifications)
        {
            Assert.DoesNotContain(nameof(MumboSessionStore.Channels), notifications);
            Assert.DoesNotContain(nameof(MumboSessionStore.ChannelTree), notifications);
            Assert.DoesNotContain(nameof(MumboSessionStore.FlatChannels), notifications);
            Assert.DoesNotContain(nameof(MumboSessionStore.ServerParticipants), notifications);
            Assert.DoesNotContain(nameof(MumboSessionStore.ParticipantsByChannel), notifications);
            Assert.DoesNotContain("ReadReceipts", notifications);
            Assert.Empty(notifications);
        }
    }

    [Fact]
    public async Task PostJoinRefreshes_AreDeferredAndExecuteAfterWindow_WhileHistoryStaysImmediate()
    {
        var transport = new WarmSpyVoiceTransport();
        var historyHit = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var channelsPostJoinHit = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var presencePostJoinHit = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var livePostJoinHit = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var readCursorsPostJoinHit = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var directConversationsHit = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int channelsCalls = 0;
        int presenceCalls = 0;

        var handler = new DelegateHttpMessageHandler((request, _) =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            if (path == "/healthz") return Task.FromResult(JsonOk(new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonOk(DefaultServerInfo()));
            if (path == "/api/v1/channels")
            {
                if (Interlocked.Increment(ref channelsCalls) >= 2)
                {
                    channelsPostJoinHit.TrySetResult();
                }

                return Task.FromResult(JsonOk(new ChannelsResponse(DefaultChannels())));
            }

            if (path == "/api/v1/presence")
            {
                if (Interlocked.Increment(ref presenceCalls) >= 2)
                {
                    presencePostJoinHit.TrySetResult();
                }

                return Task.FromResult(JsonOk(new PresenceResponse([])));
            }

            if (path == "/api/v1/channels/ch-a/token") return Task.FromResult(JsonOk(MakeToken("ch-a", "mumbo-lobby", FakeJwtA)));
            if (path == "/api/v1/channels/ch-a/messages")
            {
                historyHit.TrySetResult();
                return Task.FromResult(JsonOk(new MessageListResponse([], false)));
            }

            if (path == "/api/v1/channels/ch-a/live")
            {
                livePostJoinHit.TrySetResult();
                return Task.FromResult(JsonOk(new ChannelLiveResponse("ch-a", "mumbo-lobby", false, true, 4, 0, [])));
            }

            if (path == "/api/v1/channels/ch-a/read-cursors")
            {
                readCursorsPostJoinHit.TrySetResult();
                return Task.FromResult(JsonOk(new ChannelReadCursorsResponse("ch-a", [], 0)));
            }

            if (path == "/api/v1/direct-messages")
            {
                directConversationsHit.TrySetResult();
                return Task.FromResult(JsonOk(new DirectConversationListResponse([])));
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        });

        var releaseDeferral = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var observedDelays = new List<TimeSpan>();
        int scheduledCount = 0;
        var allFourScheduled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        using var session = new MumboSessionStore(
            transport,
            bookmarkStore: null,
            clientFactory: baseUrl => new MumboApiClient(baseUrl, new HttpClient(handler, disposeHandler: false)),
            postJoinRefreshDelayScheduler: (delay, ct) =>
            {
                lock (observedDelays)
                {
                    observedDelays.Add(delay);
                    if (++scheduledCount >= 4)
                    {
                        allFourScheduled.TrySetResult();
                    }
                }

                return releaseDeferral.Task.WaitAsync(ct);
            });

        await session.ConnectAsync(DefaultBookmark());
        await session.JoinChannelAsync("ch-a");
        Task<bool> dmTask = session.SchedulePostJoinDirectConversationsRefreshAsync();

        // Critical active channel history mount executes immediately without waiting for deferral.
        await historyHit.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await allFourScheduled.Task.WaitAsync(TimeSpan.FromSeconds(5));

        // None of the non-critical post-join refreshes may execute before the deferral window elapses.
        Assert.False(channelsPostJoinHit.Task.IsCompleted);
        Assert.False(presencePostJoinHit.Task.IsCompleted);
        Assert.False(livePostJoinHit.Task.IsCompleted);
        Assert.False(readCursorsPostJoinHit.Task.IsCompleted);
        Assert.False(directConversationsHit.Task.IsCompleted);

        lock (observedDelays)
        {
            Assert.All(observedDelays, d => Assert.InRange(d, TimeSpan.FromMilliseconds(250), TimeSpan.FromMilliseconds(300)));
        }

        // Release deferral window: all non-critical refreshes execute and complete cleanly.
        releaseDeferral.SetResult();
        Assert.True(await dmTask.WaitAsync(TimeSpan.FromSeconds(5)));
        await Task.WhenAll(
            channelsPostJoinHit.Task,
            presencePostJoinHit.Task,
            livePostJoinHit.Task,
            readCursorsPostJoinHit.Task,
            directConversationsHit.Task).WaitAsync(TimeSpan.FromSeconds(5));
    }

    [Theory]
    [InlineData("supersede")]
    [InlineData("disconnect")]
    [InlineData("dispose")]
    public async Task PostJoinRefreshes_CancelCleanlyBeforeDeferralCompletes(string cancelMode)
    {
        var transport = new WarmSpyVoiceTransport();
        int channelsCalls = 0;
        int presenceCalls = 0;
        int liveCalls = 0;
        int cursorCalls = 0;
        int dmCalls = 0;

        var handler = new DelegateHttpMessageHandler((request, _) =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            if (path == "/healthz") return Task.FromResult(JsonOk(new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonOk(DefaultServerInfo()));
            if (path == "/api/v1/channels")
            {
                Interlocked.Increment(ref channelsCalls);
                return Task.FromResult(JsonOk(new ChannelsResponse(DefaultChannels())));
            }

            if (path == "/api/v1/presence")
            {
                Interlocked.Increment(ref presenceCalls);
                return Task.FromResult(JsonOk(new PresenceResponse([])));
            }

            if (path == "/api/v1/channels/ch-a/token") return Task.FromResult(JsonOk(MakeToken("ch-a", "mumbo-lobby", FakeJwtA)));
            if (path == "/api/v1/channels/ch-b/token") return Task.FromResult(JsonOk(MakeToken("ch-b", "mumbo-studio-b", FakeJwtB)));
            if (path == "/api/v1/channels/ch-a/live")
            {
                Interlocked.Increment(ref liveCalls);
                return Task.FromResult(JsonOk(new ChannelLiveResponse("ch-a", "mumbo-lobby", false, true, 4, 0, [])));
            }

            if (path == "/api/v1/channels/ch-a/read-cursors")
            {
                Interlocked.Increment(ref cursorCalls);
                return Task.FromResult(JsonOk(new ChannelReadCursorsResponse("ch-a", [], 0)));
            }

            if (path == "/api/v1/direct-messages")
            {
                Interlocked.Increment(ref dmCalls);
                return Task.FromResult(JsonOk(new DirectConversationListResponse([])));
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        });

        var releaseWave1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var wave2Gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int cancelledCount = 0;
        int scheduledCount = 0;
        var allScheduled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var session = new MumboSessionStore(
            transport,
            bookmarkStore: null,
            clientFactory: baseUrl => new MumboApiClient(baseUrl, new HttpClient(handler, disposeHandler: false)),
            postJoinRefreshDelayScheduler: async (_, ct) =>
            {
                int index = Interlocked.Increment(ref scheduledCount);
                if (index >= 4)
                {
                    allScheduled.TrySetResult();
                }

                Task gate = index <= 4 ? releaseWave1.Task : wave2Gate.Task;
                try
                {
                    await gate.WaitAsync(ct);
                }
                catch (OperationCanceledException)
                {
                    Interlocked.Increment(ref cancelledCount);
                    throw;
                }
            });

        try
        {
            await session.ConnectAsync(DefaultBookmark());
            int baselineChannels = channelsCalls;
            int baselinePresence = presenceCalls;

            await session.JoinChannelAsync("ch-a");
            Task<bool> dmTask = session.SchedulePostJoinDirectConversationsRefreshAsync();
            await allScheduled.Task.WaitAsync(TimeSpan.FromSeconds(5));

            switch (cancelMode)
            {
                case "supersede":
                    await session.JoinChannelAsync("ch-b");
                    break;
                case "disconnect":
                    await session.DisconnectAsync();
                    break;
                case "dispose":
                    session.Dispose();
                    break;
            }

            Assert.False(await dmTask.WaitAsync(TimeSpan.FromSeconds(5)));

            // Release wave 1 gate afterward so any uncancelled ch-a continuation would run immediately.
            releaseWave1.SetResult();
            await Task.Delay(50);

            Assert.True(Volatile.Read(ref cancelledCount) >= 4);
            Assert.Equal(baselineChannels, channelsCalls);
            Assert.Equal(baselinePresence, presenceCalls);
            Assert.Equal(0, liveCalls);
            Assert.Equal(0, cursorCalls);
            Assert.Equal(0, dmCalls);
        }
        finally
        {
            session.Dispose();
            releaseWave1.TrySetResult();
            wave2Gate.TrySetResult();
        }
    }

    private static MumboSessionStore CreateSession(HttpMessageHandler handler, IVoiceTransport transport)
    {
        return new MumboSessionStore(
            transport,
            bookmarkStore: null,
            clientFactory: baseUrl => new MumboApiClient(baseUrl, new HttpClient(handler, disposeHandler: false)));
    }

    private static ServerBookmark DefaultBookmark() =>
        new("srv-1", "Demo Server", BaseUrl, "alice", "Alice");

    private static ServerInfo DefaultServerInfo() =>
        new("Demo Server", "0.1.0", "1", LiveKitUrl, "ch-a", 3);

    private static IReadOnlyList<Channel> DefaultChannels() =>
    [
        new("ch-a", null, "Lobby", "", 0, 0, "mumbo-lobby", "2026-01-01T00:00:00Z"),
        new("ch-b", "ch-a", "Studio B", "", 1, 8, "mumbo-studio-b", "2026-01-01T00:00:00Z"),
        new("ch-c", "ch-a", "Studio C", "", 2, 8, "mumbo-studio-c", "2026-01-01T00:00:00Z"),
    ];

    private static JoinTokenResponse MakeToken(string channelId, string roomName, string jwt, string url = LiveKitUrl) =>
        new(url, jwt, channelId, roomName, "alice", "Alice", "2026-12-31T00:00:00Z");

    private static HttpResponseMessage JsonOk<T>(T value)
    {
        var response = new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(JsonSerializer.Serialize(value), Encoding.UTF8),
        };
        response.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");
        return response;
    }

    private sealed class DelegateHttpMessageHandler(
        Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            handler(request, cancellationToken);
    }

    private sealed class WarmSpyVoiceTransport : IVoiceTransport
    {
        private readonly MockVoiceTransport _inner = new();

        public List<string> Ops { get; } = [];

        public VoiceConnectionState ConnectionState => _inner.ConnectionState;
        public string? ActiveChannelId => _inner.ActiveChannelId;
        public string? ActiveRoomName => _inner.ActiveRoomName;
        public bool IsMuted => _inner.IsMuted;
        public bool IsDeafened => _inner.IsDeafened;
        public bool IsTransmitting => _inner.IsTransmitting;
        public IReadOnlyList<ParticipantState> Participants => _inner.Participants;
        public ChannelSwitchStatus ChannelSwitchStatus => _inner.ChannelSwitchStatus;

        public event EventHandler? StateChanged
        {
            add => _inner.StateChanged += value;
            remove => _inner.StateChanged -= value;
        }

        public event EventHandler<ChannelSwitchStatus>? SwitchStatusChanged
        {
            add => _inner.SwitchStatusChanged += value;
            remove => _inner.SwitchStatusChanged -= value;
        }

        public Func<string, CancellationToken, Task>? OnBeginAsync { get; init; }

        public Func<Task>? OnConnectAsync { get; init; }

        public async Task<ulong> BeginChannelSwitchAsync(
            string targetChannelId,
            string targetRoomName,
            string? targetServerUrl,
            CancellationToken cancellationToken = default)
        {
            if (OnBeginAsync is not null)
            {
                await OnBeginAsync(targetChannelId, cancellationToken);
            }

            ulong gen = await _inner.BeginChannelSwitchAsync(targetChannelId, targetRoomName, targetServerUrl, cancellationToken);
            Ops.Add($"begin:{gen}:{targetChannelId}");
            return gen;
        }

        public async Task<bool> ConnectChannelSwitchAsync(
            ulong generation,
            JoinTokenResponse token,
            CancellationToken cancellationToken = default)
        {
            bool ok = await _inner.ConnectChannelSwitchAsync(generation, token, cancellationToken);
            if (ok)
            {
                Ops.Add($"warm-connect:{token.ChannelId}");
            }

            return ok;
        }

        public Task CancelChannelSwitchAsync(ulong generation = 0, CancellationToken cancellationToken = default)
        {
            Ops.Add($"cancel:{generation}");
            return _inner.CancelChannelSwitchAsync(generation, cancellationToken);
        }

        public async Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default)
        {
            Ops.Add($"connect:{token.ChannelId}");
            if (OnConnectAsync is not null)
            {
                await OnConnectAsync();
            }

            await _inner.ConnectAsync(token, cancellationToken);
        }

        public Task DisconnectAsync(CancellationToken cancellationToken = default)
        {
            Ops.Add("disconnect");
            return _inner.DisconnectAsync(cancellationToken);
        }

        public Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default) =>
            _inner.SetMutedAsync(muted, cancellationToken);

        public Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default) =>
            _inner.SetDeafenedAsync(deafened, cancellationToken);

        public Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default) =>
            _inner.SetTransmittingAsync(transmitting, cancellationToken);
    }
}
