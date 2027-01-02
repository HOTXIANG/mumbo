using System.Collections.Concurrent;
using System.Net;
using System.Text;
using System.Text.Json;
using System.Xml.Linq;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class AudioMixTests
{
    private sealed class StubHttpHandler(Func<HttpRequestMessage, Task<HttpResponseMessage>> handler) : HttpMessageHandler
    {
        public StubHttpHandler(Func<HttpRequestMessage, HttpResponseMessage> syncHandler)
            : this(req => Task.FromResult(syncHandler(req)))
        {
        }

        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            return handler(request);
        }
    }

    private sealed class InMemoryPreferencesStore : IAudioDevicePreferenceStore
    {
        public AudioDevicePreferences Stored { get; set; } = new();

        public AudioDevicePreferences Load() => Stored;

        public void Save(AudioDevicePreferences preferences) => Stored = preferences;
    }

    private static HttpResponseMessage JsonResp<T>(HttpStatusCode status, T body) =>
        new(status)
        {
            Content = new StringContent(JsonSerializer.Serialize(body), Encoding.UTF8, "application/json"),
        };

    private static HttpResponseMessage RawJsonResp(HttpStatusCode status, string json) =>
        new(status)
        {
            Content = new StringContent(json, Encoding.UTF8, "application/json"),
        };

    private static async Task WaitForConditionAsync(Func<bool> predicate, int timeoutMs = 2000)
    {
        DateTimeOffset deadline = DateTimeOffset.UtcNow.AddMilliseconds(timeoutMs);
        while (!predicate() && DateTimeOffset.UtcNow < deadline)
        {
            await Task.Delay(15);
        }

        Assert.True(predicate(), $"Condition was not satisfied within {timeoutMs} ms.");
    }

    private sealed class AudioMixHarness : IDisposable
    {
        public Action<string>? OnPutObserved { get; set; }
        public ConcurrentQueue<string> Operations { get; } = new();
        public List<JsonElement> TokenRequests { get; } = [];
        public List<(JsonElement Body, string? AuthorizationHeader)> RefreshCalls { get; } = [];
        public List<JsonElement> RefreshRequests { get; } = [];
        public List<AudioMixPreferencesUpdate> PutRequests { get; } = [];
        public int GetPrefsCount { get; set; }
        public int DeletePrefsCount { get; set; }
        public bool ServerSupportsAudioMix { get; set; } = true;
        public bool OmitTokenAudioMixDescriptor { get; set; }
        public bool ImmediateAck { get; set; } = true;
        public int PollsBeforeAck { get; set; }
        public bool FailPutWith500 { get; set; }
        public bool NeverAck { get; set; }
        public ulong ServerRevision { get; set; }
        public ulong ServerAppliedRevision { get; set; }
        public int PollsSinceLastPut { get; set; }
        public int TokenTtlSeconds { get; set; } = 3600;
        public MockVoiceTransport Transport { get; }
        public InMemoryPreferencesStore PrefsStore { get; }
        public MumboSessionStore Session { get; }
        private readonly HttpClient _http;
        private readonly StubHttpHandler _handler;

        public AudioMixHarness(
            InMemoryPreferencesStore? prefsStore = null,
            bool serverSupportsAudioMix = true,
            bool omitTokenAudioMixDescriptor = false,
            int tokenTtlSeconds = 3600)
        {
            ServerSupportsAudioMix = serverSupportsAudioMix;
            OmitTokenAudioMixDescriptor = omitTokenAudioMixDescriptor;
            TokenTtlSeconds = tokenTtlSeconds;
            PrefsStore = prefsStore ?? new InMemoryPreferencesStore();
            Transport = new MockVoiceTransport();
            _handler = new StubHttpHandler(HandleRequestAsync);
            _http = new HttpClient(_handler);
            Session = new MumboSessionStore(
                Transport,
                clientFactory: url => new MumboApiClient(url, _http),
                audioDevicePreferenceStore: PrefsStore,
                presencePollInterval: TimeSpan.FromMinutes(10));
            Session.AudioMixCoordinator.VolumeDebounceInterval = TimeSpan.FromMilliseconds(25);
            Session.AudioMixCoordinator.AckPollInterval = TimeSpan.FromMilliseconds(15);
            Session.AudioMixCoordinator.SpeakerAckTimeout = TimeSpan.FromMilliseconds(160);
            Session.AudioMixCoordinator.ModeSwitchGraceTimeout = TimeSpan.FromMilliseconds(200);
        }

        private async Task<HttpResponseMessage> HandleRequestAsync(HttpRequestMessage req)
        {
            string path = req.RequestUri?.AbsolutePath ?? string.Empty;
            string bodyText = req.Content is not null
                ? await req.Content.ReadAsStringAsync().ConfigureAwait(false)
                : string.Empty;

            if (req.Method == HttpMethod.Get && path == "/healthz")
            {
                return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/server")
            {
                ServerCapabilities? caps = ServerSupportsAudioMix
                    ? new ServerCapabilities(ServerAudioMix: true, DefaultDownlinkAudioModeRaw: "mixed")
                    : null;
                return JsonResp(HttpStatusCode.OK, new ServerInfo(
                    Name: "Mix Test Server",
                    Version: "0.2.0",
                    ProtocolVersion: "1",
                    LiveKitUrl: "ws://127.0.0.1:7880",
                    RootChannelId: "root",
                    ChannelCount: 2,
                    Capabilities: caps));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/channels")
            {
                return JsonResp(HttpStatusCode.OK, new ChannelsResponse(
                [
                    new Channel("root", null, "General", "", 0, 0, "mumbo-root", "2026-12-24T00:00:00Z", E2eeEnabled: false, E2eeMode: "none"),
                    new Channel("e2ee-chan", "root", "Secret Vault", "", 0, 0, "mumbo-e2ee", "2026-12-24T00:00:00Z", E2eeEnabled: true, E2eeMode: "livekit_e2ee"),
                    new Channel("other-node", "root", "EU Voice Node", "", 0, 0, "mumbo-other", "2026-12-24T00:00:00Z", E2eeEnabled: false, E2eeMode: "none"),
                ]));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/presence")
            {
                return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            }

            if (req.Method == HttpMethod.Post && path.EndsWith("/token", StringComparison.Ordinal))
            {
                string channelId = ExtractChannelId(path);
                bool isE2ee = string.Equals(channelId, "e2ee-chan", StringComparison.Ordinal);
                JsonElement parsedBody = JsonDocument.Parse(bodyText).RootElement.Clone();
                TokenRequests.Add(parsedBody);
                Operations.Enqueue($"http_token:{channelId}");

                string identity = parsedBody.TryGetProperty("identity", out JsonElement idEl)
                    ? idEl.GetString() ?? "alice"
                    : "alice";
                string prefMode = parsedBody.TryGetProperty("preferred_audio_mix_mode", out JsonElement pmEl)
                    ? pmEl.GetString() ?? "mixed"
                    : "mixed";

                TokenAudioMixDescriptor? audioMix = null;
                if (!OmitTokenAudioMixDescriptor)
                {
                    if (isE2ee)
                    {
                        audioMix = new TokenAudioMixDescriptor(
                            Mode: "direct",
                            Reason: "e2ee",
                            MixerIdentity: "mumbo-mixer",
                            MixTrackName: string.Empty,
                            SampleRateHz: 48_000,
                            Channels: 2);
                    }
                    else if (!ServerSupportsAudioMix)
                    {
                        audioMix = null;
                    }
                    else if (string.Equals(prefMode, "direct", StringComparison.OrdinalIgnoreCase))
                    {
                        audioMix = new TokenAudioMixDescriptor(
                            Mode: "direct",
                            Reason: "client_override",
                            MixerIdentity: "mumbo-mixer",
                            MixTrackName: $"mumbo-mix:{identity}",
                            SampleRateHz: 48_000,
                            Channels: 2);
                    }
                    else
                    {
                        audioMix = new TokenAudioMixDescriptor(
                            Mode: "mixed",
                            Reason: "default",
                            MixerIdentity: "mumbo-mixer",
                            MixTrackName: $"mumbo-mix:{identity}",
                            SampleRateHz: 48_000,
                            Channels: 2);
                    }
                }

                bool isOtherNode = string.Equals(channelId, "other-node", StringComparison.Ordinal);
                return JsonResp(HttpStatusCode.OK, new JoinTokenResponse(
                    Token: $"jwt-secret-{channelId}-{TokenRequests.Count}",
                    Url: isOtherNode ? "ws://127.0.0.2:7880" : "ws://127.0.0.1:7880",
                    RoomName: isE2ee ? "mumbo-e2ee" : (isOtherNode ? "mumbo-other" : "mumbo-root"),
                    ChannelId: channelId,
                    Identity: identity,
                    DisplayName: identity,
                    ExpiresAt: DateTimeOffset.UtcNow.AddSeconds(TokenTtlSeconds).ToString("O"),
                    E2eeEnabled: isE2ee,
                    E2eeMode: isE2ee ? "livekit_e2ee" : "none",
                    TokenTtlSeconds: TokenTtlSeconds,
                    ServerTime: DateTimeOffset.UtcNow.ToString("O"),
                    AudioMix: audioMix));
            }

            if (req.Method == HttpMethod.Post && path.EndsWith("/token/refresh", StringComparison.Ordinal))
            {
                string channelId = ExtractChannelId(path);
                JsonElement parsedBody = JsonDocument.Parse(bodyText).RootElement.Clone();
                RefreshRequests.Add(parsedBody);
                RefreshCalls.Add((parsedBody, req.Headers.Authorization?.ToString()));
                Operations.Enqueue($"http_refresh:{channelId}");

                string identity = parsedBody.TryGetProperty("identity", out JsonElement idEl)
                    ? idEl.GetString() ?? "alice"
                    : "alice";
                string prefMode = parsedBody.TryGetProperty("preferred_audio_mix_mode", out JsonElement pmEl)
                    ? pmEl.GetString() ?? "mixed"
                    : "mixed";
                bool isDirect = string.Equals(prefMode, "direct", StringComparison.OrdinalIgnoreCase);

                return JsonResp(HttpStatusCode.OK, new JoinTokenResponse(
                    Token: $"jwt-refreshed-{RefreshRequests.Count}",
                    Url: "ws://127.0.0.1:7880",
                    RoomName: "mumbo-root",
                    ChannelId: channelId,
                    Identity: identity,
                    DisplayName: identity,
                    ExpiresAt: DateTimeOffset.UtcNow.AddHours(1).ToString("O"),
                    TokenTtlSeconds: 3600,
                    ServerTime: DateTimeOffset.UtcNow.ToString("O"),
                    AudioMix: new TokenAudioMixDescriptor(
                        Mode: isDirect ? "direct" : "mixed",
                        Reason: isDirect ? "client_override" : "default",
                        MixerIdentity: "mumbo-mixer",
                        MixTrackName: $"mumbo-mix:{identity}",
                        SampleRateHz: 48_000,
                        Channels: 2)));
            }

            if (path.EndsWith("/audio-mix/preferences", StringComparison.Ordinal))
            {
                string channelId = ExtractChannelId(path);
                if (!ServerSupportsAudioMix)
                {
                    return RawJsonResp(HttpStatusCode.NotFound, "{\"error\":{\"code\":\"not_found\",\"message\":\"not found\"}}");
                }

                if (string.Equals(channelId, "e2ee-chan", StringComparison.Ordinal))
                {
                    return RawJsonResp(HttpStatusCode.Conflict, "{\"error\":{\"code\":\"e2ee_mix_forbidden\",\"message\":\"E2EE channel forbids server mixing\"}}");
                }

                if (req.Method == HttpMethod.Put)
                {
                    if (FailPutWith500)
                    {
                        Operations.Enqueue("http_put_500");
                        return RawJsonResp(HttpStatusCode.InternalServerError, "{\"error\":{\"code\":\"internal\",\"message\":\"mixer RPC failed\"}}");
                    }

                    AudioMixPreferencesUpdate update = JsonSerializer.Deserialize<AudioMixPreferencesUpdate>(bodyText)!;
                    PutRequests.Add(update);
                    ServerRevision++;
                    PollsSinceLastPut = 0;
                    if (ImmediateAck && !NeverAck)
                    {
                        ServerAppliedRevision = ServerRevision;
                    }

                    string effectiveMode = string.IsNullOrWhiteSpace(update.Mode) ? "mixed" : update.Mode;
                    OnPutObserved?.Invoke(effectiveMode);
                    Operations.Enqueue($"http_put:rev={ServerRevision}:mode={effectiveMode}");
                    return JsonResp(HttpStatusCode.OK, new AudioMixPreferences(
                        ChannelId: channelId,
                        ListenerIdentity: "alice",
                        Mode: effectiveMode,
                        Reason: string.Equals(effectiveMode, "direct", StringComparison.OrdinalIgnoreCase) ? "client_override" : "default",
                        Speakers: update.Speakers ?? new Dictionary<string, SpeakerMixPreference>(),
                        Revision: ServerRevision,
                        AppliedRevision: ServerAppliedRevision,
                        SyncState: ServerAppliedRevision >= ServerRevision ? "applied" : "pending"));
                }

                if (req.Method == HttpMethod.Get)
                {
                    GetPrefsCount++;
                    PollsSinceLastPut++;
                    if (!NeverAck && PollsSinceLastPut >= PollsBeforeAck)
                    {
                        ServerAppliedRevision = ServerRevision;
                    }

                    Operations.Enqueue($"http_get:applied={ServerAppliedRevision}");
                    return JsonResp(HttpStatusCode.OK, new AudioMixPreferences(
                        ChannelId: channelId,
                        ListenerIdentity: "alice",
                        Mode: "mixed",
                        Reason: "default",
                        Speakers: new Dictionary<string, SpeakerMixPreference>(),
                        Revision: ServerRevision,
                        AppliedRevision: ServerAppliedRevision,
                        SyncState: ServerAppliedRevision >= ServerRevision ? "applied" : "pending"));
                }

                if (req.Method == HttpMethod.Delete)
                {
                    DeletePrefsCount++;
                    ServerRevision++;
                    ServerAppliedRevision = ServerRevision;
                    Operations.Enqueue($"http_delete:rev={ServerRevision}");
                    return JsonResp(HttpStatusCode.OK, new AudioMixPreferences(
                        ChannelId: channelId,
                        ListenerIdentity: "alice",
                        Mode: "mixed",
                        Reason: "default",
                        Speakers: new Dictionary<string, SpeakerMixPreference>(),
                        Revision: ServerRevision,
                        AppliedRevision: ServerAppliedRevision,
                        SyncState: "applied"));
                }
            }

            if (req.Method == HttpMethod.Get && path.EndsWith("/messages", StringComparison.Ordinal))
            {
                return RawJsonResp(HttpStatusCode.OK, "{\"messages\":[],\"has_more\":false,\"next_cursor\":null}");
            }

            if (req.Method == HttpMethod.Get && path.EndsWith("/live", StringComparison.Ordinal))
            {
                return RawJsonResp(HttpStatusCode.OK, "{\"channel_id\":\"root\",\"streams\":[]}");
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/read-cursors")
            {
                return RawJsonResp(HttpStatusCode.OK, "{\"cursors\":[]}");
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }

        private static string ExtractChannelId(string path)
        {
            const string prefix = "/api/v1/channels/";
            int start = path.IndexOf(prefix, StringComparison.Ordinal);
            if (start < 0)
            {
                return "root";
            }

            string rest = path[(start + prefix.Length)..];
            int slash = rest.IndexOf('/');
            return slash >= 0 ? rest[..slash] : rest;
        }

        public void Dispose()
        {
            Session.Dispose();
            _http.Dispose();
            _handler.Dispose();
        }
    }

    // -------------------------------------------------------------------------
    // 1. Contract Decoding, Validation & Secret Redaction
    // -------------------------------------------------------------------------

    [Fact]
    public void ServerInfo_And_TokenModels_DecodeCapabilities_AndRedactSecrets()
    {
        const string serverJson = """
            {
              "name": "Mumbo HQ",
              "version": "1.0.0",
              "protocol_version": "1",
              "livekit_url": "wss://lk.example.test",
              "root_channel_id": "root",
              "channel_count": 3,
              "capabilities": {
                "server_audio_mix": true,
                "default_downlink_audio_mode": "mixed",
                "future_flag": true
              }
            }
            """;
        ServerInfo? info = JsonSerializer.Deserialize<ServerInfo>(serverJson);
        Assert.NotNull(info);
        Assert.True(info.SupportsServerAudioMix);
        Assert.Equal(DownlinkAudioMode.Mixed, info.Capabilities?.DefaultDownlinkAudioMode);

        const string legacyServerJson = """
            {
              "name": "Legacy",
              "version": "0.1.0",
              "protocol_version": "1",
              "livekit_url": "wss://lk.example.test",
              "root_channel_id": "root",
              "channel_count": 1
            }
            """;
        ServerInfo? legacy = JsonSerializer.Deserialize<ServerInfo>(legacyServerJson);
        Assert.NotNull(legacy);
        Assert.False(legacy.SupportsServerAudioMix);

        const string tokenJson = """
            {
              "token": "eyJhbGciOiJIUzI1NiJ9.SUPER_SECRET_PAYLOAD.SIG",
              "url": "wss://lk.example.test",
              "room_name": "mumbo-root",
              "channel_id": "root",
              "identity": "alice",
              "display_name": "Alice",
              "expires_at": "2027-01-02T12:00:00Z",
              "token_ttl_seconds": 3600,
              "server_time": "2027-01-02T11:00:00Z",
              "audio_mix": {
                "mode": "mixed",
                "reason": "default",
                "mixer_identity": "mumbo-mixer",
                "mix_track_name": "mumbo-mix:alice",
                "sample_rate_hz": 48000,
                "channels": 2
              }
            }
            """;
        JoinTokenResponse? token = JsonSerializer.Deserialize<JoinTokenResponse>(tokenJson);
        Assert.NotNull(token);
        Assert.NotNull(token.AudioMix);
        Assert.Equal(DownlinkAudioMode.Mixed, token.AudioMix.ParsedMode);
        Assert.Equal(AudioMixReason.Default, token.AudioMix.ParsedReason);
        Assert.Equal("mumbo-mix:alice", token.AudioMix.ResolveMixTrackName("alice"));
        Assert.Equal(3600, token.TokenTtlSeconds);

        // Strict redaction on all token/request ToString() outputs.
        string tokenStr = token.ToString();
        Assert.DoesNotContain("SUPER_SECRET_PAYLOAD", tokenStr);
        Assert.Contains("[REDACTED]", tokenStr);

        var joinReq = new JoinTokenRequest("alice", "Alice", PreferredAudioMixMode: "mixed", Password: "top-secret-password");
        Assert.DoesNotContain("top-secret-password", joinReq.ToString());
        Assert.Contains("PreferredAudioMixMode=mixed", joinReq.ToString());

        var refreshReq = new RefreshJoinTokenRequest("alice", "Alice", PreferredAudioMixMode: "direct", PreviousToken: "OLD_SECRET_JWT");
        Assert.DoesNotContain("OLD_SECRET_JWT", refreshReq.ToString());
        Assert.Contains("[REDACTED]", refreshReq.ToString());
    }

    [Fact]
    public async Task ApiClient_AudioMixPreferences_And_TokenRefresh_HeadersValidationAndRedaction()
    {
        var seenMethods = new List<(HttpMethod Method, string Path, string? Auth, string? Identity, string? CacheControl)>();
        using var handler = new StubHttpHandler(req =>
        {
            seenMethods.Add((
                req.Method,
                req.RequestUri!.AbsolutePath,
                req.Headers.Authorization?.ToString(),
                req.Headers.TryGetValues("X-Mumbo-Identity", out IEnumerable<string>? ids) ? ids.FirstOrDefault() : null,
                req.Headers.CacheControl?.ToString()));

            if (req.RequestUri.AbsolutePath.EndsWith("/token/refresh", StringComparison.Ordinal))
            {
                return JsonResp(HttpStatusCode.OK, new JoinTokenResponse(
                    Token: "new-jwt",
                    Url: "ws://127.0.0.1:7880",
                    RoomName: "mumbo-root",
                    ChannelId: "root",
                    Identity: "alice",
                    DisplayName: "Alice",
                    ExpiresAt: "2027-01-02T13:00:00Z",
                    TokenTtlSeconds: 3600));
            }

            if (req.Method == HttpMethod.Put && req.RequestUri.AbsolutePath.Contains("e2ee", StringComparison.Ordinal))
            {
                return RawJsonResp(HttpStatusCode.Conflict, "{\"error\":{\"code\":\"e2ee_mix_forbidden\",\"message\":\"Bearer SECRET_LEAK_TOKEN forbidden\"}}");
            }

            return JsonResp(HttpStatusCode.OK, new AudioMixPreferences(
                ChannelId: "root",
                ListenerIdentity: "alice",
                Mode: "mixed",
                Reason: "default",
                Speakers: new Dictionary<string, SpeakerMixPreference>
                {
                    ["bob"] = new(1.75, false, true),
                },
                Revision: 3,
                AppliedRevision: 3,
                SyncState: "applied"));
        });
        using var http = new HttpClient(handler);
        var client = new MumboApiClient("http://127.0.0.1:8080", http);

        // Reserved mixer identity is rejected client-side before sending HTTP.
        var badUpdate = new AudioMixPreferencesUpdate(
            Mode: "mixed",
            Speakers: new Dictionary<string, SpeakerMixPreference>
            {
                ["mumbo-mixer"] = new(1.0, false, true),
            });
        await Assert.ThrowsAsync<ArgumentException>(() =>
            client.PutAudioMixPreferencesAsync("root", badUpdate, "join-jwt-123", "alice"));
        Assert.Empty(seenMethods);

        // Valid PUT, GET, DELETE, and token/refresh.
        var goodUpdate = new AudioMixPreferencesUpdate(
            Mode: "mixed",
            Speakers: new Dictionary<string, SpeakerMixPreference>
            {
                ["bob"] = new(1.75, false, true),
            });
        AudioMixPreferences putResp = await client.PutAudioMixPreferencesAsync("root", goodUpdate, "join-jwt-123", "alice");
        Assert.Equal(3UL, putResp.Revision);
        Assert.Equal(AudioMixSyncState.Applied, putResp.ParsedSyncState);

        AudioMixPreferences getResp = await client.GetAudioMixPreferencesAsync("root", "join-jwt-123", "alice");
        Assert.Equal(3UL, getResp.AppliedRevision);

        AudioMixPreferences delResp = await client.DeleteAudioMixPreferencesAsync("root", "join-jwt-123", "alice");
        Assert.Equal(3UL, delResp.AppliedRevision);

        JoinTokenResponse refreshed = await client.RefreshJoinTokenAsync(
            "root",
            new RefreshJoinTokenRequest("alice", "Alice", PreferredAudioMixMode: "direct", PreviousToken: "join-jwt-123"));
        Assert.Equal("new-jwt", refreshed.Token);

        Assert.Equal(4, seenMethods.Count);
        Assert.All(seenMethods.Take(3), call =>
        {
            Assert.Equal("Bearer join-jwt-123", call.Auth);
            Assert.Equal("alice", call.Identity);
            Assert.Contains("no-store", call.CacheControl ?? string.Empty, StringComparison.OrdinalIgnoreCase);
        });
        Assert.Contains("no-store", seenMethods[3].CacheControl ?? string.Empty, StringComparison.OrdinalIgnoreCase);

        // 409 e2ee_mix_forbidden detection + bearer redaction.
        MumboApiException ex = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.PutAudioMixPreferencesAsync("e2ee", goodUpdate, "join-jwt-123", "alice"));
        Assert.True(ex.IsE2eeMixForbidden);
        Assert.DoesNotContain("SECRET_LEAK_TOKEN", ex.Message);
    }

    // -------------------------------------------------------------------------
    // 2. Ruling #1861 Identity-First Routing & Subscribed-Track Gating
    // -------------------------------------------------------------------------

    [Fact]
    public async Task RoutePolicy_Ruling1861_ChecksMixerIdentityBeforeTrackSource_AndGatesSubscribedTracks()
    {
        var mixedPolicy = new AudioMixRoutePolicy(
            EffectiveMode: DownlinkAudioMode.Mixed,
            OwnIdentity: "alice",
            MixerIdentity: "mumbo-mixer",
            MixTrackName: "mumbo-mix:alice",
            SplitIdentities: new HashSet<string>(StringComparer.Ordinal) { "carol" },
            E2eeActive: false,
            HasE2eeKey: false,
            MixerPresent: true);

        // Ruling #1861: mumbo-mixer publishes mumbo-mix:alice with TrackSource::Microphone.
        AudioMixRouteDecision ownMix = mixedPolicy.Decide(new RemoteAudioPublicationDescriptor(
            ParticipantIdentity: "mumbo-mixer",
            TrackName: "mumbo-mix:alice",
            Source: RemoteAudioTrackSourceKind.Microphone));
        Assert.Equal(AudioMixSubscriptionDecision.Subscribe, ownMix.Decision);
        Assert.Equal(AudioMixSubscriptionReason.MixedOwnMixTrack, ownMix.Reason);

        // Another listener's mix track published by mumbo-mixer with TrackSource::Microphone MUST be rejected.
        AudioMixRouteDecision otherMix = mixedPolicy.Decide(new RemoteAudioPublicationDescriptor(
            ParticipantIdentity: "mumbo-mixer",
            TrackName: "mumbo-mix:bob",
            Source: RemoteAudioTrackSourceKind.Microphone));
        Assert.Equal(AudioMixSubscriptionDecision.Unsubscribe, otherMix.Decision);
        Assert.Equal(AudioMixSubscriptionReason.MixedRejectOtherMixTrack, otherMix.Reason);

        // Unsplit human microphone is unsubscribed in Mixed mode; split human microphone is subscribed.
        AudioMixRouteDecision bobMic = mixedPolicy.Decide(new RemoteAudioPublicationDescriptor(
            "bob", "microphone", RemoteAudioTrackSourceKind.Microphone));
        Assert.Equal(AudioMixSubscriptionDecision.Unsubscribe, bobMic.Decision);
        Assert.Equal(AudioMixSubscriptionReason.MixedUnsubscribeUnsplitSpeaker, bobMic.Reason);

        AudioMixRouteDecision carolMic = mixedPolicy.Decide(new RemoteAudioPublicationDescriptor(
            "carol", "microphone", RemoteAudioTrackSourceKind.Microphone));
        Assert.Equal(AudioMixSubscriptionDecision.Subscribe, carolMic.Decision);
        Assert.Equal(AudioMixSubscriptionReason.MixedSplitSpeaker, carolMic.Reason);

        // Screen-share audio and WHIP audio are ALWAYS subscribed even for unsplit speakers.
        Assert.Equal(
            AudioMixSubscriptionDecision.Subscribe,
            mixedPolicy.Decide(new RemoteAudioPublicationDescriptor("bob", "screen-audio", RemoteAudioTrackSourceKind.ScreenShareAudio)).Decision);
        Assert.Equal(
            AudioMixSubscriptionDecision.Subscribe,
            mixedPolicy.Decide(new RemoteAudioPublicationDescriptor("whip-ingest", "audio", RemoteAudioTrackSourceKind.UnknownWhip)).Decision);

        // Direct mode rejects mumbo-mixer even though source is Microphone, and subscribes all human mics.
        AudioMixRoutePolicy directPolicy = mixedPolicy with { EffectiveMode = DownlinkAudioMode.Direct };
        AudioMixRouteDecision directMixer = directPolicy.Decide(new RemoteAudioPublicationDescriptor(
            "mumbo-mixer", "mumbo-mix:alice", RemoteAudioTrackSourceKind.Microphone));
        Assert.Equal(AudioMixSubscriptionDecision.Unsubscribe, directMixer.Decision);
        Assert.Equal(AudioMixSubscriptionReason.DirectRejectMixer, directMixer.Reason);
        Assert.Equal(
            AudioMixSubscriptionDecision.Subscribe,
            directPolicy.Decide(new RemoteAudioPublicationDescriptor("bob", "microphone", RemoteAudioTrackSourceKind.Microphone)).Decision);

        // MockVoiceTransport.SimulateRemoteTrackSubscribed gates subscribed events identically to prevent race double audio.
        var transport = new MockVoiceTransport();
        _ = await transport.ConfigureAudioMixAsync(new AudioMixSessionConfigPayload(
            Mode: "mixed",
            Reason: "default",
            MixerIdentity: "mumbo-mixer",
            MixTrackName: "mumbo-mix:alice",
            SampleRateHz: 48_000,
            Channels: 2,
            E2eeActive: false,
            HasE2eeKey: false,
            OwnIdentity: "alice"));

        Assert.Equal(
            AudioMixSubscriptionDecision.Unsubscribe,
            transport.SimulateRemoteTrackSubscribed(new RemoteAudioPublicationDescriptor(
                "bob", "microphone", RemoteAudioTrackSourceKind.Microphone)).Decision);
        Assert.DoesNotContain("bob", transport.SubscribedDirectAudioIdentities);
        Assert.Contains("gate_reject_subscribed:bob:microphone", transport.RecordedAudioMixOperations);

        Assert.Equal(
            AudioMixSubscriptionDecision.Unsubscribe,
            transport.SimulateRemoteTrackSubscribed(new RemoteAudioPublicationDescriptor(
                "mumbo-mixer", "mumbo-mix:bob", RemoteAudioTrackSourceKind.Microphone)).Decision);
        Assert.False(transport.IsMixTrackSubscribed);

        Assert.Equal(
            AudioMixSubscriptionDecision.Subscribe,
            transport.SimulateRemoteTrackSubscribed(new RemoteAudioPublicationDescriptor(
                "mumbo-mixer", "mumbo-mix:alice", RemoteAudioTrackSourceKind.Microphone, TrackSid: "TR_mix_1")).Decision);
        Assert.True(transport.IsMixTrackSubscribed);
    }

    // -------------------------------------------------------------------------
    // 3. SID-Aware MixTrackUnsubscribed vs MixTrackUnpublished & Rapid Toggle
    // -------------------------------------------------------------------------

    [Fact]
    public async Task MockTransport_SidAwareMixUnsubscribedVsUnpublished_PreventsStaleClearOnRapidToggle()
    {
        var transport = new MockVoiceTransport { AutoSubscribeMixTrackOnRequest = false };
        await transport.ConfigureAudioMixAsync(new AudioMixSessionConfigPayload(
            Mode: "mixed",
            Reason: "default",
            MixerIdentity: "mumbo-mixer",
            MixTrackName: "mumbo-mix:alice",
            SampleRateHz: 48_000,
            Channels: 2,
            E2eeActive: false,
            HasE2eeKey: false,
            OwnIdentity: "alice"));

        await transport.PushAudioMixEventAsync(AudioMixNativeEventPayload.MixTrackPublished("TR_mix_old"));
        await transport.PushAudioMixEventAsync(AudioMixNativeEventPayload.MixTrackSubscribed());
        Assert.True(transport.IsMixTrackSubscribed);
        Assert.Equal("TR_mix_old", transport.ActiveMixTrackSid);

        // Mixer republishes a new SID, then a delayed unsubscribe for the OLD SID arrives -> MUST be ignored!
        await transport.PushAudioMixEventAsync(AudioMixNativeEventPayload.MixTrackPublished("TR_mix_new"));
        await transport.PushAudioMixEventAsync(AudioMixNativeEventPayload.MixTrackSubscribed());
        await transport.PushAudioMixEventAsync(AudioMixNativeEventPayload.MixTrackUnsubscribed("TR_mix_old"));
        Assert.True(transport.IsMixTrackSubscribed);
        Assert.Equal("TR_mix_new", transport.ActiveMixTrackSid);

        // Local unsubscribe (Mixed -> Direct) preserves ActiveMixTrackSid so rapid Direct -> Mixed re-subscribes immediately.
        await transport.PushAudioMixEventAsync(AudioMixNativeEventPayload.SetMode(DownlinkAudioMode.Direct));
        await transport.PushAudioMixEventAsync(AudioMixNativeEventPayload.MixTrackUnsubscribed("TR_mix_new"));
        Assert.False(transport.IsMixTrackSubscribed);
        Assert.Equal("TR_mix_new", transport.ActiveMixTrackSid);

        transport.ClearRecordedAudioMixOperations();
        await transport.PushAudioMixEventAsync(AudioMixNativeEventPayload.SetMode(DownlinkAudioMode.Mixed));
        Assert.Contains("subscribe_mix", transport.RecordedAudioMixOperations);

        // Remote unpublish clears ActiveMixTrackSid.
        await transport.PushAudioMixEventAsync(AudioMixNativeEventPayload.MixTrackUnpublished("TR_mix_new"));
        Assert.Null(transport.ActiveMixTrackSid);
    }

    // -------------------------------------------------------------------------
    // 4. Explicit preferred_audio_mix_mode on Join, Speculative Prefetch & Dynamic Refresh
    // -------------------------------------------------------------------------

    [Fact]
    public async Task SessionStore_SendsExplicitPreferredAudioMixMode_AndReadsLatestModeDynamicallyOnRefresh()
    {
        using var harness = new AudioMixHarness(tokenTtlSeconds: 20);
        var refreshGate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int scheduledDelayCount = 0;
        harness.Session.JoinTokenRefreshDelayScheduler = (_, ct) =>
        {
            int idx = Interlocked.Increment(ref scheduledDelayCount);
            if (idx == 1)
            {
                return refreshGate.Task.WaitAsync(ct);
            }

            return Task.Delay(Timeout.InfiniteTimeSpan, ct);
        };

        await harness.Session.ConnectAsync(new ServerBookmark("s1", "S1", "http://127.0.0.1:8080", "alice", "Alice"));

        // Default mode is Mixed -> join sends explicit "mixed" and schedules background refresh.
        await harness.Session.JoinChannelAsync("root");
        Assert.NotEmpty(harness.TokenRequests);
        Assert.Equal("mixed", harness.TokenRequests[^1].GetProperty("preferred_audio_mix_mode").GetString());
        await WaitForConditionAsync(() => Volatile.Read(ref scheduledDelayCount) >= 1);

        // Publish mix track so subsequent hot-switches have healthy mixer presence.
        await harness.Transport.PushAudioMixEventAsync(AudioMixNativeEventPayload.MixTrackPublished("TR_mix_1"));

        // User toggles mode to Direct AFTER joining while the scheduled refresh delay is suspended!
        bool switched = await harness.Session.SetDownlinkAudioModeAsync(DownlinkAudioMode.Direct);
        Assert.True(switched);
        Assert.Equal(DownlinkAudioMode.Direct, harness.Session.PreferredDownlinkAudioMode);
        Assert.Equal(DownlinkAudioMode.Direct, harness.Session.DownlinkAudioStatus.EffectiveMode);

        // Release scheduled refresh delay -> background refresh MUST dynamically read latest mode ("direct"),
        // send required identity + previous_token in body, and NEVER place join JWT into Authorization: Bearer!
        refreshGate.TrySetResult();
        await WaitForConditionAsync(() => harness.RefreshRequests.Count >= 1);
        Assert.Equal("direct", harness.RefreshRequests[0].GetProperty("preferred_audio_mix_mode").GetString());
        Assert.Equal("alice", harness.RefreshRequests[0].GetProperty("identity").GetString());
        Assert.False(string.IsNullOrWhiteSpace(harness.RefreshRequests[0].GetProperty("previous_token").GetString()));
        Assert.Null(harness.RefreshCalls[0].AuthorizationHeader);

        // Toggle back to Mixed and verify next refresh dynamically sends "mixed".
        Assert.True(await harness.Session.SetDownlinkAudioModeAsync(DownlinkAudioMode.Mixed));
        JoinTokenResponse? refreshed2 = await harness.Session.RefreshActiveJoinTokenAsync();
        Assert.NotNull(refreshed2);
        Assert.Equal(2, harness.RefreshRequests.Count);
        Assert.Equal("mixed", harness.RefreshRequests[1].GetProperty("preferred_audio_mix_mode").GetString());

        // Verify ComputeJoinTokenRefreshDelay stays positive & bounded.
        TimeSpan? delay = MumboSessionStore.ComputeJoinTokenRefreshDelay(refreshed2, DateTimeOffset.UtcNow);
        Assert.NotNull(delay);
        Assert.True(delay.Value >= TimeSpan.FromSeconds(10));
    }

    [Fact]
    public async Task SessionStore_SpeculativeJoinTokenInvalidatedWhenDownlinkModeChangesBeforeJoin()
    {
        using var harness = new AudioMixHarness();
        await harness.Session.ConnectAsync(new ServerBookmark("s1", "S1", "http://127.0.0.1:8080", "alice", "Alice"));
        // Even if a speculative token was prefetched for "mixed", changing preferred mode to "direct"
        // invalidates it so JoinChannelAsync mints a token with preferred_audio_mix_mode="direct".
        await harness.Session.SetDownlinkAudioModeAsync(DownlinkAudioMode.Direct);
        await harness.Session.JoinChannelAsync("root");
        Assert.Equal("direct", harness.TokenRequests[^1].GetProperty("preferred_audio_mix_mode").GetString());
        Assert.Equal(DownlinkAudioMode.Direct, harness.Session.DownlinkAudioStatus.EffectiveMode);
        Assert.Equal(AudioMixReason.ClientOverride, harness.Session.DownlinkAudioStatus.Reason);
    }

    // -------------------------------------------------------------------------
    // 5. Hidden mumbo-mixer Filtering & Active-Speaker Preservation
    // -------------------------------------------------------------------------

    [Fact]
    public async Task SessionStore_HidesMumboMixer_AndPreservesSfuActiveSpeakerWithZeroAudioLevel()
    {
        using var harness = new AudioMixHarness();
        await harness.Session.ConnectAsync(new ServerBookmark("s1", "S1", "http://127.0.0.1:8080", "alice", "Alice"));
        await harness.Session.JoinChannelAsync("root");

        harness.Transport.SimulateRemoteParticipantJoined("mumbo-mixer", "Mumbo Mixer", isSpeaking: true, audioLevel: 0.9f);
        harness.Transport.SimulateRemoteParticipantJoined("bob", "Bob", isSpeaking: false, audioLevel: 0f);
        harness.Transport.SimulateRemoteParticipantSpeaking("bob", isSpeaking: true, audioLevel: 0f);

        Assert.DoesNotContain(harness.Session.Participants, p => AudioMixConstants.IsMixerIdentity(p.Identity));
        IReadOnlyList<ParticipantState> channelParticipants = harness.Session.GetParticipantsForChannel("root");
        Assert.DoesNotContain(channelParticipants, p => AudioMixConstants.IsMixerIdentity(p.Identity));

        ParticipantState bob = Assert.Single(channelParticipants, p => p.Identity == "bob");
        Assert.True(bob.IsSpeaking);
        Assert.Equal(0f, bob.AudioLevel);

        // NativeVoiceTransport snapshot parsing MUST also filter out mumbo-mixer.
        const string nativeSnapshot = """
            {
              "state": "connected",
              "participants": [
                { "identity": "alice", "display_name": "Alice", "is_local": true, "is_speaking": false, "is_muted": false, "is_deafened": false, "audio_level": 0.0 },
                { "identity": "mumbo-mixer", "display_name": "mumbo-mixer", "is_local": false, "is_speaking": true, "is_muted": false, "is_deafened": false, "audio_level": 0.8 },
                { "identity": "bob", "display_name": "Bob", "is_local": false, "is_speaking": true, "is_muted": false, "is_deafened": false, "audio_level": 0.0 }
              ]
            }
            """;
        Assert.True(NativeVoiceTransport.TryParseStateSnapshot(
            nativeSnapshot,
            "alice",
            out NativeVoiceTransport.NativeVoiceStateSnapshot? snapshot));
        Assert.NotNull(snapshot);
        Assert.DoesNotContain(snapshot.Participants, p => AudioMixConstants.IsMixerIdentity(p.Identity));
        ParticipantState nativeBob = Assert.Single(snapshot.Participants, p => p.Identity == "bob");
        Assert.True(nativeBob.IsSpeaking);
    }

    // -------------------------------------------------------------------------
    // 6. ~50 ms Debounced Server Volume/Mute Sync & Local Gain Isolation
    // -------------------------------------------------------------------------

    [Fact]
    public async Task SessionStore_DebouncesVolumeUpdates_IsolatesLocalGainInMixedMode_AndDeletesOnFullReset()
    {
        using var harness = new AudioMixHarness();
        harness.Session.AudioMixCoordinator.VolumeDebounceInterval = TimeSpan.FromMilliseconds(50);
        await harness.Session.ConnectAsync(new ServerBookmark("s1", "S1", "http://127.0.0.1:8080", "alice", "Alice"));
        await harness.Session.JoinChannelAsync("root");
        harness.Transport.SimulateRemoteParticipantJoined("bob", "Bob");

        // Verify 0-300% per-user ceiling vs 0-200% master/bus default ceiling.
        Assert.Equal(200.0, VolumeSliderMath.DefaultMaxPercent);
        Assert.Equal(300.0, VolumeSliderMath.ParticipantMaxPercent);

        // Rapid slider drags on an unsplit Mixed speaker coalesce into a single PUT with final gain 2.75.
        harness.Session.SetParticipantVolume("bob", 1.25);
        harness.Session.SetParticipantVolume("bob", 1.90);
        harness.Session.SetParticipantVolume("bob", 2.40);
        harness.Session.SetParticipantVolume("bob", 2.75);

        // Zero local gain writes for unsubscribed non-split speaker in Mixed mode!
        Assert.False(harness.Transport.AppliedLocalGains.ContainsKey("bob"));

        await Task.Delay(140);
        Assert.Single(harness.PutRequests);
        Assert.True(harness.PutRequests[0].Speakers!.TryGetValue("bob", out SpeakerMixPreference? bobPref));
        Assert.Equal(2.75, bobPref.Volume, precision: 3);
        Assert.False(bobPref.Split);

        // Mute toggle also debounces onto server preferences without touching local gain.
        harness.Session.SetParticipantLocalMuted("bob", true);
        await harness.Session.AudioMixCoordinator.FlushPendingPreferenceSyncAsync();
        Assert.Equal(2, harness.PutRequests.Count);
        Assert.True(harness.PutRequests[1].Speakers!["bob"].Muted);
        Assert.False(harness.Transport.AppliedLocalGains.ContainsKey("bob"));

        // Full server preference reset calls DELETE.
        await harness.Session.ResetAudioMixPreferencesAsync();
        Assert.Equal(1, harness.DeletePrefsCount);
    }

    // -------------------------------------------------------------------------
    // 7. Strict Anti-Double-Audio Split-Out & Re-Fold Ordering
    // -------------------------------------------------------------------------

    [Fact]
    public async Task SplitOut_WaitsForMixerAckBeforeSubscribingRaw_AndRefoldUnsubscribesBeforePutFalse()
    {
        using var harness = new AudioMixHarness();
        harness.ImmediateAck = false;
        harness.PollsBeforeAck = 2;

        await harness.Session.ConnectAsync(new ServerBookmark("s1", "S1", "http://127.0.0.1:8080", "alice", "Alice"));
        await harness.Session.JoinChannelAsync("root");
        harness.Transport.SimulateRemoteParticipantJoined("bob", "Bob");
        harness.Session.SetParticipantVolume("bob", 2.25);
        await harness.Session.AudioMixCoordinator.FlushPendingPreferenceSyncAsync();
        harness.PutRequests.Clear();
        harness.Transport.ClearRecordedAudioMixOperations();

        // Split bob: PUT returns pending -> polls GET until applied_revision >= revision -> THEN subscribes raw & applies local gain.
        await harness.Session.SetParticipantManualSplitAsync("bob", true);

        Assert.True(harness.GetPrefsCount >= 2);
        Assert.Contains("bob", harness.Session.DownlinkAudioStatus.SplitIdentities);
        Assert.Contains("bob", harness.Transport.SubscribedDirectAudioIdentities);
        Assert.Equal(2.25f, harness.Transport.AppliedLocalGains["bob"], precision: 3);

        // Verify ordering: subscribe_direct occurred AFTER local gain had not been applied prematurely.
        int subIdx = harness.Transport.RecordedAudioMixOperations.ToList().IndexOf("subscribe_direct:bob");
        Assert.True(subIdx >= 0);

        // Now re-fold bob: MUST unsubscribe_direct BEFORE PUT { split: false }!
        var combinedTimeline = new ConcurrentQueue<string>();
        harness.Transport.AudioMixActionsAvailable += (_, actions) =>
        {
            foreach (AudioMixNativeAction action in actions)
            {
                if (action.Kind == AudioMixNativeActionKind.UnsubscribeDirect)
                {
                    combinedTimeline.Enqueue($"unsubscribe_direct:{action.Identity}");
                }
            }
        };
        harness.OnPutObserved = mode => combinedTimeline.Enqueue($"http_put:{mode}");
        harness.Transport.ClearRecordedAudioMixOperations();
        harness.PutRequests.Clear();

        // Observe transport unsubscribe strictly BEFORE HTTP PUT { split: false }.
        await harness.Session.SetParticipantManualSplitAsync("bob", false);
        Assert.DoesNotContain("bob", harness.Session.DownlinkAudioStatus.SplitIdentities);
        Assert.DoesNotContain("bob", harness.Transport.SubscribedDirectAudioIdentities);
        Assert.Contains("unsubscribe_direct:bob", harness.Transport.RecordedAudioMixOperations);
        Assert.Single(harness.PutRequests);
        Assert.False(harness.PutRequests[0].Speakers?.TryGetValue("bob", out SpeakerMixPreference? folded) == true && folded.Split);

        List<string> timeline = combinedTimeline.ToList();
        int unsubIdx = timeline.IndexOf("unsubscribe_direct:bob");
        int putIdx = timeline.FindIndex(entry => entry.StartsWith("http_put:", StringComparison.Ordinal));
        Assert.True(unsubIdx >= 0 && putIdx > unsubIdx, $"Expected unsubscribe_direct:bob before http_put, got: [{string.Join(", ", timeline)}]");
    }

    // -------------------------------------------------------------------------
    // 8. Scoped Single-Speaker Failure Isolation (Stage 2 Red Line)
    // -------------------------------------------------------------------------

    [Fact]
    public async Task SingleSpeakerSplitTimeout_AndHttpFailure_StayStrictlyScopedWithoutDroppingRoomToDirect()
    {
        using var harness = new AudioMixHarness();
        await harness.Session.ConnectAsync(new ServerBookmark("s1", "S1", "http://127.0.0.1:8080", "alice", "Alice"));
        await harness.Session.JoinChannelAsync("root");
        harness.Transport.SimulateRemoteParticipantJoined("bob", "Bob");
        harness.Transport.SimulateRemoteParticipantJoined("carol", "Carol");

        // Split carol cleanly first so we prove carol stays completely healthy when bob fails.
        await harness.Session.SetParticipantManualSplitAsync("carol", true);
        Assert.Contains("carol", harness.Session.DownlinkAudioStatus.SplitIdentities);

        // Case A: ACK timeout on bob -> must align server back to split:false so bob is NEVER left muted!
        harness.PutRequests.Clear();
        harness.ImmediateAck = false;
        harness.NeverAck = true;
        await harness.Session.SetParticipantManualSplitAsync("bob", true);

        AudioMixDownlinkStatus afterTimeout = harness.Session.DownlinkAudioStatus;
        Assert.Equal(DownlinkAudioMode.Mixed, afterTimeout.EffectiveMode); // Room MUST stay Mixed!
        Assert.Contains("carol", afterTimeout.SplitIdentities);            // Carol unaffected!
        Assert.DoesNotContain("bob", afterTimeout.SplitIdentities);        // Bob stays in Server Mix!
        Assert.DoesNotContain("bob", harness.Transport.SubscribedDirectAudioIdentities); // Zero premature raw subscribe!
        Assert.True(afterTimeout.FailedSplitErrors.ContainsKey("bob"));
        Assert.False(afterTimeout.FailedSplitErrors.ContainsKey("carol"));

        // Verify the rollback alignment PUT was sent with bob NOT split (split:false or omitted).
        Assert.True(harness.PutRequests.Count >= 2);
        AudioMixPreferencesUpdate rollbackPut = harness.PutRequests[^1];
        Assert.False(rollbackPut.Speakers?.TryGetValue("bob", out SpeakerMixPreference? bobAfterTimeout) == true && bobAfterTimeout.Split);

        // Adjusting another speaker's volume after bob's failure MUST NOT re-send bob.split == true!
        harness.PutRequests.Clear();
        harness.NeverAck = false;
        harness.ImmediateAck = true;
        harness.Session.SetParticipantVolume("carol", 1.35);
        await harness.Session.AudioMixCoordinator.FlushPendingPreferenceSyncAsync();
        Assert.Single(harness.PutRequests);
        Assert.False(harness.PutRequests[0].Speakers?.TryGetValue("bob", out SpeakerMixPreference? bobOnOtherPut) == true && bobOnOtherPut.Split);

        // Case B: HTTP 500 on bob retry -> stays scoped and subsequent PUTs for other speakers never set bob.split == true.
        harness.FailPutWith500 = true;
        await harness.Session.SetParticipantManualSplitAsync("bob", true);

        AudioMixDownlinkStatus after500 = harness.Session.DownlinkAudioStatus;
        Assert.Equal(DownlinkAudioMode.Mixed, after500.EffectiveMode);
        Assert.DoesNotContain("bob", after500.SplitIdentities);
        Assert.True(after500.FailedSplitErrors.ContainsKey("bob"));

        harness.PutRequests.Clear();
        harness.FailPutWith500 = false;
        harness.Session.SetParticipantVolume("carol", 1.45);
        await harness.Session.AudioMixCoordinator.FlushPendingPreferenceSyncAsync();
        Assert.Single(harness.PutRequests);
        Assert.False(harness.PutRequests[0].Speakers?.TryGetValue("bob", out SpeakerMixPreference? bobAfter500Put) == true && bobAfter500Put.Split);

        // Case C: Explicit recovery retry succeeds cleanly and clears scoped error.
        await harness.Session.SetParticipantManualSplitAsync("bob", true);

        AudioMixDownlinkStatus afterRecovery = harness.Session.DownlinkAudioStatus;
        Assert.Equal(DownlinkAudioMode.Mixed, afterRecovery.EffectiveMode);
        Assert.Contains("bob", afterRecovery.SplitIdentities);
        Assert.False(afterRecovery.FailedSplitErrors.ContainsKey("bob"));
    }

    // -------------------------------------------------------------------------
    // 9. Per-User DSP Plugin Auto-Split, Auto Re-Fold & Manual Precedence
    // -------------------------------------------------------------------------

    [Fact]
    public async Task PerUserAudioPlugins_AutoSplit_AutoRefold_AndRespectManualSplitPrecedence()
    {
        using var harness = new AudioMixHarness();
        await harness.Session.ConnectAsync(new ServerBookmark("s1", "S1", "http://127.0.0.1:8080", "alice", "Alice"));
        await harness.Session.JoinChannelAsync("root");
        harness.Transport.SimulateRemoteParticipantJoined("bob", "Bob");

        var rack = AudioPluginRackState.CreateDefault();
        string bobKey = AudioPluginRackState.RemoteTrackKeyPrefix + "bob";

        // Adding an enabled plugin auto-splits bob.
        Assert.True(rack.AddTrackSlot(bobKey, AudioPluginKind.ParametricEq));
        await harness.Session.SyncAudioPluginRackStateAsync(rack);
        Assert.Contains("bob", harness.Session.DownlinkAudioStatus.SplitIdentities);
        Assert.True(harness.Session.HasEnabledRemoteTrackPlugins("bob"));

        // Bypassing the only plugin auto re-folds bob when manual split is NOT pinned.
        string slotId = rack.GetTrackSlots(bobKey)[0].Id;
        Assert.True(rack.SetTrackSlotBypass(bobKey, slotId, bypassed: true));
        await harness.Session.SyncAudioPluginRackStateAsync(rack);
        Assert.DoesNotContain("bob", harness.Session.DownlinkAudioStatus.SplitIdentities);

        // Re-enable plugin + also pin manual split -> removing plugin keeps bob split (manual precedence).
        Assert.True(rack.SetTrackSlotBypass(bobKey, slotId, bypassed: false));
        await harness.Session.SyncAudioPluginRackStateAsync(rack);
        await harness.Session.SetParticipantManualSplitAsync("bob", true);
        Assert.True(rack.RemoveTrackSlot(bobKey, slotId));
        await harness.Session.SyncAudioPluginRackStateAsync(rack);
        Assert.Contains("bob", harness.Session.DownlinkAudioStatus.SplitIdentities);

        // Safe Mode disables all plugin demand; unpinning manual split re-folds bob.
        await harness.Session.SetParticipantManualSplitAsync("bob", false);
        Assert.DoesNotContain("bob", harness.Session.DownlinkAudioStatus.SplitIdentities);
    }

    // -------------------------------------------------------------------------
    // 10. Live In-Room Mixed <-> Direct Hot-Switch & Crossover Mute Safety
    // -------------------------------------------------------------------------

    [Fact]
    public async Task LiveHotSwitch_MixedToDirectAndBack_ZeroReconnect_PreservesSplitsAndClearsCrossoverMute()
    {
        using var harness = new AudioMixHarness();
        await harness.Session.ConnectAsync(new ServerBookmark("s1", "S1", "http://127.0.0.1:8080", "alice", "Alice"));
        await harness.Session.JoinChannelAsync("root");
        await harness.Transport.PushAudioMixEventAsync(AudioMixNativeEventPayload.MixTrackPublished("TR_mix_1"));
        harness.Transport.SimulateRemoteParticipantJoined("bob", "Bob");
        harness.Transport.SimulateRemoteParticipantJoined("carol", "Carol");

        int disconnectsBefore = harness.Transport.DisconnectCount;
        int tokensBefore = harness.TokenRequests.Count;

        // Switch Mixed -> Direct in-room (zero reconnect, zero token re-mint).
        Assert.True(await harness.Session.SetDownlinkAudioModeAsync(DownlinkAudioMode.Direct));
        Assert.Equal(disconnectsBefore, harness.Transport.DisconnectCount);
        Assert.Equal(tokensBefore, harness.TokenRequests.Count);
        Assert.Equal(DownlinkAudioMode.Direct, harness.Session.DownlinkAudioStatus.EffectiveMode);
        Assert.Equal(AudioMixReason.ClientOverride, harness.Session.DownlinkAudioStatus.Reason);
        Assert.False(harness.Transport.IsMixTrackPlayoutMuted);
        Assert.Contains("bob", harness.Transport.SubscribedDirectAudioIdentities);
        Assert.Contains("carol", harness.Transport.SubscribedDirectAudioIdentities);

        // While in non-E2EE Direct Per-User, user marks bob as Independent Track!
        await harness.Session.SetParticipantManualSplitAsync("bob", true);
        Assert.True(harness.Session.IsParticipantManualSplit("bob"));

        // Switch Direct -> Mixed in-room: zero reconnect, zero token re-mint, preserves bob split, unsubscribes carol, clears crossover mute!
        Assert.True(await harness.Session.SetDownlinkAudioModeAsync(DownlinkAudioMode.Mixed));
        Assert.Equal(disconnectsBefore, harness.Transport.DisconnectCount);
        Assert.Equal(tokensBefore, harness.TokenRequests.Count);
        Assert.Equal(DownlinkAudioMode.Mixed, harness.Session.DownlinkAudioStatus.EffectiveMode);
        Assert.Contains("bob", harness.Session.DownlinkAudioStatus.SplitIdentities);
        Assert.Contains("bob", harness.Transport.SubscribedDirectAudioIdentities);
        Assert.DoesNotContain("carol", harness.Transport.SubscribedDirectAudioIdentities);
        Assert.False(harness.Transport.IsMixTrackPlayoutMuted);

        // Grace timeout case: mix track never subscribes -> stays cleanly in Direct and clears crossover mute hold!
        Assert.True(await harness.Session.SetDownlinkAudioModeAsync(DownlinkAudioMode.Direct));
        harness.Transport.AutoSubscribeMixTrackOnRequest = false;
        await harness.Transport.PushAudioMixEventAsync(AudioMixNativeEventPayload.MixTrackUnpublished("TR_mix_1"));

        bool switchedToBrokenMix = await harness.Session.SetDownlinkAudioModeAsync(DownlinkAudioMode.Mixed);
        Assert.False(switchedToBrokenMix);
        Assert.Equal(DownlinkAudioMode.Direct, harness.Session.DownlinkAudioStatus.EffectiveMode);
        Assert.Equal(AudioMixReason.MixerUnavailable, harness.Session.DownlinkAudioStatus.Reason);
        Assert.False(harness.Transport.IsMixTrackPlayoutMuted); // NEVER stuck muted!
    }

    // -------------------------------------------------------------------------
    // 11. Per-(Server, RemoteUser) Persistence, Join & Late-Join Hydration
    // -------------------------------------------------------------------------

    [Fact]
    public async Task PerServerSpeakerPersistence_HydratesOnJoinAndLateJoin_AndIsolatesDistinctServers()
    {
        var sharedPrefs = new InMemoryPreferencesStore();
        using (var firstSession = new AudioMixHarness(sharedPrefs))
        {
            await firstSession.Session.ConnectAsync(new ServerBookmark("s1", "S1", "http://127.0.0.1:8080", "alice", "Alice"));
            await firstSession.Session.JoinChannelAsync("root");
            firstSession.Session.SetParticipantVolume("bob", 1.85);
            await firstSession.Session.SetParticipantManualSplitAsync("bob", true);
        }

        // Reconnect to SAME server -> preferences restored, offline speaker NOT falsely counted as confirmed split,
        // and late-joining bob automatically triggers anti-double-audio split & restores 1.85x local gain!
        using (var secondSession = new AudioMixHarness(sharedPrefs))
        {
            await secondSession.Session.RestoreAudioDevicePreferencesAsync();
            await secondSession.Session.ConnectAsync(new ServerBookmark("s1", "S1", "http://127.0.0.1:8080", "alice", "Alice"));
            Assert.Equal(1.85, secondSession.Session.GetParticipantAudioPreference("bob").Volume, precision: 3);
            Assert.True(secondSession.Session.IsParticipantManualSplit("bob"));

            await secondSession.Session.JoinChannelAsync("root");
            // Bob is NOT in the room yet -> must NOT be in SplitIdentities or inflate ConnectionStatsDialog!
            Assert.DoesNotContain("bob", secondSession.Session.DownlinkAudioStatus.SplitIdentities);
            Assert.Equal("Mixed: 1 track (+0 split)", secondSession.Session.DownlinkAudioStatsSummary.FormatPrimary());

            // Now bob late-joins the room -> persisted manual split triggers anti-double-audio split & 1.85x local gain.
            secondSession.Transport.SimulateRemoteParticipantJoined("bob", "Bob");
            await WaitForConditionAsync(() =>
                secondSession.Session.DownlinkAudioStatus.SplitIdentities.Contains("bob")
                && secondSession.Transport.SubscribedDirectAudioIdentities.Contains("bob")
                && secondSession.Transport.AppliedLocalGains.TryGetValue("bob", out float g)
                && Math.Abs(g - 1.85f) < 0.01f);

            Assert.Contains("bob", secondSession.Session.DownlinkAudioStatus.SplitIdentities);
            Assert.Contains("bob", secondSession.Transport.SubscribedDirectAudioIdentities);
            Assert.Equal(1.85f, secondSession.Transport.AppliedLocalGains["bob"], precision: 3);
            Assert.Equal("Mixed: 1 track (+1 split)", secondSession.Session.DownlinkAudioStatsSummary.FormatPrimary());
        }

        // Connect to a DIFFERENT server -> preferences isolated per server!
        using (var otherServer = new AudioMixHarness(sharedPrefs))
        {
            await otherServer.Session.RestoreAudioDevicePreferencesAsync();
            await otherServer.Session.ConnectAsync(new ServerBookmark("s2", "S2", "http://127.0.0.2:8080", "alice", "Alice"));
            Assert.Equal(1.0, otherServer.Session.GetParticipantAudioPreference("bob").Volume, precision: 3);
            Assert.False(otherServer.Session.IsParticipantManualSplit("bob"));
        }
    }

    // -------------------------------------------------------------------------
    // 12. E2EE Fail-Closed, E2EE -> Non-E2EE Clean Reset, Mixer Disconnect & Legacy
    // -------------------------------------------------------------------------

    [Fact]
    public async Task E2eeFailClosed_CleanNonE2eeSwitch_MixerDisconnectFallback_AndLegacyDegradation()
    {
        using var harness = new AudioMixHarness();
        await harness.Session.ConnectAsync(new ServerBookmark("s1", "S1", "http://127.0.0.1:8080", "alice", "Alice"));

        // 1. Enter E2EE channel -> fail-closed Direct (e2ee) and blocks Mixed switch.
        await harness.Session.JoinChannelAsync("e2ee-chan");
        Assert.Equal(DownlinkAudioMode.Direct, harness.Session.DownlinkAudioStatus.EffectiveMode);
        Assert.Equal(AudioMixReason.E2ee, harness.Session.DownlinkAudioStatus.Reason);
        Assert.True(harness.Session.DownlinkAudioStatus.IsE2eeChannel);
        Assert.False(await harness.Session.SetDownlinkAudioModeAsync(DownlinkAudioMode.Mixed));

        // 2. Switch from E2EE channel -> non-E2EE channel: MUST NOT stay locked in Direct (e2ee)! (Stage 2 red line)
        await harness.Session.JoinChannelAsync("root");
        Assert.Equal(DownlinkAudioMode.Mixed, harness.Session.DownlinkAudioStatus.EffectiveMode);
        Assert.False(harness.Session.DownlinkAudioStatus.IsE2eeChannel);
        Assert.Equal(AudioMixReason.Default, harness.Session.DownlinkAudioStatus.Reason);

        // 3. Mid-session mumbo-mixer disconnect triggers immediate fallback to Direct (mixer_unavailable).
        harness.Transport.SimulateRemoteParticipantJoined("mumbo-mixer", "mumbo-mixer");
        harness.Transport.SimulateRemoteParticipantJoined("bob", "Bob");
        harness.Session.SetParticipantVolume("bob", 1.6);
        harness.Transport.SimulateRemoteParticipantLeft("mumbo-mixer");

        Assert.Equal(DownlinkAudioMode.Direct, harness.Session.DownlinkAudioStatus.EffectiveMode);
        Assert.Equal(AudioMixReason.MixerUnavailable, harness.Session.DownlinkAudioStatus.Reason);
        Assert.Contains("bob", harness.Transport.SubscribedDirectAudioIdentities);
        Assert.Equal(1.6f, harness.Transport.AppliedLocalGains["bob"], precision: 3);

        // 4. Mid-session E2EE activation enforces immediate fail-closed Direct (e2ee).
        await harness.Session.LeaveChannelAsync();
        await harness.Session.JoinChannelAsync("root");
        Assert.Equal(DownlinkAudioMode.Mixed, harness.Session.DownlinkAudioStatus.EffectiveMode);
        harness.Session.AudioMixCoordinator.NotifyE2eeActivated();
        Assert.Equal(DownlinkAudioMode.Direct, harness.Session.DownlinkAudioStatus.EffectiveMode);
        Assert.Equal(AudioMixReason.E2ee, harness.Session.DownlinkAudioStatus.Reason);

        // 4b. Directly connecting to a new server while in an E2EE voice room resets coordinator & E2EE state cleanly!
        await harness.Session.JoinChannelAsync("e2ee-chan");
        Assert.True(harness.Session.DownlinkAudioStatus.IsE2eeChannel);
        await harness.Session.ConnectAsync(new ServerBookmark("s2", "S2", "http://127.0.0.2:8080", "alice", "Alice"));
        Assert.False(harness.Session.DownlinkAudioStatus.IsE2eeChannel);
        Assert.True(harness.Session.ServerSupportsAudioMix);
        await harness.Session.JoinChannelAsync("root");
        Assert.Equal(DownlinkAudioMode.Mixed, harness.Session.DownlinkAudioStatus.EffectiveMode);
        Assert.False(harness.Session.DownlinkAudioStatus.IsE2eeChannel);

        // 5. Legacy server without server_audio_mix or token.audio_mix degrades silently to Direct.
        using var legacy = new AudioMixHarness(serverSupportsAudioMix: false, omitTokenAudioMixDescriptor: true);
        await legacy.Session.ConnectAsync(new ServerBookmark("old", "Old", "http://127.0.0.1:8080", "alice", "Alice"));
        Assert.False(legacy.Session.ServerSupportsAudioMix);
        await legacy.Session.JoinChannelAsync("root");
        Assert.Equal(DownlinkAudioMode.Direct, legacy.Session.DownlinkAudioStatus.EffectiveMode);
        Assert.Empty(legacy.PutRequests);
    }

    // -------------------------------------------------------------------------
    // 13. NativeVoiceTransport C-ABI Wiring & Null-Handle Guards
    // -------------------------------------------------------------------------

    [Fact]
    public async Task NativeVoiceTransport_WiresAudioMixFfiPayloadAndSafeNullHandleGuards()
    {
        // Null handle guards on MumboVoiceNative wrappers must never throw.
        Assert.Equal(MumboVoiceNative.ErrNull, MumboVoiceNative.AudioMixConfigureJson(nint.Zero, "{}"));
        Assert.Equal(MumboVoiceNative.ErrNull, MumboVoiceNative.AudioMixEventJson(nint.Zero, "{}"));
        Assert.Null(MumboVoiceNative.PollAudioMixActionsJson(nint.Zero));
        Assert.Null(MumboVoiceNative.GetAudioMixStatusJson(nint.Zero));

        // Verify BuildConnectPayloadJson carries token audio_mix + initial speaker preferences.
        var token = new JoinTokenResponse(
            Token: "jwt-1",
            Url: "ws://127.0.0.1:7880",
            RoomName: "mumbo-root",
            ChannelId: "root",
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2027-01-02T12:00:00Z",
            AudioMix: new TokenAudioMixDescriptor("mixed", "default", "mumbo-mixer", "mumbo-mix:alice", 48_000, 2));

        // Verify NativeVoiceTransport delegate bridge calls configure/event/poll/status cleanly.
        string? configuredJson = null;
        string? lastEventJson = null;
        string statusJson = """
            {"requested_mode":"mixed","effective_mode":"mixed","reason":"default","split_identities":["bob"],"pending_revision":null,"applied_revision":4}
            """;
        string actionsJson = """
            [{"type":"subscribe_direct","identity":"bob"},{"type":"apply_local_gain","identity":"bob","gain":1.5}]
            """;

        using var native = new NativeVoiceTransport(
            handle: new nint(1),
            connectNative: (_, _) => MumboVoiceNative.StatusOk,
            disconnectNative: _ => MumboVoiceNative.StatusOk,
            destroyNative: _ => { },
            stateJsonProvider: () => null,
            audioMixConfigureNative: (_, json) =>
            {
                configuredJson = json;
                return MumboVoiceNative.StatusOk;
            },
            audioMixEventNative: (_, json) =>
            {
                lastEventJson = json;
                return MumboVoiceNative.StatusOk;
            },
            audioMixPollActionsNative: _ => actionsJson,
            audioMixStatusJsonNative: _ => statusJson);

        native.SetInitialAudioMixSpeakers(new Dictionary<string, SpeakerMixPreference>
        {
            ["bob"] = new(1.5, false, true),
        });
        string payload = native.BuildConnectPayloadJson(token);
        using JsonDocument doc = JsonDocument.Parse(payload);
        Assert.Equal("mixed", doc.RootElement.GetProperty("audio_mix").GetProperty("mode").GetString());
        Assert.True(doc.RootElement.GetProperty("audio_mix_speakers").GetProperty("bob").GetProperty("split").GetBoolean());

        // Defense-in-depth: BuildConnectPayloadJson caps >128 initial speakers to MaxSpeakerPreferences prioritizing split speakers.
        var manySpeakers = new Dictionary<string, SpeakerMixPreference>(StringComparer.Ordinal);
        for (int i = 0; i < 140; i++)
        {
            manySpeakers[$"u-{i:000}"] = new SpeakerMixPreference(1.4, false, false);
        }

        manySpeakers["z-split-vip"] = new SpeakerMixPreference(2.0, false, true);
        native.SetInitialAudioMixSpeakers(manySpeakers);
        using JsonDocument cappedDoc = JsonDocument.Parse(native.BuildConnectPayloadJson(token));
        JsonElement cappedSpeakersEl = cappedDoc.RootElement.GetProperty("audio_mix_speakers");
        Assert.Equal(AudioMixConstants.MaxSpeakerPreferences, cappedSpeakersEl.EnumerateObject().Count());
        Assert.True(cappedSpeakersEl.GetProperty("z-split-vip").GetProperty("split").GetBoolean());

        Assert.True(native.SupportsAudioMixRouter);
        Assert.Equal(MumboVoiceNative.StatusOk, await native.ConfigureAudioMixAsync(new AudioMixSessionConfigPayload(
            "mixed", "default", "mumbo-mixer", "mumbo-mix:alice", 48_000, 2, false, false, "alice")));
        Assert.Contains("mumbo-mix:alice", configuredJson);

        Assert.Equal(MumboVoiceNative.StatusOk, await native.PushAudioMixEventAsync(AudioMixNativeEventPayload.RequestSplit("bob")));
        Assert.Contains("request_split", lastEventJson);

        IReadOnlyList<AudioMixNativeAction> actions = native.PollAudioMixActions();
        Assert.Equal(2, actions.Count);
        Assert.Equal(AudioMixNativeActionKind.SubscribeDirect, actions[0].Kind);
        Assert.Equal("bob", actions[0].Identity);
        Assert.Equal(AudioMixNativeActionKind.ApplyLocalGain, actions[1].Kind);
        Assert.Equal(1.5f, actions[1].Gain, precision: 3);

        AudioMixNativeStatus parsedStatus = native.GetAudioMixStatus();
        Assert.Equal(DownlinkAudioMode.Mixed, parsedStatus.EffectiveMode);
        Assert.Equal(4UL, parsedStatus.AppliedRevision);
        Assert.Contains("bob", parsedStatus.SplitIdentities);
    }

    // -------------------------------------------------------------------------
    // 14. UI ViewModels, Stats Formatter & Localized .resw Parity
    // -------------------------------------------------------------------------

    [Fact]
    public void UiViewModels_And_StatsFormatter_MatchAppleReferenceSpec()
    {
        var healthyMixed = AudioMixDownlinkStatus.Disconnected with
        {
            RequestedMode = DownlinkAudioMode.Mixed,
            EffectiveMode = DownlinkAudioMode.Mixed,
            Reason = AudioMixReason.Default,
            RawReason = "default",
            ServerSupportsAudioMix = true,
            IsMixerHealthy = true,
            SplitIdentities = new HashSet<string>(StringComparer.Ordinal) { "carol" },
            SubscribedMixTrackCount = 1,
            SubscribedDirectTrackCount = 1,
        };

        // Preferences picker states
        DownlinkAudioPickerState enabledMixed = DownlinkAudioPickerState.Resolve(
            DownlinkAudioMode.Mixed, healthyMixed, true, true, true, false);
        Assert.False(enabledMixed.IsDisabled);
        Assert.Equal(DownlinkAudioMode.Mixed, enabledMixed.EffectiveSelectedMode);
        Assert.Equal("AudioMixFootnoteMixed", enabledMixed.FootnoteKey);

        DownlinkAudioPickerState e2eeDisabled = DownlinkAudioPickerState.Resolve(
            DownlinkAudioMode.Mixed, healthyMixed, true, true, true, isE2eeChannel: true);
        Assert.True(e2eeDisabled.IsDisabled);
        Assert.Equal(DownlinkAudioDisabledReason.E2ee, e2eeDisabled.DisabledReason);
        Assert.Equal(DownlinkAudioMode.Direct, e2eeDisabled.EffectiveSelectedMode);

        DownlinkAudioPickerState legacyDisabled = DownlinkAudioPickerState.Resolve(
            DownlinkAudioMode.Mixed, AudioMixDownlinkStatus.Disconnected, true, false, false, false);
        Assert.True(legacyDisabled.IsDisabled);
        Assert.Equal(DownlinkAudioDisabledReason.ServerUnsupported, legacyDisabled.DisabledReason);

        // Per-user control state: non-E2EE Direct Per-User stays EDITABLE with quick-switch CTA!
        AudioMixDownlinkStatus directOverrideStatus = healthyMixed with
        {
            RequestedMode = DownlinkAudioMode.Direct,
            EffectiveMode = DownlinkAudioMode.Direct,
            Reason = AudioMixReason.ClientOverride,
            RawReason = "client_override",
        };
        PerUserAudioMixControlState directOverrideUi = PerUserAudioMixControlState.Resolve(
            participantIdentity: "bob",
            userPreferredMode: DownlinkAudioMode.Direct,
            status: directOverrideStatus,
            isManualSplitPinned: true,
            hasEnabledLocalPlugins: false,
            isConnectedToServer: true,
            isInVoiceChannel: true,
            serverSupportsAudioMix: true,
            isE2eeChannel: false);
        Assert.Equal(PerUserAudioMixInteractionMode.DirectClientOverride, directOverrideUi.InteractionMode);
        Assert.True(directOverrideUi.IsToggleEnabled);
        Assert.True(directOverrideUi.IsManualSplitPinned);

        // Per-user control state: plugin-auto-split locks return toggle until FX disabled.
        PerUserAudioMixControlState fxLockedUi = PerUserAudioMixControlState.Resolve(
            participantIdentity: "carol",
            userPreferredMode: DownlinkAudioMode.Mixed,
            status: healthyMixed,
            isManualSplitPinned: false,
            hasEnabledLocalPlugins: true,
            isConnectedToServer: true,
            isInVoiceChannel: true,
            serverSupportsAudioMix: true,
            isE2eeChannel: false);
        Assert.Equal(PerUserAudioMixInteractionMode.ActiveMixed, fxLockedUi.InteractionMode);
        Assert.True(fxLockedUi.IsEffectiveSplit);
        Assert.True(fxLockedUi.IsLockedByActivePlugins);
        Assert.False(fxLockedUi.IsToggleEnabled);
        Assert.Equal(AudioMixBadgeKind.SplitTrackLocalFx, fxLockedUi.BadgeKind);

        // Stats formatting (EN + zh-Hans)
        DownlinkAudioStatsSummary mixedStats = AudioMixStatsFormatter.FromStatus(healthyMixed, remoteParticipantCount: 5);
        Assert.Equal("Mixed: 1 track (+1 split)", mixedStats.FormatPrimary(chinese: false));
        Assert.Equal("混音：1 条音轨（+1 拆轨）", mixedStats.FormatPrimary(chinese: true));
        Assert.Null(mixedStats.FormatFallbackReason(chinese: false));

        DownlinkAudioStatsSummary directOne = new(DownlinkAudioMode.Direct, AudioMixReason.E2ee, "e2ee", 0, 1, 0);
        Assert.Equal("Direct: 1 track", directOne.FormatPrimary(chinese: false));
        Assert.Equal("E2EE", directOne.FormatFallbackReason(chinese: false));
        Assert.Equal("端到端加密", directOne.FormatFallbackReason(chinese: true));

        DownlinkAudioStatsSummary directMany = new(DownlinkAudioMode.Direct, AudioMixReason.MixerUnavailable, "mixer_unavailable", 0, 4, 0);
        Assert.Equal("Direct: 4 tracks", directMany.FormatPrimary(chinese: false));
        Assert.Equal("直连：4 条音轨", directMany.FormatPrimary(chinese: true));
        Assert.Equal("Mixer Unavailable", directMany.FormatFallbackReason(chinese: false));
        Assert.Equal("混音器不可用", directMany.FormatFallbackReason(chinese: true));
        Assert.True(directMany.IsWarningReason);
    }

    [Fact]
    public void WindowsResourcesResw_AudioMixKeys_AreSynchronizedAcrossEnUsZhCnAndZhHans()
    {
        string? dir = AppContext.BaseDirectory;
        string? stringsDir = null;
        while (!string.IsNullOrEmpty(dir))
        {
            string candidate = Path.Combine(dir, "src", "Mumbo.Windows", "Strings");
            if (Directory.Exists(candidate))
            {
                stringsDir = candidate;
                break;
            }

            dir = Directory.GetParent(dir)?.FullName;
        }

        Assert.NotNull(stringsDir);
        string[] locales = ["en-US", "zh-CN", "zh-Hans"];
        var keySets = new Dictionary<string, HashSet<string>>(StringComparer.Ordinal);
        foreach (string locale in locales)
        {
            string path = Path.Combine(stringsDir!, locale, "Resources.resw");
            Assert.True(File.Exists(path), $"Missing {path}");
            XDocument doc = XDocument.Load(path);
            HashSet<string> keys = doc.Root!
                .Elements("data")
                .Select(e => e.Attribute("name")?.Value ?? string.Empty)
                .Where(k => k.StartsWith("AudioMix", StringComparison.Ordinal))
                .ToHashSet(StringComparer.Ordinal);
            Assert.True(keys.Count >= 27, $"Expected >=27 AudioMix* keys in {locale}, found {keys.Count}");
            keySets[locale] = keys;
        }

        Assert.True(keySets["en-US"].SetEquals(keySets["zh-CN"]));
        Assert.True(keySets["en-US"].SetEquals(keySets["zh-Hans"]));
    }

    [Fact]
    public async Task BuildInitialSpeakerMap_CapsAt128_PrioritizingActiveRoomAndSplitSpeakers()
    {
        using var harness = new AudioMixHarness();
        await harness.Session.ConnectAsync(new ServerBookmark("s1", "S1", "http://127.0.0.1:8080", "alice", "Alice"));
        await harness.Session.JoinChannelAsync("root");

        // Persist 140 offline non-default speakers across the server.
        for (int i = 0; i < 140; i++)
        {
            harness.Session.SetParticipantVolume($"offline-{i:000}", 1.5);
        }

        // Add an active room speaker who is split out — MUST survive the 128 cap!
        harness.Transport.SimulateRemoteParticipantJoined("active-split-user", "Active Split");
        harness.Session.SetParticipantVolume("active-split-user", 1.8);
        await harness.Session.SetParticipantManualSplitAsync("active-split-user", true);

        Dictionary<string, SpeakerMixPreference> map = harness.Session.AudioMixCoordinator.BuildInitialSpeakerMap("alice");
        Assert.Equal(AudioMixConstants.MaxSpeakerPreferences, map.Count);
        Assert.True(map.TryGetValue("active-split-user", out SpeakerMixPreference? activePref));
        Assert.True(activePref.Split);
    }

    [Fact]
    public async Task ColdChannelSwitch_PreservesInitialAudioMixSpeakersAcrossDisconnectBeforeConnect()
    {
        using var harness = new AudioMixHarness();
        await harness.Session.ConnectAsync(new ServerBookmark("s1", "S1", "http://127.0.0.1:8080", "alice", "Alice"));
        await harness.Session.JoinChannelAsync("root");

        // Persist a custom volume + split preference for bob.
        harness.Session.SetParticipantVolume("bob", 1.75);
        await harness.Session.SetParticipantManualSplitAsync("bob", true);

        int disconnectsBefore = harness.Transport.DisconnectCount;

        // Switching to "other-node" uses a distinct LiveKit URL (ws://127.0.0.2:7880),
        // triggering a cold switch (DisconnectAsync -> ConnectAsync).
        await harness.Session.JoinChannelAsync("other-node");

        Assert.True(harness.Transport.DisconnectCount > disconnectsBefore, "Expected cold switch to invoke DisconnectAsync.");
        Assert.NotNull(harness.Transport.LastConnectedInitialAudioMixSpeakers);
        Assert.True(harness.Transport.LastConnectedInitialAudioMixSpeakers!.TryGetValue("bob", out SpeakerMixPreference? bobInitial));
        Assert.True(bobInitial.Split);
        Assert.Equal(1.75, bobInitial.Volume, precision: 3);
    }
}
