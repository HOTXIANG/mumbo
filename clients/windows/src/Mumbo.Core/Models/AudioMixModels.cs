using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Mumbo.Core.Models;

/// <summary>Downlink audio delivery mode aligned with ADR-0009 and OpenAPI <c>AudioMixMode</c>.</summary>
public enum DownlinkAudioMode
{
    Mixed = 0,
    Direct = 1,
}

/// <summary>Why the effective downlink mode was chosen (OpenAPI <c>AudioMixReason</c>).</summary>
public enum AudioMixReason
{
    Default = 0,
    E2ee = 1,
    MixerUnavailable = 2,
    ClientOverride = 3,
    Unknown = 4,
}

/// <summary>Mixer synchronization state of a listener's preferences (OpenAPI <c>AudioMixSyncState</c>).</summary>
public enum AudioMixSyncState
{
    Applied = 0,
    Pending = 1,
    Unavailable = 2,
    Unknown = 3,
}

/// <summary>Route badge kind matching <c>docs/ui-reference/server-mixed-audio-splitout/README.md</c>.</summary>
public enum AudioMixBadgeKind
{
    ServerMix = 0,
    SplitTrackLocalFx = 1,
}

/// <summary>Per-speaker anti-double-audio handshake phase.</summary>
public enum AudioMixSpeakerPhase
{
    Mixed = 0,
    SplitRequested = 1,
    RawSubscribing = 2,
    Split = 3,
    FoldRequested = 4,
    FoldSyncing = 5,
}

/// <summary>SDK-independent classification of a remote audio track's LiveKit source.</summary>
public enum RemoteAudioTrackSourceKind
{
    Microphone = 0,
    ScreenShareAudio = 1,
    UnknownWhip = 2,
    Other = 3,
}

/// <summary>Whether the voice transport should subscribe to a remote audio publication.</summary>
public enum AudioMixSubscriptionDecision
{
    Subscribe = 0,
    Unsubscribe = 1,
}

/// <summary>Deterministic machine-readable reason explaining an <see cref="AudioMixSubscriptionDecision"/>.</summary>
public enum AudioMixSubscriptionReason
{
    DirectHumanMicrophone = 0,
    DirectRejectMixer = 1,
    MixedOwnMixTrack = 2,
    MixedRejectOtherMixTrack = 3,
    MixedSplitSpeaker = 4,
    MixedUnsubscribeUnsplitSpeaker = 5,
    AlwaysSubscribeScreenShareAudio = 6,
    AlwaysSubscribeWhipOrUnknownAudio = 7,
    AlwaysSubscribeOtherAudio = 8,
}

/// <summary>Wire-format helpers for <see cref="DownlinkAudioMode"/>.</summary>
public static class DownlinkAudioModeExtensions
{
    public static string ToWireName(this DownlinkAudioMode mode) => mode switch
    {
        DownlinkAudioMode.Mixed => "mixed",
        _ => "direct",
    };

    /// <summary>Tolerant decode: unknown mode strings degrade safely to <see cref="DownlinkAudioMode.Direct"/>.</summary>
    public static DownlinkAudioMode ParseOrDirect(string? raw) =>
        string.Equals(raw?.Trim(), "mixed", StringComparison.OrdinalIgnoreCase)
            ? DownlinkAudioMode.Mixed
            : DownlinkAudioMode.Direct;

    public static DownlinkAudioMode ParseOrDefault(string? raw, DownlinkAudioMode fallback)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return fallback;
        }

        string trimmed = raw.Trim();
        if (string.Equals(trimmed, "mixed", StringComparison.OrdinalIgnoreCase))
        {
            return DownlinkAudioMode.Mixed;
        }

        if (string.Equals(trimmed, "direct", StringComparison.OrdinalIgnoreCase))
        {
            return DownlinkAudioMode.Direct;
        }

        return fallback;
    }
}

/// <summary>Wire-format helpers for <see cref="AudioMixReason"/>.</summary>
public static class AudioMixReasonExtensions
{
    public static string ToWireName(this AudioMixReason reason) => reason switch
    {
        AudioMixReason.Default => "default",
        AudioMixReason.E2ee => "e2ee",
        AudioMixReason.MixerUnavailable => "mixer_unavailable",
        AudioMixReason.ClientOverride => "client_override",
        _ => "unknown",
    };

    public static AudioMixReason Parse(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return AudioMixReason.Default;
        }

        return raw.Trim().ToLowerInvariant() switch
        {
            "default" => AudioMixReason.Default,
            "e2ee" => AudioMixReason.E2ee,
            "mixer_unavailable" => AudioMixReason.MixerUnavailable,
            "client_override" => AudioMixReason.ClientOverride,
            _ => AudioMixReason.Unknown,
        };
    }
}

/// <summary>Wire-format helpers for <see cref="AudioMixSyncState"/>.</summary>
public static class AudioMixSyncStateExtensions
{
    public static string ToWireName(this AudioMixSyncState state) => state switch
    {
        AudioMixSyncState.Applied => "applied",
        AudioMixSyncState.Pending => "pending",
        AudioMixSyncState.Unavailable => "unavailable",
        _ => "unknown",
    };

    public static AudioMixSyncState Parse(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return AudioMixSyncState.Unavailable;
        }

        return raw.Trim().ToLowerInvariant() switch
        {
            "applied" => AudioMixSyncState.Applied,
            "pending" => AudioMixSyncState.Pending,
            "unavailable" => AudioMixSyncState.Unavailable,
            _ => AudioMixSyncState.Unknown,
        };
    }
}

/// <summary>Shared constants and validation rules aligned with ADR-0009 and Rust <c>mumbo-core</c>.</summary>
public static class AudioMixConstants
{
    public const string DefaultMixerIdentity = "mumbo-mixer";
    public const string MixTrackNamePrefix = "mumbo-mix:";
    public const uint DefaultSampleRateHz = 48_000;
    public const int DefaultChannels = 2;
    public const double MinSpeakerVolume = 0.0;
    public const double MaxSpeakerVolume = 3.0;
    public const double DefaultSpeakerVolume = 1.0;
    public const int MaxSpeakerPreferences = 128;
    public const int MaxSpeakerIdentityBytes = 128;
    public const int DefaultVolumeDebounceMs = 50;
    public const int DefaultSpeakerAckTimeoutMs = 1_500;
    public const int DefaultModeSwitchGraceMs = 3_000;
    public const int DefaultReturnToMixedStableMs = 10_000;

    /// <summary>
    /// Returns <see langword="true"/> when <paramref name="identity"/> matches the hidden mixer service
    /// participant (case-insensitive, trimmed comparison per ADR-0009 §1).
    /// </summary>
    public static bool IsMixerIdentity(string? identity, string? configuredMixerIdentity = null)
    {
        if (string.IsNullOrWhiteSpace(identity))
        {
            return false;
        }

        string candidate = identity.Trim();
        if (string.Equals(candidate, DefaultMixerIdentity, StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        string? configured = configuredMixerIdentity?.Trim();
        return !string.IsNullOrEmpty(configured)
            && string.Equals(candidate, configured, StringComparison.OrdinalIgnoreCase);
    }

    public static string MixTrackNameFor(string identity) =>
        string.IsNullOrEmpty(identity) ? string.Empty : $"{MixTrackNamePrefix}{identity}";

    public static double ClampSpeakerVolume(double raw)
    {
        if (double.IsNaN(raw))
        {
            return DefaultSpeakerVolume;
        }

        if (double.IsInfinity(raw))
        {
            return raw > 0 ? MaxSpeakerVolume : MinSpeakerVolume;
        }

        return Math.Clamp(raw, MinSpeakerVolume, MaxSpeakerVolume);
    }

    public static bool IsValidSpeakerIdentity(string? identity, string? configuredMixerIdentity = null)
    {
        if (string.IsNullOrEmpty(identity))
        {
            return false;
        }

        int byteCount = Encoding.UTF8.GetByteCount(identity);
        if (byteCount == 0 || byteCount > MaxSpeakerIdentityBytes)
        {
            return false;
        }

        if (!string.Equals(identity.Trim(), identity, StringComparison.Ordinal))
        {
            return false;
        }

        foreach (char c in identity)
        {
            if (char.IsControl(c))
            {
                return false;
            }
        }

        return !IsMixerIdentity(identity, configuredMixerIdentity);
    }

    public static bool TryValidateSpeakerPreferences(
        IReadOnlyDictionary<string, SpeakerMixPreference>? speakers,
        out string? error,
        string? configuredMixerIdentity = null)
    {
        error = null;
        if (speakers is null)
        {
            return true;
        }

        if (speakers.Count > MaxSpeakerPreferences)
        {
            error = $"speakers map has {speakers.Count} entries; maximum is {MaxSpeakerPreferences}.";
            return false;
        }

        foreach ((string key, SpeakerMixPreference? pref) in speakers)
        {
            if (!IsValidSpeakerIdentity(key, configuredMixerIdentity))
            {
                error = "invalid speaker identity.";
                return false;
            }

            if (pref is null || !pref.IsValid())
            {
                error = $"speaker '{key}' volume must be finite and within [0.0, 3.0].";
                return false;
            }
        }

        return true;
    }
}

/// <summary>Non-sensitive server capabilities advertised on <c>GET /api/v1/server</c>.</summary>
public sealed record ServerCapabilities(
    [property: JsonPropertyName("server_audio_mix")] bool ServerAudioMix = false,
    [property: JsonPropertyName("default_downlink_audio_mode")] string? DefaultDownlinkAudioModeRaw = null)
{
    [JsonIgnore]
    public DownlinkAudioMode? DefaultDownlinkAudioMode =>
        string.IsNullOrWhiteSpace(DefaultDownlinkAudioModeRaw)
            ? null
            : DownlinkAudioModeExtensions.ParseOrDirect(DefaultDownlinkAudioModeRaw);
}

/// <summary>
/// Effective server-side mixed downlink audio descriptor delivered alongside a channel join or refresh token
/// (OpenAPI <c>AudioMixDescriptor</c>). Contains no secrets or join tokens.
/// </summary>
public sealed record TokenAudioMixDescriptor(
    [property: JsonPropertyName("mode")] string Mode = "direct",
    [property: JsonPropertyName("reason")] string Reason = "mixer_unavailable",
    [property: JsonPropertyName("mixer_identity")] string MixerIdentity = AudioMixConstants.DefaultMixerIdentity,
    [property: JsonPropertyName("mix_track_name")] string MixTrackName = "",
    [property: JsonPropertyName("sample_rate_hz")] uint SampleRateHz = AudioMixConstants.DefaultSampleRateHz,
    [property: JsonPropertyName("channels")] int Channels = AudioMixConstants.DefaultChannels)
{
    [JsonIgnore]
    public DownlinkAudioMode ParsedMode => DownlinkAudioModeExtensions.ParseOrDirect(Mode);

    [JsonIgnore]
    public AudioMixReason ParsedReason => AudioMixReasonExtensions.Parse(Reason);

    [JsonIgnore]
    public string ResolvedMixerIdentity =>
        string.IsNullOrWhiteSpace(MixerIdentity) ? AudioMixConstants.DefaultMixerIdentity : MixerIdentity.Trim();

    public string ResolveMixTrackName(string? ownIdentity) =>
        !string.IsNullOrWhiteSpace(MixTrackName)
            ? MixTrackName
            : AudioMixConstants.MixTrackNameFor(ownIdentity ?? string.Empty);

    public override string ToString() =>
        $"TokenAudioMixDescriptor(Mode={ParsedMode.ToWireName()}, Reason={Reason}, MixerIdentity={ResolvedMixerIdentity}, SampleRateHz={SampleRateHz}, Channels={Channels})";
}

/// <summary>Per-speaker preference applied inside the server mix or locally when split out.</summary>
public sealed record SpeakerMixPreference(
    [property: JsonPropertyName("volume")] double Volume = AudioMixConstants.DefaultSpeakerVolume,
    [property: JsonPropertyName("muted")] bool Muted = false,
    [property: JsonPropertyName("split")] bool Split = false)
{
    public bool IsValid() =>
        double.IsFinite(Volume)
        && Volume >= AudioMixConstants.MinSpeakerVolume
        && Volume <= AudioMixConstants.MaxSpeakerVolume;

    public SpeakerMixPreference Clamped() =>
        new(AudioMixConstants.ClampSpeakerVolume(Volume), Muted, Split);

    [JsonIgnore]
    public float EffectiveGain =>
        Muted ? 0f : (float)AudioMixConstants.ClampSpeakerVolume(Volume);

    [JsonIgnore]
    public bool IsDefault =>
        !Muted && !Split && Math.Abs(AudioMixConstants.ClampSpeakerVolume(Volume) - AudioMixConstants.DefaultSpeakerVolume) <= 0.001;
}

/// <summary>
/// Per-listener audio mix preferences snapshot aligned with OpenAPI <c>AudioMixPreferences</c>
/// (<c>GET</c>/<c>PUT</c>/<c>DELETE /api/v1/channels/{id}/audio-mix/preferences</c>).
/// </summary>
public sealed record AudioMixPreferences(
    [property: JsonPropertyName("channel_id")] string ChannelId = "",
    [property: JsonPropertyName("room_name")] string RoomName = "",
    [property: JsonPropertyName("listener_identity")] string ListenerIdentity = "",
    [property: JsonPropertyName("mode")] string Mode = "direct",
    [property: JsonPropertyName("reason")] string Reason = "default",
    [property: JsonPropertyName("preferred_mode")] string? PreferredMode = null,
    [property: JsonPropertyName("mixer_identity")] string MixerIdentity = AudioMixConstants.DefaultMixerIdentity,
    [property: JsonPropertyName("mix_track_name")] string MixTrackName = "",
    [property: JsonPropertyName("sample_rate_hz")] uint SampleRateHz = AudioMixConstants.DefaultSampleRateHz,
    [property: JsonPropertyName("channels")] int Channels = AudioMixConstants.DefaultChannels,
    [property: JsonPropertyName("revision")] ulong Revision = 0,
    [property: JsonPropertyName("applied_revision")] ulong AppliedRevision = 0,
    [property: JsonPropertyName("sync_state")] string SyncState = "unavailable",
    [property: JsonPropertyName("updated_at")] string? UpdatedAt = null,
    [property: JsonPropertyName("speakers")] Dictionary<string, SpeakerMixPreference>? Speakers = null)
{
    [JsonIgnore]
    public DownlinkAudioMode ParsedMode => DownlinkAudioModeExtensions.ParseOrDirect(Mode);

    [JsonIgnore]
    public AudioMixReason ParsedReason => AudioMixReasonExtensions.Parse(Reason);

    [JsonIgnore]
    public DownlinkAudioMode? ParsedPreferredMode =>
        string.IsNullOrWhiteSpace(PreferredMode) ? null : DownlinkAudioModeExtensions.ParseOrDirect(PreferredMode);

    [JsonIgnore]
    public AudioMixSyncState ParsedSyncState => AudioMixSyncStateExtensions.Parse(SyncState);

    [JsonIgnore]
    public IReadOnlyDictionary<string, SpeakerMixPreference> SafeSpeakers =>
        Speakers is not null
            ? Speakers
            : new Dictionary<string, SpeakerMixPreference>(StringComparer.Ordinal);
}

/// <summary>Request payload for <c>PUT /api/v1/channels/{id}/audio-mix/preferences</c>.</summary>
public sealed record AudioMixPreferencesUpdate(
    [property: JsonPropertyName("identity"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Identity = null,
    [property: JsonPropertyName("mode"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Mode = null,
    [property: JsonPropertyName("speakers"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] Dictionary<string, SpeakerMixPreference>? Speakers = null);

/// <summary>
/// Strictly redacted diagnostic snapshot returned by <c>mumbo_voice_audio_mix_status_json</c>.
/// </summary>
public sealed record AudioMixNativeStatus(
    DownlinkAudioMode RequestedMode,
    DownlinkAudioMode EffectiveMode,
    AudioMixReason Reason,
    string RawReason,
    IReadOnlyList<string> SplitIdentities,
    ulong? PendingRevision,
    ulong AppliedRevision)
{
    public static AudioMixNativeStatus Default { get; } = new(
        RequestedMode: DownlinkAudioMode.Direct,
        EffectiveMode: DownlinkAudioMode.Direct,
        Reason: AudioMixReason.Default,
        RawReason: "default",
        SplitIdentities: [],
        PendingRevision: null,
        AppliedRevision: 0);

    public static bool TryParseJson(string? json, out AudioMixNativeStatus? status)
    {
        status = null;
        if (string.IsNullOrWhiteSpace(json))
        {
            return false;
        }

        try
        {
            using JsonDocument doc = JsonDocument.Parse(json);
            JsonElement root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return false;
            }

            string? requestedWire = ReadOptionalString(root, "requested_mode");
            string? effectiveWire = ReadOptionalString(root, "effective_mode");
            string rawReason = ReadOptionalString(root, "reason") ?? "default";
            ulong? pendingRevision = root.TryGetProperty("pending_revision", out JsonElement pendingEl)
                && pendingEl.ValueKind == JsonValueKind.Number
                && pendingEl.TryGetUInt64(out ulong parsedPending)
                ? parsedPending
                : null;
            ulong appliedRevision = root.TryGetProperty("applied_revision", out JsonElement appliedEl)
                && appliedEl.ValueKind == JsonValueKind.Number
                && appliedEl.TryGetUInt64(out ulong parsedApplied)
                ? parsedApplied
                : 0;

            var splits = new List<string>();
            if (root.TryGetProperty("split_identities", out JsonElement splitEl)
                && splitEl.ValueKind == JsonValueKind.Array)
            {
                foreach (JsonElement item in splitEl.EnumerateArray())
                {
                    if (item.ValueKind == JsonValueKind.String)
                    {
                        string? id = item.GetString();
                        if (!string.IsNullOrWhiteSpace(id))
                        {
                            splits.Add(id);
                        }
                    }
                }
            }

            status = new AudioMixNativeStatus(
                RequestedMode: DownlinkAudioModeExtensions.ParseOrDirect(requestedWire),
                EffectiveMode: DownlinkAudioModeExtensions.ParseOrDirect(effectiveWire),
                Reason: AudioMixReasonExtensions.Parse(rawReason),
                RawReason: rawReason,
                SplitIdentities: splits,
                PendingRevision: pendingRevision,
                AppliedRevision: appliedRevision);
            return true;
        }
        catch (JsonException)
        {
            return false;
        }
    }

    private static string? ReadOptionalString(JsonElement obj, string name) =>
        obj.TryGetProperty(name, out JsonElement el) && el.ValueKind == JsonValueKind.String
            ? el.GetString()
            : null;
}

/// <summary>Action tag emitted by <c>mumbo_voice_audio_mix_poll_actions_json</c>.</summary>
public enum AudioMixNativeActionKind
{
    Unknown = 0,
    PushPreferences = 1,
    SubscribeDirect = 2,
    UnsubscribeDirect = 3,
    SubscribeMix = 4,
    UnsubscribeMix = 5,
    ApplyLocalGain = 6,
    FallbackToDirect = 7,
    ReturnToMixed = 8,
}

/// <summary>Ordered side-effect action drained from <c>mumbo_voice_audio_mix_poll_actions_json</c>.</summary>
public sealed record AudioMixNativeAction(
    AudioMixNativeActionKind Kind,
    ulong Revision = 0,
    DownlinkAudioMode Mode = DownlinkAudioMode.Direct,
    IReadOnlyDictionary<string, SpeakerMixPreference>? Speakers = null,
    string? Identity = null,
    float Gain = 1.0f,
    AudioMixReason Reason = AudioMixReason.Default,
    string? RawReason = null)
{
    public static IReadOnlyList<AudioMixNativeAction> ParseActionsJson(string? json)
    {
        if (string.IsNullOrWhiteSpace(json))
        {
            return [];
        }

        try
        {
            using JsonDocument doc = JsonDocument.Parse(json);
            if (doc.RootElement.ValueKind != JsonValueKind.Array)
            {
                return [];
            }

            var actions = new List<AudioMixNativeAction>();
            foreach (JsonElement item in doc.RootElement.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object)
                {
                    continue;
                }

                string? type = item.TryGetProperty("type", out JsonElement typeEl)
                    && typeEl.ValueKind == JsonValueKind.String
                    ? typeEl.GetString()
                    : null;
                switch (type)
                {
                    case "push_preferences":
                    {
                        ulong rev = item.TryGetProperty("revision", out JsonElement revEl) && revEl.TryGetUInt64(out ulong r) ? r : 0;
                        string? modeStr = item.TryGetProperty("mode", out JsonElement modeEl) && modeEl.ValueKind == JsonValueKind.String ? modeEl.GetString() : null;
                        var speakers = new Dictionary<string, SpeakerMixPreference>(StringComparer.Ordinal);
                        if (item.TryGetProperty("speakers", out JsonElement spEl) && spEl.ValueKind == JsonValueKind.Object)
                        {
                            foreach (JsonProperty prop in spEl.EnumerateObject())
                            {
                                if (prop.Value.ValueKind != JsonValueKind.Object)
                                {
                                    continue;
                                }

                                double vol = prop.Value.TryGetProperty("volume", out JsonElement vEl) && vEl.TryGetDouble(out double dv)
                                    ? AudioMixConstants.ClampSpeakerVolume(dv)
                                    : AudioMixConstants.DefaultSpeakerVolume;
                                bool muted = prop.Value.TryGetProperty("muted", out JsonElement mEl) && mEl.ValueKind == JsonValueKind.True;
                                bool split = prop.Value.TryGetProperty("split", out JsonElement sEl) && sEl.ValueKind == JsonValueKind.True;
                                speakers[prop.Name] = new SpeakerMixPreference(vol, muted, split);
                            }
                        }

                        actions.Add(new AudioMixNativeAction(
                            Kind: AudioMixNativeActionKind.PushPreferences,
                            Revision: rev,
                            Mode: DownlinkAudioModeExtensions.ParseOrDirect(modeStr),
                            Speakers: speakers));
                        break;
                    }
                    case "subscribe_direct":
                    {
                        string? id = item.TryGetProperty("identity", out JsonElement idEl) && idEl.ValueKind == JsonValueKind.String ? idEl.GetString() : null;
                        if (!string.IsNullOrWhiteSpace(id))
                        {
                            actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.SubscribeDirect, Identity: id));
                        }
                        break;
                    }
                    case "unsubscribe_direct":
                    {
                        string? id = item.TryGetProperty("identity", out JsonElement idEl) && idEl.ValueKind == JsonValueKind.String ? idEl.GetString() : null;
                        if (!string.IsNullOrWhiteSpace(id))
                        {
                            actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.UnsubscribeDirect, Identity: id));
                        }
                        break;
                    }
                    case "subscribe_mix":
                        actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.SubscribeMix));
                        break;
                    case "unsubscribe_mix":
                        actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.UnsubscribeMix));
                        break;
                    case "apply_local_gain":
                    {
                        string? id = item.TryGetProperty("identity", out JsonElement idEl) && idEl.ValueKind == JsonValueKind.String ? idEl.GetString() : null;
                        float gain = item.TryGetProperty("gain", out JsonElement gEl) && gEl.TryGetSingle(out float gv) && float.IsFinite(gv)
                            ? Math.Clamp(gv, (float)AudioMixConstants.MinSpeakerVolume, (float)AudioMixConstants.MaxSpeakerVolume)
                            : 1.0f;
                        if (!string.IsNullOrWhiteSpace(id))
                        {
                            actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.ApplyLocalGain, Identity: id, Gain: gain));
                        }
                        break;
                    }
                    case "fallback_to_direct":
                    {
                        string rawReason = item.TryGetProperty("reason", out JsonElement rEl) && rEl.ValueKind == JsonValueKind.String
                            ? rEl.GetString() ?? "mixer_unavailable"
                            : "mixer_unavailable";
                        actions.Add(new AudioMixNativeAction(
                            AudioMixNativeActionKind.FallbackToDirect,
                            Reason: AudioMixReasonExtensions.Parse(rawReason),
                            RawReason: rawReason));
                        break;
                    }
                    case "return_to_mixed":
                        actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.ReturnToMixed));
                        break;
                }
            }

            return actions;
        }
        catch (JsonException)
        {
            return [];
        }
    }
}

/// <summary>
/// Configuration payload passed to <c>mumbo_voice_audio_mix_configure_json</c>.
/// Contains no tokens or join secrets.
/// </summary>
public sealed record AudioMixSessionConfigPayload(
    [property: JsonPropertyName("mode")] string Mode,
    [property: JsonPropertyName("reason")] string Reason,
    [property: JsonPropertyName("mixer_identity")] string MixerIdentity,
    [property: JsonPropertyName("mix_track_name")] string MixTrackName,
    [property: JsonPropertyName("sample_rate_hz")] uint SampleRateHz,
    [property: JsonPropertyName("channels")] int Channels,
    [property: JsonPropertyName("e2ee_active")] bool E2eeActive,
    [property: JsonPropertyName("has_e2ee_key")] bool HasE2eeKey,
    [property: JsonPropertyName("own_identity"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? OwnIdentity = null,
    [property: JsonPropertyName("server_audio_mix_supported"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? ServerAudioMixSupported = null,
    [property: JsonPropertyName("speakers"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] Dictionary<string, SpeakerMixPreference>? Speakers = null,
    [property: JsonPropertyName("now_ms"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ulong? NowMs = null);

/// <summary>Event payload passed to <c>mumbo_voice_audio_mix_event_json</c>.</summary>
public sealed record AudioMixNativeEventPayload(
    [property: JsonPropertyName("type")] string Type,
    [property: JsonPropertyName("mode"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Mode = null,
    [property: JsonPropertyName("identity"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Identity = null,
    [property: JsonPropertyName("volume"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] float? Volume = null,
    [property: JsonPropertyName("muted"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Muted = null,
    [property: JsonPropertyName("present"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Present = null,
    [property: JsonPropertyName("sid"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Sid = null,
    [property: JsonPropertyName("applied_revision"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ulong? AppliedRevision = null,
    [property: JsonPropertyName("speakers"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] Dictionary<string, SpeakerMixPreference>? Speakers = null,
    [property: JsonPropertyName("now_ms"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ulong? NowMs = null)
{
    public static AudioMixNativeEventPayload SetMode(DownlinkAudioMode mode, ulong? nowMs = null) =>
        new("set_mode", Mode: mode.ToWireName(), NowMs: nowMs);

    public static AudioMixNativeEventPayload HydrateSpeakerPreferences(
        Dictionary<string, SpeakerMixPreference> speakers,
        ulong? nowMs = null) =>
        new("hydrate_speaker_preferences", Speakers: speakers, NowMs: nowMs);

    public static AudioMixNativeEventPayload RequestSplit(string identity, ulong? nowMs = null) =>
        new("request_split", Identity: identity, NowMs: nowMs);

    public static AudioMixNativeEventPayload RequestRefold(string identity, ulong? nowMs = null) =>
        new("request_refold", Identity: identity, NowMs: nowMs);

    public static AudioMixNativeEventPayload SetSpeakerVolume(string identity, float volume, ulong? nowMs = null) =>
        new("set_speaker_volume", Identity: identity, Volume: (float)AudioMixConstants.ClampSpeakerVolume(volume), NowMs: nowMs);

    public static AudioMixNativeEventPayload SetSpeakerMuted(string identity, bool muted, ulong? nowMs = null) =>
        new("set_speaker_muted", Identity: identity, Muted: muted, NowMs: nowMs);

    public static AudioMixNativeEventPayload PreferencesAcked(ulong appliedRevision, ulong? nowMs = null) =>
        new("preferences_acked", AppliedRevision: appliedRevision, NowMs: nowMs);

    public static AudioMixNativeEventPayload MixerPresence(bool present, ulong? nowMs = null) =>
        new("mixer_presence", Present: present, NowMs: nowMs);

    public static AudioMixNativeEventPayload MixTrackPublished(string sid, ulong? nowMs = null) =>
        new("mix_track_published", Sid: sid, NowMs: nowMs);

    public static AudioMixNativeEventPayload MixTrackSubscribed(ulong? nowMs = null) =>
        new("mix_track_subscribed", NowMs: nowMs);

    public static AudioMixNativeEventPayload MixTrackUnsubscribed(string? sid = null, ulong? nowMs = null) =>
        new("mix_track_unsubscribed", Sid: sid, NowMs: nowMs);

    public static AudioMixNativeEventPayload MixTrackUnpublished(string? sid = null, ulong? nowMs = null) =>
        new("mix_track_unpublished", Sid: sid, NowMs: nowMs);

    public static AudioMixNativeEventPayload DirectTrackSubscribed(string identity, ulong? nowMs = null) =>
        new("direct_track_subscribed", Identity: identity, NowMs: nowMs);

    public static AudioMixNativeEventPayload DirectTrackUnsubscribed(string identity, ulong? nowMs = null) =>
        new("direct_track_unsubscribed", Identity: identity, NowMs: nowMs);

    public static AudioMixNativeEventPayload RemoteParticipantJoined(string identity, ulong? nowMs = null) =>
        new("remote_participant_joined", Identity: identity, NowMs: nowMs);

    public static AudioMixNativeEventPayload RemoteParticipantLeft(string identity, ulong? nowMs = null) =>
        new("remote_participant_left", Identity: identity, NowMs: nowMs);

    public static AudioMixNativeEventPayload Tick(ulong? nowMs = null) =>
        new("tick", NowMs: nowMs);
}

/// <summary>SDK-independent remote audio publication descriptor for routing policy evaluation.</summary>
public sealed record RemoteAudioPublicationDescriptor(
    string ParticipantIdentity,
    string TrackName,
    RemoteAudioTrackSourceKind Source,
    bool IsMuted = false,
    string? TrackSid = null);

/// <summary>Result of evaluating <see cref="AudioMixRoutePolicy"/>.</summary>
public readonly record struct AudioMixRouteDecision(
    AudioMixSubscriptionDecision Decision,
    AudioMixSubscriptionReason Reason);

/// <summary>
/// Pure identity-first subscription routing policy aligned with Ruling #1861 and Rust
/// <c>AudioMixSubscriptionRouter</c>.
/// Because <c>mumbo-mixer</c> publishes <c>mumbo-mix:&lt;listener&gt;</c> with
/// <see cref="RemoteAudioTrackSourceKind.Microphone"/>, mixer identity is ALWAYS checked
/// before <see cref="RemoteAudioPublicationDescriptor.Source"/> on both discovery and
/// subscribed-track gating.
/// </summary>
public sealed record AudioMixRoutePolicy(
    DownlinkAudioMode EffectiveMode,
    string OwnIdentity,
    string MixerIdentity,
    string MixTrackName,
    IReadOnlySet<string> SplitIdentities,
    bool E2eeActive = false,
    bool HasE2eeKey = false,
    bool MixerPresent = true)
{
    public DownlinkAudioMode ResolvedEffectiveMode =>
        EffectiveMode == DownlinkAudioMode.Mixed && !E2eeActive && !HasE2eeKey && MixerPresent
            ? DownlinkAudioMode.Mixed
            : DownlinkAudioMode.Direct;

    public string ExpectedMixTrackName =>
        !string.IsNullOrWhiteSpace(MixTrackName)
            ? MixTrackName
            : AudioMixConstants.MixTrackNameFor(OwnIdentity);

    public AudioMixRouteDecision Decide(RemoteAudioPublicationDescriptor publication)
    {
        ArgumentNullException.ThrowIfNull(publication);
        DownlinkAudioMode mode = ResolvedEffectiveMode;

        // Ruling #1861: ALWAYS check mixer identity BEFORE TrackSource.
        if (AudioMixConstants.IsMixerIdentity(publication.ParticipantIdentity, MixerIdentity))
        {
            if (mode == DownlinkAudioMode.Direct)
            {
                return new AudioMixRouteDecision(
                    AudioMixSubscriptionDecision.Unsubscribe,
                    AudioMixSubscriptionReason.DirectRejectMixer);
            }

            string expected = ExpectedMixTrackName;
            if (!string.IsNullOrEmpty(expected)
                && string.Equals(publication.TrackName, expected, StringComparison.Ordinal))
            {
                return new AudioMixRouteDecision(
                    AudioMixSubscriptionDecision.Subscribe,
                    AudioMixSubscriptionReason.MixedOwnMixTrack);
            }

            return new AudioMixRouteDecision(
                AudioMixSubscriptionDecision.Unsubscribe,
                AudioMixSubscriptionReason.MixedRejectOtherMixTrack);
        }

        // Stream/WHIP/other audio tracks are never server-mixed and stay subscribed.
        switch (publication.Source)
        {
            case RemoteAudioTrackSourceKind.ScreenShareAudio:
                return new AudioMixRouteDecision(
                    AudioMixSubscriptionDecision.Subscribe,
                    AudioMixSubscriptionReason.AlwaysSubscribeScreenShareAudio);
            case RemoteAudioTrackSourceKind.UnknownWhip:
                return new AudioMixRouteDecision(
                    AudioMixSubscriptionDecision.Subscribe,
                    AudioMixSubscriptionReason.AlwaysSubscribeWhipOrUnknownAudio);
            case RemoteAudioTrackSourceKind.Other:
                return new AudioMixRouteDecision(
                    AudioMixSubscriptionDecision.Subscribe,
                    AudioMixSubscriptionReason.AlwaysSubscribeOtherAudio);
            default:
                if (mode == DownlinkAudioMode.Direct)
                {
                    return new AudioMixRouteDecision(
                        AudioMixSubscriptionDecision.Subscribe,
                        AudioMixSubscriptionReason.DirectHumanMicrophone);
                }

                return SplitIdentities.Contains(publication.ParticipantIdentity)
                    ? new AudioMixRouteDecision(
                        AudioMixSubscriptionDecision.Subscribe,
                        AudioMixSubscriptionReason.MixedSplitSpeaker)
                    : new AudioMixRouteDecision(
                        AudioMixSubscriptionDecision.Unsubscribe,
                        AudioMixSubscriptionReason.MixedUnsubscribeUnsplitSpeaker);
        }
    }
}

/// <summary>
/// Rich redacted downlink audio-mix status surfaced by <see cref="Services.MumboSessionStore"/>
/// for Preferences, UserAudioSettingsFlyout, AudioMixerView, and ConnectionStatsDialog.
/// </summary>
public sealed record AudioMixDownlinkStatus(
    DownlinkAudioMode RequestedMode,
    DownlinkAudioMode EffectiveMode,
    AudioMixReason Reason,
    string RawReason,
    bool ServerSupportsAudioMix,
    bool IsE2eeChannel,
    bool IsMixerHealthy,
    bool IsModeSwitchInFlight,
    string MixerIdentity,
    string MixTrackName,
    uint SampleRateHz,
    int Channels,
    IReadOnlySet<string> SplitIdentities,
    IReadOnlySet<string> PendingSplitIdentities,
    IReadOnlyDictionary<string, string> FailedSplitErrors,
    int SubscribedMixTrackCount,
    int SubscribedDirectTrackCount,
    ulong? PendingRevision,
    ulong AppliedRevision)
{
    public static AudioMixDownlinkStatus Disconnected { get; } = new(
        RequestedMode: DownlinkAudioMode.Mixed,
        EffectiveMode: DownlinkAudioMode.Direct,
        Reason: AudioMixReason.Default,
        RawReason: "default",
        ServerSupportsAudioMix: false,
        IsE2eeChannel: false,
        IsMixerHealthy: false,
        IsModeSwitchInFlight: false,
        MixerIdentity: AudioMixConstants.DefaultMixerIdentity,
        MixTrackName: string.Empty,
        SampleRateHz: AudioMixConstants.DefaultSampleRateHz,
        Channels: AudioMixConstants.DefaultChannels,
        SplitIdentities: new HashSet<string>(StringComparer.Ordinal),
        PendingSplitIdentities: new HashSet<string>(StringComparer.Ordinal),
        FailedSplitErrors: new Dictionary<string, string>(StringComparer.Ordinal),
        SubscribedMixTrackCount: 0,
        SubscribedDirectTrackCount: 0,
        PendingRevision: null,
        AppliedRevision: 0);

    public bool IsSpeakerSplit(string identity) =>
        !string.IsNullOrWhiteSpace(identity) && SplitIdentities.Contains(identity);

    public bool IsSpeakerPending(string identity) =>
        !string.IsNullOrWhiteSpace(identity) && PendingSplitIdentities.Contains(identity);

    public string? GetSpeakerScopedError(string identity) =>
        !string.IsNullOrWhiteSpace(identity) && FailedSplitErrors.TryGetValue(identity, out string? error)
            ? error
            : null;
}

/// <summary>Compact downlink audio statistics summary for <c>ConnectionStatsDialog</c>.</summary>
public sealed record DownlinkAudioStatsSummary(
    DownlinkAudioMode EffectiveMode,
    AudioMixReason Reason,
    string RawReason,
    int SplitTrackCount,
    int DirectTrackCount,
    int MixTrackCount = 1)
{
    public string FormatPrimary(bool chinese = false) =>
        AudioMixStatsFormatter.FormatPrimaryReadout(this, chinese);

    public string? FormatFallbackReason(bool chinese = false) =>
        AudioMixStatsFormatter.FormatFallbackReason(this, chinese);

    public bool IsWarningReason =>
        EffectiveMode == DownlinkAudioMode.Direct && Reason == AudioMixReason.MixerUnavailable;
}

/// <summary>
/// Formats downlink audio track counts and fallback reasons matching
/// <c>docs/ui-reference/server-mixed-audio-splitout/README.md</c> §3.4.
/// </summary>
public static class AudioMixStatsFormatter
{
    public static DownlinkAudioStatsSummary FromStatus(
        AudioMixDownlinkStatus status,
        int remoteParticipantCount)
    {
        ArgumentNullException.ThrowIfNull(status);
        int safeRemote = Math.Max(0, remoteParticipantCount);
        int splitCount = status.EffectiveMode == DownlinkAudioMode.Mixed
            ? Math.Max(0, status.SplitIdentities.Count)
            : 0;
        int directCount = status.EffectiveMode == DownlinkAudioMode.Direct
            ? (status.SubscribedDirectTrackCount > 0 ? status.SubscribedDirectTrackCount : safeRemote)
            : splitCount;
        int mixCount = status.EffectiveMode == DownlinkAudioMode.Mixed
            ? Math.Max(1, status.SubscribedMixTrackCount)
            : 0;

        return new DownlinkAudioStatsSummary(
            EffectiveMode: status.EffectiveMode,
            Reason: status.Reason,
            RawReason: status.RawReason,
            SplitTrackCount: splitCount,
            DirectTrackCount: directCount,
            MixTrackCount: mixCount);
    }

    public static string FormatPrimaryReadout(DownlinkAudioStatsSummary summary, bool chinese = false)
    {
        ArgumentNullException.ThrowIfNull(summary);
        if (summary.EffectiveMode == DownlinkAudioMode.Mixed)
        {
            int mixTracks = Math.Max(1, summary.MixTrackCount);
            int splitTracks = Math.Max(0, summary.SplitTrackCount);
            return chinese
                ? string.Create(CultureInfo.InvariantCulture, $"混音：{mixTracks} 条音轨（+{splitTracks} 拆轨）")
                : string.Create(CultureInfo.InvariantCulture, $"Mixed: {mixTracks} track (+{splitTracks} split)");
        }

        int directTracks = Math.Max(0, summary.DirectTrackCount);
        if (chinese)
        {
            return string.Create(CultureInfo.InvariantCulture, $"直连：{directTracks} 条音轨");
        }

        return directTracks == 1
            ? "Direct: 1 track"
            : string.Create(CultureInfo.InvariantCulture, $"Direct: {directTracks} tracks");
    }

    public static string? FormatFallbackReason(DownlinkAudioStatsSummary summary, bool chinese = false)
    {
        ArgumentNullException.ThrowIfNull(summary);
        if (summary.EffectiveMode != DownlinkAudioMode.Direct)
        {
            return null;
        }

        return summary.Reason switch
        {
            AudioMixReason.E2ee => chinese ? "端到端加密" : "E2EE",
            AudioMixReason.MixerUnavailable => chinese ? "混音器不可用" : "Mixer Unavailable",
            AudioMixReason.ClientOverride => chinese ? "客户端覆盖" : "Client Override",
            AudioMixReason.Default => null,
            _ => string.IsNullOrWhiteSpace(summary.RawReason) ? null : summary.RawReason.Trim(),
        };
    }
}

/// <summary>Hard-unavailable reason disabling downlink mode controls (§3.1 / §3.2).</summary>
public enum DownlinkAudioDisabledReason
{
    E2ee = 0,
    ServerUnsupported = 1,
    MixerUnavailable = 2,
}

/// <summary>
/// Pure view-model state for Preferences → Audio → Downlink Audio Mode picker
/// matching <c>MumboDownlinkAudioPickerState.resolve</c> in the Apple benchmark.
/// </summary>
public sealed record DownlinkAudioPickerState(
    bool IsDisabled,
    DownlinkAudioDisabledReason? DisabledReason,
    DownlinkAudioMode EffectiveSelectedMode,
    string FootnoteKey,
    bool IsModeSwitchInFlight)
{
    public static DownlinkAudioPickerState Resolve(
        DownlinkAudioMode preferredMode,
        AudioMixDownlinkStatus status,
        bool isConnectedToServer,
        bool isInVoiceChannel,
        bool serverSupportsAudioMix,
        bool isE2eeChannel)
    {
        ArgumentNullException.ThrowIfNull(status);

        if (isE2eeChannel || status.IsE2eeChannel || status.Reason == AudioMixReason.E2ee)
        {
            return new DownlinkAudioPickerState(
                IsDisabled: true,
                DisabledReason: DownlinkAudioDisabledReason.E2ee,
                EffectiveSelectedMode: DownlinkAudioMode.Direct,
                FootnoteKey: "AudioMixFootnoteE2ee",
                IsModeSwitchInFlight: false);
        }

        if (isConnectedToServer && !serverSupportsAudioMix && !status.ServerSupportsAudioMix)
        {
            return new DownlinkAudioPickerState(
                IsDisabled: true,
                DisabledReason: DownlinkAudioDisabledReason.ServerUnsupported,
                EffectiveSelectedMode: DownlinkAudioMode.Direct,
                FootnoteKey: "AudioMixFootnoteServerUnsupported",
                IsModeSwitchInFlight: false);
        }

        if (isInVoiceChannel && (!status.IsMixerHealthy || status.Reason == AudioMixReason.MixerUnavailable))
        {
            return new DownlinkAudioPickerState(
                IsDisabled: true,
                DisabledReason: DownlinkAudioDisabledReason.MixerUnavailable,
                EffectiveSelectedMode: DownlinkAudioMode.Direct,
                FootnoteKey: "AudioMixFootnoteMixerUnavailable",
                IsModeSwitchInFlight: false);
        }

        string footnoteKey = preferredMode == DownlinkAudioMode.Mixed
            ? "AudioMixFootnoteMixed"
            : "AudioMixFootnoteDirect";
        return new DownlinkAudioPickerState(
            IsDisabled: false,
            DisabledReason: null,
            EffectiveSelectedMode: preferredMode,
            FootnoteKey: footnoteKey,
            IsModeSwitchInFlight: status.IsModeSwitchInFlight);
    }
}

/// <summary>Interaction mode for per-user audio routing controls (§3.2).</summary>
public enum PerUserAudioMixInteractionMode
{
    ActiveMixed = 0,
    DirectClientOverride = 1,
    Disabled = 2,
}

/// <summary>
/// Pure view-model state for per-user audio routing controls in
/// <c>UserAudioSettingsFlyout</c> and <c>AudioMixerView</c>, matching
/// <c>MumboPerUserAudioMixControlState</c> in the Apple benchmark.
/// </summary>
public sealed record PerUserAudioMixControlState(
    PerUserAudioMixInteractionMode InteractionMode,
    DownlinkAudioDisabledReason? DisabledReason,
    AudioMixBadgeKind BadgeKind,
    bool IsBadgePending,
    bool IsEffectiveSplit,
    bool IsManualSplitPinned,
    bool HasEnabledLocalPlugins,
    bool IsToggleEnabled,
    bool IsLockedByActivePlugins,
    bool IsModeSwitchInFlight,
    string? ScopedErrorMessage)
{
    public static PerUserAudioMixControlState Resolve(
        string participantIdentity,
        DownlinkAudioMode userPreferredMode,
        AudioMixDownlinkStatus status,
        bool isManualSplitPinned,
        bool hasEnabledLocalPlugins,
        bool isConnectedToServer,
        bool isInVoiceChannel,
        bool serverSupportsAudioMix,
        bool isE2eeChannel)
    {
        ArgumentNullException.ThrowIfNull(status);
        string id = participantIdentity ?? string.Empty;
        bool isPending = status.IsSpeakerPending(id) || status.IsModeSwitchInFlight;
        string? scopedError = status.GetSpeakerScopedError(id);

        if (isE2eeChannel || status.IsE2eeChannel || status.Reason == AudioMixReason.E2ee)
        {
            return new PerUserAudioMixControlState(
                InteractionMode: PerUserAudioMixInteractionMode.Disabled,
                DisabledReason: DownlinkAudioDisabledReason.E2ee,
                BadgeKind: AudioMixBadgeKind.SplitTrackLocalFx,
                IsBadgePending: false,
                IsEffectiveSplit: true,
                IsManualSplitPinned: isManualSplitPinned,
                HasEnabledLocalPlugins: hasEnabledLocalPlugins,
                IsToggleEnabled: false,
                IsLockedByActivePlugins: false,
                IsModeSwitchInFlight: false,
                ScopedErrorMessage: null);
        }

        if (isConnectedToServer && !serverSupportsAudioMix && !status.ServerSupportsAudioMix)
        {
            return new PerUserAudioMixControlState(
                InteractionMode: PerUserAudioMixInteractionMode.Disabled,
                DisabledReason: DownlinkAudioDisabledReason.ServerUnsupported,
                BadgeKind: AudioMixBadgeKind.SplitTrackLocalFx,
                IsBadgePending: false,
                IsEffectiveSplit: true,
                IsManualSplitPinned: isManualSplitPinned,
                HasEnabledLocalPlugins: hasEnabledLocalPlugins,
                IsToggleEnabled: false,
                IsLockedByActivePlugins: false,
                IsModeSwitchInFlight: false,
                ScopedErrorMessage: null);
        }

        if (isInVoiceChannel && (!status.IsMixerHealthy || status.Reason == AudioMixReason.MixerUnavailable))
        {
            return new PerUserAudioMixControlState(
                InteractionMode: PerUserAudioMixInteractionMode.Disabled,
                DisabledReason: DownlinkAudioDisabledReason.MixerUnavailable,
                BadgeKind: AudioMixBadgeKind.SplitTrackLocalFx,
                IsBadgePending: false,
                IsEffectiveSplit: true,
                IsManualSplitPinned: isManualSplitPinned,
                HasEnabledLocalPlugins: hasEnabledLocalPlugins,
                IsToggleEnabled: false,
                IsLockedByActivePlugins: false,
                IsModeSwitchInFlight: false,
                ScopedErrorMessage: null);
        }

        if (status.EffectiveMode == DownlinkAudioMode.Direct
            && (status.Reason == AudioMixReason.ClientOverride || userPreferredMode == DownlinkAudioMode.Direct))
        {
            return new PerUserAudioMixControlState(
                InteractionMode: PerUserAudioMixInteractionMode.DirectClientOverride,
                DisabledReason: null,
                BadgeKind: AudioMixBadgeKind.SplitTrackLocalFx,
                IsBadgePending: status.IsModeSwitchInFlight,
                IsEffectiveSplit: true,
                IsManualSplitPinned: isManualSplitPinned,
                HasEnabledLocalPlugins: hasEnabledLocalPlugins,
                IsToggleEnabled: true,
                IsLockedByActivePlugins: false,
                IsModeSwitchInFlight: status.IsModeSwitchInFlight,
                ScopedErrorMessage: scopedError);
        }

        // Active Mixed mode (or pre-join preview with preferred Mixed).
        bool isSplit = isInVoiceChannel
            ? (status.IsSpeakerSplit(id) || (status.IsSpeakerPending(id) && (isManualSplitPinned || hasEnabledLocalPlugins)))
            : (isManualSplitPinned || hasEnabledLocalPlugins);
        bool lockedByFx = isSplit && hasEnabledLocalPlugins && !isManualSplitPinned;
        bool toggleEnabled = !isPending && !lockedByFx;

        return new PerUserAudioMixControlState(
            InteractionMode: PerUserAudioMixInteractionMode.ActiveMixed,
            DisabledReason: null,
            BadgeKind: isSplit ? AudioMixBadgeKind.SplitTrackLocalFx : AudioMixBadgeKind.ServerMix,
            IsBadgePending: isPending,
            IsEffectiveSplit: isSplit,
            IsManualSplitPinned: isManualSplitPinned,
            HasEnabledLocalPlugins: hasEnabledLocalPlugins,
            IsToggleEnabled: toggleEnabled,
            IsLockedByActivePlugins: lockedByFx,
            IsModeSwitchInFlight: status.IsModeSwitchInFlight,
            ScopedErrorMessage: scopedError);
    }
}
