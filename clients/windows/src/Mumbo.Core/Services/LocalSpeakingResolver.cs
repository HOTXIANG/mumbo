using Mumbo.Core.Models;

namespace Mumbo.Core.Services;

/// <summary>
/// Strict post-VAD / post-PTT local talking state resolver mirroring Apple's
/// <c>MumboLocalTalkingStateResolver</c>.
/// </summary>
/// <remarks>
/// Local talking state is <see langword="true"/> only when the voice transport is
/// connected with unpaused uplink, loopback is inactive, neither local nor server
/// mute/deafen is active, transmission is enabled, and the post-VAD / post-PTT gate
/// is actually open. Pre-VAD raw microphone levels or <c>isTransmitting &amp;&amp; !isMuted</c>
/// must never light up the local talking indicator.
/// </remarks>
public static class LocalSpeakingResolver
{
    public static bool Resolve(
        VoiceConnectionState connectionState,
        bool isMuted,
        bool isDeafened,
        bool isLoopbackActive,
        bool isTransmitting,
        bool isPostVadGateOpen,
        bool isServerMuted = false,
        bool isServerDeafened = false,
        bool isLoopbackUplinkPaused = false,
        TransmitMode transmitMode = TransmitMode.VoiceActivity,
        bool isPttActive = false,
        bool isProcessorActive = true)
    {
        // 1. Active voice room, uplink unpaused, and loopback inactive.
        if (connectionState != VoiceConnectionState.Connected
            || isLoopbackActive
            || isLoopbackUplinkPaused)
        {
            return false;
        }

        // 2. No local or server mute/deafen suppression.
        if (isMuted || isDeafened || isServerMuted || isServerDeafened)
        {
            return false;
        }

        // 3. Must be actively transmitting.
        if (!isTransmitting)
        {
            return false;
        }

        // 4. Real-time post-VAD / post-PTT capture gate must be open for upstream audio.
        return transmitMode switch
        {
            TransmitMode.PushToTalk => isPttActive && isProcessorActive && isPostVadGateOpen,
            TransmitMode.VoiceActivity => isProcessorActive && isPostVadGateOpen,
            _ => isProcessorActive ? isPostVadGateOpen : true,
        };
    }
}
