using System.Net;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class LoopbackTests
{
    private sealed class StubHandler(Func<HttpRequestMessage, HttpResponseMessage> handler) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken) =>
            Task.FromResult(handler(request));
    }

    private static HttpResponseMessage JsonResp<T>(HttpStatusCode status, T body) =>
        new(status)
        {
            Content = new StringContent(JsonSerializer.Serialize(body), Encoding.UTF8, "application/json"),
        };

    [Fact]
    public void LoopbackDefaults_ClampsGainAndRedactsSessionResponse()
    {
        Assert.Equal(0.8, LoopbackDefaults.DefaultGain);
        Assert.Equal(0.8, LoopbackDefaults.ClampGain(double.NaN));
        Assert.Equal(0.0, LoopbackDefaults.ClampGain(-1.5));
        Assert.Equal(0.0, LoopbackDefaults.ClampGain(double.NegativeInfinity));
        Assert.Equal(1.0, LoopbackDefaults.ClampGain(2.5));
        Assert.Equal(1.0, LoopbackDefaults.ClampGain(double.PositiveInfinity));
        Assert.Equal(0.42, LoopbackDefaults.ClampGain(0.42), precision: 6);

        var session = new LoopbackSessionResponse(
            SessionId: "sess-1",
            RoomName: "mumbo-loopback-secret",
            Url: "wss://lk.example.test",
            AudioProfile: "music_hifi",
            PublisherIdentity: "pub-alice",
            SubscriberIdentity: "sub-alice",
            PublisherToken: "SECRET_PUB_JWT",
            SubscriberToken: "SECRET_SUB_JWT",
            TokenTtlSeconds: 300,
            ExpiresAt: "2026-12-25T00:00:00Z");

        string text = session.ToString();
        Assert.DoesNotContain("SECRET_PUB_JWT", text);
        Assert.DoesNotContain("SECRET_SUB_JWT", text);
        Assert.DoesNotContain("mumbo-loopback-secret", text);
        Assert.Contains("[REDACTED]", text);
    }

    [Fact]
    public async Task SessionStore_LoopbackLifecycle_PausesUplink_CleansUpServerSession()
    {
        var deletedSessions = new List<string>();
        bool serverLoopbackEnabled = true;

        using var handler = new StubHandler(req =>
        {
            string path = req.RequestUri?.AbsolutePath ?? string.Empty;
            if (req.Method == HttpMethod.Get && path == "/healthz")
            {
                return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/server")
            {
                return JsonResp(HttpStatusCode.OK, new ServerInfo(
                    Name: "Test Server",
                    Version: "0.1.0",
                    ProtocolVersion: "1",
                    LiveKitUrl: "ws://127.0.0.1:7880",
                    RootChannelId: "root",
                    ChannelCount: 1,
                    ServerLoopbackEnabled: serverLoopbackEnabled));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/channels")
            {
                return JsonResp(HttpStatusCode.OK, new ChannelsResponse(
                [
                    new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-12-24T00:00:00Z"),
                ]));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/presence")
            {
                return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            }

            if (req.Method == HttpMethod.Post && path == "/api/v1/loopback/session")
            {
                return JsonResp(HttpStatusCode.Created, new LoopbackSessionResponse(
                    SessionId: "lb-42",
                    RoomName: "mumbo-loopback-nonce",
                    Url: "ws://127.0.0.1:7880",
                    AudioProfile: "voice",
                    PublisherIdentity: "pub-alice",
                    SubscriberIdentity: "sub-alice",
                    PublisherToken: "pub-tok",
                    SubscriberToken: "sub-tok",
                    TokenTtlSeconds: 300,
                    ExpiresAt: "2026-12-25T00:00:00Z"));
            }

            if (req.Method == HttpMethod.Delete && path.StartsWith("/api/v1/loopback/session/", StringComparison.Ordinal))
            {
                deletedSessions.Add(path["/api/v1/loopback/session/".Length..]);
                return new HttpResponseMessage(HttpStatusCode.NoContent);
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        var transport = new MockVoiceTransport();
        using var session = new MumboSessionStore(
            transport,
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromSeconds(30));

        // Offline: Local loopback works; Server loopback disabled with clear reason.
        Assert.False(session.IsServerLoopbackAvailable);
        Assert.Contains("Connect to a Mumbo server", session.LoopbackServerDisabledReason);

        await session.SetLoopbackModeAsync(LoopbackMode.Local);
        Assert.Equal(LoopbackMode.Local, session.LoopbackMode);
        Assert.True(session.IsLoopbackUplinkPaused);
        Assert.Equal(0.8, session.LoopbackGain);

        await session.SetLoopbackGainAsync(1.8);
        Assert.Equal(1.0, session.LoopbackGain);
        await session.SetLoopbackGainAsync(-0.5);
        Assert.Equal(0.0, session.LoopbackGain);

        // Connect and switch to Server loopback.
        await session.ConnectAsync(new ServerBookmark("t", "T", "http://127.0.0.1:8080", "alice", "Alice"));
        Assert.True(session.IsServerLoopbackAvailable);

        await session.SetLoopbackModeAsync(LoopbackMode.Server);
        Assert.Equal(LoopbackMode.Server, session.LoopbackMode);
        Assert.True(session.IsLoopbackUplinkPaused);
        Assert.NotNull(session.LoopbackTelemetry);

        // Switching to Local cleans up server session first.
        await session.SetLoopbackModeAsync(LoopbackMode.Local);
        Assert.Equal(LoopbackMode.Local, session.LoopbackMode);
        Assert.Equal(["lb-42"], deletedSessions);

        // Disconnecting stops active loopback.
        await session.DisconnectAsync();
        Assert.Equal(LoopbackMode.Off, session.LoopbackMode);
        Assert.False(session.IsLoopbackUplinkPaused);
    }

    [Fact]
    public void NativeVoiceTransport_ParsesLoopbackSnapshotFields()
    {
        const string json = """
            {
              "state": "Connected",
              "muted": false,
              "deafened": false,
              "transmitting": false,
              "local_audio_level": 0.0,
              "loopback_mode": "server",
              "loopback_gain": 0.65,
              "loopback_uplink_paused": true,
              "loopback_audio_level": 0.55,
              "loopback_telemetry": {
                "rtt_ms": 18,
                "jitter_ms": 1.4,
                "packet_loss_pct": 0.2,
                "bitrate_kbps": 32,
                "audio_codec": "opus",
                "audio_profile": "music_hifi"
              },
              "participants": []
            }
            """;

        bool ok = NativeVoiceTransport.TryParseStateSnapshot(json, "alice", out NativeVoiceTransport.NativeVoiceStateSnapshot? snap);
        Assert.True(ok);
        Assert.NotNull(snap);
        Assert.Equal(LoopbackMode.Server, snap.LoopbackMode);
        Assert.Equal(0.65, snap.LoopbackGain, precision: 3);
        Assert.True(snap.LoopbackUplinkPaused);
        Assert.Equal(0.55f, snap.LoopbackAudioLevel, precision: 3);
        Assert.Equal((uint)18, snap.LoopbackTelemetry?.RttMs);
        Assert.Equal("opus", snap.LoopbackTelemetry?.AudioCodec);
    }

    [Fact]
    public async Task NativeVoiceTransport_LoopbackMethods_HonorCancellationAndDisposal()
    {
        var inner = new MockVoiceTransport();
        var transport = new NativeVoiceTransport(inner);

        var session = new LoopbackSessionResponse(
            SessionId: "sess-1",
            RoomName: "mumbo-loopback-room",
            Url: "ws://127.0.0.1:7880",
            AudioProfile: "voice",
            PublisherIdentity: "pub-alice",
            SubscriberIdentity: "sub-alice",
            PublisherToken: "pub-tok",
            SubscriberToken: "sub-tok",
            TokenTtlSeconds: 300,
            ExpiresAt: "2099-01-01T00:00:00Z");

        await transport.SetLoopbackLocalAsync(true);
        Assert.Equal(LoopbackMode.Local, transport.LoopbackMode);
        await transport.SetLoopbackGainAsync(0.5);
        Assert.Equal(0.5, transport.LoopbackGain, precision: 3);
        await transport.StartServerLoopbackAsync(session);
        Assert.Equal(LoopbackMode.Server, transport.LoopbackMode);
        await transport.StopLoopbackAsync();
        Assert.Equal(LoopbackMode.Off, transport.LoopbackMode);

        using var cts = new CancellationTokenSource();
        cts.Cancel();
        await Assert.ThrowsAsync<OperationCanceledException>(() => transport.SetLoopbackLocalAsync(true, cts.Token));
        await Assert.ThrowsAsync<OperationCanceledException>(() => transport.StartServerLoopbackAsync(session, cts.Token));
        await Assert.ThrowsAsync<OperationCanceledException>(() => transport.StopLoopbackAsync(cts.Token));
        await Assert.ThrowsAsync<OperationCanceledException>(() => transport.SetLoopbackGainAsync(0.4, cts.Token));

        transport.Dispose();
        await Assert.ThrowsAsync<ObjectDisposedException>(() => transport.SetLoopbackLocalAsync(true));
        await Assert.ThrowsAsync<ObjectDisposedException>(() => transport.StartServerLoopbackAsync(session));
        await Assert.ThrowsAsync<ObjectDisposedException>(() => transport.StopLoopbackAsync());
        await Assert.ThrowsAsync<ObjectDisposedException>(() => transport.SetLoopbackGainAsync(0.4));
    }
}
