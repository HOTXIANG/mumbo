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
}
