using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace Mumbo.Core.Models;

/// <summary>Response payload from GET /healthz.</summary>
public sealed record HealthResponse(
    [property: JsonPropertyName("status")] string Status);

/// <summary>Response payload from GET /api/v1/server.</summary>
public sealed record ServerInfo(
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("version")] string Version,
    [property: JsonPropertyName("protocol_version")] string ProtocolVersion,
    [property: JsonPropertyName("livekit_url")] string LiveKitUrl,
    [property: JsonPropertyName("root_channel_id")] string RootChannelId,
    [property: JsonPropertyName("channel_count")] int ChannelCount,
    [property: JsonPropertyName("server_loopback_enabled")] bool? ServerLoopbackEnabled = null);

/// <summary>Channel model matching protocol/openapi.yaml and core/mumbo-core.</summary>
public sealed record Channel(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("parent_id")] string? ParentId,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("description")] string Description,
    [property: JsonPropertyName("position")] int Position,
    [property: JsonPropertyName("max_users")] int MaxUsers,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("e2ee_enabled")] bool E2eeEnabled = false,
    [property: JsonPropertyName("e2ee_mode")] string E2eeMode = "none",
    [property: JsonPropertyName("allow_screen_share")] bool AllowScreenShare = false,
    [property: JsonPropertyName("allow_video")] bool AllowVideo = false);

/// <summary>Response payload from GET /api/v1/channels.</summary>
public sealed record ChannelsResponse(
    [property: JsonPropertyName("channels")] IReadOnlyList<Channel> Channels);

/// <summary>Active participant presence entry from GET /api/v1/presence matching protocol/openapi.yaml.</summary>
public sealed record PresenceParticipant(
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("display_name")] string DisplayName,
    [property: JsonPropertyName("channel_id")] string ChannelId,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("is_muted")] bool IsMuted,
    [property: JsonPropertyName("joined_at")] string JoinedAt,
    [property: JsonPropertyName("metadata")] string? Metadata = null,
    [property: JsonPropertyName("attributes")] IReadOnlyDictionary<string, string>? Attributes = null,
    [property: JsonPropertyName("hidden")] bool? Hidden = null,
    [property: JsonPropertyName("agent")] bool? Agent = null,
    [property: JsonPropertyName("recorder")] bool? Recorder = null,
    [property: JsonPropertyName("server_muted")] bool ServerMuted = false,
    [property: JsonPropertyName("server_deafened")] bool ServerDeafened = false);

/// <summary>Response payload from GET /api/v1/presence.</summary>
public sealed record PresenceResponse(
    [property: JsonPropertyName("participants")] IReadOnlyList<PresenceParticipant> Participants);

/// <summary>Public Server-Sent Event payload streamed from GET /api/v1/events.</summary>
public sealed record ServerEvent(
    [property: JsonPropertyName("id")] ulong? Id = null,
    [property: JsonPropertyName("timestamp")] string? Timestamp = null,
    [property: JsonPropertyName("type")] string Type = "",
    [property: JsonPropertyName("channel_id")] string? ChannelId = null,
    [property: JsonPropertyName("room_name")] string? RoomName = null,
    [property: JsonPropertyName("identity")] string? Identity = null,
    [property: JsonPropertyName("action")] string? Action = null,
    [property: JsonPropertyName("channel")] Channel? Channel = null,
    [property: JsonPropertyName("participants")] IReadOnlyList<PresenceParticipant>? Participants = null,
    [property: JsonPropertyName("reason")] string? Reason = null,
    [property: JsonPropertyName("dropped")] ulong? Dropped = null);
/// <summary>Request payload for POST /api/v1/channels.</summary>
public sealed record CreateChannelRequest(
    [property: JsonPropertyName("parent_id")] string ParentId,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("description")] string Description = "",
    [property: JsonPropertyName("position")] int Position = 0,
    [property: JsonPropertyName("max_users")] int MaxUsers = 0,
    [property: JsonPropertyName("e2ee_enabled")] bool E2eeEnabled = false,
    [property: JsonPropertyName("e2ee_mode")] string E2eeMode = "none",
    [property: JsonPropertyName("allow_screen_share")] bool AllowScreenShare = false,
    [property: JsonPropertyName("allow_video")] bool AllowVideo = false);

/// <summary>Request payload for POST /api/v1/channels/{id}/token.</summary>
public sealed record JoinTokenRequest(
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("display_name")] string DisplayName = "",
    [property: JsonPropertyName("metadata")] string Metadata = "");

/// <summary>Response payload from POST /api/v1/channels/{id}/token.</summary>
public sealed record JoinTokenResponse(
    [property: JsonPropertyName("url")] string Url,
    [property: JsonPropertyName("token")] string Token,
    [property: JsonPropertyName("channel_id")] string ChannelId,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("display_name")] string DisplayName,
    [property: JsonPropertyName("expires_at")] string ExpiresAt,
    [property: JsonPropertyName("e2ee_enabled")] bool E2eeEnabled = false,
    [property: JsonPropertyName("e2ee_mode")] string E2eeMode = "none",
    [property: JsonPropertyName("allow_screen_share")] bool AllowScreenShare = false,
    [property: JsonPropertyName("allow_video")] bool AllowVideo = false);

/// <summary>Error detail inside <see cref="ApiErrorEnvelope"/>.</summary>
public sealed record ApiErrorDetail(
    [property: JsonPropertyName("code")] string Code,
    [property: JsonPropertyName("message")] string Message);

/// <summary>Standard control-plane error envelope.</summary>
public sealed record ApiErrorEnvelope(
    [property: JsonPropertyName("error")] ApiErrorDetail Error);

/// <summary>Recursive channel tree node returned by mumbo_core_build_channel_tree_json.</summary>
public sealed record ChannelNode(
    [property: JsonPropertyName("channel")] Channel Channel,
    [property: JsonPropertyName("children")] IReadOnlyList<ChannelNode> Children);

/// <summary>Flattened channel entry paired with its tree depth (0 for root-level nodes).</summary>
public sealed record FlatChannelEntry(
    [property: JsonPropertyName("channel")] Channel Channel,
    [property: JsonPropertyName("depth")] int Depth);

/// <summary>Saved Mumbo server bookmark persisted locally on Windows.</summary>
public sealed record ServerBookmark(
    string Id,
    string Name,
    string BaseUrl,
    string Identity,
    string DisplayName)
{
    public static ServerBookmark CreateDefault() =>
        new(
            Id: "local-dev",
            Name: "Local Dev Server",
            BaseUrl: "http://127.0.0.1:8080",
            Identity: Environment.UserName,
            DisplayName: Environment.UserName);
}

/// <summary>Voice participant state surfaced by <see cref="Services.IVoiceTransport"/>.</summary>
public sealed record ParticipantState(
    string Identity,
    string DisplayName,
    bool IsSpeaking,
    bool IsMuted,
    bool IsDeafened,
    bool IsLocal,
    bool IsServerMuted = false,
    bool IsServerDeafened = false,
    double LocalVolume = ParticipantAudioPreference.DefaultVolume,
    bool IsLocalMuted = false,
    float AudioLevel = 0f);

/// <summary>Per-user local playback preferences mirroring NeoMumble UserAudioSettings.</summary>
public sealed record ParticipantAudioPreference(
    double Volume = ParticipantAudioPreference.DefaultVolume,
    bool IsLocalMuted = false)
{
    public const double MinVolume = 0.0;
    public const double MaxVolume = 3.0;
    public const double DefaultVolume = 1.0;
    public const double SnapThreshold = 0.025;

    /// <summary>Clamps volume to [0, 3] and magnetically snaps values within +/-0.025 of 1.0.</summary>
    public static double NormalizeVolume(double raw)
    {
        if (double.IsNaN(raw) || double.IsInfinity(raw))
        {
            return DefaultVolume;
        }

        double clamped = Math.Clamp(raw, MinVolume, MaxVolume);
        return Math.Abs(clamped - DefaultVolume) <= SnapThreshold ? DefaultVolume : clamped;
    }

    public bool IsDefault =>
        !IsLocalMuted && Math.Abs(Volume - DefaultVolume) <= 0.001;
}

/// <summary>Per-channel text chat message entry displayed in the NeoMumble workspace feed.</summary>
public sealed record ChatMessage(
    string Id,
    string ChannelId,
    string SenderIdentity,
    string SenderDisplayName,
    string Body,
    DateTimeOffset SentAt,
    bool IsSystem = false,
    IReadOnlyList<string>? AttachmentIds = null);

/// <summary>Image attachment download variant matching <c>protocol/openapi.yaml</c>.</summary>
public enum AttachmentVariant
{
    Original = 0,
    Thumb = 1,
}

/// <summary>Upload limits, MIME allowlist, and ID validation helpers matching <c>protocol/openapi.yaml</c>.</summary>
public static class AttachmentUploadLimits
{
    public const int MaxUploadBytes = 10 * 1024 * 1024; // 10 MiB
    public const int MaxImageDimension = 2048;
    public const double DefaultJpegQuality = 0.82;
    public const int MaxAttachmentsPerMessage = 10;
    public const int MaxMessageBodyBytes = 4096;

    public static IReadOnlySet<string> AllowedMimeTypes { get; } =
        new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "image/jpeg",
            "image/png",
            "image/gif",
            "image/webp",
        };

    public static string ToWireName(this AttachmentVariant variant) => variant switch
    {
        AttachmentVariant.Thumb => "thumb",
        _ => "original",
    };

    /// <summary>Extracts the bare media type (lowercase, trimmed, stripping any parameters).</summary>
    public static string NormalizeMimeType(string? mimeType)
    {
        if (string.IsNullOrWhiteSpace(mimeType))
        {
            return string.Empty;
        }

        int semi = mimeType.IndexOf(';');
        string bare = semi >= 0 ? mimeType[..semi] : mimeType;
        return bare.Trim().ToLowerInvariant();
    }

    public static bool IsAllowedMimeType(string? mimeType)
    {
        string normalized = NormalizeMimeType(mimeType);
        return normalized.Length > 0 && AllowedMimeTypes.Contains(normalized);
    }

    /// <summary>Strictly validates an attachment ID matches <c>^att_[0-9a-f]{32}$</c> (no trailing newline).</summary>
    public static bool IsValidAttachmentId(string? id)
    {
        if (id is null || id.Length != 36 || !id.StartsWith("att_", StringComparison.Ordinal))
        {
            return false;
        }

        for (int i = 4; i < 36; i++)
        {
            char c = id[i];
            bool isLowerHex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
            if (!isLowerHex)
            {
                return false;
            }
        }

        return true;
    }

    /// <summary>Formats byte sizes consistently with the Apple gallery footer.</summary>
    public static string FormatFileSize(long sizeBytes)
    {
        long safe = Math.Max(0, sizeBytes);
        if (safe < 1024)
        {
            return string.Create(System.Globalization.CultureInfo.InvariantCulture, $"{safe} B");
        }

        if (safe < 1024 * 1024)
        {
            return string.Create(System.Globalization.CultureInfo.InvariantCulture, $"{safe / 1024.0:F1} KB");
        }

        return string.Create(System.Globalization.CultureInfo.InvariantCulture, $"{safe / (1024.0 * 1024.0):F1} MB");
    }
}

/// <summary>Response payload from POST /api/v1/attachments.</summary>
public sealed record AttachmentResponse(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("mime_type")] string MimeType,
    [property: JsonPropertyName("width")] int Width,
    [property: JsonPropertyName("height")] int Height,
    [property: JsonPropertyName("size_bytes")] long SizeBytes,
    [property: JsonPropertyName("url")] string Url,
    [property: JsonPropertyName("thumb_url")] string ThumbUrl,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("expires_at")] string? ExpiresAt = null);

/// <summary>Result returned from GET /api/v1/attachments/{id}.</summary>
public sealed record AttachmentDownloadResult(
    bool IsNotModified,
    byte[]? Data = null,
    string? MimeType = null,
    string? ETag = null)
{
    public static AttachmentDownloadResult NotModified(string? eTag = null) =>
        new(IsNotModified: true, Data: null, MimeType: null, ETag: eTag);

    public static AttachmentDownloadResult FromData(byte[] data, string mimeType, string? eTag = null) =>
        new(IsNotModified: false, Data: data, MimeType: mimeType, ETag: eTag);
}

/// <summary>Request payload for POST /api/v1/channels/{id}/messages.</summary>
public sealed record CreateMessageRequest(
    [property: JsonPropertyName("client_msg_id")] string ClientMsgId,
    [property: JsonPropertyName("body")] string Body = "",
    [property: JsonPropertyName("format")] string Format = "plain",
    [property: JsonPropertyName("sender_identity"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? SenderIdentity = null,
    [property: JsonPropertyName("sender_display_name"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? SenderDisplayName = null,
    [property: JsonPropertyName("reply_to_id"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ReplyToId = null,
    [property: JsonPropertyName("attachment_ids"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyList<string>? AttachmentIds = null);

/// <summary>Persisted message DTO matching <c>protocol/openapi.yaml</c>.</summary>
public sealed record MessageDto(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("seq")] long Seq,
    [property: JsonPropertyName("client_msg_id")] string ClientMsgId,
    [property: JsonPropertyName("scope")] string Scope,
    [property: JsonPropertyName("sender_identity")] string SenderIdentity,
    [property: JsonPropertyName("body")] string Body,
    [property: JsonPropertyName("format")] string Format,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("channel_id")] string? ChannelId = null,
    [property: JsonPropertyName("sender_display_name")] string? SenderDisplayName = null,
    [property: JsonPropertyName("recipient_identity")] string? RecipientIdentity = null,
    [property: JsonPropertyName("reply_to_id")] string? ReplyToId = null,
    [property: JsonPropertyName("tree_root_id")] string? TreeRootId = null,
    [property: JsonPropertyName("attachment_ids")] IReadOnlyList<string>? AttachmentIds = null);

/// <summary>Response payload from POST /api/v1/channels/{id}/messages.</summary>
public sealed record MessageMutationResponse(
    [property: JsonPropertyName("message")] MessageDto Message,
    [property: JsonPropertyName("deduplicated")] bool Deduplicated);

/// <summary>Response payload from GET /api/v1/channels/{id}/messages.</summary>
public sealed record MessageListResponse(
    [property: JsonPropertyName("messages")] IReadOnlyList<MessageDto> Messages,
    [property: JsonPropertyName("has_more")] bool HasMore,
    [property: JsonPropertyName("next_cursor")] string? NextCursor = null);

/// <summary>RTT latency quality buckets matching NeoMumble design tokens.</summary>
public enum LatencyTier
{
    Good = 0,
    Fair = 1,
    Poor = 2,
    Unreachable = 3,
}

/// <summary>Precomputed pixel dimensions for the 3-zone NeoMumble VAD level meter.</summary>
public sealed record VadMeterZones(
    double ClampedLevel,
    double ClampedLower,
    double ClampedUpper,
    double LowerX,
    double UpperX,
    double LevelX,
    double RedFillWidth,
    double YellowFillWidth,
    double GreenFillWidth,
    int Percentage)
{
    public const float DefaultLowerThreshold = 0.25f;
    public const float DefaultUpperThreshold = 0.50f;
    public const float MinThresholdGap = 0.05f;

    public static VadMeterZones Compute(double level, double lower, double upper, double totalWidth)
    {
        double safeWidth = double.IsFinite(totalWidth) && totalWidth > 0 ? totalWidth : 0;
        double safeLevel = double.IsFinite(level) ? Math.Clamp(level, 0.0, 1.0) : 0.0;
        double safeLower = double.IsFinite(lower) ? Math.Clamp(lower, 0.0, 1.0) : DefaultLowerThreshold;
        double safeUpper = double.IsFinite(upper) ? Math.Clamp(upper, safeLower, 1.0) : Math.Max(safeLower, DefaultUpperThreshold);

        double lowerX = safeLower * safeWidth;
        double upperX = safeUpper * safeWidth;
        double levelX = safeLevel * safeWidth;

        double redFill = Math.Min(lowerX, levelX);
        double yellowFill = Math.Min(Math.Max(levelX - lowerX, 0.0), Math.Max(upperX - lowerX, 0.0));
        double greenFill = Math.Max(levelX - upperX, 0.0);
        int percentage = (int)Math.Round(safeLevel * 100.0);

        return new VadMeterZones(
            ClampedLevel: safeLevel,
            ClampedLower: safeLower,
            ClampedUpper: safeUpper,
            LowerX: lowerX,
            UpperX: upperX,
            LevelX: levelX,
            RedFillWidth: redFill,
            YellowFillWidth: yellowFill,
            GreenFillWidth: greenFill,
            Percentage: percentage);
    }

    public static (float Lower, float Upper) NormalizeThresholds(float lower, float upper)
    {
        float safeLower = float.IsFinite(lower) ? Math.Clamp(lower, 0f, 1f - MinThresholdGap) : DefaultLowerThreshold;
        float safeUpper = float.IsFinite(upper) ? Math.Clamp(upper, safeLower + MinThresholdGap, 1f) : Math.Max(safeLower + MinThresholdGap, DefaultUpperThreshold);
        return (safeLower, safeUpper);
    }
}

/// <summary>Pure formatting and view-state helpers shared between Mumbo.Windows and offline tests.</summary>
public static class WorkspaceFormatting
{
    public static LatencyTier GetLatencyTier(long? latencyMs)
    {
        if (latencyMs is null || latencyMs < 0)
        {
            return LatencyTier.Unreachable;
        }

        if (latencyMs <= 125)
        {
            return LatencyTier.Good;
        }

        if (latencyMs <= 250)
        {
            return LatencyTier.Fair;
        }

        return LatencyTier.Poor;
    }

    public static string FormatLatencyLabel(long? latencyMs) =>
        latencyMs is >= 0 ? $"{latencyMs.Value} ms" : "—";

    public static string FormatUserCountPill(int count, int maxUsers)
    {
        int safeCount = Math.Max(0, count);
        if (maxUsers > 0)
        {
            return $"{safeCount}/{maxUsers}";
        }

        return safeCount > 0 ? safeCount.ToString(System.Globalization.CultureInfo.InvariantCulture) : string.Empty;
    }

    public static bool IsChannelFull(int count, int maxUsers) =>
        maxUsers > 0 && count >= maxUsers;

    public static string FormatVolumePercent(double volume) =>
        $"{(int)Math.Round(ParticipantAudioPreference.NormalizeVolume(volume) * 100.0)}%";

    public static string GetAvatarInitial(string? displayName, string? identity)
    {
        string source = !string.IsNullOrWhiteSpace(displayName)
            ? displayName.Trim()
            : (!string.IsNullOrWhiteSpace(identity) ? identity.Trim() : string.Empty);
        return source.Length > 0
            ? char.ToUpperInvariant(source[0]).ToString()
            : "?";
    }

    public static string FormatParticipantStatusLabel(ParticipantState participant)
    {
        ArgumentNullException.ThrowIfNull(participant);
        var flags = new List<string>(6);
        if (participant.IsLocal)
        {
            flags.Add("you");
        }

        if (participant.IsSpeaking && !participant.IsMuted && !participant.IsServerMuted && !participant.IsServerDeafened)
        {
            flags.Add("speaking");
        }

        if (participant.IsServerDeafened)
        {
            flags.Add("server deafened");
        }
        else if (participant.IsDeafened)
        {
            flags.Add("deafened");
        }

        if (participant.IsServerMuted)
        {
            flags.Add("server muted");
        }
        else if (participant.IsMuted)
        {
            flags.Add("muted");
        }

        if (participant.IsLocalMuted)
        {
            flags.Add("locally muted");
        }

        return flags.Count == 0
            ? participant.DisplayName
            : $"{participant.DisplayName} ({string.Join(", ", flags)})";
    }

    public static string GetE2eeStatusLabel(Channel channel)
    {
        ArgumentNullException.ThrowIfNull(channel);
        return channel.E2eeEnabled
            ? $"E2EE: {channel.E2eeMode}"
            : "E2EE Off";
    }

    public static string FormatChatTimestamp(DateTimeOffset sentAt) =>
        sentAt.ToLocalTime().ToString("HH:mm", System.Globalization.CultureInfo.InvariantCulture);

    public static string GetChannelJoinStateLabel(VoiceConnectionState state, string? activeChannelName) =>
        state switch
        {
            VoiceConnectionState.Connected when !string.IsNullOrWhiteSpace(activeChannelName) =>
                $"#{activeChannelName}",
            VoiceConnectionState.Connected => "Connected",
            VoiceConnectionState.Connecting => "Connecting...",
            VoiceConnectionState.Reconnecting => "Reconnecting...",
            _ => "Not in a voice channel",
        };

    public static bool CanDeleteChannel(Channel channel, string? rootChannelId, int childCount, int participantCount)
    {
        ArgumentNullException.ThrowIfNull(channel);
        if (channel.ParentId is null)
        {
            return false;
        }

        if (!string.IsNullOrEmpty(rootChannelId) && string.Equals(channel.Id, rootChannelId, StringComparison.Ordinal))
        {
            return false;
        }

        return childCount <= 0 && participantCount <= 0;
    }
}

/// <summary>Voice transmission mode.</summary>
public enum TransmitMode
{
    VoiceActivity = 0,
    PushToTalk = 1,
}

/// <summary>Voice transport connection lifecycle state.</summary>
public enum VoiceConnectionState
{
    Disconnected = 0,
    Connecting = 1,
    Connected = 2,
    Reconnecting = 3,
}

/// <summary>
/// Lifecycle phase for a client-initiated warm channel switch transition.
/// Matches <c>ChannelSwitchPhase</c> in <c>core/crates/mumbo-voice/src/channel_switch.rs</c>.
/// </summary>
[JsonConverter(typeof(ChannelSwitchPhaseJsonConverter))]
public enum ChannelSwitchPhase
{
    Idle = 0,
    RequestingToken = 1,
    ConnectingMedia = 2,
    Finalizing = 3,
    Ready = 4,
    Failed = 5,
}

/// <summary>JSON converter mapping <see cref="ChannelSwitchPhase"/> to Rust <c>snake_case</c> wire names.</summary>
public sealed class ChannelSwitchPhaseJsonConverter : JsonConverter<ChannelSwitchPhase>
{
    public override ChannelSwitchPhase Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType == JsonTokenType.String)
        {
            string? raw = reader.GetString();
            if (ChannelSwitchStatus.TryParsePhase(raw, out ChannelSwitchPhase parsed))
            {
                return parsed;
            }
        }

        return ChannelSwitchPhase.Idle;
    }

    public override void Write(Utf8JsonWriter writer, ChannelSwitchPhase value, JsonSerializerOptions options) =>
        writer.WriteStringValue(value.ToWireName());
}

/// <summary>Apple-benchmark labels, progress fractions, and helpers for <see cref="ChannelSwitchPhase"/>.</summary>
public static class ChannelSwitchPhaseExtensions
{
    public static bool IsInFlight(this ChannelSwitchPhase phase) =>
        phase is ChannelSwitchPhase.RequestingToken
            or ChannelSwitchPhase.ConnectingMedia
            or ChannelSwitchPhase.Finalizing;

    public static string ToWireName(this ChannelSwitchPhase phase) => phase switch
    {
        ChannelSwitchPhase.RequestingToken => "requesting_token",
        ChannelSwitchPhase.ConnectingMedia => "connecting_media",
        ChannelSwitchPhase.Finalizing => "finalizing",
        ChannelSwitchPhase.Ready => "ready",
        ChannelSwitchPhase.Failed => "failed",
        _ => "idle",
    };

    /// <summary>Canonical normalized progress fraction matching Apple <c>ChannelSwitchTransition.swift</c>.</summary>
    public static float GetDefaultProgress(this ChannelSwitchPhase phase) => phase switch
    {
        ChannelSwitchPhase.RequestingToken => 0.15f,
        ChannelSwitchPhase.ConnectingMedia => 0.55f,
        ChannelSwitchPhase.Finalizing => 0.90f,
        ChannelSwitchPhase.Ready => 1.0f,
        _ => 0.0f,
    };

    /// <summary>Concise user-facing status label displayed in the switch status capsule.</summary>
    public static string GetStatusLabel(this ChannelSwitchPhase phase) => phase switch
    {
        ChannelSwitchPhase.RequestingToken => "Preparing…",
        ChannelSwitchPhase.ConnectingMedia => "Connecting…",
        ChannelSwitchPhase.Finalizing => "Finalizing…",
        ChannelSwitchPhase.Ready => "Connected",
        ChannelSwitchPhase.Failed => "Switch failed",
        _ => string.Empty,
    };

    /// <summary>Screen-reader announcement phrase for UI Automation / VoiceOver parity.</summary>
    public static string GetAccessibilityLabel(this ChannelSwitchPhase phase) => phase switch
    {
        ChannelSwitchPhase.RequestingToken => "Preparing channel switch",
        ChannelSwitchPhase.ConnectingMedia => "Connecting voice audio",
        ChannelSwitchPhase.Finalizing => "Finalizing channel switch",
        ChannelSwitchPhase.Ready => "Channel switch complete",
        ChannelSwitchPhase.Failed => "Channel switch failed",
        _ => string.Empty,
    };
}

/// <summary>
/// Strictly redacted snapshot of a client-initiated warm channel switch transition.
/// Matches <c>ChannelSwitchTransitionSnapshot</c> returned by <c>mumbo_voice_switch_status_json</c>.
/// Never carries raw JWTs, E2EE keys, URL query strings, or secrets.
/// </summary>
public sealed partial record ChannelSwitchStatus(
    [property: JsonPropertyName("phase")] ChannelSwitchPhase Phase = ChannelSwitchPhase.Idle,
    [property: JsonPropertyName("switch_generation")] ulong SwitchGeneration = 0,
    [property: JsonPropertyName("progress")] float Progress = 0f,
    [property: JsonPropertyName("target_channel_id")] string? TargetChannelId = null,
    [property: JsonPropertyName("target_room_name")] string? TargetRoomName = null,
    [property: JsonPropertyName("warm_audio_retained")] bool WarmAudioRetained = false,
    [property: JsonPropertyName("same_server")] bool SameServer = false,
    [property: JsonPropertyName("error")] string? Error = null,
    [property: JsonPropertyName("updated_at_ms")] ulong UpdatedAtMs = 0,
    [property: JsonIgnore] string? TargetDisplayName = null)
{
    public const int MaxErrorLength = 240;

    public static readonly ChannelSwitchStatus Idle = new();

    private static readonly JsonSerializerOptions SnapshotJsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
    };

    [GeneratedRegex(@"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]*", RegexOptions.CultureInvariant)]
    private static partial Regex JwtRegex();

    [GeneratedRegex(@"(?i)\bBearer\s+[^\s""',;<>]+", RegexOptions.CultureInvariant)]
    private static partial Regex BearerRegex();

    [GeneratedRegex(@"(?i)(https?|wss?)://(?:[^\s/@?#]+@)?([^\s/?#]+)(/[^\s?#]*)?[?#][^\s""'<>]+", RegexOptions.CultureInvariant)]
    private static partial Regex UrlWithQueryOrFragmentRegex();

    [GeneratedRegex(@"(?i)(https?|wss?)://[^\s/@?#]+@([^\s/?#]+)(/[^\s?#]*)?", RegexOptions.CultureInvariant)]
    private static partial Regex UrlWithUserInfoRegex();

    [GeneratedRegex(@"(?i)\b(token|access_token|refresh_token|authorization|secret|key|password|e2ee_key)=([^\s&""',;<>]+)", RegexOptions.CultureInvariant)]
    private static partial Regex SecretParamRegex();

    [JsonIgnore]
    public bool IsIdle => Phase == ChannelSwitchPhase.Idle;

    [JsonIgnore]
    public bool IsInFlight => Phase.IsInFlight();

    [JsonIgnore]
    public bool IsFailed => Phase == ChannelSwitchPhase.Failed;

    [JsonIgnore]
    public bool IsReady => Phase == ChannelSwitchPhase.Ready;

    /// <summary>Human-readable target channel display name for UI labels (never raw <c>room_name</c>).</summary>
    [JsonIgnore]
    public string? DisplayChannelName =>
        string.IsNullOrWhiteSpace(TargetDisplayName) ? null : TargetDisplayName.Trim();

    /// <summary>Returns <see langword="true"/> when an in-flight switch targets <paramref name="channelId"/>.</summary>
    public bool IsTargeting(string? channelId) =>
        IsInFlight
        && !string.IsNullOrEmpty(channelId)
        && string.Equals(TargetChannelId, channelId, StringComparison.Ordinal);

    /// <summary>Redacted summary that never echoes raw errors, JWTs, URLs, or room slugs.</summary>
    public override string ToString() =>
        $"ChannelSwitch(gen={SwitchGeneration}, phase={Phase.ToWireName()}, progress={ClampProgress(Progress):F2}, same_server={SameServer}, warm_audio={WarmAudioRetained})";

    /// <summary>Parses a JSON payload from <c>mumbo_voice_switch_status_json</c> and strictly redacts errors.</summary>
    public static bool TryParseJson(string? json, out ChannelSwitchStatus? status)
    {
        status = null;
        if (string.IsNullOrWhiteSpace(json))
        {
            return false;
        }

        try
        {
            ChannelSwitchStatus? parsed = JsonSerializer.Deserialize<ChannelSwitchStatus>(json, SnapshotJsonOptions);
            if (parsed is null)
            {
                return false;
            }

            status = parsed with
            {
                Progress = ClampProgress(parsed.Progress),
                Error = string.IsNullOrWhiteSpace(parsed.Error) ? null : SanitizeError(parsed.Error),
            };
            return true;
        }
        catch (JsonException)
        {
            return false;
        }
    }

    public static bool TryParsePhase(string? raw, out ChannelSwitchPhase phase)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            phase = ChannelSwitchPhase.Idle;
            return false;
        }

        switch (raw.Trim().ToLowerInvariant())
        {
            case "idle":
                phase = ChannelSwitchPhase.Idle;
                return true;
            case "requesting_token":
            case "requestingtoken":
                phase = ChannelSwitchPhase.RequestingToken;
                return true;
            case "connecting_media":
            case "connectingmedia":
                phase = ChannelSwitchPhase.ConnectingMedia;
                return true;
            case "finalizing":
                phase = ChannelSwitchPhase.Finalizing;
                return true;
            case "ready":
                phase = ChannelSwitchPhase.Ready;
                return true;
            case "failed":
                phase = ChannelSwitchPhase.Failed;
                return true;
            default:
                phase = ChannelSwitchPhase.Idle;
                return false;
        }
    }

    public static float ClampProgress(float value) =>
        float.IsFinite(value) ? Math.Clamp(value, 0f, 1f) : 0f;

    /// <summary>
    /// Redacts JWTs, bearer tokens, secret key-value parameters, URL userinfo/queries/fragments,
    /// collapses newlines, and bounds output to <see cref="MaxErrorLength"/> characters.
    /// </summary>
    public static string SanitizeError(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return "Unable to switch channels.";
        }

        string redacted = raw.Trim();
        redacted = UrlWithQueryOrFragmentRegex().Replace(redacted, "$1://$2$3");
        redacted = UrlWithUserInfoRegex().Replace(redacted, "$1://$2$3");
        redacted = BearerRegex().Replace(redacted, "Bearer [redacted]");
        redacted = JwtRegex().Replace(redacted, "[redacted]");
        redacted = SecretParamRegex().Replace(redacted, "$1=[redacted]");

        string collapsed = redacted
            .Replace("\r", " ", StringComparison.Ordinal)
            .Replace("\n", " ", StringComparison.Ordinal)
            .Trim();

        if (string.IsNullOrEmpty(collapsed))
        {
            return "Unable to switch channels.";
        }

        if (collapsed.Length <= MaxErrorLength)
        {
            return collapsed;
        }

        return collapsed[..(MaxErrorLength - 1)] + "…";
    }

    /// <summary>
    /// Returns <see langword="true"/> iff both URLs are valid <c>ws://</c> or <c>wss://</c> endpoints
    /// sharing the same normalized <c>(scheme, host, effectivePort)</c> origin.
    /// Fails closed on malformed URLs, non-WebSocket schemes, port 0, backslashes, or userinfo (<c>@</c>).
    /// </summary>
    public static bool IsSameServerOrigin(string? currentUrl, string? targetUrl)
    {
        string? lhs = NormalizeWsOrigin(currentUrl);
        string? rhs = NormalizeWsOrigin(targetUrl);
        return lhs is not null && rhs is not null && string.Equals(lhs, rhs, StringComparison.Ordinal);
    }

    private static string? NormalizeWsOrigin(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return null;
        }

        string trimmed = raw.Trim();
        if (trimmed.Contains('\\', StringComparison.Ordinal))
        {
            return null;
        }

        int schemeEnd = trimmed.IndexOf("://", StringComparison.Ordinal);
        if (schemeEnd <= 0)
        {
            return null;
        }

        string scheme = trimmed[..schemeEnd].ToLowerInvariant();
        if (scheme is not ("ws" or "wss"))
        {
            return null;
        }

        string rest = trimmed[(schemeEnd + 3)..];
        int authorityEnd = rest.IndexOfAny(['/', '?', '#']);
        string authority = authorityEnd >= 0 ? rest[..authorityEnd] : rest;
        if (string.IsNullOrEmpty(authority) || authority.Contains('@', StringComparison.Ordinal))
        {
            return null;
        }

        foreach (char c in authority)
        {
            if (char.IsWhiteSpace(c) || char.IsControl(c))
            {
                return null;
            }
        }

        string host;
        int? explicitPort = null;
        if (authority.StartsWith('['))
        {
            int closeBracket = authority.IndexOf(']');
            if (closeBracket <= 1)
            {
                return null;
            }

            string ipv6 = authority[1..closeBracket];
            if (ipv6.Contains('[', StringComparison.Ordinal))
            {
                return null;
            }

            string tail = authority[(closeBracket + 1)..];
            if (tail.Length > 0)
            {
                if (!tail.StartsWith(':') || !TryParsePort(tail[1..], out int parsedPort))
                {
                    return null;
                }

                explicitPort = parsedPort;
            }

            host = $"[{ipv6.ToLowerInvariant()}]";
        }
        else
        {
            int lastColon = authority.LastIndexOf(':');
            if (lastColon >= 0)
            {
                string hostPart = authority[..lastColon];
                string portPart = authority[(lastColon + 1)..];
                if (string.IsNullOrEmpty(hostPart)
                    || hostPart.Contains(':', StringComparison.Ordinal)
                    || hostPart.Contains('[', StringComparison.Ordinal)
                    || hostPart.Contains(']', StringComparison.Ordinal)
                    || !TryParsePort(portPart, out int parsedPort))
                {
                    return null;
                }

                host = hostPart.ToLowerInvariant();
                explicitPort = parsedPort;
            }
            else
            {
                if (authority.Contains('[', StringComparison.Ordinal)
                    || authority.Contains(']', StringComparison.Ordinal))
                {
                    return null;
                }

                host = authority.ToLowerInvariant();
            }
        }

        int port = explicitPort ?? (scheme == "wss" ? 443 : 80);
        return $"{scheme}://{host}:{port}";
    }

    private static bool TryParsePort(string raw, out int port)
    {
        port = 0;
        if (raw.Length == 0)
        {
            return false;
        }

        foreach (char c in raw)
        {
            if (c < '0' || c > '9')
            {
                return false;
            }
        }

        if (!int.TryParse(raw, out int parsed) || parsed < 1 || parsed > 65535)
        {
            return false;
        }

        port = parsed;
        return true;
    }
}

/// <summary>Severity for transient toast notifications.</summary>
public enum ToastSeverity
{
    Info = 0,
    Success = 1,
    Warning = 2,
    Error = 3,
}

/// <summary>Transient user-facing status message.</summary>
public sealed record ToastMessage(
    string Title,
    string Message,
    ToastSeverity Severity);

/// <summary>Direction of an audio device matching <c>mumbo-voice</c> <c>AudioDeviceKind</c>.</summary>
public enum AudioDeviceKind
{
    Input = 0,
    Output = 1,
}

/// <summary>Descriptor for an available audio input or output device.</summary>
public sealed record AudioDeviceInfo(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("index")] int Index = 0,
    [property: JsonPropertyName("is_default")] bool IsDefault = false)
{
    /// <summary>
    /// Stable picker sentinel representing the OS system default audio route.
    /// Mirrors <c>MumboAudioDevice.systemDefaultID</c> on Apple.
    /// </summary>
    public const string SystemDefaultId = "__mumbo_system_default__";

    /// <summary>
    /// Returns <see langword="true"/> when <paramref name="id"/> represents the System Default sentinel
    /// (<see langword="null"/>, empty/whitespace, or <see cref="SystemDefaultId"/>).
    /// </summary>
    public static bool IsSystemDefaultSelection(string? id) =>
        string.IsNullOrWhiteSpace(id) || string.Equals(id.Trim(), SystemDefaultId, StringComparison.Ordinal);

    /// <summary>
    /// Returns the concrete picker identifier matching either a present device ID or <see cref="SystemDefaultId"/>,
    /// ensuring device ComboBoxes never render blank when devices are missing or unplugged.
    /// </summary>
    public static string PickerSelection(string? selectedId, IReadOnlyList<AudioDeviceInfo> devices)
    {
        if (IsSystemDefaultSelection(selectedId))
        {
            return SystemDefaultId;
        }

        string trimmed = selectedId!.Trim();
        return devices.Any(d => string.Equals(d.Id, trimmed, StringComparison.Ordinal))
            ? trimmed
            : SystemDefaultId;
    }

    /// <summary>
    /// Normalizes a stored/transport device ID against <paramref name="devices"/>,
    /// returning <see langword="null"/> (follow System Default) when unset, sentinel, or unplugged.
    /// </summary>
    public static string? ResolveSelectedDeviceId(string? selectedId, IReadOnlyList<AudioDeviceInfo> devices)
    {
        string picked = PickerSelection(selectedId, devices);
        return string.Equals(picked, SystemDefaultId, StringComparison.Ordinal) ? null : picked;
    }

    /// <summary>Resolves the effective hardware device currently in use for the given selection.</summary>
    public static AudioDeviceInfo? ResolveEffectiveDevice(string? selectedId, IReadOnlyList<AudioDeviceInfo> devices)
    {
        string? resolvedId = ResolveSelectedDeviceId(selectedId, devices);
        if (resolvedId is not null)
        {
            AudioDeviceInfo? match = devices.FirstOrDefault(d => string.Equals(d.Id, resolvedId, StringComparison.Ordinal));
            if (match is not null)
            {
                return match;
            }
        }

        return devices.FirstOrDefault(d => d.IsDefault) ?? (devices.Count > 0 ? devices[0] : null);
    }

    /// <summary>
    /// Display label for the top "System Default" picker option, including the active OS default
    /// device name when a concrete hardware name is available.
    /// </summary>
    public static string SystemDefaultDisplayLabel(IReadOnlyList<AudioDeviceInfo> devices)
    {
        AudioDeviceInfo? defaultDevice = devices.FirstOrDefault(d => d.IsDefault);
        if (defaultDevice is null)
        {
            return "System Default";
        }

        string trimmed = defaultDevice.Name.Trim();
        string lowered = trimmed.ToLowerInvariant();
        if (string.IsNullOrEmpty(trimmed) || lowered == "default" || lowered == "system default")
        {
            return "System Default";
        }

        return $"System Default ({trimmed})";
    }
}

/// <summary>User-selectable audio quality preset profile aligned with <c>core/crates/mumbo-voice</c>.</summary>
public enum AudioQualityProfile
{
    LowBandwidth = 0,
    Voice = 1,
    MusicHiFi = 2,
    Custom = 3,
}

/// <summary>
/// Shared Opus bitrate tiers and audio quality defaults aligned with the Apple benchmark
/// and <c>core/crates/mumbo-voice</c> (<c>128_000</c> bps default, <c>12–510 kbps</c> range).
/// </summary>
public static class AudioQualityDefaults
{
    public const uint MinOpusBitrateBps = 12_000;
    public const uint LowBandwidthBitrateBps = 12_000;
    public const uint VoiceBitrateBps = 128_000;
    public const uint DefaultBitrateBps = 128_000;
    public const uint MusicHiFiBitrateBps = 256_000;
    public const uint MaxOpusBitrateBps = 510_000;

    public static IReadOnlyList<uint> SupportedBitrateTiersBps { get; } =
    [
        32_000,
        64_000,
        96_000,
        128_000,
        192_000,
        256_000,
        320_000,
        510_000,
    ];

    public static uint ClampBitrateBps(uint rawBps) =>
        Math.Clamp(rawBps, MinOpusBitrateBps, MaxOpusBitrateBps);

    public static IReadOnlyList<uint> SelectableBitrateTiersBps(uint currentBitrateBps)
    {
        var tiers = new SortedSet<uint>(SupportedBitrateTiersBps)
        {
            ClampBitrateBps(currentBitrateBps == 0 ? DefaultBitrateBps : currentBitrateBps),
        };
        return tiers.ToArray();
    }

    public static string FormatBitrateTierLabel(uint bps)
    {
        uint kbps = (uint)Math.Round(bps / 1_000.0);
        return bps == DefaultBitrateBps ? $"{kbps} kbps (Default)" : $"{kbps} kbps";
    }

    public static string ToWireName(AudioQualityProfile profile) => profile switch
    {
        AudioQualityProfile.LowBandwidth => "low_bandwidth",
        AudioQualityProfile.Voice => "voice",
        AudioQualityProfile.MusicHiFi => "music_hifi",
        AudioQualityProfile.Custom => "custom",
        _ => "voice",
    };

    public static string ToVoiceEngineProfileWireName(AudioQualityProfile profile, bool hiResAudio) => profile switch
    {
        AudioQualityProfile.LowBandwidth => "low_bandwidth",
        AudioQualityProfile.MusicHiFi => "music_hifi",
        AudioQualityProfile.Custom => hiResAudio ? "music_hifi" : "voice",
        _ => "voice",
    };

    public static AudioQualityProfile ParseProfile(string? raw) =>
        raw?.Trim().ToLowerInvariant() switch
        {
            "low_bandwidth" => AudioQualityProfile.LowBandwidth,
            "voice" => AudioQualityProfile.Voice,
            "music_hifi" => AudioQualityProfile.MusicHiFi,
            "custom" => AudioQualityProfile.Custom,
            _ => AudioQualityProfile.Voice,
        };

    public static AudioQualityProfile InferProfile(uint bitrateBps, bool hiResAudio)
    {
        if (bitrateBps == LowBandwidthBitrateBps && !hiResAudio)
        {
            return AudioQualityProfile.LowBandwidth;
        }

        if (bitrateBps == VoiceBitrateBps && !hiResAudio)
        {
            return AudioQualityProfile.Voice;
        }

        if (bitrateBps == MusicHiFiBitrateBps && hiResAudio)
        {
            return AudioQualityProfile.MusicHiFi;
        }

        return AudioQualityProfile.Custom;
    }

    public static (uint BitrateBps, bool HiResAudio) GetPresetValues(
        AudioQualityProfile profile,
        uint fallbackBitrateBps,
        bool fallbackHiRes) => profile switch
    {
        AudioQualityProfile.LowBandwidth => (LowBandwidthBitrateBps, false),
        AudioQualityProfile.Voice => (VoiceBitrateBps, false),
        AudioQualityProfile.MusicHiFi => (MusicHiFiBitrateBps, true),
        AudioQualityProfile.Custom => (
            ClampBitrateBps(fallbackBitrateBps == 0 ? DefaultBitrateBps : fallbackBitrateBps),
            fallbackHiRes),
        _ => (VoiceBitrateBps, false),
    };

    public static string FormatProfileLabel(AudioQualityProfile profile) => profile switch
    {
        AudioQualityProfile.LowBandwidth => "Low Bandwidth (12 kbps)",
        AudioQualityProfile.Voice => "Voice (128 kbps)",
        AudioQualityProfile.MusicHiFi => "Music / Hi-Fi (256 kbps)",
        AudioQualityProfile.Custom => "Custom",
        _ => "Voice (128 kbps)",
    };

    public static string FormatEffectiveSummary(
        AudioQualityProfile profile,
        uint bitrateBps,
        bool hiResAudio,
        bool effectivePostVadAgc)
    {
        uint clamped = ClampBitrateBps(bitrateBps == 0 ? DefaultBitrateBps : bitrateBps);
        uint kbps = (uint)Math.Round(clamped / 1_000.0);
        string profileName = profile switch
        {
            AudioQualityProfile.LowBandwidth => "Low Bandwidth",
            AudioQualityProfile.Voice => "Voice",
            AudioQualityProfile.MusicHiFi => "Music / Hi-Fi",
            AudioQualityProfile.Custom => "Custom",
            _ => "Voice",
        };
        string mode = hiResAudio ? "Stereo 48 kHz · Hi-Res" : "Mono 48 kHz · Voice";
        string agc = effectivePostVadAgc
            ? "Post-VAD AGC On"
            : (hiResAudio ? "Post-VAD AGC Bypassed" : "Post-VAD AGC Off");
        return string.Create(
            System.Globalization.CultureInfo.InvariantCulture,
            $"{profileName} · {kbps} kbps Opus · {mode} · {agc}");
    }
}

/// <summary>Enumerated audio input/output devices and active selections from <c>mumbo-voice</c>.</summary>
public sealed record AudioDeviceList(
    [property: JsonPropertyName("inputs")] IReadOnlyList<AudioDeviceInfo> Inputs,
    [property: JsonPropertyName("outputs")] IReadOnlyList<AudioDeviceInfo> Outputs,
    [property: JsonPropertyName("selected_input_id")] string? SelectedInputId = null,
    [property: JsonPropertyName("selected_output_id")] string? SelectedOutputId = null)
{
    public static AudioDeviceList Empty { get; } = new([], []);
}

/// <summary>Persisted user preferences for audio input/output devices and audio quality settings.</summary>
public sealed record AudioDevicePreferences(
    [property: JsonPropertyName("input_device_id")] string? InputDeviceId = null,
    [property: JsonPropertyName("output_device_id")] string? OutputDeviceId = null,
    [property: JsonPropertyName("audio_profile")] string? AudioProfile = null,
    [property: JsonPropertyName("audio_bitrate_bps")] uint? AudioBitrateBps = null,
    [property: JsonPropertyName("hi_res_audio")] bool? HiResAudioEnabled = null,
    [property: JsonPropertyName("auto_gain_control")] bool? AutoGainControlEnabled = null);

/// <summary>Mutually exclusive audio loopback monitoring mode aligned with Apple benchmark.</summary>
public enum LoopbackMode
{
    Off = 0,
    Local = 1,
    Server = 2,
}

/// <summary>Safe default constants and clamping utilities for loopback playback gain.</summary>
public static class LoopbackDefaults
{
    public const double DefaultGain = 0.8;
    public const double MinGain = 0.0;
    public const double MaxGain = 1.0;

    public static double ClampGain(double raw)
    {
        if (double.IsNaN(raw))
        {
            return DefaultGain;
        }

        if (double.IsInfinity(raw))
        {
            return raw > 0 ? MaxGain : MinGain;
        }

        return Math.Clamp(raw, MinGain, MaxGain);
    }

    public static string ToWireName(LoopbackMode mode) => mode switch
    {
        LoopbackMode.Local => "local",
        LoopbackMode.Server => "server",
        _ => "off",
    };

    public static LoopbackMode ParseWireName(string? value) =>
        value?.Trim().ToLowerInvariant() switch
        {
            "local" => LoopbackMode.Local,
            "server" => LoopbackMode.Server,
            _ => LoopbackMode.Off,
        };
}

/// <summary>Request payload for POST /api/v1/loopback/session.</summary>
public sealed record CreateLoopbackSessionRequest(
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("display_name")] string? DisplayName = null,
    [property: JsonPropertyName("channel_id")] string? ChannelId = null);

/// <summary>
/// Ephemeral dual-identity loopback session response from POST /api/v1/loopback/session.
/// <see cref="ToString"/> strictly redacts tokens and room name.
/// </summary>
public sealed record LoopbackSessionResponse(
    [property: JsonPropertyName("session_id")] string SessionId,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("url")] string Url,
    [property: JsonPropertyName("audio_profile")] string AudioProfile,
    [property: JsonPropertyName("publisher_identity")] string PublisherIdentity,
    [property: JsonPropertyName("subscriber_identity")] string SubscriberIdentity,
    [property: JsonPropertyName("publisher_token")] string PublisherToken,
    [property: JsonPropertyName("subscriber_token")] string SubscriberToken,
    [property: JsonPropertyName("token_ttl_seconds")] int TokenTtlSeconds,
    [property: JsonPropertyName("expires_at")] string ExpiresAt)
{
    public override string ToString() =>
        $"LoopbackSessionResponse(SessionId={SessionId}, AudioProfile={AudioProfile}, TokenTtlSeconds={TokenTtlSeconds}, ExpiresAt={ExpiresAt}, PublisherToken=[REDACTED], SubscriberToken=[REDACTED], RoomName=[REDACTED])";
}

/// <summary>Strictly redacted SFU round-trip telemetry for Server Loopback mode.</summary>
public sealed record LoopbackTelemetry(
    [property: JsonPropertyName("rtt_ms")] uint? RttMs = null,
    [property: JsonPropertyName("jitter_ms")] float? JitterMs = null,
    [property: JsonPropertyName("packet_loss_pct")] float? PacketLossPct = null,
    [property: JsonPropertyName("bitrate_kbps")] uint? BitrateKbps = null,
    [property: JsonPropertyName("audio_codec")] string? AudioCodec = null,
    [property: JsonPropertyName("audio_profile")] string? AudioProfile = null);
