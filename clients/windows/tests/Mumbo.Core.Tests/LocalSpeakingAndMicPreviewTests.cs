using System.Net;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class LocalSpeakingAndMicPreviewTests
{
    [Fact]
    public void LocalSpeakingResolver_RequiresAllGuardsAndPostVadGate()
    {
        // All guards satisfied + post-VAD gate open -> true.
        Assert.True(LocalSpeakingResolver.Resolve(
            connectionState: VoiceConnectionState.Connected,
            isMuted: false,
            isDeafened: false,
            isLoopbackActive: false,
            isTransmitting: true,
            isPostVadGateOpen: true));

        // Disconnected / connecting / reconnecting -> false.
        Assert.False(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Disconnected, false, false, false, true, true));
        Assert.False(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Connecting, false, false, false, true, true));
        Assert.False(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Reconnecting, false, false, false, true, true));

        // Muted / deafened / server muted / server deafened -> false.
        Assert.False(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Connected, true, false, false, true, true));
        Assert.False(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Connected, false, true, false, true, true));
        Assert.False(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Connected, false, false, false, true, true, isServerMuted: true));
        Assert.False(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Connected, false, false, false, true, true, isServerDeafened: true));

        // Loopback active or uplink paused -> false.
        Assert.False(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Connected, false, false, true, true, true));
        Assert.False(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Connected, false, false, false, true, true, isLoopbackUplinkPaused: true));

        // Transmitting false or post-VAD gate closed -> false.
        Assert.False(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Connected, false, false, false, false, true));
        Assert.False(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Connected, false, false, false, true, false));
    }

    [Fact]
    public void LocalSpeakingResolver_EnforcesPttAndContinuousSemantics()
    {
        // PTT mode requires isPttActive && isPostVadGateOpen.
        Assert.False(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Connected, false, false, false, true, true,
            transmitMode: TransmitMode.PushToTalk, isPttActive: false));
        Assert.False(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Connected, false, false, false, true, false,
            transmitMode: TransmitMode.PushToTalk, isPttActive: true));
        Assert.True(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Connected, false, false, false, true, true,
            transmitMode: TransmitMode.PushToTalk, isPttActive: true));

        // VoiceActivity requires processor active && post-VAD gate open.
        Assert.False(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Connected, false, false, false, true, true,
            transmitMode: TransmitMode.VoiceActivity, isProcessorActive: false));

        // Continuous / non-gated fallback mode respects processor gate when active; falls back only when bypassed.
        TransmitMode continuousFallback = (TransmitMode)2;
        Assert.False(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Connected, false, false, false, true, false,
            transmitMode: continuousFallback, isProcessorActive: true));
        Assert.True(LocalSpeakingResolver.Resolve(
            VoiceConnectionState.Connected, false, false, false, true, false,
            transmitMode: continuousFallback, isProcessorActive: false));
    }

    [Fact]
    public void NativeVoiceTransport_ParsesLocalMicPreviewAndSuppressesSpeakingDuringLoopback()
    {
        const string json = """
            {
              "state": "Connected",
              "muted": false,
              "deafened": false,
              "transmitting": true,
              "ptt_active": true,
              "local_audio_level": 0.4,
              "local_mic_preview_active": true,
              "local_mic_preview_level": 0.62,
              "loopback_mode": "local",
              "loopback_uplink_paused": true,
              "identity": "alice",
              "participants": [
                {"identity": "alice", "display_name": "Alice", "is_muted": false, "is_speaking": true, "is_deafened": false, "audio_level": 0.5}
              ]
            }
            """;

        bool ok = NativeVoiceTransport.TryParseStateSnapshot(json, "alice", out var snap);
        Assert.True(ok);
        Assert.NotNull(snap);
        Assert.True(snap.PttActive);
        Assert.True(snap.LocalMicPreviewActive);
        Assert.Equal(0.62f, snap.LocalMicPreviewLevel, precision: 3);
        // Loopback active must strictly suppress local IsSpeaking even when is_speaking=true in payload.
        Assert.False(snap.Participants.Single(p => p.Identity == "alice").IsSpeaking);

        const string inactivePreviewJson = """
            {
              "state": "Disconnected",
              "local_mic_preview_active": false,
              "local_mic_preview_level": 0.85,
              "participants": []
            }
            """;
        Assert.True(NativeVoiceTransport.TryParseStateSnapshot(inactivePreviewJson, "alice", out var inactive));
        Assert.False(inactive!.LocalMicPreviewActive);
        Assert.Equal(0f, inactive.LocalMicPreviewLevel);
    }

    [Fact]
    public async Task NativeVoiceTransport_LocalMicPreviewLease_DelegatesRefCountsAndResetsOnConnect()
    {
        int leaseCount = 0;
        float nativeLevel = 0.45f;
        using var transport = new NativeVoiceTransport(
            handle: 1,
            connectNative: (_, _) =>
            {
                leaseCount = 0;
                return 0;
            },
            disconnectNative: _ => 0,
            destroyNative: _ => { },
            startLocalMicPreviewNative: _ =>
            {
                leaseCount++;
                return 0;
            },
            stopLocalMicPreviewNative: _ =>
            {
                if (leaseCount > 0) leaseCount--;
                return 0;
            },
            isLocalMicPreviewActiveNative: _ => leaseCount > 0,
            localMicPreviewLevelNative: _ => leaseCount > 0 ? nativeLevel : 0f);

        Assert.False(transport.IsLocalMicPreviewActive);
        Assert.Equal(0f, transport.LocalMicPreviewLevel);

        await transport.StartLocalMicPreviewAsync();
        await transport.StartLocalMicPreviewAsync();
        Assert.True(transport.IsLocalMicPreviewActive);
        Assert.Equal(0.45f, transport.LocalMicPreviewLevel, precision: 3);

        await transport.StopLocalMicPreviewAsync();
        Assert.True(transport.IsLocalMicPreviewActive);

        await transport.StopLocalMicPreviewAsync();
        Assert.False(transport.IsLocalMicPreviewActive);
        Assert.Equal(0f, transport.LocalMicPreviewLevel);

        // Connect tears down any active preview lease to avoid hardware collision.
        await transport.StartLocalMicPreviewAsync();
        Assert.True(transport.IsLocalMicPreviewActive);
        await transport.ConnectAsync(new JoinTokenResponse(
            Url: "ws://127.0.0.1:7880",
            Token: "tok",
            ChannelId: "root",
            RoomName: "mumbo-root",
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2099-01-01T00:00:00Z"));
        Assert.False(transport.IsLocalMicPreviewActive);
        Assert.Equal(0f, transport.LocalMicPreviewLevel);

        using var cts = new CancellationTokenSource();
        cts.Cancel();
        await Assert.ThrowsAsync<OperationCanceledException>(() => transport.StartLocalMicPreviewAsync(cts.Token));
        await Assert.ThrowsAsync<OperationCanceledException>(() => transport.StopLocalMicPreviewAsync(cts.Token));

        transport.Dispose();
        await Assert.ThrowsAsync<ObjectDisposedException>(() => transport.StartLocalMicPreviewAsync());
        await Assert.ThrowsAsync<ObjectDisposedException>(() => transport.StopLocalMicPreviewAsync());
    }

    [Fact]
    public async Task MockVoiceTransport_LocalMicPreview_RefCountsAndClearsOnConnectAndDisconnect()
    {
        var transport = new MockVoiceTransport();
        Assert.False(transport.IsLocalMicPreviewActive);
        Assert.Equal(0f, transport.LocalMicPreviewLevel);

        await transport.StartLocalMicPreviewAsync();
        transport.SetSimulatedLocalMicPreviewLevel(0.73f);
        Assert.True(transport.IsLocalMicPreviewActive);
        Assert.Equal(0.73f, transport.LocalMicPreviewLevel, precision: 3);

        await transport.StartLocalMicPreviewAsync();
        await transport.StopLocalMicPreviewAsync();
        Assert.True(transport.IsLocalMicPreviewActive);

        await transport.StopLocalMicPreviewAsync();
        Assert.False(transport.IsLocalMicPreviewActive);
        Assert.Equal(0f, transport.LocalMicPreviewLevel);

        await transport.StartLocalMicPreviewAsync();
        transport.SetSimulatedLocalMicPreviewLevel(0.55f);
        await transport.ConnectAsync(new JoinTokenResponse(
            Url: "ws://127.0.0.1:7880",
            Token: "tok",
            ChannelId: "root",
            RoomName: "mumbo-root",
            Identity: "alice",
            DisplayName: "Alice",
            ExpiresAt: "2099-01-01T00:00:00Z"));
        Assert.False(transport.IsLocalMicPreviewActive);
        Assert.Equal(0f, transport.LocalMicPreviewLevel);
    }

    [Fact]
    public void LocalVadGate_EnforcesDualThresholdHysteresisHoldResetAndSanitization()
    {
        var gate = new LocalVadGate();

        // Stays strictly closed at 0f and below upper threshold.
        Assert.False(gate.Evaluate(0f, 20, 0.25f, 0.50f, 100, suppressed: false));
        Assert.False(gate.IsOpen);
        Assert.Equal(0.0, gate.HoldRemainingMs);
        Assert.False(gate.Evaluate(0.49f, 20, 0.25f, 0.50f, 100, suppressed: false));
        Assert.False(gate.IsOpen);

        // Opens only at >= upper threshold.
        Assert.True(gate.Evaluate(0.50f, 20, 0.25f, 0.50f, 100, suppressed: false));
        Assert.True(gate.IsOpen);
        Assert.Equal(100.0, gate.HoldRemainingMs, 3);

        // Negative / NaN / Inf deltaMs are sanitized to 0 and do not corrupt hold timer.
        Assert.True(gate.Evaluate(0.10f, -25, 0.25f, 0.50f, 100, suppressed: false));
        Assert.True(gate.Evaluate(0.10f, double.NaN, 0.25f, 0.50f, 100, suppressed: false));
        Assert.True(gate.Evaluate(0.10f, double.PositiveInfinity, 0.25f, 0.50f, 100, suppressed: false));
        Assert.Equal(100.0, gate.HoldRemainingMs, 3);

        // Decrements hold while below lower threshold.
        Assert.True(gate.Evaluate(0.10f, 40, 0.25f, 0.50f, 100, suppressed: false));
        Assert.True(gate.IsOpen);
        Assert.Equal(60.0, gate.HoldRemainingMs, 3);

        // Refreshes hold while between lower and upper thresholds.
        Assert.True(gate.Evaluate(0.30f, 20, 0.25f, 0.50f, 100, suppressed: false));
        Assert.True(gate.IsOpen);
        Assert.Equal(100.0, gate.HoldRemainingMs, 3);

        // Closes promptly once below lower threshold for >= silenceHoldMs.
        Assert.True(gate.Evaluate(0.05f, 40, 0.25f, 0.50f, 100, suppressed: false));
        Assert.False(gate.Evaluate(0.05f, 60, 0.25f, 0.50f, 100, suppressed: false));
        Assert.False(gate.IsOpen);
        Assert.Equal(0.0, gate.HoldRemainingMs);

        // Reopen then verify immediate closure on suppressed = true or non-finite level.
        Assert.True(gate.Evaluate(0.80f, 20, 0.25f, 0.50f, 100, suppressed: false));
        Assert.False(gate.Evaluate(0.80f, 20, 0.25f, 0.50f, 100, suppressed: true));
        Assert.False(gate.IsOpen);
        Assert.Equal(0.0, gate.HoldRemainingMs);

        Assert.True(gate.Evaluate(0.80f, 20, 0.25f, 0.50f, 100, suppressed: false));
        Assert.False(gate.Evaluate(float.NaN, 20, 0.25f, 0.50f, 100, suppressed: false));
        Assert.False(gate.IsOpen);
        Assert.True(gate.Evaluate(0.80f, 20, 0.25f, 0.50f, 100, suppressed: false));
        Assert.False(gate.Evaluate(float.PositiveInfinity, 20, 0.25f, 0.50f, 100, suppressed: false));
        Assert.False(gate.IsOpen);

        // NaN silenceHoldMs clamps to 0 so drop below lower closes immediately.
        Assert.True(gate.Evaluate(0.80f, 20, 0.25f, 0.50f, double.NaN, suppressed: false));
        Assert.False(gate.Evaluate(0.05f, 1, 0.25f, 0.50f, double.NaN, suppressed: false));
        Assert.False(gate.IsOpen);

        // Explicit Reset clears open state and hold timer immediately.
        Assert.True(gate.Evaluate(0.80f, 20, 0.25f, 0.50f, 200, suppressed: false));
        gate.Reset();
        Assert.False(gate.IsOpen);
        Assert.Equal(0.0, gate.HoldRemainingMs);
    }

    [Fact]
    public async Task SessionStore_ReportLocalCaptureLevel_GatesSpeakingAndClearsImmediatelyOnSuppression()
    {
        using var http = CreateSessionHttpClient();
        var transport = new MockVoiceTransport();
        using var session = new MumboSessionStore(
            transport,
            new InMemoryBookmarkStore(),
            url => new MumboApiClient(url, http));

        var changedProperties = new List<string?>();
        session.PropertyChanged += (_, e) => changedProperties.Add(e.PropertyName);

        await session.ConnectAsync(new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice"));
        await session.JoinChannelAsync("general");

        Assert.Equal(VoiceConnectionState.Connected, session.VoiceState);
        Assert.True(session.IsTransmitting);
        Assert.Equal(TransmitMode.VoiceActivity, session.TransmitMode);

        // Silent in VAD mode must remain strictly not speaking.
        changedProperties.Clear();
        session.ReportLocalCaptureLevel(0.01f, 20);
        Assert.False(session.IsLocalSpeaking);
        Assert.False(session.GetParticipantsForChannel("general").Single(p => p.IsLocal).IsSpeaking);

        // Speaking above upper threshold emits ParticipantsByChannel change and sets IsSpeaking = true.
        changedProperties.Clear();
        session.ReportLocalCaptureLevel(0.65f, 20);
        Assert.Contains(nameof(MumboSessionStore.ParticipantsByChannel), changedProperties);
        Assert.True(session.IsLocalSpeaking);
        Assert.True(session.GetParticipantsForChannel("general").Single(p => p.IsLocal).IsSpeaking);
        Assert.InRange(session.LocalAudioLevel, 0.64f, 0.66f);

        // Silence within hold duration keeps gate open; past hold closes it.
        session.ReportLocalCaptureLevel(0.01f, 40);
        Assert.True(session.IsLocalSpeaking);
        changedProperties.Clear();
        session.ReportLocalCaptureLevel(0.01f, 60);
        Assert.Contains(nameof(MumboSessionStore.ParticipantsByChannel), changedProperties);
        Assert.False(session.IsLocalSpeaking);
        Assert.False(session.GetParticipantsForChannel("general").Single(p => p.IsLocal).IsSpeaking);

        // Mute immediately clears local speaking and level.
        session.ReportLocalCaptureLevel(0.75f, 20);
        Assert.True(session.IsLocalSpeaking);
        await session.ToggleMuteAsync();
        Assert.True(session.IsMuted);
        Assert.False(session.IsLocalSpeaking);
        Assert.False(session.GetParticipantsForChannel("general").Single(p => p.IsLocal).IsSpeaking);
        Assert.Equal(0f, session.LocalAudioLevel);

        // Deafen immediately clears local speaking and level.
        await session.ToggleMuteAsync();
        session.ReportLocalCaptureLevel(0.75f, 20);
        Assert.True(session.IsLocalSpeaking);
        await session.ToggleDeafenAsync();
        Assert.True(session.IsDeafened);
        Assert.False(session.IsLocalSpeaking);
        Assert.False(session.GetParticipantsForChannel("general").Single(p => p.IsLocal).IsSpeaking);
        Assert.Equal(0f, session.LocalAudioLevel);

        // Loopback immediately clears local speaking and level.
        await session.ToggleDeafenAsync();
        await session.ToggleMuteAsync();
        session.ReportLocalCaptureLevel(0.75f, 20);
        Assert.True(session.IsLocalSpeaking);
        await session.SetLoopbackModeAsync(LoopbackMode.Local);
        Assert.Equal(LoopbackMode.Local, session.LoopbackMode);
        Assert.False(session.IsLocalSpeaking);
        Assert.False(session.GetParticipantsForChannel("general").Single(p => p.IsLocal).IsSpeaking);
        Assert.Equal(0f, session.LocalAudioLevel);

        // PTT release immediately clears local speaking.
        await session.StopLoopbackAsync();
        await session.SetTransmitModeAsync(TransmitMode.PushToTalk);
        await session.SetPushToTalkActiveAsync(true);
        session.ReportLocalCaptureLevel(0.75f, 20);
        Assert.True(session.IsLocalSpeaking);
        await session.SetPushToTalkActiveAsync(false);
        Assert.False(session.IsLocalSpeaking);
        Assert.False(session.GetParticipantsForChannel("general").Single(p => p.IsLocal).IsSpeaking);
    }

    [Fact]
    public void MergeParticipantsByChannel_LocalCaptureVadGateDoesNotAffectRemoteParticipants()
    {
        var live = new ParticipantState[]
        {
            new("alice", "Alice", IsSpeaking: false, IsMuted: false, IsDeafened: false, IsLocal: true),
            new("bob", "Bob", IsSpeaking: true, IsMuted: false, IsDeafened: false, IsLocal: false, AudioLevel: 0.55f),
        };

        var closed = MumboSessionStore.MergeParticipantsByChannel(
            serverParticipants: [],
            liveParticipants: live,
            voiceState: VoiceConnectionState.Connected,
            activeChannelId: "general",
            localIdentity: "alice",
            audioPreferences: null,
            isLoopbackActive: false,
            isLoopbackUplinkPaused: false,
            isTransmitting: true,
            transmitMode: TransmitMode.VoiceActivity,
            isPttActive: false,
            localCaptureVadOpen: false);
        Assert.False(closed["general"].Single(p => p.Identity == "alice").IsSpeaking);
        Assert.True(closed["general"].Single(p => p.Identity == "bob").IsSpeaking);

        var open = MumboSessionStore.MergeParticipantsByChannel(
            serverParticipants: [],
            liveParticipants: live,
            voiceState: VoiceConnectionState.Connected,
            activeChannelId: "general",
            localIdentity: "alice",
            audioPreferences: null,
            isLoopbackActive: false,
            isLoopbackUplinkPaused: false,
            isTransmitting: true,
            transmitMode: TransmitMode.VoiceActivity,
            isPttActive: false,
            localCaptureVadOpen: true);
        Assert.True(open["general"].Single(p => p.Identity == "alice").IsSpeaking);
        Assert.True(open["general"].Single(p => p.Identity == "bob").IsSpeaking);

        var suppressedLoopback = MumboSessionStore.MergeParticipantsByChannel(
            serverParticipants: [],
            liveParticipants: live,
            voiceState: VoiceConnectionState.Connected,
            activeChannelId: "general",
            localIdentity: "alice",
            audioPreferences: null,
            isLoopbackActive: true,
            isLoopbackUplinkPaused: true,
            isTransmitting: true,
            transmitMode: TransmitMode.VoiceActivity,
            isPttActive: false,
            localCaptureVadOpen: true);
        Assert.False(suppressedLoopback["general"].Single(p => p.Identity == "alice").IsSpeaking);
        Assert.True(suppressedLoopback["general"].Single(p => p.Identity == "bob").IsSpeaking);
    }

    private static HttpClient CreateSessionHttpClient()
    {
        var channels = new List<Channel>
        {
            new("root", null, "Root", string.Empty, 0, 0, "mumbo-root", "2026-12-24T00:00:00Z"),
            new("general", "root", "General", string.Empty, 1, 0, "mumbo-general", "2026-12-24T00:00:00Z"),
        };

        var handler = new StubHttpMessageHandler(request => (request.Method.Method, request.RequestUri?.AbsolutePath) switch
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
                    ExpiresAt: "2099-01-01T00:00:00Z")),
            _ => new HttpResponseMessage(HttpStatusCode.NotFound),
        });

        return new HttpClient(handler);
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
        private List<ServerBookmark> _bookmarks = [];

        public IReadOnlyList<ServerBookmark> Load() => _bookmarks.AsReadOnly();

        public void Save(IReadOnlyList<ServerBookmark> bookmarks) => _bookmarks = [.. bookmarks];
    }
}
