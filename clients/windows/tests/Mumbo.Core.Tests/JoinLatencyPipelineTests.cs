using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class JoinLatencyPipelineTests
{
    private const string BaseUrl = "http://127.0.0.1:8080";
    private const string LiveKitWssUrl = "wss://sfu.example.com:7880";
    private const string FakeJwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJhbGljZSJ9.fake_sig_secret";

    [Fact]
    public void ServerTimingMetrics_ParsesKnownDurationsAndIgnoresDescriptionsAndSecrets()
    {
        string[] headers =
        [
            "acl;desc=\"secret,token=eyJhbGciOi;alice\";dur=0.4, conflict;dur=12.5, unknown;dur=99.9",
            "MINT;dur=\"1.25\", acl;dur=-5, conflict;dur=NaN, mint;dur=Infinity",
        ];

        ServerTimingMetrics parsed = ServerTimingMetrics.Parse(headers);

        Assert.True(parsed.HasAny);
        Assert.Equal(0.4, parsed.AclMs);
        Assert.Equal(12.5, parsed.ConflictMs);
        Assert.Equal(1.25, parsed.MintMs);

        string formatted = parsed.ToString();
        Assert.Contains("acl=0.4ms", formatted, StringComparison.Ordinal);
        Assert.Contains("conflict=12.5ms", formatted, StringComparison.Ordinal);
        Assert.Contains("mint=1.2ms", formatted, StringComparison.Ordinal);
        Assert.DoesNotContain("eyJ", formatted, StringComparison.Ordinal);
        Assert.DoesNotContain("alice", formatted, StringComparison.Ordinal);
        Assert.DoesNotContain("secret", formatted, StringComparison.Ordinal);
        Assert.DoesNotContain("unknown", formatted, StringComparison.Ordinal);
        Assert.Equal(ServerTimingMetrics.Empty, ServerTimingMetrics.Parse((string?)null));
        Assert.Equal("none", ServerTimingMetrics.Empty.ToString());
    }

    [Fact]
    public async Task RequestJoinTokenWithTimingAsync_CapturesServerTimingWithoutLeakingSecrets()
    {
        bool includeHeader = true;
        var handler = new DelegateHttpMessageHandler((request, _) =>
        {
            var resp = JsonOk(MakeToken("ch-a", "mumbo-a", FakeJwt));
            if (includeHeader)
            {
                resp.Headers.TryAddWithoutValidation(
                    "Server-Timing",
                    "acl;dur=0.6, conflict;dur=3.2;desc=\"alice_secret\", mint;dur=0.9");
            }

            return Task.FromResult(resp);
        });

        using var http = new HttpClient(handler);
        var client = new MumboApiClient(BaseUrl, http);

        (JoinTokenResponse token, ServerTimingMetrics timing) = await client.RequestJoinTokenWithTimingAsync(
            "ch-a",
            new JoinTokenRequest("alice", "Alice", Metadata: "super-password"));

        Assert.Equal(FakeJwt, token.Token);
        Assert.Equal(0.6, timing.AclMs);
        Assert.Equal(3.2, timing.ConflictMs);
        Assert.Equal(0.9, timing.MintMs);
        Assert.Equal(timing, client.LastJoinTokenServerTiming);

        var diag = new JoinTimingDiagnostics(
            ServerConnectMs: 14.2,
            TokenMintMs: 8.5,
            ServerAclMs: timing.AclMs,
            ServerConflictMs: timing.ConflictMs,
            ServerMintMs: timing.MintMs,
            AudioPrepMs: 6.1,
            MediaConnectMs: 42.0,
            MicPublishMs: 19.3,
            TimeToEnterMs: 51.0,
            TotalReadyMs: 70.3);
        string text = diag.ToString();
        Assert.Contains("connect=14.2ms", text, StringComparison.Ordinal);
        Assert.Contains("srv_acl=0.6ms", text, StringComparison.Ordinal);
        Assert.Contains("srv_conflict=3.2ms", text, StringComparison.Ordinal);
        Assert.Contains("srv_mint=0.9ms", text, StringComparison.Ordinal);
        Assert.Contains("total=70.3ms", text, StringComparison.Ordinal);
        Assert.DoesNotContain(FakeJwt, text, StringComparison.Ordinal);
        Assert.DoesNotContain("alice", text, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("super-password", text, StringComparison.Ordinal);
        Assert.DoesNotContain("?", text, StringComparison.Ordinal);

        includeHeader = false;
        (_, ServerTimingMetrics emptyTiming) = await client.RequestJoinTokenWithTimingAsync(
            "ch-a",
            new JoinTokenRequest("alice", "Alice"));
        Assert.Equal(ServerTimingMetrics.Empty, emptyTiming);
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("ftp://sfu.example.com:21")]
    [InlineData("file:///etc/passwd")]
    [InlineData("javascript:alert(1)")]
    [InlineData("wss://user:pass@sfu.example.com:7880")]
    [InlineData("https://token@sfu.example.com")]
    [InlineData("wss://sfu.example.com:0")]
    [InlineData("wss://sfu.example.com:99999")]
    [InlineData("wss://sfu.example.com\\evil")]
    [InlineData("wss://sfu.example.com\r\nHost:evil")]
    [InlineData("not-a-url")]
    [InlineData("wss://")]
    public void PrewarmLiveKitEndpoint_RejectsUnsafeOrInvalidUrls(string? url)
    {
        Assert.False(MumboApiClient.TryValidatePrewarmEndpoint(url, out Uri? endpoint, out _));
        Assert.Null(endpoint);
    }

    [Theory]
    [InlineData("wss://sfu.example.com:7880/rtc?access_token=eyJsecret#frag", "wss://sfu.example.com:7880/", true)]
    [InlineData("https://sfu.example.com/health?x=1", "https://sfu.example.com/", true)]
    [InlineData("ws://127.0.0.1:7880/rtc?token=abc", "ws://127.0.0.1:7880/", false)]
    [InlineData("http://127.0.0.1:7880", "http://127.0.0.1:7880/", false)]
    public void PrewarmLiveKitEndpoint_AcceptsValidUrlsAndStripsQueryAndFragment(
        string input,
        string expectedOrigin,
        bool expectedTls)
    {
        Assert.True(MumboApiClient.TryValidatePrewarmEndpoint(input, out Uri? endpoint, out bool useTls));
        Assert.NotNull(endpoint);
        Assert.Equal(expectedOrigin, endpoint.ToString());
        Assert.Equal(expectedTls, useTls);
        Assert.DoesNotContain("token", endpoint.ToString(), StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("frag", endpoint.ToString(), StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task PrewarmLiveKitEndpointCore_IsBestEffortBoundedAndNeverThrows()
    {
        bool ok = await MumboApiClient.PrewarmLiveKitEndpointCoreAsync(
            LiveKitWssUrl,
            TimeSpan.FromSeconds(1),
            dnsResolver: (_, _) => Task.FromResult<IPAddress[]>([IPAddress.Loopback]),
            tcpTlsConnector: (_, port, tls, _, _) =>
            {
                Assert.Equal(7880, port);
                Assert.True(tls);
                return Task.CompletedTask;
            },
            CancellationToken.None);
        Assert.True(ok);

        bool dnsFailed = await MumboApiClient.PrewarmLiveKitEndpointCoreAsync(
            LiveKitWssUrl,
            TimeSpan.FromSeconds(1),
            dnsResolver: (_, _) => throw new InvalidOperationException("dns boom"),
            tcpTlsConnector: null,
            CancellationToken.None);
        Assert.False(dnsFailed);

        bool timedOut = await MumboApiClient.PrewarmLiveKitEndpointCoreAsync(
            LiveKitWssUrl,
            TimeSpan.FromMilliseconds(40),
            dnsResolver: async (_, ct) =>
            {
                await Task.Delay(TimeSpan.FromSeconds(5), ct);
                return [IPAddress.Loopback];
            },
            tcpTlsConnector: null,
            CancellationToken.None);
        Assert.False(timedOut);

        bool emptyDns = await MumboApiClient.PrewarmLiveKitEndpointCoreAsync(
            LiveKitWssUrl,
            TimeSpan.FromSeconds(1),
            dnsResolver: (_, _) => Task.FromResult<IPAddress[]>([]),
            tcpTlsConnector: null,
            CancellationToken.None);
        Assert.False(emptyDns);

        bool rejected = await MumboApiClient.PrewarmLiveKitEndpointCoreAsync(
            "wss://user:secret@sfu.example.com:7880",
            TimeSpan.FromSeconds(1),
            dnsResolver: (_, _) => throw new InvalidOperationException("must not resolve"),
            tcpTlsConnector: null,
            CancellationToken.None);
        Assert.False(rejected);
    }

    [Fact]
    public async Task ConnectAsync_FansOutConcurrently_PrewarmsNonBlocking_AndKeepsHardwareIdle()
    {
        var serverStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var channelsStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var presenceStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseAll = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var prewarmCalled = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        var prewarmBlock = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

        var handler = new DelegateHttpMessageHandler(async (request, _) =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            switch (path)
            {
                case "/healthz":
                    return JsonOk(new HealthResponse("ok"));
                case "/api/v1/server":
                    serverStarted.TrySetResult();
                    await releaseAll.Task;
                    return JsonOk(new ServerInfo("Mumbo", "0.1.0", "1", LiveKitWssUrl, "root", 2));
                case "/api/v1/channels":
                    channelsStarted.TrySetResult();
                    await releaseAll.Task;
                    return JsonOk(new ChannelsResponse(DefaultChannels()));
                case "/api/v1/presence":
                    presenceStarted.TrySetResult();
                    await releaseAll.Task;
                    return JsonOk(new PresenceResponse([]));
                default:
                    return new HttpResponseMessage(HttpStatusCode.NotFound);
            }
        });

        var transport = new SpyLatencyTransport();
        using var http = new HttpClient(handler);
        using var session = new MumboSessionStore(
            transport,
            new InMemoryBookmarkStore(),
            url => new MumboApiClient(url, http))
        {
            LiveKitPrewarmHandler = async (_, url, _) =>
            {
                prewarmCalled.TrySetResult(url);
                return await prewarmBlock.Task;
            },
        };

        Task connectTask = session.ConnectAsync(DefaultBookmark());

        // Proves all 3 calls are launched concurrently rather than sequentially.
        await Task.WhenAll(serverStarted.Task, channelsStarted.Task, presenceStarted.Task)
            .WaitAsync(TimeSpan.FromSeconds(5));
        releaseAll.SetResult();

        // ConnectAsync must complete even while pre-warm is still blocked!
        await connectTask.WaitAsync(TimeSpan.FromSeconds(5));
        string prewarmedUrl = await prewarmCalled.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal(LiveKitWssUrl, prewarmedUrl);
        Assert.True(session.IsConnected);
        Assert.NotNull(session.LastJoinTimingDiagnostics.ServerConnectMs);
        Assert.Equal(0, transport.SetTransmittingCalls);
        Assert.Equal(0, transport.ListAudioDevicesCalls);
        Assert.Equal(VoiceConnectionState.Disconnected, session.VoiceState);

        prewarmBlock.SetResult(true);
    }

    [Fact]
    public async Task ConnectAsync_SpeculativeAutoJoinToken_ReusesOnce_AndFallsBackWhenDeletedOrDenied()
    {
        int tokenCalls = 0;
        bool denyToken = false;
        bool includeTargetChannel = true;

        var handler = new DelegateHttpMessageHandler((request, _) =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            switch (path)
            {
                case "/healthz":
                    return Task.FromResult(JsonOk(new HealthResponse("ok")));
                case "/api/v1/server":
                    return Task.FromResult(JsonOk(new ServerInfo("Mumbo", "0.1.0", "1", "ws://127.0.0.1:7880", "root", 2)));
                case "/api/v1/channels":
                    IReadOnlyList<Channel> channels = includeTargetChannel
                        ? DefaultChannels()
                        : [DefaultChannels()[0]];
                    return Task.FromResult(JsonOk(new ChannelsResponse(channels)));
                case "/api/v1/presence":
                    return Task.FromResult(JsonOk(new PresenceResponse([])));
                case "/api/v1/channels/ch-a/token":
                    Interlocked.Increment(ref tokenCalls);
                    if (denyToken)
                    {
                        return Task.FromResult(JsonError(HttpStatusCode.Forbidden, "channel_password_required", "password required"));
                    }

                    var resp = JsonOk(MakeToken("ch-a", "mumbo-a", FakeJwt));
                    resp.Headers.TryAddWithoutValidation("Server-Timing", "acl;dur=0.5, conflict;dur=0.2, mint;dur=0.3");
                    return Task.FromResult(resp);
                default:
                    return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
            }
        });

        var transport = new SpyLatencyTransport();
        using var http = new HttpClient(handler);
        using var session = new MumboSessionStore(
            transport,
            new InMemoryBookmarkStore(),
            url => new MumboApiClient(url, http))
        {
            LiveKitPrewarmHandler = (_, _, _) => Task.FromResult(true),
        };

        // 1. Valid auto-join target: speculative fetch runs on connect, reused on JoinChannelAsync (1 HTTP call total).
        await session.ConnectAsync(DefaultBookmark(), autoJoinChannelId: "ch-a");
        Assert.True(session.HasSpeculativeJoinToken);
        Assert.Equal(0, transport.SetTransmittingCalls); // Idle connect keeps mic untouched.
        await session.JoinChannelAsync("ch-a");
        Assert.Equal(1, tokenCalls);
        Assert.Equal("ch-a", session.ActiveChannelId);
        Assert.Equal(0.5, session.LastJoinTimingDiagnostics.ServerAclMs);
        Assert.Equal(0.2, session.LastJoinTimingDiagnostics.ServerConflictMs);
        Assert.Equal(0.3, session.LastJoinTimingDiagnostics.ServerMintMs);
        Assert.False(session.HasSpeculativeJoinToken);

        // 2. Deleted target channel: speculative token discarded, browsing state preserved.
        tokenCalls = 0;
        includeTargetChannel = false;
        await session.ConnectAsync(DefaultBookmark(), autoJoinChannelId: "ch-a");
        Assert.True(session.IsConnected);
        Assert.False(session.HasSpeculativeJoinToken);
        Assert.Equal(VoiceConnectionState.Disconnected, session.VoiceState);
        Assert.Equal(ToastSeverity.Success, session.LatestToast?.Severity);

        // 3. Password-gated / 403 target channel: connect still succeeds cleanly; explicit join retries and throws.
        tokenCalls = 0;
        transport.SetTransmittingCalls = 0;
        includeTargetChannel = true;
        denyToken = true;
        await session.ConnectAsync(DefaultBookmark(), autoJoinChannelId: "ch-a");
        Assert.True(session.IsConnected);
        Assert.Equal(VoiceConnectionState.Disconnected, session.VoiceState);
        Assert.Equal(0, transport.SetTransmittingCalls);
        Assert.Equal(ToastSeverity.Success, session.LatestToast?.Severity);

        MumboApiException ex = await Assert.ThrowsAsync<MumboApiException>(() => session.JoinChannelAsync("ch-a"));
        Assert.Equal(HttpStatusCode.Forbidden, ex.StatusCode);
        Assert.Equal("channel_password_required", ex.ErrorCode);
    }

    [Fact]
    public async Task JoinChannelAsync_OverlapsAudioPrepWithTokenMint_AndDeduplicatesConcurrentRefreshes()
    {
        var audioStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var tokenStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseBoth = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var transport = new SpyLatencyTransport
        {
            OnListAudioDevices = () =>
            {
                audioStarted.TrySetResult();
                releaseBoth.Task.GetAwaiter().GetResult();
                return new AudioDeviceList(
                    Inputs: [new AudioDeviceInfo("mic-1", "Mic 1", "input", 0, IsDefault: true)],
                    Outputs: [new AudioDeviceInfo("spk-1", "Spk 1", "output", 0, IsDefault: true)]);
            },
        };

        var handler = new DelegateHttpMessageHandler(async (request, _) =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            switch (path)
            {
                case "/healthz":
                    return JsonOk(new HealthResponse("ok"));
                case "/api/v1/server":
                    return JsonOk(new ServerInfo("Mumbo", "0.1.0", "1", "ws://127.0.0.1:7880", "root", 2));
                case "/api/v1/channels":
                    return JsonOk(new ChannelsResponse(DefaultChannels()));
                case "/api/v1/presence":
                    return JsonOk(new PresenceResponse([]));
                case "/api/v1/channels/ch-a/token":
                    tokenStarted.TrySetResult();
                    await releaseBoth.Task;
                    return JsonOk(MakeToken("ch-a", "mumbo-a", FakeJwt));
                default:
                    return new HttpResponseMessage(HttpStatusCode.NotFound);
            }
        });

        using var http = new HttpClient(handler);
        using var session = new MumboSessionStore(
            transport,
            new InMemoryBookmarkStore(),
            url => new MumboApiClient(url, http),
            audioDevicePreferenceStore: new StubPrefStore(new AudioDevicePreferences("mic-1", "spk-1")))
        {
            LiveKitPrewarmHandler = (_, _, _) => Task.FromResult(true),
        };

        await session.ConnectAsync(DefaultBookmark());
        Assert.Equal(0, transport.ListAudioDevicesCalls);

        Task joinTask = session.JoinChannelAsync("ch-a");

        // Both audio enumeration and token request MUST be running in parallel before either completes.
        await Task.WhenAll(audioStarted.Task, tokenStarted.Task).WaitAsync(TimeSpan.FromSeconds(5));

        // Concurrent refresh must deduplicate into the same in-flight enumeration.
        Task extraRefresh = session.RefreshAudioDevicesAsync();

        releaseBoth.SetResult();
        await Task.WhenAll(joinTask, extraRefresh).WaitAsync(TimeSpan.FromSeconds(5));

        Assert.Equal(1, transport.ListAudioDevicesCalls);
        Assert.NotNull(session.LastJoinTimingDiagnostics.AudioPrepMs);
        Assert.NotNull(session.LastJoinTimingDiagnostics.TokenMintMs);
        Assert.NotNull(session.LastJoinTimingDiagnostics.TimeToEnterMs);
    }

    [Fact]
    public async Task JoinChannelAsync_NonBlockingMicEnable_SurfacesError_AndIsolatesStaleGeneration()
    {
        var micStartedA = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var micGateA = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var micFailA = false;
        int micCallCount = 0;

        var transport = new SpyLatencyTransport
        {
            OnSetTransmittingAsync = async (transmitting, ct) =>
            {
                if (!transmitting)
                {
                    return;
                }

                int idx = Interlocked.Increment(ref micCallCount);
                if (idx == 1)
                {
                    micStartedA.TrySetResult();
                    await micGateA.Task;
                    if (micFailA)
                    {
                        throw new InvalidOperationException("microphone permission denied");
                    }
                }
            },
        };

        var handler = new DelegateHttpMessageHandler((request, _) =>
        {
            string path = request.RequestUri?.AbsolutePath ?? string.Empty;
            return path switch
            {
                "/healthz" => Task.FromResult(JsonOk(new HealthResponse("ok"))),
                "/api/v1/server" => Task.FromResult(JsonOk(new ServerInfo("Mumbo", "0.1.0", "1", "ws://127.0.0.1:7880", "root", 2))),
                "/api/v1/channels" => Task.FromResult(JsonOk(new ChannelsResponse(DefaultChannels()))),
                "/api/v1/presence" => Task.FromResult(JsonOk(new PresenceResponse([]))),
                "/api/v1/channels/ch-a/token" => Task.FromResult(JsonOk(MakeToken("ch-a", "mumbo-a", FakeJwt))),
                "/api/v1/channels/ch-b/token" => Task.FromResult(JsonOk(MakeToken("ch-b", "mumbo-b", FakeJwt))),
                _ => Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound)),
            };
        });

        using var http = new HttpClient(handler);
        using var session = new MumboSessionStore(
            transport,
            new InMemoryBookmarkStore(),
            url => new MumboApiClient(url, http))
        {
            LiveKitPrewarmHandler = (_, _, _) => Task.FromResult(true),
        };

        await session.ConnectAsync(DefaultBookmark());

        // Case 1: Ready commits while SetTransmittingAsync(true) is still blocked.
        await session.JoinChannelAsync("ch-a").WaitAsync(TimeSpan.FromSeconds(5));
        await micStartedA.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal("ch-a", session.ActiveChannelId);
        Assert.False(session.IsChannelSwitching);
        Assert.Equal(ChannelSwitchPhase.Idle, session.SwitchPhase);
        Assert.Equal("Joined channel", session.LatestToast?.Title);
        Assert.NotNull(session.LastJoinTimingDiagnostics.TimeToEnterMs);
        Assert.Null(session.LastJoinTimingDiagnostics.MicPublishMs);

        // Fail A's mic publish while A is still the active generation -> surfaces Microphone error toast.
        micFailA = true;
        micGateA.SetResult();
        await SpinUntilAsync(() => session.LatestToast?.Title == "Microphone error");
        Assert.Contains("permission denied", session.LatestToast?.Message ?? string.Empty, StringComparison.OrdinalIgnoreCase);

        // Case 2: Superseded generation failure MUST NOT clobber newer switch B's toast or diagnostics.
        await session.LeaveChannelAsync();
        micCallCount = 0;
        micStartedA = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        micGateA = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        micFailA = true;
        await session.JoinChannelAsync("ch-a").WaitAsync(TimeSpan.FromSeconds(5));
        await micStartedA.Task.WaitAsync(TimeSpan.FromSeconds(5));

        await session.JoinChannelAsync("ch-b").WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal("ch-b", session.ActiveChannelId);
        Assert.Equal("Joined channel", session.LatestToast?.Title);
        Assert.Contains("Studio B", session.LatestToast?.Message ?? string.Empty, StringComparison.Ordinal);

        // Now release stale A failure.
        micGateA.SetResult();
        await Task.Delay(50);

        Assert.Equal("ch-b", session.ActiveChannelId);
        Assert.Equal("Joined channel", session.LatestToast?.Title);
        Assert.Contains("Studio B", session.LatestToast?.Message ?? string.Empty, StringComparison.Ordinal);
    }

    [Fact]
    public async Task NativeVoiceTransport_MediaConnectTimingHook_RecordsOperationsAndIsolatesHookErrors()
    {
        var recorded = new List<(string Op, double Ms)>();
        using var transport = new NativeVoiceTransport(new MockVoiceTransport())
        {
            MediaConnectTimingHook = (op, ms) =>
            {
                recorded.Add((op, ms));
                throw new InvalidOperationException("observer bug");
            },
        };

        await transport.ConnectAsync(MakeToken("ch-a", "mumbo-a", FakeJwt));
        Assert.NotNull(transport.LastMediaConnectMs);
        Assert.True(transport.LastMediaConnectMs >= 0);

        ulong gen = await transport.BeginChannelSwitchAsync("ch-b", "mumbo-b", "ws://127.0.0.1:7880");
        bool committed = await transport.ConnectChannelSwitchAsync(gen, MakeToken("ch-b", "mumbo-b", FakeJwt));
        Assert.True(committed);
        Assert.Equal(["connect", "warm_switch"], recorded.Select(r => r.Op).ToArray());
        Assert.All(recorded, r => Assert.True(r.Ms >= 0 && double.IsFinite(r.Ms)));
    }

    private static async Task SpinUntilAsync(Func<bool> predicate, int timeoutMs = 2000)
    {
        var deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
        while (!predicate())
        {
            if (DateTime.UtcNow >= deadline)
            {
                Assert.Fail("Condition was not satisfied within timeout.");
            }

            await Task.Delay(10);
        }
    }

    private static ServerBookmark DefaultBookmark() =>
        new("dev", "Dev", BaseUrl, "alice", "Alice");

    private static IReadOnlyList<Channel> DefaultChannels() =>
    [
        new("root", null, "Root", string.Empty, 0, 0, "mumbo-root", "2026-12-26T00:00:00Z"),
        new("ch-a", "root", "Studio A", string.Empty, 1, 0, "mumbo-a", "2026-12-26T00:00:00Z"),
        new("ch-b", "root", "Studio B", string.Empty, 2, 0, "mumbo-b", "2026-12-26T00:00:00Z"),
    ];

    private static JoinTokenResponse MakeToken(string channelId, string roomName, string jwt) =>
        new(
            Url: "ws://127.0.0.1:7880",
            Token: jwt,
            ChannelId: channelId,
            RoomName: roomName,
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2026-12-27T00:00:00Z");

    private static HttpResponseMessage JsonOk<T>(T payload) =>
        new(HttpStatusCode.OK)
        {
            Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json"),
        };

    private static HttpResponseMessage JsonError(HttpStatusCode status, string code, string message) =>
        new(status)
        {
            Content = new StringContent(
                JsonSerializer.Serialize(new ApiErrorEnvelope(new ApiErrorDetail(code, message))),
                Encoding.UTF8,
                "application/json"),
        };

    private sealed class InMemoryBookmarkStore : IBookmarkStore
    {
        private List<ServerBookmark> _items = [];
        public IReadOnlyList<ServerBookmark> Load() => _items;
        public void Save(IReadOnlyList<ServerBookmark> bookmarks) => _items = [.. bookmarks];
    }

    private sealed class StubPrefStore(AudioDevicePreferences prefs) : IAudioDevicePreferenceStore
    {
        public AudioDevicePreferences Load() => prefs;
        public void Save(AudioDevicePreferences preferences) { }
    }

    private sealed class DelegateHttpMessageHandler(
        Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken) =>
            handler(request, cancellationToken);
    }

    private sealed class SpyLatencyTransport : IVoiceTransport
    {
        private readonly MockVoiceTransport _inner = new();

        public int SetTransmittingCalls;
        public int ListAudioDevicesCalls;

        public Func<AudioDeviceList>? OnListAudioDevices { get; init; }
        public Func<bool, CancellationToken, Task>? OnSetTransmittingAsync { get; init; }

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

        public AudioDeviceList ListAudioDevices()
        {
            Interlocked.Increment(ref ListAudioDevicesCalls);
            return OnListAudioDevices is not null ? OnListAudioDevices() : _inner.ListAudioDevices();
        }

        public Task<ulong> BeginChannelSwitchAsync(
            string targetChannelId,
            string targetRoomName,
            string? targetServerUrl,
            CancellationToken cancellationToken = default) =>
            _inner.BeginChannelSwitchAsync(targetChannelId, targetRoomName, targetServerUrl, cancellationToken);

        public Task<bool> ConnectChannelSwitchAsync(
            ulong generation,
            JoinTokenResponse token,
            CancellationToken cancellationToken = default) =>
            _inner.ConnectChannelSwitchAsync(generation, token, cancellationToken);

        public Task CancelChannelSwitchAsync(ulong generation = 0, CancellationToken cancellationToken = default) =>
            _inner.CancelChannelSwitchAsync(generation, cancellationToken);

        public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default) =>
            _inner.ConnectAsync(token, cancellationToken);

        public Task DisconnectAsync(CancellationToken cancellationToken = default) =>
            _inner.DisconnectAsync(cancellationToken);

        public Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default) =>
            _inner.SetMutedAsync(muted, cancellationToken);

        public Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default) =>
            _inner.SetDeafenedAsync(deafened, cancellationToken);

        public async Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default)
        {
            Interlocked.Increment(ref SetTransmittingCalls);
            if (OnSetTransmittingAsync is not null)
            {
                await OnSetTransmittingAsync(transmitting, cancellationToken);
            }

            await _inner.SetTransmittingAsync(transmitting, cancellationToken);
        }
    }
}
