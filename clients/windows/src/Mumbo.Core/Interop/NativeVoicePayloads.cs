using System.Text.Json.Serialization;
using Mumbo.Core.Models;

namespace Mumbo.Core.Interop;

/// <summary>Join parameters passed to <c>mumbo_voice</c>.</summary>
internal sealed record NativeConnectPayload(
    [property: JsonPropertyName("url")] string Url,
    [property: JsonPropertyName("token")] string Token,
    [property: JsonPropertyName("channel_id")] string ChannelId,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("display_name")] string? DisplayName,
    [property: JsonPropertyName("options")] NativeConnectOptions Options);

/// <summary>Media options inside <see cref="NativeConnectPayload"/>.</summary>
internal sealed record NativeConnectOptions(
    [property: JsonPropertyName("muted")] bool Muted,
    [property: JsonPropertyName("deafened")] bool Deafened,
    [property: JsonPropertyName("echo_cancellation")] bool EchoCancellation,
    [property: JsonPropertyName("noise_suppression")] bool NoiseSuppression,
    [property: JsonPropertyName("auto_gain_control")] bool AutoGainControl,
    [property: JsonPropertyName("e2ee_enabled")] bool E2eeEnabled,
    [property: JsonPropertyName("e2ee_mode")] string E2eeMode,
    [property: JsonPropertyName("audio_profile")] string AudioProfile,
    [property: JsonPropertyName("audio_preset")] AudioProfilePreset? AudioPreset,
    [property: JsonPropertyName("allow_screen_share")] bool AllowScreenShare,
    [property: JsonPropertyName("allow_video")] bool AllowVideo,
    [property: JsonPropertyName("auto_reconnect")] bool AutoReconnect,
    [property: JsonPropertyName("force_relay")] bool ForceRelay,
    [property: JsonPropertyName("target_bitrate_bps")] uint TargetBitrateBps,
    [property: JsonPropertyName("hi_res_audio")] bool HiResAudio);

/// <summary>Server loopback parameters passed to <c>mumbo_voice</c>.</summary>
internal sealed record NativeLoopbackPayload(
    [property: JsonPropertyName("session_id")] string SessionId,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("url")] string Url,
    [property: JsonPropertyName("publisher_token")] string PublisherToken,
    [property: JsonPropertyName("subscriber_token")] string SubscriberToken,
    [property: JsonPropertyName("publisher_identity")] string PublisherIdentity,
    [property: JsonPropertyName("subscriber_identity")] string SubscriberIdentity,
    [property: JsonPropertyName("audio_profile")] string? AudioProfile);
