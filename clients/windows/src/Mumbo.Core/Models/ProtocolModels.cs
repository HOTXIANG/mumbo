using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace Mumbo.Core.Models;

/// <summary>Response payload from GET /healthz.</summary>
public sealed record HealthResponse(
    [property: JsonPropertyName("status")] string Status);

/// <summary>Response payload from GET /api/v1/status.</summary>
public sealed record PublicStatusResponse(
    [property: JsonPropertyName("status")] string Status,
    [property: JsonPropertyName("version")] string Version,
    [property: JsonPropertyName("channel_count")] int ChannelCount,
    [property: JsonPropertyName("allow_anonymous")] bool AllowAnonymous,
    [property: JsonPropertyName("server_time")] string ServerTime,
    [property: JsonPropertyName("active_users")] int? ActiveUsers = null,
    [property: JsonPropertyName("max_users")] int? MaxUsers = null,
    [property: JsonPropertyName("server_loopback_enabled")] bool? ServerLoopbackEnabled = null)
{
    /// <summary>Whether the server reports a finite capacity and is currently full.</summary>
    [JsonIgnore]
    public bool IsFull => WorkspaceFormatting.IsServerFull(ActiveUsers, MaxUsers);

    /// <summary>Formatted online user count label, or null when <see cref="ActiveUsers"/> is omitted.</summary>
    [JsonIgnore]
    public string? FormattedUserCountLabel => WorkspaceFormatting.FormatServerUserCountLabel(ActiveUsers, MaxUsers);
}

/// <summary>Server retention policy metadata from GET /api/v1/server.</summary>
public sealed record RetentionPolicyInfo(
    [property: JsonPropertyName("message_retention_seconds")] long MessageRetentionSeconds,
    [property: JsonPropertyName("attachment_retention_seconds")] long AttachmentRetentionSeconds,
    [property: JsonPropertyName("max_retention_seconds")] long MaxRetentionSeconds)
{
    [JsonIgnore]
    public int AttachmentRetentionDays =>
        (int)Math.Max(1, Math.Round(Math.Max(0, AttachmentRetentionSeconds) / 86400.0));

    [JsonIgnore]
    public int MessageRetentionDays =>
        (int)Math.Max(1, Math.Round(Math.Max(0, MessageRetentionSeconds) / 86400.0));
}

/// <summary>Response payload from GET /api/v1/server.</summary>
public sealed record ServerInfo(
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("version")] string Version,
    [property: JsonPropertyName("protocol_version")] string ProtocolVersion,
    [property: JsonPropertyName("livekit_url")] string LiveKitUrl,
    [property: JsonPropertyName("root_channel_id")] string RootChannelId,
    [property: JsonPropertyName("channel_count")] int ChannelCount,
    [property: JsonPropertyName("server_loopback_enabled")] bool? ServerLoopbackEnabled = null,
    [property: JsonPropertyName("retention_policy")] RetentionPolicyInfo? RetentionPolicy = null,
    [property: JsonPropertyName("auth_mode")] string? AuthMode = null,
    [property: JsonPropertyName("allow_local_accounts")] bool? AllowLocalAccounts = null,
    [property: JsonPropertyName("guest_direct_messages")] bool? GuestDirectMessages = null,
    [property: JsonPropertyName("admin_api_available")] bool? AdminApiAvailable = null,
    [property: JsonPropertyName("capabilities")] ServerCapabilities? Capabilities = null)
{
    [JsonIgnore]
    public bool SupportsServerAudioMix => Capabilities?.ServerAudioMix == true;

    [JsonIgnore]
    public string? NormalizedAuthMode
    {
        get
        {
            string trimmed = (AuthMode ?? string.Empty).Trim().ToLowerInvariant();
            return trimmed.Length == 0 ? null : trimmed;
        }
    }

    [JsonIgnore]
    public bool RequiresPassphraseForAccountRegistration =>
        string.Equals(NormalizedAuthMode, "passphrase", StringComparison.Ordinal);

    [JsonIgnore]
    public bool RequiresInviteForAccountRegistration =>
        string.Equals(NormalizedAuthMode, "invite_only", StringComparison.Ordinal);

    [JsonIgnore]
    public bool AreLocalAccountsExplicitlyDisabled => AllowLocalAccounts == false;

    [JsonIgnore]
    public bool AreGuestDirectMessagesExplicitlyDisabled => GuestDirectMessages == false;

    [JsonIgnore]
    public bool IsAdminApiExplicitlyUnavailable => AdminApiAvailable == false;
}

/// <summary>Channel lock classification matching Apple <c>MumboChannelLockState</c>.</summary>
public enum ChannelLockState
{
    Open = 0,
    PasswordProtected = 1,
    Restricted = 2,
}

/// <summary>
/// Pure sidebar display and interaction classification derived from ACL state and tree structure.
/// Matches Apple <c>MumboChannelPresentationKind</c>; requires no separate server-side category entity.
/// </summary>
public enum ChannelPresentationKind
{
    /// <summary>Enterable channel without a password (<see cref="ChannelLockState.Open"/>).</summary>
    Channel = 0,
    /// <summary>Enterable channel requiring a password (<see cref="ChannelLockState.PasswordProtected"/>).</summary>
    PasswordChannel = 1,
    /// <summary>Non-enterable parent node (<see cref="ChannelLockState.Restricted"/> with children), styled as a category/folder.</summary>
    CategoryFolder = 2,
    /// <summary>Non-enterable leaf node (<see cref="ChannelLockState.Restricted"/> without children), styled as restricted.</summary>
    RestrictedChannel = 3,
}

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
    [property: JsonPropertyName("allow_video")] bool AllowVideo = false,
    [property: JsonPropertyName("unread_count")] int? UnreadCount = null,
    [property: JsonPropertyName("last_read_message_id")] string? LastReadMessageId = null,
    [property: JsonPropertyName("my_permissions")] EffectivePermissions? MyPermissions = null,
    [property: JsonPropertyName("has_password")] bool HasPassword = false,
    [property: JsonPropertyName("voice_node_id")] string? VoiceNodeId = null,
    [property: JsonPropertyName("stream_node_id")] string? StreamNodeId = null)
{
    /// <summary>Whether this channel requires a password to join.</summary>
    [JsonIgnore]
    public bool IsPasswordProtected => HasPassword;

    /// <summary>Whether this channel explicitly pins a separate Live-Stream node from its voice node.</summary>
    [JsonIgnore]
    public bool HasSplitStreamNode =>
        !string.IsNullOrWhiteSpace(StreamNodeId)
        && !string.Equals(StreamNodeId.Trim(), (VoiceNodeId ?? string.Empty).Trim(), StringComparison.Ordinal);

    /// <summary>
    /// Evaluated lock classification matching Apple <c>MumboChannel.lockState</c>.
    /// Missing permissions (<see langword="null"/>) stay enterable to prevent false lockouts,
    /// and <see cref="ChannelLockState.Restricted"/> takes precedence over password protection.
    /// </summary>
    [JsonIgnore]
    public ChannelLockState LockState =>
        MyPermissions?.Enter == false
            ? ChannelLockState.Restricted
            : (IsPasswordProtected ? ChannelLockState.PasswordProtected : ChannelLockState.Open);

    /// <summary>Whether the caller is allowed to enter this channel based on evaluated ACL permissions.</summary>
    [JsonIgnore]
    public bool IsEnterable => LockState != ChannelLockState.Restricted;

    /// <summary>Pure sidebar display classification derived from <see cref="LockState"/> and child presence.</summary>
    public ChannelPresentationKind GetPresentationKind(bool hasChildren) => LockState switch
    {
        ChannelLockState.Restricted => hasChildren
            ? ChannelPresentationKind.CategoryFolder
            : ChannelPresentationKind.RestrictedChannel,
        ChannelLockState.PasswordProtected => ChannelPresentationKind.PasswordChannel,
        _ => ChannelPresentationKind.Channel,
    };
}

/// <summary>Effective ACL permissions for the caller on a channel (matching protocol/openapi.yaml).</summary>
public sealed record EffectivePermissions(
    [property: JsonPropertyName("traverse")] bool Traverse = false,
    [property: JsonPropertyName("enter")] bool Enter = false,
    [property: JsonPropertyName("speak")] bool Speak = false,
    [property: JsonPropertyName("text_message")] bool TextMessage = false,
    [property: JsonPropertyName("screen_share")] bool ScreenShare = false,
    [property: JsonPropertyName("screen_share_audio")] bool ScreenShareAudio = false,
    [property: JsonPropertyName("camera")] bool Camera = false,
    [property: JsonPropertyName("write_acl")] bool WriteAcl = false,
    [property: JsonPropertyName("move")] bool Move = false,
    [property: JsonPropertyName("create_invite")] bool CreateInvite = false,
    [property: JsonPropertyName("manage_messages")] bool ManageMessages = false);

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
    [property: JsonPropertyName("dropped")] ulong? Dropped = null,
    [property: JsonPropertyName("live_stream")] LiveStream? LiveStream = null,
    [property: JsonPropertyName("message")] MessageDto? Message = null,
    [property: JsonPropertyName("read_cursor")] ReadCursorUpdatedPayload? ReadCursor = null,
    [property: JsonPropertyName("typing")] TypingUpdatedPayload? Typing = null,
    [property: JsonPropertyName("reaction")] MessageReactionsUpdatedPayload? Reaction = null,
    [property: JsonIgnore] bool HasWireEventId = false);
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
    [property: JsonPropertyName("allow_video")] bool AllowVideo = false,
    [property: JsonPropertyName("voice_node_id"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? VoiceNodeId = null,
    [property: JsonPropertyName("stream_node_id"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? StreamNodeId = null);

/// <summary>
/// Request payload for <c>PATCH /api/v1/channels/{id}</c> and <c>PATCH /api/v1/admin/channels/{id}</c>.
/// Null properties are omitted; passing <c>""</c> for <see cref="VoiceNodeId"/> or <see cref="StreamNodeId"/>
/// explicitly clears the binding back to default routing.
/// </summary>
public sealed record UpdateChannelRequest(
    [property: JsonPropertyName("parent_id"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ParentId = null,
    [property: JsonPropertyName("name"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Name = null,
    [property: JsonPropertyName("description"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Description = null,
    [property: JsonPropertyName("position"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int? Position = null,
    [property: JsonPropertyName("max_users"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int? MaxUsers = null,
    [property: JsonPropertyName("temporary"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Temporary = null,
    [property: JsonPropertyName("password"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Password = null,
    [property: JsonPropertyName("clear_password"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? ClearPassword = null,
    [property: JsonPropertyName("audio_profile"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? AudioProfile = null,
    [property: JsonPropertyName("e2ee_enabled"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? E2eeEnabled = null,
    [property: JsonPropertyName("allow_screen_share"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? AllowScreenShare = null,
    [property: JsonPropertyName("allow_video"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? AllowVideo = null,
    [property: JsonPropertyName("voice_node_id"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? VoiceNodeId = null,
    [property: JsonPropertyName("stream_node_id"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? StreamNodeId = null)
{
    public override string ToString() =>
        $"UpdateChannelRequest(Name={Name ?? "(unchanged)"}, VoiceNodeId={VoiceNodeId ?? "(unchanged)"}, StreamNodeId={StreamNodeId ?? "(unchanged)"}, Password={(Password is null ? "(unchanged)" : "[REDACTED]")})";
}

/// <summary>Request payload for POST /api/v1/channels/{id}/token.</summary>
public sealed record JoinTokenRequest(
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("display_name")] string DisplayName = "",
    [property: JsonPropertyName("metadata")] string Metadata = "",
    [property: JsonPropertyName("preferred_audio_mix_mode"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? PreferredAudioMixMode = null,
    [property: JsonPropertyName("password"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Password = null)
{
    public override string ToString() =>
        $"JoinTokenRequest(Identity={Identity}, DisplayName={DisplayName}, PreferredAudioMixMode={PreferredAudioMixMode ?? "(omitted)"}, Password={(Password is null ? "(none)" : "[REDACTED]")})";
}

/// <summary>Request payload for POST /api/v1/channels/{id}/token/refresh.</summary>
public sealed record RefreshJoinTokenRequest(
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("display_name")] string DisplayName = "",
    [property: JsonPropertyName("metadata")] string Metadata = "",
    [property: JsonPropertyName("preferred_audio_mix_mode"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? PreferredAudioMixMode = null,
    [property: JsonPropertyName("previous_token"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? PreviousToken = null,
    [property: JsonPropertyName("password"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Password = null)
{
    public override string ToString() =>
        $"RefreshJoinTokenRequest(Identity={Identity}, DisplayName={DisplayName}, PreferredAudioMixMode={PreferredAudioMixMode ?? "(omitted)"}, PreviousToken={(PreviousToken is null ? "(none)" : "[REDACTED]")}, Password={(Password is null ? "(none)" : "[REDACTED]")})";
}

/// <summary>Room audio policy as received from the control plane and passed to mumbo-voice.</summary>
public sealed record AudioProfilePreset(
    [property: JsonPropertyName("profile")] string Profile,
    [property: JsonPropertyName("max_bitrate_bps")] uint MaxBitrateBps,
    [property: JsonPropertyName("stereo")] bool Stereo,
    [property: JsonPropertyName("dtx")] bool Dtx,
    [property: JsonPropertyName("red")] bool Red,
    [property: JsonPropertyName("in_band_fec")] bool InBandFec = true,
    [property: JsonPropertyName("sample_rate_hz")] uint SampleRateHz = 48_000,
    [property: JsonPropertyName("recommended_aec")] bool RecommendedAec = false,
    [property: JsonPropertyName("recommended_ns")] bool RecommendedNs = false,
    [property: JsonPropertyName("recommended_agc")] bool RecommendedAgc = false,
    [property: JsonPropertyName("noise_cancellation_mode")] string NoiseCancellationMode = "");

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
    [property: JsonPropertyName("allow_video")] bool AllowVideo = false,
    [property: JsonPropertyName("audio_profile")] string? AudioProfile = null,
    [property: JsonPropertyName("audio_preset")] AudioProfilePreset? AudioPreset = null,
    [property: JsonPropertyName("voice_node_id")] string? VoiceNodeId = null,
    [property: JsonPropertyName("voice_node_region")] string? VoiceNodeRegion = null,
    [property: JsonPropertyName("stream_node_id")] string? StreamNodeId = null,
    [property: JsonPropertyName("stream_node_region")] string? StreamNodeRegion = null,
    [property: JsonPropertyName("stream_split")] bool StreamSplit = false,
    [property: JsonPropertyName("live_room_name")] string? LiveRoomName = null,
    [property: JsonPropertyName("token_ttl_seconds")] int? TokenTtlSeconds = null,
    [property: JsonPropertyName("server_time")] string? ServerTime = null,
    [property: JsonPropertyName("audio_mix")] TokenAudioMixDescriptor? AudioMix = null)
{
    /// <summary>Redacted summary that never exposes the minted JWT or URL query/userinfo.</summary>
    public override string ToString() =>
        $"JoinTokenResponse(ChannelId={ChannelId}, RoomName={RoomName}, Url={StreamRoomStatusSnapshot.RedactUrlForLog(Url)}, Identity={Identity}, VoiceNodeId={VoiceNodeId ?? "(default)"}, StreamNodeId={StreamNodeId ?? "(default)"}, StreamSplit={StreamSplit}, LiveRoomName={LiveRoomName ?? "(none)"}, AudioMix={(AudioMix is null ? "(none)" : $"{AudioMix.ParsedMode.ToWireName()}/{AudioMix.Reason}")}, Token=[REDACTED])";
}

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
    [property: JsonPropertyName("children")] IReadOnlyList<ChannelNode> Children)
{
    /// <summary>Pure sidebar display classification derived from <see cref="Channel.LockState"/> and child presence.</summary>
    [JsonIgnore]
    public ChannelPresentationKind PresentationKind => Channel.GetPresentationKind(Children.Count > 0);

    /// <summary>Whether the caller can enter this node directly.</summary>
    [JsonIgnore]
    public bool IsEnterable => Channel.IsEnterable;
}

/// <summary>Flattened channel entry paired with its tree depth (0 for root-level nodes).</summary>
public sealed record FlatChannelEntry(
    [property: JsonPropertyName("channel")] Channel Channel,
    [property: JsonPropertyName("depth")] int Depth);

/// <summary>Canonical bookmark authentication modes persisted in non-secret bookmark JSON.</summary>
public static class BookmarkAuthModes
{
    public const string Guest = "guest";
    public const string Account = "account";

    public static string Normalize(string? raw) =>
        string.Equals(raw?.Trim(), Account, StringComparison.OrdinalIgnoreCase)
            ? Account
            : Guest;
}

/// <summary>Saved Mumbo server bookmark persisted locally on Windows (strictly non-secret).</summary>
public sealed record ServerBookmark(
    string Id,
    string Name,
    string BaseUrl,
    string Identity,
    string DisplayName,
    string AuthMode = BookmarkAuthModes.Guest,
    string? SavedUsername = null,
    bool RememberPassword = false)
{
    [JsonIgnore]
    public bool IsAccountMode =>
        string.Equals(BookmarkAuthModes.Normalize(AuthMode), BookmarkAuthModes.Account, StringComparison.Ordinal);

    [JsonIgnore]
    public string PreferredDisplayLabel =>
        ResolvedIdentitySummary.ResolvePreferredDisplayLabel(
            DisplayName,
            SavedUsername,
            Identity,
            isGuest: !IsAccountMode);

    public ServerBookmark NormalizedForPersistence()
    {
        bool isAccount = IsAccountMode;
        string? normalizedUser = isAccount && !string.IsNullOrWhiteSpace(SavedUsername)
            ? AccountAuthValidation.NormalizeUsername(SavedUsername)
            : null;
        return this with
        {
            AuthMode = isAccount ? BookmarkAuthModes.Account : BookmarkAuthModes.Guest,
            SavedUsername = string.IsNullOrEmpty(normalizedUser) ? null : normalizedUser,
            RememberPassword = isAccount && RememberPassword,
        };
    }

    public static ServerBookmark CreateDefault() =>
        new(
            Id: "local-dev",
            Name: "Local Dev Server",
            BaseUrl: "http://127.0.0.1:8080",
            Identity: Environment.UserName,
            DisplayName: Environment.UserName);
}

/// <summary>Strictly non-secret bookmark export entry; <see cref="RememberPassword"/> is always <see langword="false"/>.</summary>
public sealed record BookmarkExportItem(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("baseUrl")] string BaseUrl,
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("displayName")] string DisplayName,
    [property: JsonPropertyName("authMode")] string AuthMode,
    [property: JsonPropertyName("savedUsername"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? SavedUsername,
    [property: JsonPropertyName("rememberPassword")] bool RememberPassword);

/// <summary>Versioned, strictly secret-free bookmark export envelope.</summary>
public sealed record BookmarkExportEnvelope(
    [property: JsonPropertyName("version")] int Version,
    [property: JsonPropertyName("bookmarks")] IReadOnlyList<BookmarkExportItem> Bookmarks);

/// <summary>
/// Helpers guaranteeing exported bookmark payloads never carry passwords, tokens,
/// passphrases, or invite codes, and always emit <c>rememberPassword: false</c>.
/// </summary>
public static class BookmarkExportHelper
{
    private static readonly JsonSerializerOptions ExportJsonOptions = new()
    {
        WriteIndented = true,
    };

    private static readonly HashSet<string> ForbiddenSecretKeys = new(StringComparer.OrdinalIgnoreCase)
    {
        "password",
        "accountPassword",
        "account_password",
        "accessToken",
        "access_token",
        "refreshToken",
        "refresh_token",
        "passphrase",
        "serverPassphrase",
        "server_passphrase",
        "token",
        "secret",
        "inviteCode",
        "invite_code",
    };

    public static ServerBookmark StripSecretsForExport(ServerBookmark bookmark)
    {
        ArgumentNullException.ThrowIfNull(bookmark);
        ServerBookmark normalized = bookmark.NormalizedForPersistence();
        return normalized with { RememberPassword = false };
    }

    public static BookmarkExportEnvelope CreateExportEnvelope(IEnumerable<ServerBookmark> bookmarks)
    {
        ArgumentNullException.ThrowIfNull(bookmarks);
        List<BookmarkExportItem> items = [];
        foreach (ServerBookmark bookmark in bookmarks)
        {
            ServerBookmark clean = StripSecretsForExport(bookmark);
            items.Add(new BookmarkExportItem(
                Id: clean.Id,
                Name: clean.Name,
                BaseUrl: clean.BaseUrl,
                Identity: clean.Identity,
                DisplayName: clean.DisplayName,
                AuthMode: clean.AuthMode,
                SavedUsername: clean.SavedUsername,
                RememberPassword: false));
        }

        return new BookmarkExportEnvelope(Version: 1, Bookmarks: items);
    }

    public static string SerializeForExport(IEnumerable<ServerBookmark> bookmarks) =>
        JsonSerializer.Serialize(CreateExportEnvelope(bookmarks), ExportJsonOptions);

    /// <summary>
    /// Parses arbitrary bookmark JSON (either an envelope <c>{ "bookmarks": [...] }</c> or a JSON array),
    /// drops all unknown and secret-bearing keys, and re-emits a clean envelope with <c>rememberPassword: false</c>.
    /// </summary>
    public static string StripSecretsFromRawJson(string rawJson)
    {
        using JsonDocument doc = JsonDocument.Parse(rawJson);
        JsonElement arrayElement;
        if (doc.RootElement.ValueKind == JsonValueKind.Array)
        {
            arrayElement = doc.RootElement;
        }
        else if (doc.RootElement.ValueKind == JsonValueKind.Object
                 && TryGetPropertyIgnoreCase(doc.RootElement, "bookmarks", out JsonElement nested)
                 && nested.ValueKind == JsonValueKind.Array)
        {
            arrayElement = nested;
        }
        else
        {
            throw new JsonException("Expected a bookmark array or an object with a 'bookmarks' array.");
        }

        List<ServerBookmark> cleaned = [];
        foreach (JsonElement item in arrayElement.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object)
            {
                continue;
            }

            string id = ReadStringIgnoreCase(item, "id") ?? string.Empty;
            string name = ReadStringIgnoreCase(item, "name") ?? string.Empty;
            string baseUrl = ReadStringIgnoreCase(item, "baseUrl") ?? ReadStringIgnoreCase(item, "base_url") ?? string.Empty;
            string identity = ReadStringIgnoreCase(item, "identity") ?? string.Empty;
            string displayName = ReadStringIgnoreCase(item, "displayName") ?? ReadStringIgnoreCase(item, "display_name") ?? string.Empty;
            string authMode = BookmarkAuthModes.Normalize(
                ReadStringIgnoreCase(item, "authMode") ?? ReadStringIgnoreCase(item, "auth_mode"));
            string? savedUsername = ReadStringIgnoreCase(item, "savedUsername") ?? ReadStringIgnoreCase(item, "saved_username");

            cleaned.Add(new ServerBookmark(
                Id: id,
                Name: name,
                BaseUrl: baseUrl,
                Identity: identity,
                DisplayName: displayName,
                AuthMode: authMode,
                SavedUsername: savedUsername,
                RememberPassword: false).NormalizedForPersistence() with { RememberPassword = false });
        }

        return SerializeForExport(cleaned);
    }

    public static bool ContainsForbiddenSecretKey(string rawJson, out string? keyName)
    {
        keyName = null;
        using JsonDocument doc = JsonDocument.Parse(rawJson);
        return FindForbiddenKey(doc.RootElement, out keyName);
    }

    private static bool FindForbiddenKey(JsonElement element, out string? keyName)
    {
        keyName = null;
        if (element.ValueKind == JsonValueKind.Object)
        {
            foreach (JsonProperty prop in element.EnumerateObject())
            {
                if (ForbiddenSecretKeys.Contains(prop.Name))
                {
                    keyName = prop.Name;
                    return true;
                }

                if (FindForbiddenKey(prop.Value, out keyName))
                {
                    return true;
                }
            }
        }
        else if (element.ValueKind == JsonValueKind.Array)
        {
            foreach (JsonElement item in element.EnumerateArray())
            {
                if (FindForbiddenKey(item, out keyName))
                {
                    return true;
                }
            }
        }

        return false;
    }

    private static bool TryGetPropertyIgnoreCase(JsonElement obj, string name, out JsonElement value)
    {
        foreach (JsonProperty prop in obj.EnumerateObject())
        {
            if (string.Equals(prop.Name, name, StringComparison.OrdinalIgnoreCase))
            {
                value = prop.Value;
                return true;
            }
        }

        value = default;
        return false;
    }

    private static string? ReadStringIgnoreCase(JsonElement obj, string name) =>
        TryGetPropertyIgnoreCase(obj, name, out JsonElement prop) && prop.ValueKind == JsonValueKind.String
            ? prop.GetString()
            : null;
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
    float AudioLevel = 0f,
    string? AvatarUrl = null,
    byte[]? AvatarBytes = null);

/// <summary>Per-user local playback preferences mirroring NeoMumble UserAudioSettings.</summary>
public sealed record ParticipantAudioPreference(
    [property: JsonPropertyName("volume")] double Volume = ParticipantAudioPreference.DefaultVolume,
    [property: JsonPropertyName("is_local_muted")] bool IsLocalMuted = false,
    [property: JsonPropertyName("is_manual_split")] bool IsManualSplit = false)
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

    [JsonIgnore]
    public bool IsDefault =>
        !IsLocalMuted && !IsManualSplit && Math.Abs(Volume - DefaultVolume) <= 0.001;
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
    IReadOnlyList<string>? AttachmentIds = null,
    string? ClientMsgId = null,
    long? Seq = null,
    IReadOnlyList<string>? MentionIdentities = null,
    bool MentionAll = false,
    bool IsDirectMessage = false,
    DateTimeOffset? EditedAt = null,
    DateTimeOffset? DeletedAt = null,
    string? ReplyToId = null,
    IReadOnlyList<MessageReactionSummary>? Reactions = null);

/// <summary>Action resolved for composer arrow-up / escape keys under strict precedence.</summary>
public enum ComposerQuickEditKeyAction
{
    PassThrough = 0,
    EditLastMessage = 1,
    CancelEdit = 2,
}

/// <summary>
/// Pure, testable Telegram-style composer Up-Arrow quick-edit and Escape precedence rules
/// matching the Apple benchmark (<c>docs/ui-reference/message-actions/README.md</c>).
/// </summary>
public static class ComposerQuickEditResolver
{
    /// <summary>
    /// Returns <see langword="true"/> when <paramref name="message"/> represents a server-confirmed
    /// message rather than a local optimistic echo.
    /// </summary>
    public static bool IsServerConfirmed(ChatMessage? message)
    {
        if (message is null)
        {
            return false;
        }

        if (message.Seq is > 0)
        {
            return true;
        }

        string id = message.Id?.Trim() ?? string.Empty;
        if (id.Length == 0)
        {
            return false;
        }

        if (!string.IsNullOrWhiteSpace(message.ClientMsgId)
            && string.Equals(id, message.ClientMsgId.Trim(), StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        if (id.StartsWith("local-", StringComparison.OrdinalIgnoreCase)
            || id.StartsWith("optimistic-", StringComparison.OrdinalIgnoreCase)
            || id.StartsWith("temp-", StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        return true;
    }

    /// <summary>
    /// Scans <paramref name="messages"/> newest-to-oldest and returns the latest server-confirmed,
    /// non-system, non-deleted, non-whitespace message authored by <paramref name="localIdentity"/>.
    /// Works identically for channels and 1:1 direct messages.
    /// </summary>
    public static ChatMessage? FindLatestEditableMessage(
        IReadOnlyList<ChatMessage>? messages,
        string? localIdentity)
    {
        if (messages is null || messages.Count == 0 || string.IsNullOrWhiteSpace(localIdentity))
        {
            return null;
        }

        string local = localIdentity.Trim();
        for (int i = messages.Count - 1; i >= 0; i--)
        {
            ChatMessage candidate = messages[i];
            if (candidate.IsSystem || candidate.DeletedAt is not null)
            {
                continue;
            }

            if (string.IsNullOrWhiteSpace(candidate.Body))
            {
                continue;
            }

            if (string.IsNullOrWhiteSpace(candidate.SenderIdentity)
                || !string.Equals(candidate.SenderIdentity.Trim(), local, StringComparison.Ordinal))
            {
                continue;
            }

            if (!IsServerConfirmed(candidate))
            {
                continue;
            }

            return candidate;
        }

        return null;
    }

    /// <summary>
    /// Returns <see langword="true"/> when submitting <paramref name="draftText"/> would leave
    /// <paramref name="target"/>'s trimmed body unchanged (ordinal comparison).
    /// </summary>
    public static bool IsNoOpEdit(ChatMessage target, string? draftText)
    {
        ArgumentNullException.ThrowIfNull(target);
        return string.Equals(
            (draftText ?? string.Empty).Trim(),
            (target.Body ?? string.Empty).Trim(),
            StringComparison.Ordinal);
    }

    /// <summary>
    /// Resolves Up-Arrow precedence: IME &gt; @mention autocomplete &gt; Up-Arrow quick edit &gt; normal caret movement.
    /// </summary>
    public static ComposerQuickEditKeyAction ResolveArrowUpAction(
        bool isImeComposing,
        bool isMentionPopoverOpen,
        bool isComposerEmpty,
        bool hasPendingAttachments,
        bool isReplying,
        bool isAlreadyEditing,
        bool hasEditableMessage)
    {
        if (isImeComposing
            || isMentionPopoverOpen
            || !isComposerEmpty
            || hasPendingAttachments
            || isReplying
            || isAlreadyEditing
            || !hasEditableMessage)
        {
            return ComposerQuickEditKeyAction.PassThrough;
        }

        return ComposerQuickEditKeyAction.EditLastMessage;
    }

    /// <summary>
    /// Resolves Escape precedence: IME &gt; @mention autocomplete &gt; cancel edit (keeps focus) &gt; pass-through.
    /// </summary>
    public static ComposerQuickEditKeyAction ResolveEscapeAction(
        bool isImeComposing,
        bool isMentionPopoverOpen,
        bool isEditingMessage)
    {
        if (isImeComposing || isMentionPopoverOpen || !isEditingMessage)
        {
            return ComposerQuickEditKeyAction.PassThrough;
        }

        return ComposerQuickEditKeyAction.CancelEdit;
    }

    /// <summary>Compares two optional mention identity lists using normalized ordinal equality.</summary>
    public static bool MentionsEqual(IReadOnlyList<string>? left, IReadOnlyList<string>? right)
    {
        IReadOnlyList<string> normLeft = MentionTokenizer.NormalizeMentionIdentities(left) ?? [];
        IReadOnlyList<string> normRight = MentionTokenizer.NormalizeMentionIdentities(right) ?? [];
        if (normLeft.Count != normRight.Count)
        {
            return false;
        }

        for (int i = 0; i < normLeft.Count; i++)
        {
            if (!string.Equals(normLeft[i], normRight[i], StringComparison.Ordinal))
            {
                return false;
            }
        }

        return true;
    }
}

/// <summary>Image/Live Photo attachment download variant matching <c>protocol/openapi.yaml</c>.</summary>
public enum AttachmentVariant
{
    Original = 0,
    Thumb = 1,
    LiveVideo = 2,
}

/// <summary>Upload limits, MIME allowlist, and ID validation helpers matching <c>protocol/openapi.yaml</c>.</summary>
public static class AttachmentUploadLimits
{
    public const int MaxUploadBytes = 10 * 1024 * 1024; // 10 MiB
    public const int MaxLiveVideoBytes = 15 * 1024 * 1024; // 15 MiB
    public const int MaxLiveVideoDurationMs = 6000;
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

    public static IReadOnlySet<string> AllowedLiveVideoMimeTypes { get; } =
        new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "video/mp4",
            "video/quicktime",
        };

    public static string ToWireName(this AttachmentVariant variant) => variant switch
    {
        AttachmentVariant.Thumb => "thumb",
        AttachmentVariant.LiveVideo => "live_video",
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

    public static bool IsAllowedLiveVideoMimeType(string? mimeType)
    {
        string normalized = NormalizeMimeType(mimeType);
        return normalized.Length > 0 && AllowedLiveVideoMimeTypes.Contains(normalized);
    }

    /// <summary>
    /// Validates MIME type strictly for the requested variant:
    /// <see cref="AttachmentVariant.LiveVideo"/> accepts only <c>video/mp4</c> and <c>video/quicktime</c>;
    /// image variants accept only <c>image/jpeg</c>, <c>image/png</c>, <c>image/gif</c>, and <c>image/webp</c>.
    /// SVG and HTML are always rejected.
    /// </summary>
    public static bool IsAllowedMimeType(string? mimeType, AttachmentVariant variant) =>
        variant == AttachmentVariant.LiveVideo
            ? IsAllowedLiveVideoMimeType(mimeType)
            : IsAllowedMimeType(mimeType);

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

/// <summary>Response payload from POST /api/v1/attachments and PUT /api/v1/attachments/{id}/live-video.</summary>
public sealed record AttachmentResponse(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("mime_type")] string MimeType,
    [property: JsonPropertyName("width")] int Width,
    [property: JsonPropertyName("height")] int Height,
    [property: JsonPropertyName("size_bytes")] long SizeBytes,
    [property: JsonPropertyName("url")] string Url,
    [property: JsonPropertyName("thumb_url")] string ThumbUrl,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("expires_at")] string? ExpiresAt = null,
    [property: JsonPropertyName("encrypted")] bool Encrypted = false,
    [property: JsonPropertyName("is_hdr")] bool IsHdr = false,
    [property: JsonPropertyName("hdr_format")] string? HdrFormat = null,
    [property: JsonPropertyName("media_kind")] string? MediaKind = null,
    [property: JsonPropertyName("live_video_mime_type")] string? LiveVideoMimeType = null,
    [property: JsonPropertyName("live_video_size_bytes")] long? LiveVideoSizeBytes = null,
    [property: JsonPropertyName("live_video_etag")] string? LiveVideoETag = null,
    [property: JsonPropertyName("live_video_duration_ms")] long? LiveVideoDurationMs = null,
    [property: JsonPropertyName("live_video_url")] string? LiveVideoUrl = null)
{
    [JsonIgnore]
    public bool IsHdrEnabled => !Encrypted && IsHdr;

    [JsonIgnore]
    public bool IsLivePhoto =>
        !Encrypted
        && (string.Equals(MediaKind, "live_photo", StringComparison.OrdinalIgnoreCase)
            || !string.IsNullOrWhiteSpace(LiveVideoUrl));
}

/// <summary>Result returned from GET /api/v1/attachments/{id}.</summary>
public sealed record AttachmentDownloadResult(
    bool IsNotModified,
    byte[]? Data = null,
    string? MimeType = null,
    string? ETag = null,
    bool IsPartialContent = false,
    string? ContentRange = null,
    string? AcceptRanges = null,
    long? TotalLength = null,
    bool IsExpired = false)
{
    public static AttachmentDownloadResult NotModified(string? eTag = null) =>
        new(IsNotModified: true, Data: null, MimeType: null, ETag: eTag);

    public static AttachmentDownloadResult FromData(
        byte[] data,
        string mimeType,
        string? eTag = null,
        string? acceptRanges = null) =>
        new(
            IsNotModified: false,
            Data: data,
            MimeType: mimeType,
            ETag: eTag,
            IsPartialContent: false,
            AcceptRanges: acceptRanges);

    public static AttachmentDownloadResult Partial(
        byte[] data,
        string mimeType,
        string? eTag = null,
        string? contentRange = null,
        string? acceptRanges = null,
        long? totalLength = null) =>
        new(
            IsNotModified: false,
            Data: data,
            MimeType: mimeType,
            ETag: eTag,
            IsPartialContent: true,
            ContentRange: contentRange,
            AcceptRanges: acceptRanges,
            TotalLength: totalLength);

    public static AttachmentDownloadResult Expired() =>
        new(IsNotModified: false, Data: null, MimeType: null, ETag: null, IsExpired: true);
}

/// <summary>Request payload for POST /api/v1/channels/{id}/messages or POST /api/v1/direct-messages/{identity}.</summary>
public sealed record CreateMessageRequest(
    [property: JsonPropertyName("client_msg_id")] string ClientMsgId,
    [property: JsonPropertyName("body")] string Body = "",
    [property: JsonPropertyName("format")] string Format = "plain",
    [property: JsonPropertyName("sender_identity"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? SenderIdentity = null,
    [property: JsonPropertyName("sender_display_name"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? SenderDisplayName = null,
    [property: JsonPropertyName("reply_to_id"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ReplyToId = null,
    [property: JsonPropertyName("attachment_ids"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyList<string>? AttachmentIds = null,
    [property: JsonPropertyName("mention_identities"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyList<string>? MentionIdentities = null,
    [property: JsonPropertyName("mention_all"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] bool MentionAll = false);

/// <summary>
/// Request payload for <c>PATCH /api/v1/channels/{id}/messages/{messageId}</c>
/// or <c>PATCH /api/v1/direct-messages/{identity}/messages/{messageId}</c>.
/// Optional fields serialize only when non-null so omitted fields preserve server state,
/// while an explicit empty <c>[]</c> for <see cref="MentionIdentities"/> clears mentions.
/// </summary>
public sealed record UpdateMessageRequest(
    [property: JsonPropertyName("body")] string Body,
    [property: JsonPropertyName("format"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Format = null,
    [property: JsonPropertyName("mention_identities"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyList<string>? MentionIdentities = null,
    [property: JsonPropertyName("mention_all"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? MentionAll = null);

/// <summary>Aggregated emoji reaction summary attached to a message matching <c>protocol/openapi.yaml</c>.</summary>
public sealed record MessageReactionSummary(
    [property: JsonPropertyName("emoji")] string Emoji,
    [property: JsonPropertyName("count")] int Count,
    [property: JsonPropertyName("reacted_by_me")] bool ReactedByMe = false);

/// <summary>Response payload from <c>PUT</c>/<c>DELETE .../reactions/{emoji}</c> matching <c>protocol/openapi.yaml</c>.</summary>
public sealed record MessageReactionResponse(
    [property: JsonPropertyName("message_id")] string MessageId,
    [property: JsonPropertyName("scope")] string Scope,
    [property: JsonPropertyName("emoji")] string Emoji,
    [property: JsonPropertyName("count")] int Count,
    [property: JsonPropertyName("action")] string Action,
    [property: JsonPropertyName("changed")] bool Changed,
    [property: JsonPropertyName("reactions")] IReadOnlyList<MessageReactionSummary> Reactions,
    [property: JsonPropertyName("channel_id"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ChannelId = null);

/// <summary>Reaction update payload carried on <c>message_reactions_updated</c> SSE events.</summary>
public sealed record MessageReactionsUpdatedPayload(
    [property: JsonPropertyName("message_id")] string MessageId,
    [property: JsonPropertyName("scope")] string Scope,
    [property: JsonPropertyName("emoji")] string Emoji,
    [property: JsonPropertyName("count")] int Count,
    [property: JsonPropertyName("actor")] string Actor,
    [property: JsonPropertyName("action")] string Action,
    [property: JsonPropertyName("updated_at")] string UpdatedAt,
    [property: JsonPropertyName("channel_id"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ChannelId = null,
    [property: JsonPropertyName("peer_identity"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? PeerIdentity = null);

/// <summary>Response payload from <c>DELETE .../messages/{messageId}</c> matching <c>protocol/openapi.yaml</c>.</summary>
public sealed record MessageDeleteResponse(
    [property: JsonPropertyName("message")] MessageDto Message,
    [property: JsonPropertyName("deleted")] bool Deleted,
    [property: JsonPropertyName("already_deleted")] bool AlreadyDeleted);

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
    [property: JsonPropertyName("attachment_ids")] IReadOnlyList<string>? AttachmentIds = null,
    [property: JsonPropertyName("mention_identities"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyList<string>? MentionIdentities = null,
    [property: JsonPropertyName("mention_all"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)] bool MentionAll = false,
    [property: JsonPropertyName("edited_at"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? EditedAt = null,
    [property: JsonPropertyName("deleted_at"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? DeletedAt = null,
    [property: JsonPropertyName("reactions"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyList<MessageReactionSummary>? Reactions = null)
{
    public override string ToString()
    {
        if (string.Equals(Scope, "direct", StringComparison.OrdinalIgnoreCase))
        {
            return $"MessageDto {{ Scope = direct, Seq = {Seq}, HasBody = {!string.IsNullOrEmpty(Body)}, Attachments = {AttachmentIds?.Count ?? 0}, Edited = {EditedAt is not null}, Deleted = {DeletedAt is not null} }}";
        }

        return $"MessageDto {{ Id = {Id}, Seq = {Seq}, Scope = {Scope}, ChannelId = {ChannelId}, Mentions = {MentionIdentities?.Count ?? 0}, MentionAll = {MentionAll}, Edited = {EditedAt is not null}, Deleted = {DeletedAt is not null} }}";
    }
}

/// <summary>
/// Summary of a caller's direct-message thread with a peer matching <c>protocol/openapi.yaml</c>.
/// Overrides <see cref="ToString"/> to redact peer identity, preview, and message identifiers.
/// </summary>
public sealed record DirectConversation(
    [property: JsonPropertyName("peer_identity")] string PeerIdentity,
    [property: JsonPropertyName("last_message_id")] string LastMessageId,
    [property: JsonPropertyName("last_message_seq")] long LastMessageSeq,
    [property: JsonPropertyName("last_message_preview")] string LastMessagePreview,
    [property: JsonPropertyName("last_message_sender_identity")] string LastMessageSenderIdentity,
    [property: JsonPropertyName("last_message_at")] string LastMessageAt,
    [property: JsonPropertyName("unread_count")] int UnreadCount,
    [property: JsonPropertyName("peer_display_name"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? PeerDisplayName = null,
    [property: JsonPropertyName("peer_has_avatar"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? PeerHasAvatar = null,
    [property: JsonPropertyName("peer_avatar_etag"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? PeerAvatarETag = null)
{
    public override string ToString() =>
        $"DirectConversation {{ LastMessageSeq = {LastMessageSeq}, UnreadCount = {UnreadCount}, HasAvatar = {PeerHasAvatar?.ToString() ?? "null"} }}";
}

/// <summary>
/// Response payload from <c>GET /api/v1/direct-messages</c> matching <c>protocol/openapi.yaml</c>.
/// Overrides <see cref="ToString"/> to avoid leaking conversation details.
/// </summary>
public sealed record DirectConversationListResponse(
    [property: JsonPropertyName("conversations")] IReadOnlyList<DirectConversation> Conversations)
{
    public override string ToString() =>
        $"DirectConversationListResponse {{ Count = {Conversations?.Count ?? 0} }}";
}

/// <summary>Response payload from POST /api/v1/channels/{id}/messages.</summary>
public sealed record MessageMutationResponse(
    [property: JsonPropertyName("message")] MessageDto Message,
    [property: JsonPropertyName("deduplicated")] bool Deduplicated);

/// <summary>Response payload from GET /api/v1/channels/{id}/messages.</summary>
public sealed record MessageListResponse(
    [property: JsonPropertyName("messages")] IReadOnlyList<MessageDto> Messages,
    [property: JsonPropertyName("has_more")] bool HasMore,
    [property: JsonPropertyName("next_cursor")] string? NextCursor = null,
    [property: JsonPropertyName("read_cursor")] ReadCursor? ReadCursor = null,
    [property: JsonPropertyName("read_cursors")] IReadOnlyList<ReadCursor>? ReadCursors = null);

/// <summary>Persisted channel read cursor matching <c>protocol/openapi.yaml</c>.</summary>
public sealed record ReadCursor(
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("channel_id")] string ChannelId,
    [property: JsonPropertyName("last_read_message_id")] string LastReadMessageId,
    [property: JsonPropertyName("unread_count")] int UnreadCount,
    [property: JsonPropertyName("updated_at")] string UpdatedAt,
    [property: JsonPropertyName("last_read_seq")] ulong? LastReadSeq = null,
    [property: JsonPropertyName("display_name")] string? DisplayName = null,
    [property: JsonPropertyName("has_avatar")] bool? HasAvatar = null,
    [property: JsonPropertyName("avatar_etag")] string? AvatarETag = null);

/// <summary>Caller's own DM read cursor matching <c>protocol/openapi.yaml</c>.</summary>
public sealed record DirectReadCursor(
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("peer_identity")] string PeerIdentity,
    [property: JsonPropertyName("last_read_message_id")] string LastReadMessageId,
    [property: JsonPropertyName("unread_count")] int UnreadCount,
    [property: JsonPropertyName("last_read_seq")] ulong? LastReadSeq = null,
    [property: JsonPropertyName("updated_at")] string? UpdatedAt = null);

/// <summary>
/// DM peer's read receipt matching <c>protocol/openapi.yaml</c>.
/// Intentionally omits <c>unread_count</c> to enforce the server privacy contract.
/// </summary>
public sealed record PeerReadReceipt(
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("last_read_message_id")] string LastReadMessageId,
    [property: JsonPropertyName("last_read_seq")] ulong? LastReadSeq = null,
    [property: JsonPropertyName("updated_at")] string? UpdatedAt = null,
    [property: JsonPropertyName("display_name")] string? DisplayName = null,
    [property: JsonPropertyName("has_avatar")] bool? HasAvatar = null,
    [property: JsonPropertyName("avatar_etag")] string? AvatarETag = null);

/// <summary>Response payload from GET /api/v1/channels/{id}/read-cursors.</summary>
public sealed record ChannelReadCursorsResponse(
    [property: JsonPropertyName("channel_id")] string ChannelId,
    [property: JsonPropertyName("read_cursors")] IReadOnlyList<ReadCursor> ReadCursors,
    [property: JsonPropertyName("total_readers")] int TotalReaders);

/// <summary>Response payload from GET/PUT /api/v1/direct-messages/{identity}/read-cursor.</summary>
public sealed record DirectReadCursorResponse(
    [property: JsonPropertyName("peer_identity")] string PeerIdentity,
    [property: JsonPropertyName("self_cursor")] DirectReadCursor SelfCursor,
    [property: JsonPropertyName("peer_cursor")] PeerReadReceipt? PeerCursor = null);

/// <summary>Response payload from GET /api/v1/direct-messages/{identity}.</summary>
public sealed record DirectMessageListResponse(
    [property: JsonPropertyName("messages")] IReadOnlyList<MessageDto> Messages,
    [property: JsonPropertyName("has_more")] bool HasMore,
    [property: JsonPropertyName("next_cursor")] string? NextCursor = null,
    [property: JsonPropertyName("self_cursor")] DirectReadCursor? SelfCursor = null,
    [property: JsonPropertyName("peer_cursor")] PeerReadReceipt? PeerCursor = null);

/// <summary>Request payload for PUT channel/direct read-cursor endpoints.</summary>
public sealed record SetReadCursorRequest(
    [property: JsonPropertyName("last_read_message_id")] string LastReadMessageId,
    [property: JsonPropertyName("identity"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Identity = null);

/// <summary>
/// Payload emitted inside <c>read_cursor_updated</c> SSE events.
/// Intentionally omits <c>unread_count</c> so private badge counts are never broadcast.
/// </summary>
public sealed record ReadCursorUpdatedPayload(
    [property: JsonPropertyName("scope")] string Scope,
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("last_read_message_id")] string LastReadMessageId,
    [property: JsonPropertyName("updated_at")] string UpdatedAt,
    [property: JsonPropertyName("channel_id")] string? ChannelId = null,
    [property: JsonPropertyName("peer_identity")] string? PeerIdentity = null,
    [property: JsonPropertyName("last_read_seq")] ulong? LastReadSeq = null,
    [property: JsonPropertyName("display_name")] string? DisplayName = null,
    [property: JsonPropertyName("has_avatar")] bool? HasAvatar = null,
    [property: JsonPropertyName("avatar_etag")] string? AvatarETag = null);

/// <summary>Optional request body for channel or direct typing indicator endpoints.</summary>
public sealed record SetTypingRequest(
    [property: JsonPropertyName("is_typing"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? IsTyping = null);

/// <summary>Response payload echoed by channel or direct typing indicator endpoints.</summary>
public sealed record TypingStatusResponse(
    [property: JsonPropertyName("scope")] string Scope,
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("is_typing")] bool IsTyping,
    [property: JsonPropertyName("channel_id")] string? ChannelId = null,
    [property: JsonPropertyName("peer_identity")] string? PeerIdentity = null,
    [property: JsonPropertyName("expires_at")] string? ExpiresAt = null);

/// <summary>
/// Ephemeral payload emitted inside <c>typing_updated</c> SSE events for both
/// <c>channel</c> and <c>direct</c> scopes. Never persisted, buffered, or logged for DMs.
/// </summary>
public sealed record TypingUpdatedPayload(
    [property: JsonPropertyName("scope")] string Scope,
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("is_typing")] bool IsTyping,
    [property: JsonPropertyName("updated_at")] string UpdatedAt,
    [property: JsonPropertyName("channel_id")] string? ChannelId = null,
    [property: JsonPropertyName("peer_identity")] string? PeerIdentity = null,
    [property: JsonPropertyName("expires_at")] string? ExpiresAt = null,
    [property: JsonPropertyName("display_name")] string? DisplayName = null,
    [property: JsonPropertyName("has_avatar")] bool? HasAvatar = null,
    [property: JsonPropertyName("avatar_etag")] string? AvatarETag = null);

/// <summary>
/// Resolved reader entry displayed in watermark avatar stacks, inline summaries,
/// and the Reader Inspector flyout. Parity with Apple <c>MumboMessageReader</c>.
/// </summary>
public sealed record MessageReader(
    string Identity,
    string DisplayName,
    bool? HasAvatar,
    string? AvatarETag,
    string? ReadAt,
    DateTimeOffset? ReadAtUtc,
    string LastReadMessageId,
    ulong? LastReadSeq);

/// <summary>Channel participant who has not yet read a given message.</summary>
public sealed record UnreadChannelParticipant(
    string Identity,
    string DisplayName);

/// <summary>
/// Merged optional reader profile metadata preserving non-null fields from older/partial payloads.
/// </summary>
public readonly record struct MergedReaderMetadata(
    string? DisplayName,
    bool? HasAvatar,
    string? AvatarETag);

/// <summary>
/// Pure, offline-testable data model for the Reader Inspector flyout.
/// Parity with Apple <c>MumboReaderInspectorModel</c>.
/// </summary>
public sealed record ReaderInspectorModel(
    IReadOnlyList<MessageReader> Readers,
    IReadOnlyList<UnreadChannelParticipant> UnreadParticipants,
    bool IsDirectMessage)
{
    public bool IsEmpty => Readers.Count == 0;

    public static ReaderInspectorModel Empty(bool isDirectMessage = false) =>
        new([], [], isDirectMessage);

    public static ReaderInspectorModel Build(
        ChatMessage message,
        bool isDirectMessage = false,
        IEnumerable<ReadCursor>? channelReadCursors = null,
        PeerReadReceipt? directPeerReceipt = null,
        string? directPeerDisplayName = null,
        IEnumerable<ParticipantState>? channelParticipants = null,
        IEnumerable<PresenceParticipant>? presenceParticipants = null,
        string? localIdentity = null,
        IReadOnlyDictionary<string, string>? socialAliases = null,
        IReadOnlyDictionary<string, string>? historySenderNames = null)
    {
        ArgumentNullException.ThrowIfNull(message);

        string senderId = message.SenderIdentity?.Trim() ?? string.Empty;
        string? localId = ReadReceiptPolicy.NonEmptyTrimmed(localIdentity);
        string serverMsgId = ReadReceiptPolicy.NonEmptyTrimmed(message.Id) ?? string.Empty;
        ulong? msgSeq = message.Seq is > 0 ? (ulong)message.Seq.Value : null;

        if (isDirectMessage)
        {
            if (serverMsgId.Length == 0
                || directPeerReceipt is null
                || !ReadReceiptPolicy.IsMessageReadByPeer(directPeerReceipt, serverMsgId, msgSeq))
            {
                return Empty(isDirectMessage: true);
            }

            string peerId = directPeerReceipt.Identity?.Trim() ?? string.Empty;
            string displayName = ReadReceiptPolicy.ResolveReaderDisplayName(
                identity: peerId,
                cursorDisplayName: ReadReceiptPolicy.NonEmptyTrimmed(directPeerReceipt.DisplayName) ?? directPeerDisplayName,
                socialAliases: socialAliases,
                presenceParticipants: presenceParticipants,
                channelParticipants: channelParticipants,
                historySenderNames: historySenderNames);
            string? readAt = ReadReceiptPolicy.NonEmptyTrimmed(directPeerReceipt.UpdatedAt);
            var reader = new MessageReader(
                Identity: peerId,
                DisplayName: displayName,
                HasAvatar: directPeerReceipt.HasAvatar,
                AvatarETag: directPeerReceipt.HasAvatar == false
                    ? null
                    : ReadReceiptPolicy.NonEmptyTrimmed(directPeerReceipt.AvatarETag),
                ReadAt: readAt,
                ReadAtUtc: ReadReceiptPolicy.ParseIso8601Timestamp(readAt),
                LastReadMessageId: directPeerReceipt.LastReadMessageId,
                LastReadSeq: directPeerReceipt.LastReadSeq);
            return new ReaderInspectorModel(
                Readers: [reader],
                UnreadParticipants: [],
                IsDirectMessage: true);
        }

        IReadOnlyList<MessageReader> readers = serverMsgId.Length == 0
            ? []
            : ReadReceiptPolicy.ReadersForMessage(
                cursors: channelReadCursors,
                messageId: serverMsgId,
                messageSeq: msgSeq,
                excludingIdentity: senderId,
                socialAliases: socialAliases,
                presenceParticipants: presenceParticipants,
                channelParticipants: channelParticipants,
                historySenderNames: historySenderNames);

        var readerIds = new HashSet<string>(readers.Select(r => r.Identity), StringComparer.Ordinal);
        var seenUnread = new HashSet<string>(StringComparer.Ordinal);
        var unread = new List<UnreadChannelParticipant>();

        if (channelParticipants is not null)
        {
            foreach (ParticipantState participant in channelParticipants)
            {
                string? pid = ReadReceiptPolicy.NonEmptyTrimmed(participant.Identity);
                if (pid is null || string.Equals(pid, senderId, StringComparison.Ordinal))
                {
                    continue;
                }

                if (localId is not null
                    && string.Equals(senderId, localId, StringComparison.Ordinal)
                    && string.Equals(pid, localId, StringComparison.Ordinal))
                {
                    continue;
                }

                if (readerIds.Contains(pid) || !seenUnread.Add(pid))
                {
                    continue;
                }

                string resolvedName = ReadReceiptPolicy.ResolveReaderDisplayName(
                    identity: pid,
                    cursorDisplayName: null,
                    socialAliases: socialAliases,
                    presenceParticipants: presenceParticipants,
                    channelParticipants: channelParticipants,
                    historySenderNames: historySenderNames);
                unread.Add(new UnreadChannelParticipant(pid, resolvedName));
            }
        }

        unread.Sort(static (lhs, rhs) =>
        {
            int ci = string.Compare(lhs.DisplayName, rhs.DisplayName, StringComparison.OrdinalIgnoreCase);
            if (ci != 0)
            {
                return ci;
            }

            int cs = string.Compare(lhs.DisplayName, rhs.DisplayName, StringComparison.Ordinal);
            if (cs != 0)
            {
                return cs;
            }

            return string.Compare(lhs.Identity, rhs.Identity, StringComparison.Ordinal);
        });

        return new ReaderInspectorModel(
            Readers: readers,
            UnreadParticipants: unread,
            IsDirectMessage: false);
    }
}

/// <summary>
/// Pure read-receipt policy helpers enforcing monotonic cursor advancement,
/// fail-closed DM privacy isolation, and reader-count calculation.
/// Parity with Apple <c>MumboReadReceiptPolicy</c>.
/// </summary>
public static class ReadReceiptPolicy
{
    /// <summary>
    /// Fail-closed check for <c>scope == "direct"</c> SSE <c>read_cursor_updated</c> payloads.
    /// Rejects any event when <paramref name="localIdentity"/> is missing/empty or is neither
    /// <c>identity</c> nor <c>peer_identity</c>, or when <c>identity == peer_identity</c>.
    /// </summary>
    public static bool IsAuthorizedDirectEvent(ReadCursorUpdatedPayload? payload, string? localIdentity)
    {
        if (payload is null
            || !string.Equals(payload.Scope, "direct", StringComparison.Ordinal)
            || string.IsNullOrWhiteSpace(localIdentity))
        {
            return false;
        }

        string local = localIdentity.Trim();
        string reader = payload.Identity?.Trim() ?? string.Empty;
        string peer = payload.PeerIdentity?.Trim() ?? string.Empty;
        if (reader.Length == 0 || peer.Length == 0 || string.Equals(reader, peer, StringComparison.Ordinal))
        {
            return false;
        }

        return string.Equals(local, reader, StringComparison.Ordinal)
            || string.Equals(local, peer, StringComparison.Ordinal);
    }

    /// <summary>
    /// Fail-closed check for ephemeral <c>direct_message_created</c> SSE payloads.
    /// Rejects any message unless <c>scope == "direct"</c>, sender/recipient/local identities
    /// are non-empty, <c>sender != recipient</c>, and <paramref name="localIdentity"/> matches
    /// either <c>sender_identity</c> or <c>recipient_identity</c>.
    /// </summary>
    public static bool IsAuthorizedDirectMessageEvent(MessageDto? msg, string? localIdentity)
    {
        if (msg is null
            || !string.Equals(msg.Scope, "direct", StringComparison.Ordinal)
            || string.IsNullOrWhiteSpace(localIdentity))
        {
            return false;
        }

        string local = localIdentity.Trim();
        string sender = msg.SenderIdentity?.Trim() ?? string.Empty;
        string recipient = msg.RecipientIdentity?.Trim() ?? string.Empty;
        if (sender.Length == 0 || recipient.Length == 0 || string.Equals(sender, recipient, StringComparison.Ordinal))
        {
            return false;
        }

        return string.Equals(local, sender, StringComparison.Ordinal)
            || string.Equals(local, recipient, StringComparison.Ordinal);
    }

    /// <summary>Returns <see langword="true"/> when the candidate strictly advances past the current cursor.</summary>
    public static bool ShouldAdvance(
        string? currentMessageId,
        ulong? currentSeq,
        string? candidateMessageId,
        ulong? candidateSeq)
    {
        string trimmedCandidate = candidateMessageId?.Trim() ?? string.Empty;
        if (trimmedCandidate.Length == 0)
        {
            return false;
        }

        string trimmedCurrent = currentMessageId?.Trim() ?? string.Empty;
        if (trimmedCurrent.Length == 0)
        {
            return true;
        }

        if (currentSeq is ulong curSeq && candidateSeq is ulong candSeq)
        {
            return candSeq > curSeq;
        }

        if (currentSeq is null && candidateSeq is ulong positiveCandSeq && positiveCandSeq > 0)
        {
            return true;
        }

        // Never regress when currentSeq is known and candidate omits sequence metadata.
        if (currentSeq is not null && candidateSeq is null)
        {
            return false;
        }

        return !string.Equals(trimmedCandidate, trimmedCurrent, StringComparison.Ordinal)
            && candidateSeq is null;
    }

    /// <summary>Returns <see langword="true"/> when a cursor covers the specified message.</summary>
    public static bool CursorCoversMessage(
        string? cursorMessageId,
        ulong? cursorSeq,
        string? messageId,
        ulong? messageSeq)
    {
        if (string.IsNullOrEmpty(cursorMessageId) || string.IsNullOrEmpty(messageId))
        {
            return false;
        }

        if (string.Equals(cursorMessageId, messageId, StringComparison.Ordinal))
        {
            return true;
        }

        if (cursorSeq is ulong curSeq && curSeq > 0 && messageSeq is ulong msgSeq && msgSeq > 0)
        {
            return curSeq >= msgSeq;
        }

        return false;
    }

    /// <summary>Counts distinct non-self readers whose cursor covers the given channel message.</summary>
    public static int ChannelReaderCount(
        IEnumerable<ReadCursor>? cursors,
        string? messageId,
        ulong? messageSeq,
        string? excludingIdentity)
    {
        if (cursors is null || string.IsNullOrEmpty(messageId))
        {
            return 0;
        }

        string excluded = excludingIdentity?.Trim() ?? string.Empty;
        var readers = new HashSet<string>(StringComparer.Ordinal);
        foreach (ReadCursor cursor in cursors)
        {
            string reader = cursor.Identity?.Trim() ?? string.Empty;
            if (reader.Length == 0
                || (excluded.Length > 0 && string.Equals(reader, excluded, StringComparison.Ordinal)))
            {
                continue;
            }

            if (CursorCoversMessage(cursor.LastReadMessageId, cursor.LastReadSeq, messageId, messageSeq))
            {
                readers.Add(reader);
            }
        }

        return readers.Count;
    }

    /// <summary>Returns <see langword="true"/> when a DM peer receipt covers the given outgoing DM message.</summary>
    public static bool IsMessageReadByPeer(
        PeerReadReceipt? receipt,
        string? messageId,
        ulong? messageSeq)
    {
        if (receipt is null)
        {
            return false;
        }

        return CursorCoversMessage(receipt.LastReadMessageId, receipt.LastReadSeq, messageId, messageSeq);
    }

    /// <summary>Trims a string and returns <see langword="null"/> when empty or whitespace.</summary>
    public static string? NonEmptyTrimmed(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return null;
        }

        return raw.Trim();
    }

    /// <summary>Parses an ISO-8601 timestamp string to UTC <see cref="DateTimeOffset"/>, or <see langword="null"/>.</summary>
    public static DateTimeOffset? ParseIso8601Timestamp(string? raw)
    {
        string? trimmed = NonEmptyTrimmed(raw);
        if (trimmed is null)
        {
            return null;
        }

        if (DateTimeOffset.TryParse(
                trimmed,
                System.Globalization.CultureInfo.InvariantCulture,
                System.Globalization.DateTimeStyles.RoundtripKind,
                out DateTimeOffset parsed))
        {
            return parsed.ToUniversalTime();
        }

        return null;
    }

    /// <summary>Returns <see langword="true"/> when <paramref name="candidate"/> represents a strictly newer timestamp than <paramref name="current"/>.</summary>
    public static bool IsNewerTimestamp(string? candidate, string? current)
    {
        string? cand = NonEmptyTrimmed(candidate);
        if (cand is null)
        {
            return false;
        }

        string? cur = NonEmptyTrimmed(current);
        if (cur is null)
        {
            return true;
        }

        DateTimeOffset? candDate = ParseIso8601Timestamp(cand);
        DateTimeOffset? curDate = ParseIso8601Timestamp(cur);
        if (candDate is DateTimeOffset cd && curDate is DateTimeOffset curd)
        {
            return cd > curd;
        }

        if (candDate is not null && curDate is null)
        {
            return true;
        }

        if (candDate is null && curDate is not null)
        {
            return false;
        }

        return string.Compare(cand, cur, StringComparison.Ordinal) > 0;
    }

    /// <summary>
    /// Merges optional reader profile metadata without clobbering existing non-null fields
    /// when omitted by an older server or partial SSE payload.
    /// Explicitly clears <c>AvatarETag</c> when <paramref name="incomingHasAvatar"/> is <see langword="false"/>.
    /// </summary>
    public static MergedReaderMetadata MergeReaderMetadata(
        string? existingDisplayName,
        bool? existingHasAvatar,
        string? existingAvatarETag,
        string? incomingDisplayName,
        bool? incomingHasAvatar,
        string? incomingAvatarETag)
    {
        string? displayName = NonEmptyTrimmed(incomingDisplayName) ?? NonEmptyTrimmed(existingDisplayName);
        bool? hasAvatar = incomingHasAvatar ?? existingHasAvatar;
        string? avatarETag;
        if (incomingHasAvatar == false)
        {
            avatarETag = null;
        }
        else if (hasAvatar == false)
        {
            avatarETag = null;
        }
        else
        {
            avatarETag = NonEmptyTrimmed(incomingAvatarETag) ?? NonEmptyTrimmed(existingAvatarETag);
        }

        return new MergedReaderMetadata(displayName, hasAvatar, avatarETag);
    }

    /// <summary>
    /// Resolves a reader's display label using the exact 5-step fallback chain:
    /// 1. Local social alias
    /// 2. <paramref name="cursorDisplayName"/>
    /// 3. Live presence display name (<paramref name="presenceParticipants"/> then <paramref name="channelParticipants"/>)
    /// 4. History message sender display name
    /// 5. Raw <paramref name="identity"/>
    /// </summary>
    public static string ResolveReaderDisplayName(
        string? identity,
        string? cursorDisplayName = null,
        IReadOnlyDictionary<string, string>? socialAliases = null,
        IEnumerable<PresenceParticipant>? presenceParticipants = null,
        IEnumerable<ParticipantState>? channelParticipants = null,
        IReadOnlyDictionary<string, string>? historySenderNames = null)
    {
        string trimmedId = identity?.Trim() ?? string.Empty;
        if (trimmedId.Length == 0)
        {
            return string.Empty;
        }

        if (socialAliases is not null
            && socialAliases.TryGetValue(trimmedId, out string? rawAlias)
            && NonEmptyTrimmed(rawAlias) is string alias)
        {
            return alias;
        }

        if (NonEmptyTrimmed(cursorDisplayName) is string cursorName)
        {
            return cursorName;
        }

        if (presenceParticipants is not null)
        {
            foreach (PresenceParticipant p in presenceParticipants)
            {
                if (string.Equals(p.Identity?.Trim(), trimmedId, StringComparison.Ordinal)
                    && NonEmptyTrimmed(p.DisplayName) is string presenceName)
                {
                    return presenceName;
                }
            }
        }

        if (channelParticipants is not null)
        {
            foreach (ParticipantState p in channelParticipants)
            {
                if (string.Equals(p.Identity?.Trim(), trimmedId, StringComparison.Ordinal)
                    && NonEmptyTrimmed(p.DisplayName) is string participantName)
                {
                    return participantName;
                }
            }
        }

        if (historySenderNames is not null
            && historySenderNames.TryGetValue(trimmedId, out string? rawHistory)
            && NonEmptyTrimmed(rawHistory) is string historyName)
        {
            return historyName;
        }

        return trimmedId;
    }

    /// <summary>
    /// Builds a lookup of non-empty history sender display names keyed by trimmed identity.
    /// Later messages take precedence so renamed senders reflect their most recent name.
    /// </summary>
    public static Dictionary<string, string> BuildHistorySenderNames(IEnumerable<ChatMessage>? messages)
    {
        var result = new Dictionary<string, string>(StringComparer.Ordinal);
        if (messages is null)
        {
            return result;
        }

        foreach (ChatMessage message in messages)
        {
            if (message.IsSystem)
            {
                continue;
            }

            string? id = NonEmptyTrimmed(message.SenderIdentity);
            string? name = NonEmptyTrimmed(message.SenderDisplayName);
            if (id is not null && name is not null)
            {
                result[id] = name;
            }
        }

        return result;
    }

    /// <summary>
    /// Deterministic reader sort order matching Apple:
    /// <c>updated_at DESC -&gt; display_name ASC (case-insensitive, ordinal tie-break) -&gt; identity ASC</c>.
    /// </summary>
    public static int CompareReaders(MessageReader lhs, MessageReader rhs)
    {
        ArgumentNullException.ThrowIfNull(lhs);
        ArgumentNullException.ThrowIfNull(rhs);

        if (lhs.ReadAtUtc is DateTimeOffset lDate && rhs.ReadAtUtc is DateTimeOffset rDate && lDate != rDate)
        {
            return rDate.CompareTo(lDate);
        }

        if (lhs.ReadAtUtc is not null && rhs.ReadAtUtc is null)
        {
            return -1;
        }

        if (lhs.ReadAtUtc is null && rhs.ReadAtUtc is not null)
        {
            return 1;
        }

        if (IsNewerTimestamp(lhs.ReadAt, rhs.ReadAt))
        {
            return -1;
        }

        if (IsNewerTimestamp(rhs.ReadAt, lhs.ReadAt))
        {
            return 1;
        }

        int ci = string.Compare(lhs.DisplayName, rhs.DisplayName, StringComparison.OrdinalIgnoreCase);
        if (ci != 0)
        {
            return ci;
        }

        int cs = string.Compare(lhs.DisplayName, rhs.DisplayName, StringComparison.Ordinal);
        if (cs != 0)
        {
            return cs;
        }

        return string.Compare(lhs.Identity, rhs.Identity, StringComparison.Ordinal);
    }

    /// <summary>
    /// Returns distinct non-excluded readers whose cursor covers <paramref name="messageId"/> / <paramref name="messageSeq"/>,
    /// sorted deterministically via <see cref="CompareReaders"/>.
    /// </summary>
    public static IReadOnlyList<MessageReader> ReadersForMessage(
        IEnumerable<ReadCursor>? cursors,
        string? messageId,
        ulong? messageSeq,
        string? excludingIdentity = null,
        IReadOnlyDictionary<string, string>? socialAliases = null,
        IEnumerable<PresenceParticipant>? presenceParticipants = null,
        IEnumerable<ParticipantState>? channelParticipants = null,
        IReadOnlyDictionary<string, string>? historySenderNames = null)
    {
        string? msgId = NonEmptyTrimmed(messageId);
        if (cursors is null || msgId is null)
        {
            return [];
        }

        string? excluded = NonEmptyTrimmed(excludingIdentity);
        var presenceList = presenceParticipants as IReadOnlyList<PresenceParticipant> ?? presenceParticipants?.ToList();
        var participantList = channelParticipants as IReadOnlyList<ParticipantState> ?? channelParticipants?.ToList();
        var byIdentity = new Dictionary<string, MessageReader>(StringComparer.Ordinal);

        foreach (ReadCursor cursor in cursors)
        {
            string? readerId = NonEmptyTrimmed(cursor.Identity);
            if (readerId is null || string.Equals(readerId, excluded, StringComparison.Ordinal))
            {
                continue;
            }

            if (!CursorCoversMessage(cursor.LastReadMessageId, cursor.LastReadSeq, msgId, messageSeq))
            {
                continue;
            }

            string resolvedName = ResolveReaderDisplayName(
                identity: readerId,
                cursorDisplayName: cursor.DisplayName,
                socialAliases: socialAliases,
                presenceParticipants: presenceList,
                channelParticipants: participantList,
                historySenderNames: historySenderNames);
            string? readAt = NonEmptyTrimmed(cursor.UpdatedAt);
            var candidate = new MessageReader(
                Identity: readerId,
                DisplayName: resolvedName,
                HasAvatar: cursor.HasAvatar,
                AvatarETag: cursor.HasAvatar == false ? null : NonEmptyTrimmed(cursor.AvatarETag),
                ReadAt: readAt,
                ReadAtUtc: ParseIso8601Timestamp(readAt),
                LastReadMessageId: cursor.LastReadMessageId,
                LastReadSeq: cursor.LastReadSeq);

            if (byIdentity.TryGetValue(readerId, out MessageReader? existing))
            {
                bool isFresher = ShouldAdvance(
                    existing.LastReadMessageId,
                    existing.LastReadSeq,
                    candidate.LastReadMessageId,
                    candidate.LastReadSeq)
                    || (string.Equals(candidate.LastReadMessageId, existing.LastReadMessageId, StringComparison.Ordinal)
                        && IsNewerTimestamp(candidate.ReadAt, existing.ReadAt));
                if (isFresher)
                {
                    MergedReaderMetadata mergedMeta = MergeReaderMetadata(
                        existing.DisplayName,
                        existing.HasAvatar,
                        existing.AvatarETag,
                        candidate.DisplayName,
                        candidate.HasAvatar,
                        candidate.AvatarETag);
                    byIdentity[readerId] = candidate with
                    {
                        DisplayName = mergedMeta.DisplayName ?? candidate.DisplayName,
                        HasAvatar = mergedMeta.HasAvatar,
                        AvatarETag = mergedMeta.AvatarETag,
                    };
                }
            }
            else
            {
                byIdentity[readerId] = candidate;
            }
        }

        if (byIdentity.Count == 0)
        {
            return [];
        }

        var result = byIdentity.Values.ToList();
        result.Sort(CompareReaders);
        return result;
    }

    /// <summary>
    /// Maps each non-excluded reader to the latest visible non-system, sent message they did NOT author
    /// whose <c>(id, seq)</c> is covered by their cursor, keyed by message ID.
    /// </summary>
    public static IReadOnlyDictionary<string, IReadOnlyList<MessageReader>> WatermarkReadersByMessage(
        IReadOnlyList<ChatMessage>? messages,
        IEnumerable<ReadCursor>? cursors,
        string? excludingIdentity = null,
        IReadOnlyDictionary<string, string>? socialAliases = null,
        IEnumerable<PresenceParticipant>? presenceParticipants = null,
        IEnumerable<ParticipantState>? channelParticipants = null,
        IReadOnlyDictionary<string, string>? historySenderNames = null)
    {
        if (messages is null || messages.Count == 0 || cursors is null)
        {
            return new Dictionary<string, IReadOnlyList<MessageReader>>(StringComparer.Ordinal);
        }

        var candidateMessages = new List<ChatMessage>(messages.Count);
        foreach (ChatMessage msg in messages)
        {
            if (!msg.IsSystem && NonEmptyTrimmed(msg.Id) is not null)
            {
                candidateMessages.Add(msg);
            }
        }

        if (candidateMessages.Count == 0)
        {
            return new Dictionary<string, IReadOnlyList<MessageReader>>(StringComparer.Ordinal);
        }

        string? excluded = NonEmptyTrimmed(excludingIdentity);
        IReadOnlyDictionary<string, string> resolvedHistory = historySenderNames ?? BuildHistorySenderNames(messages);
        var presenceList = presenceParticipants as IReadOnlyList<PresenceParticipant> ?? presenceParticipants?.ToList();
        var participantList = channelParticipants as IReadOnlyList<ParticipantState> ?? channelParticipants?.ToList();

        var latestCursorByReader = new Dictionary<string, ReadCursor>(StringComparer.Ordinal);
        foreach (ReadCursor cursor in cursors)
        {
            string? readerId = NonEmptyTrimmed(cursor.Identity);
            if (readerId is null || string.Equals(readerId, excluded, StringComparison.Ordinal))
            {
                continue;
            }

            if (NonEmptyTrimmed(cursor.LastReadMessageId) is null)
            {
                continue;
            }

            if (latestCursorByReader.TryGetValue(readerId, out ReadCursor? existing))
            {
                bool shouldReplace = ShouldAdvance(
                    existing.LastReadMessageId,
                    existing.LastReadSeq,
                    cursor.LastReadMessageId,
                    cursor.LastReadSeq)
                    || (string.Equals(cursor.LastReadMessageId, existing.LastReadMessageId, StringComparison.Ordinal)
                        && IsNewerTimestamp(cursor.UpdatedAt, existing.UpdatedAt));
                if (shouldReplace)
                {
                    MergedReaderMetadata mergedMeta = MergeReaderMetadata(
                        existing.DisplayName,
                        existing.HasAvatar,
                        existing.AvatarETag,
                        cursor.DisplayName,
                        cursor.HasAvatar,
                        cursor.AvatarETag);
                    latestCursorByReader[readerId] = cursor with
                    {
                        DisplayName = mergedMeta.DisplayName,
                        HasAvatar = mergedMeta.HasAvatar,
                        AvatarETag = mergedMeta.AvatarETag,
                    };
                }
            }
            else
            {
                latestCursorByReader[readerId] = cursor;
            }
        }

        var buckets = new Dictionary<string, List<MessageReader>>(StringComparer.Ordinal);
        foreach ((string readerId, ReadCursor cursor) in latestCursorByReader)
        {
            ChatMessage? landing = null;
            for (int i = candidateMessages.Count - 1; i >= 0; i--)
            {
                ChatMessage candidate = candidateMessages[i];
                if (string.Equals(candidate.SenderIdentity?.Trim(), readerId, StringComparison.Ordinal))
                {
                    continue;
                }

                ulong? msgSeq = candidate.Seq is > 0 ? (ulong)candidate.Seq.Value : null;
                if (CursorCoversMessage(cursor.LastReadMessageId, cursor.LastReadSeq, candidate.Id, msgSeq))
                {
                    landing = candidate;
                    break;
                }
            }

            if (landing is null)
            {
                continue;
            }

            string landingId = landing.Id.Trim();
            string displayName = ResolveReaderDisplayName(
                identity: readerId,
                cursorDisplayName: cursor.DisplayName,
                socialAliases: socialAliases,
                presenceParticipants: presenceList,
                channelParticipants: participantList,
                historySenderNames: resolvedHistory);
            string? readAt = NonEmptyTrimmed(cursor.UpdatedAt);
            var reader = new MessageReader(
                Identity: readerId,
                DisplayName: displayName,
                HasAvatar: cursor.HasAvatar,
                AvatarETag: cursor.HasAvatar == false ? null : NonEmptyTrimmed(cursor.AvatarETag),
                ReadAt: readAt,
                ReadAtUtc: ParseIso8601Timestamp(readAt),
                LastReadMessageId: cursor.LastReadMessageId,
                LastReadSeq: cursor.LastReadSeq);

            if (!buckets.TryGetValue(landingId, out List<MessageReader>? list))
            {
                list = [];
                buckets[landingId] = list;
            }

            list.Add(reader);
        }

        var result = new Dictionary<string, IReadOnlyList<MessageReader>>(buckets.Count, StringComparer.Ordinal);
        foreach ((string key, List<MessageReader> list) in buckets)
        {
            list.Sort(CompareReaders);
            result[key] = list;
        }

        return result;
    }

    public static bool IsChineseCulture(System.Globalization.CultureInfo? culture = null)
    {
        System.Globalization.CultureInfo effective = culture ?? System.Globalization.CultureInfo.CurrentUICulture;
        return effective.Name.StartsWith("zh", StringComparison.OrdinalIgnoreCase)
            || effective.TwoLetterISOLanguageName.Equals("zh", StringComparison.OrdinalIgnoreCase);
    }

    /// <summary>
    /// Formats a compact localized inline reader summary for channel messages.
    /// EN: <c>"Read by Alice"</c>, <c>"Read by Alice, Bob"</c>, <c>"Read by Alice, Bob +2"</c>.
    /// ZH: <c>"Alice 已读"</c>, <c>"Alice、Bob 已读"</c>, <c>"Alice、Bob 等 4 人已读"</c>.
    /// </summary>
    public static string FormatReaderSummary(
        IReadOnlyList<MessageReader>? readers,
        System.Globalization.CultureInfo? culture = null)
    {
        if (readers is null || readers.Count == 0)
        {
            return string.Empty;
        }

        bool isZh = IsChineseCulture(culture);
        string first = readers[0].DisplayName;
        if (readers.Count == 1)
        {
            return isZh ? $"{first} 已读" : $"Read by {first}";
        }

        string second = readers[1].DisplayName;
        if (readers.Count == 2)
        {
            return isZh ? $"{first}、{second} 已读" : $"Read by {first}, {second}";
        }

        if (isZh)
        {
            return string.Create(
                System.Globalization.CultureInfo.InvariantCulture,
                $"{first}、{second} 等 {readers.Count} 人已读");
        }

        int overflow = readers.Count - 2;
        return string.Create(
            System.Globalization.CultureInfo.InvariantCulture,
            $"Read by {first}, {second} +{overflow}");
    }

    /// <summary>
    /// Formats an ISO-8601 read timestamp as <c>HH:mm</c> in the specified timezone.
    /// Returns <see langword="null"/> when absent or unparseable.
    /// </summary>
    public static string? FormatReadTimestamp(string? raw, TimeZoneInfo? timeZone = null)
    {
        DateTimeOffset? parsed = ParseIso8601Timestamp(raw);
        if (parsed is null)
        {
            return null;
        }

        TimeZoneInfo tz = timeZone ?? TimeZoneInfo.Local;
        DateTimeOffset local = TimeZoneInfo.ConvertTime(parsed.Value, tz);
        return local.ToString("HH:mm", System.Globalization.CultureInfo.InvariantCulture);
    }

    /// <summary>
    /// Formats a DM read receipt label: <c>"Read · HH:mm"</c> (or plain <c>"Read"</c> if timestamp absent/unparseable).
    /// </summary>
    public static string FormatDirectReceiptLabel(
        string? updatedAt,
        System.Globalization.CultureInfo? culture = null,
        TimeZoneInfo? timeZone = null)
    {
        bool isZh = IsChineseCulture(culture);
        string? hhmm = FormatReadTimestamp(updatedAt, timeZone);
        if (hhmm is null)
        {
            return isZh ? "已读" : "Read";
        }

        return isZh ? $"已读 · {hhmm}" : $"Read · {hhmm}";
    }

    public static string FormatReadByMenuLabel(System.Globalization.CultureInfo? culture = null) =>
        IsChineseCulture(culture) ? "查看已读人员" : "Read by…";

    public static string FormatReadBySectionHeader(int count, System.Globalization.CultureInfo? culture = null) =>
        IsChineseCulture(culture)
            ? string.Create(System.Globalization.CultureInfo.InvariantCulture, $"已读 ({Math.Max(0, count)})")
            : string.Create(System.Globalization.CultureInfo.InvariantCulture, $"Read by ({Math.Max(0, count)})");

    public static string FormatNotYetReadSectionHeader(int count, System.Globalization.CultureInfo? culture = null) =>
        IsChineseCulture(culture)
            ? string.Create(System.Globalization.CultureInfo.InvariantCulture, $"频道内未读 ({Math.Max(0, count)})")
            : string.Create(System.Globalization.CultureInfo.InvariantCulture, $"Not yet read in channel ({Math.Max(0, count)})");

    public static string FormatNoReadersYet(System.Globalization.CultureInfo? culture = null) =>
        IsChineseCulture(culture) ? "暂无已读人员" : "No readers yet";

    public static string FormatReadReceiptsTitle(System.Globalization.CultureInfo? culture = null) =>
        IsChineseCulture(culture) ? "已读回执" : "Read receipts";

    public static string FormatShowsWhoReadHint(System.Globalization.CultureInfo? culture = null) =>
        IsChineseCulture(culture) ? "查看已读此消息的人员" : "Shows who has read this message";

    public static string FormatCloseLabel(System.Globalization.CultureInfo? culture = null) =>
        IsChineseCulture(culture) ? "关闭" : "Close";

    /// <summary>Middle-truncates long handles (e.g. <c>@very-long-id...end</c>) to match Apple Reader Inspector.</summary>
    public static string TruncateMiddle(string? text, int maxLength = 24)
    {
        if (string.IsNullOrEmpty(text) || maxLength < 5 || text.Length <= maxLength)
        {
            return text ?? string.Empty;
        }

        int keep = maxLength - 1;
        int head = (keep + 1) / 2;
        int tail = keep - head;
        return string.Concat(text.AsSpan(0, head), "…", text.AsSpan(text.Length - tail, tail));
    }
}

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

    /// <summary>Welcome card label: measured ping, "Offline", or an ellipsis while the first probe runs.</summary>
    public static string FormatPingLabel(long? latencyMs, bool pingFailed) =>
        pingFailed ? "Offline" : latencyMs is null ? "…" : FormatLatencyLabel(latencyMs);

    /// <summary>
    /// Formats a pre-connect server online user count pill for the Welcome Hub.
    /// Returns <see langword="null"/> when <paramref name="activeUsers"/> is omitted so clients never fabricate <c>"0"</c>,
    /// <c>"0"</c> when <paramref name="activeUsers"/> is <c>0</c> and unlimited, and <c>"{safe}/{max}"</c> when capped.
    /// </summary>
    public static string? FormatServerUserCountLabel(int? activeUsers, int? maxUsers)
    {
        if (activeUsers is null)
        {
            return null;
        }

        int safeCount = Math.Max(0, activeUsers.Value);
        return maxUsers is > 0
            ? string.Create(CultureInfo.InvariantCulture, $"{safeCount}/{maxUsers.Value}")
            : safeCount.ToString(CultureInfo.InvariantCulture);
    }

    /// <summary>Formats an accessible label for the Welcome Hub online user count pill.</summary>
    public static string? FormatServerUserCountAccessibilityLabel(int? activeUsers, int? maxUsers)
    {
        if (activeUsers is null)
        {
            return null;
        }

        int safeCount = Math.Max(0, activeUsers.Value);
        return maxUsers is > 0
            ? string.Create(CultureInfo.InvariantCulture, $"{safeCount} of {maxUsers.Value} online")
            : string.Create(CultureInfo.InvariantCulture, $"{safeCount} online");
    }

    /// <summary>Returns <see langword="true"/> only when capacity is finite and reached or exceeded.</summary>
    public static bool IsServerFull(int? activeUsers, int? maxUsers) =>
        maxUsers is > 0 && activeUsers is >= 0 && activeUsers.Value >= maxUsers.Value;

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
    /// <summary>Progress shown once the join token has been issued.</summary>
    public const float TokenReceivedProgress = 0.28f;

    /// <summary>Progress shown once local audio is prepared for the target room.</summary>
    public const float AudioPreparedProgress = 0.40f;

    /// <summary>Progress shown when the media connection starts.</summary>
    public const float ConnectingStartedProgress = 0.50f;

    /// <summary>Progress shown while the target room is being finalized.</summary>
    public const float FinalizingProgress = 0.96f;

    /// <summary>Delay between two coarse <see cref="ConnectingMilestones"/>.</summary>
    public static readonly TimeSpan ConnectingMilestoneInterval = TimeSpan.FromMilliseconds(250);

    /// <summary>Coarse milestones shown while media connects; smooth visual progression is driven by GPU-composited animation.</summary>
    public static IReadOnlyList<float> ConnectingMilestones { get; } =
        [0.64f, 0.80f, 0.90f];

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
/// Privacy-safe parsed durations (in milliseconds) from the control-plane
/// <c>Server-Timing</c> header emitted by <c>POST /api/v1/channels/{id}/token</c>.
/// Stores finite non-negative numeric durations only; never stores raw headers,
/// descriptions, tokens, or identities.
/// </summary>
public sealed record ServerTimingMetrics(
    double? AclMs = null,
    double? ConflictMs = null,
    double? MintMs = null)
{
    public static readonly ServerTimingMetrics Empty = new();

    [JsonIgnore]
    public bool HasAny => AclMs.HasValue || ConflictMs.HasValue || MintMs.HasValue;

    public static ServerTimingMetrics Parse(string? headerValue) =>
        string.IsNullOrWhiteSpace(headerValue) ? Empty : Parse([headerValue]);

    public static ServerTimingMetrics Parse(IEnumerable<string>? headerValues)
    {
        if (headerValues is null)
        {
            return Empty;
        }

        double? acl = null;
        double? conflict = null;
        double? mint = null;

        foreach (string rawLine in headerValues)
        {
            if (string.IsNullOrWhiteSpace(rawLine))
            {
                continue;
            }

            foreach (string entry in SplitUnquoted(rawLine, ','))
            {
                string trimmedEntry = entry.Trim();
                if (trimmedEntry.Length == 0)
                {
                    continue;
                }

                List<string> segments = SplitUnquoted(trimmedEntry, ';');
                string metricName = segments[0].Trim().ToLowerInvariant();
                if (metricName is not ("acl" or "conflict" or "mint"))
                {
                    continue;
                }

                double? duration = null;
                for (int i = 1; i < segments.Count; i++)
                {
                    string param = segments[i].Trim();
                    int eq = param.IndexOf('=');
                    if (eq <= 0)
                    {
                        continue;
                    }

                    string key = param[..eq].Trim();
                    if (!string.Equals(key, "dur", StringComparison.OrdinalIgnoreCase))
                    {
                        continue;
                    }

                    string rawValue = param[(eq + 1)..].Trim().Trim('"');
                    if (double.TryParse(
                            rawValue,
                            NumberStyles.Float,
                            CultureInfo.InvariantCulture,
                            out double parsed)
                        && double.IsFinite(parsed)
                        && parsed >= 0d)
                    {
                        duration = parsed;
                        break;
                    }
                }

                if (!duration.HasValue)
                {
                    continue;
                }

                switch (metricName)
                {
                    case "acl":
                        acl = duration;
                        break;
                    case "conflict":
                        conflict = duration;
                        break;
                    case "mint":
                        mint = duration;
                        break;
                }
            }
        }

        return acl.HasValue || conflict.HasValue || mint.HasValue
            ? new ServerTimingMetrics(acl, conflict, mint)
            : Empty;
    }

    public override string ToString()
    {
        var parts = new List<string>(3);
        if (AclMs is double acl && double.IsFinite(acl) && acl >= 0d)
        {
            parts.Add(string.Create(CultureInfo.InvariantCulture, $"acl={acl:F1}ms"));
        }

        if (ConflictMs is double conflict && double.IsFinite(conflict) && conflict >= 0d)
        {
            parts.Add(string.Create(CultureInfo.InvariantCulture, $"conflict={conflict:F1}ms"));
        }

        if (MintMs is double mint && double.IsFinite(mint) && mint >= 0d)
        {
            parts.Add(string.Create(CultureInfo.InvariantCulture, $"mint={mint:F1}ms"));
        }

        return parts.Count == 0 ? "none" : string.Join(' ', parts);
    }

    private static List<string> SplitUnquoted(string input, char separator)
    {
        var parts = new List<string>();
        bool inQuotes = false;
        bool escaped = false;
        int start = 0;

        for (int i = 0; i < input.Length; i++)
        {
            char c = input[i];
            if (escaped)
            {
                escaped = false;
                continue;
            }

            if (c == '\\' && inQuotes)
            {
                escaped = true;
                continue;
            }

            if (c == '"')
            {
                inQuotes = !inQuotes;
                continue;
            }

            if (c == separator && !inQuotes)
            {
                parts.Add(input[start..i]);
                start = i + 1;
            }
        }

        parts.Add(input[start..]);
        return parts;
    }
}

/// <summary>
/// Privacy-safe per-phase timing breakdown (in milliseconds) for server connect and channel join.
/// <see cref="ToString"/> emits durations only and never contains JWTs, identities, passwords,
/// raw headers, or URLs with query strings.
/// </summary>
public sealed record JoinTimingDiagnostics(
    double? ServerConnectMs = null,
    double? TokenMintMs = null,
    double? ServerAclMs = null,
    double? ServerConflictMs = null,
    double? ServerMintMs = null,
    double? AudioPrepMs = null,
    double? MediaConnectMs = null,
    double? MicPublishMs = null,
    double? TimeToEnterMs = null,
    double? TotalReadyMs = null)
{
    public static readonly JoinTimingDiagnostics Empty = new();

    public static double? NormalizeDurationMs(double? value) =>
        value is double ms && double.IsFinite(ms) && ms >= 0d ? ms : null;

    public override string ToString()
    {
        var parts = new List<string>(10);
        Append(parts, "connect", ServerConnectMs);
        Append(parts, "token", TokenMintMs);
        Append(parts, "srv_acl", ServerAclMs);
        Append(parts, "srv_conflict", ServerConflictMs);
        Append(parts, "srv_mint", ServerMintMs);
        Append(parts, "audio_prep", AudioPrepMs);
        Append(parts, "media", MediaConnectMs);
        Append(parts, "mic_pub", MicPublishMs);
        Append(parts, "enter", TimeToEnterMs);
        Append(parts, "total", TotalReadyMs);
        return parts.Count == 0 ? "JoinTiming(none)" : $"JoinTiming({string.Join(' ', parts)})";
    }

    private static void Append(List<string> parts, string label, double? value)
    {
        if (value is double ms && double.IsFinite(ms) && ms >= 0d)
        {
            parts.Add(string.Create(CultureInfo.InvariantCulture, $"{label}={ms:F1}ms"));
        }
    }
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
    [property: JsonIgnore] string? TargetDisplayName = null,
    [property: JsonIgnore] JoinTimingDiagnostics? TimingDiagnostics = null)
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

/// <summary>Optional action attached to a transient <see cref="ToastMessage"/>.</summary>
public enum ToastAction
{
    None = 0,
    OpenAccountAuth = 1,
}

/// <summary>Transient user-facing status message.</summary>
public sealed record ToastMessage(
    string Title,
    string Message,
    ToastSeverity Severity,
    ToastAction Action = ToastAction.None,
    string? ActionLabel = null);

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

/// <summary>Desktop audio session role controlling OS ducking and Bluetooth profile behavior.</summary>
public enum AudioRole
{
    /// <summary>Non-ducking media/console role (<c>WASAPI eConsole</c> / <c>WinRtAudioDeviceRole.Default</c>).</summary>
    NonDuckingMedia = 0,

    /// <summary>OS communications/call role (opt-in on desktop; standard on iOS/Android).</summary>
    SystemCallMode = 1,
}

/// <summary>Platform-neutral default audio endpoint role lookup order mirroring WinRT <c>AudioDeviceRole</c>.</summary>
public enum AudioDeviceRoleLookup
{
    /// <summary>Default console/multimedia role (<c>eConsole</c>).</summary>
    Default = 0,

    /// <summary>Communications/call role (<c>eCommunications</c>).</summary>
    Communications = 1,
}

/// <summary>Truthful active acoustic echo cancellation (AEC) mode matching <c>mumbo-voice</c>.</summary>
public enum ActiveAecMode
{
    /// <summary>Echo cancellation is inactive (disconnected, <c>music_hifi</c>, <c>hi_res_audio</c>, or user opt-out).</summary>
    None = 0,

    /// <summary>WebRTC software AEC3 echo cancellation is active.</summary>
    SoftwareAec3 = 1,

    /// <summary>Platform/hardware built-in echo cancellation is active.</summary>
    Hardware = 2,
}

/// <summary>
/// Strictly redacted diagnostic snapshot for desktop <see cref="AudioRole"/> and AEC3 state
/// matching <c>mumbo_voice_audio_role_status_json</c>.
/// </summary>
public sealed record AudioRoleStatus(
    [property: JsonPropertyName("audio_role")] AudioRole AudioRole = AudioRole.NonDuckingMedia,
    [property: JsonPropertyName("applied_mechanism")] string AppliedMechanism = "uninitialized",
    [property: JsonPropertyName("linux_pre_adm_env_applied")] bool LinuxPreAdmEnvApplied = false,
    [property: JsonPropertyName("windows_endpoint_pinned")] bool WindowsEndpointPinned = false,
    [property: JsonPropertyName("active_aec_mode")] ActiveAecMode ActiveAecMode = ActiveAecMode.None,
    [property: JsonPropertyName("effective_echo_cancellation")] bool EffectiveEchoCancellation = true)
{
    public static AudioRoleStatus CreateDefault(AudioRole role = AudioRole.NonDuckingMedia) =>
        new(
            AudioRole: role,
            AppliedMechanism: role == AudioRole.SystemCallMode ? "system_call_mode" : "uninitialized",
            LinuxPreAdmEnvApplied: false,
            WindowsEndpointPinned: false,
            ActiveAecMode: ActiveAecMode.None,
            EffectiveEchoCancellation: true);

    /// <summary>
    /// Parses a strictly redacted <c>mumbo_voice_audio_role_status_json</c> payload without
    /// throwing on malformed, partial, or unknown enum values.
    /// </summary>
    public static bool TryParseJson(string? json, out AudioRoleStatus? status)
    {
        status = null;
        if (string.IsNullOrWhiteSpace(json))
        {
            return false;
        }

        JsonDocument document;
        try
        {
            document = JsonDocument.Parse(json);
        }
        catch (JsonException)
        {
            return false;
        }

        using (document)
        {
            JsonElement root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return false;
            }

            string? roleRaw = root.TryGetProperty("audio_role", out JsonElement roleEl) && roleEl.ValueKind == JsonValueKind.String
                ? roleEl.GetString()
                : null;
            string? mechanismRaw = root.TryGetProperty("applied_mechanism", out JsonElement mechEl) && mechEl.ValueKind == JsonValueKind.String
                ? mechEl.GetString()
                : null;
            bool linuxPreAdmEnvApplied = root.TryGetProperty("linux_pre_adm_env_applied", out JsonElement linuxEl)
                && linuxEl.ValueKind == JsonValueKind.True;
            bool windowsEndpointPinned = root.TryGetProperty("windows_endpoint_pinned", out JsonElement winEl)
                && winEl.ValueKind == JsonValueKind.True;
            string? aecRaw = root.TryGetProperty("active_aec_mode", out JsonElement aecEl) && aecEl.ValueKind == JsonValueKind.String
                ? aecEl.GetString()
                : null;
            bool effectiveEchoCancellation = !root.TryGetProperty("effective_echo_cancellation", out JsonElement effEl)
                || effEl.ValueKind == JsonValueKind.True;

            AudioRole role = AudioRoleDefaults.ParseAudioRole(roleRaw);
            string mechanism = string.IsNullOrWhiteSpace(mechanismRaw)
                ? (role == AudioRole.SystemCallMode ? "system_call_mode" : "uninitialized")
                : mechanismRaw.Trim();
            ActiveAecMode aecMode = AudioRoleDefaults.ParseActiveAecMode(aecRaw);

            status = new AudioRoleStatus(
                AudioRole: role,
                AppliedMechanism: mechanism,
                LinuxPreAdmEnvApplied: linuxPreAdmEnvApplied,
                WindowsEndpointPinned: windowsEndpointPinned,
                ActiveAecMode: aecMode,
                EffectiveEchoCancellation: effectiveEchoCancellation);
            return true;
        }
    }
}

/// <summary>
/// Wire serialization, default-role lookup order, WASAPI endpoint checks, and Apple-benchmark
/// display copy for desktop <see cref="AudioRole"/> and <see cref="ActiveAecMode"/>.
/// </summary>
public static class AudioRoleDefaults
{
    public const string NonDuckingMediaWireName = "non_ducking_media";
    public const string SystemCallModeWireName = "system_call_mode";
    public const string AecNoneWireName = "none";
    public const string AecSoftwareAec3WireName = "software_aec3";
    public const string AecHardwareWireName = "hardware";

    private static readonly AudioDeviceRoleLookup[] NonDuckingLookupOrder =
    [
        AudioDeviceRoleLookup.Default,
        AudioDeviceRoleLookup.Communications,
    ];

    private static readonly AudioDeviceRoleLookup[] SystemCallLookupOrder =
    [
        AudioDeviceRoleLookup.Communications,
        AudioDeviceRoleLookup.Default,
    ];

    public static string ToWireName(AudioRole role) => role switch
    {
        AudioRole.SystemCallMode => SystemCallModeWireName,
        _ => NonDuckingMediaWireName,
    };

    public static AudioRole ParseAudioRole(string? raw) =>
        raw?.Trim().ToLowerInvariant() switch
        {
            SystemCallModeWireName => AudioRole.SystemCallMode,
            _ => AudioRole.NonDuckingMedia,
        };

    public static string ToWireName(ActiveAecMode mode) => mode switch
    {
        ActiveAecMode.SoftwareAec3 => AecSoftwareAec3WireName,
        ActiveAecMode.Hardware => AecHardwareWireName,
        _ => AecNoneWireName,
    };

    public static ActiveAecMode ParseActiveAecMode(string? raw) =>
        raw?.Trim().ToLowerInvariant() switch
        {
            AecSoftwareAec3WireName => ActiveAecMode.SoftwareAec3,
            AecHardwareWireName => ActiveAecMode.Hardware,
            _ => ActiveAecMode.None,
        };

    /// <summary>
    /// Returns the deterministic OS default endpoint lookup order for <paramref name="role"/>:
    /// <see cref="AudioRole.NonDuckingMedia"/> queries <c>Default</c> (<c>eConsole</c>) first,
    /// while <see cref="AudioRole.SystemCallMode"/> queries <c>Communications</c> first.
    /// </summary>
    public static IReadOnlyList<AudioDeviceRoleLookup> GetDefaultDeviceLookupOrder(AudioRole role) =>
        role == AudioRole.SystemCallMode ? SystemCallLookupOrder : NonDuckingLookupOrder;

    /// <summary>
    /// Resolves the first non-empty default endpoint ID following
    /// <see cref="GetDefaultDeviceLookupOrder"/>, swallowing headless/service-disabled exceptions.
    /// </summary>
    public static string? ResolveDefaultDeviceId(
        AudioRole role,
        Func<AudioDeviceRoleLookup, string?> getter,
        Func<string, string>? normalizer = null)
    {
        ArgumentNullException.ThrowIfNull(getter);

        try
        {
            foreach (AudioDeviceRoleLookup lookup in GetDefaultDeviceLookupOrder(role))
            {
                string? raw = getter(lookup);
                if (string.IsNullOrWhiteSpace(raw))
                {
                    continue;
                }

                string normalized = normalizer is not null ? normalizer(raw) : raw.Trim();
                if (!string.IsNullOrWhiteSpace(normalized))
                {
                    return normalized;
                }
            }
        }
        catch
        {
            // Headless hosts or disabled Windows Audio service may have no default endpoint.
        }

        return null;
    }

    /// <summary>
    /// Returns <see langword="true"/> when <paramref name="deviceId"/> is a normalized WASAPI
    /// MMDevice endpoint ID (<c>{0.0.x.00000000}.{guid}</c>), matching Rust
    /// <c>extract_wasapi_endpoint_id</c>.
    /// </summary>
    public static bool IsWasapiEndpointId(string? deviceId)
    {
        if (string.IsNullOrWhiteSpace(deviceId))
        {
            return false;
        }

        string trimmed = deviceId.Trim();
        return trimmed.Length >= 5
            && trimmed.StartsWith("{0.0.", StringComparison.OrdinalIgnoreCase)
            && !trimmed.Contains('#', StringComparison.Ordinal);
    }

    /// <summary>
    /// Mirrors Rust <c>resolve_active_aec_mode</c>: unconditionally returns
    /// <see cref="ActiveAecMode.None"/> when <paramref name="effectiveEchoCancellation"/> is false.
    /// </summary>
    public static ActiveAecMode ResolveActiveAecMode(
        bool effectiveEchoCancellation,
        bool hardwareAecAvailable)
    {
        if (!effectiveEchoCancellation)
        {
            return ActiveAecMode.None;
        }

        return hardwareAecAvailable ? ActiveAecMode.Hardware : ActiveAecMode.SoftwareAec3;
    }

    public static string FormatAudioRoleLabel(AudioRole role) => role switch
    {
        AudioRole.SystemCallMode => "OS System Call Mode",
        _ => "Non-Ducking Media (Default)",
    };

    public static string FormatAudioRoleDescription(AudioRole role, bool hiResAudioEnabled)
    {
        if (hiResAudioEnabled)
        {
            return "Automatically bypassed in Hi-Res Audio mode to preserve full dynamic range.";
        }

        return role == AudioRole.SystemCallMode
            ? "Uses OS System Call Mode (Windows Communications role). May duck other apps' audio (games, music, browsers) while in voice chat."
            : "Uses in-app WebRTC software AEC3 / noise suppression on the Windows eConsole role so other apps keep full volume. Turn off to use OS System Call Mode (ducks other apps).";
    }

    public static string FormatActiveAecReadout(
        AudioRoleStatus status,
        bool hiResAudioEnabled,
        bool isConnected)
    {
        ArgumentNullException.ThrowIfNull(status);

        if (hiResAudioEnabled)
        {
            return "None — bypassed in Hi-Res Audio";
        }

        if (!status.EffectiveEchoCancellation)
        {
            return isConnected
                ? "None — processing bypassed"
                : (status.AudioRole == AudioRole.SystemCallMode
                    ? "Configured: OS System Call Mode (may duck other apps when connected)"
                    : "Configured: WebRTC software AEC3 (non-ducking when connected)");
        }

        if (!isConnected && status.ActiveAecMode == ActiveAecMode.None)
        {
            return status.AudioRole == AudioRole.SystemCallMode
                ? "Configured: OS System Call Mode (may duck other apps when connected)"
                : "Configured: WebRTC software AEC3 (non-ducking when connected)";
        }

        return status.ActiveAecMode switch
        {
            ActiveAecMode.SoftwareAec3 => status.AudioRole == AudioRole.SystemCallMode
                ? "Software AEC3 (OS System Call Mode — may duck other apps)"
                : "Software AEC3 (non-ducking)",
            ActiveAecMode.Hardware => "Hardware",
            _ => "Waiting for active capture",
        };
    }

    public static string FormatEndpointPinBadge(AudioRoleStatus status)
    {
        ArgumentNullException.ThrowIfNull(status);

        if (status.WindowsEndpointPinned)
        {
            return status.AudioRole == AudioRole.NonDuckingMedia
                ? "eConsole endpoint pinned"
                : "Endpoint pinned";
        }

        return status.AudioRole == AudioRole.SystemCallMode
            ? "OS Communications role"
            : "System default (unpinned)";
    }
}

/// <summary>Persisted user preferences for audio input/output devices, audio quality, audio role, and downlink audio mix settings.</summary>
public sealed record AudioDevicePreferences(
    [property: JsonPropertyName("input_device_id")] string? InputDeviceId = null,
    [property: JsonPropertyName("output_device_id")] string? OutputDeviceId = null,
    [property: JsonPropertyName("audio_profile")] string? AudioProfile = null,
    [property: JsonPropertyName("audio_bitrate_bps")] uint? AudioBitrateBps = null,
    [property: JsonPropertyName("hi_res_audio")] bool? HiResAudioEnabled = null,
    [property: JsonPropertyName("auto_gain_control")] bool? AutoGainControlEnabled = null,
    [property: JsonPropertyName("audio_role")] string? AudioRole = null,
    [property: JsonPropertyName("downlink_audio_mode")] string? DownlinkAudioMode = null,
    [property: JsonPropertyName("per_server_participant_audio")] Dictionary<string, Dictionary<string, ParticipantAudioPreference>>? PerServerParticipantAudio = null);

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

// ---------------------------------------------------------------------------
// LiveStage, Direct Screen Share & WHIP Ingress Models (#489)
// ---------------------------------------------------------------------------

/// <summary>Constants aligned with <c>core/crates/mumbo-voice/src/video_stage.rs</c> and <c>protocol/openapi.yaml</c>.</summary>
public static class LiveStageConstants
{
    public const int MaxConcurrentStreams = 2;
    public const uint MaxVideoWidth = 1920;
    public const uint MaxVideoHeight = 1080;
    public const float DefaultScreenAudioVolume = 1.0f;
    public const float ScreenAudioMuteThreshold = 0.001f;
    public const string HardMuteAndSoftwareGainPendingBackend = "hard_mute_and_software_gain_pending";

    public const string SourceScreenShare = "screen_share";
    public const string SourceWhip = "whip";

    public const string PresetBypass = "bypass";
    public const string Preset720p30 = "720p30";
    public const string Preset1080p60 = "1080p60";

    public const int MaxWhipTitleRunes = 128;

    /// <summary>Clamps screen-share audio volume to <c>[0.0, 1.0]</c>; NaN/Infinity falls back to <c>1.0</c>.</summary>
    public static float ClampScreenAudioVolume(float raw) =>
        float.IsFinite(raw) ? Math.Clamp(raw, 0f, 1f) : DefaultScreenAudioVolume;

    /// <summary>Returns <see langword="true"/> when <paramref name="volume"/> triggers hard mute in <c>mumbo-voice</c>.</summary>
    public static bool IsScreenAudioHardMuted(float volume) =>
        ClampScreenAudioVolume(volume) <= ScreenAudioMuteThreshold;

    /// <summary>Formats the compact LIVE badge text (<c>"LIVE"</c> or <c>"LIVE N"</c> when &gt; 1).</summary>
    public static string FormatLiveBadgeText(int count) =>
        count > 1
            ? string.Create(System.Globalization.CultureInfo.InvariantCulture, $"LIVE {count}")
            : "LIVE";

    /// <summary>Formats the VoiceOver / UIA accessibility label for a channel's live badge.</summary>
    public static string FormatLiveAccessibilityLabel(int count) =>
        count == 1
            ? "1 live stream active"
            : string.Create(System.Globalization.CultureInfo.InvariantCulture, $"{Math.Max(0, count)} live streams active");

    /// <summary>Validates that a WHIP stream title does not exceed <see cref="MaxWhipTitleRunes"/> Unicode scalar values.</summary>
    public static bool IsValidWhipTitle(string? title) =>
        string.IsNullOrEmpty(title) || title.EnumerateRunes().Count() <= MaxWhipTitleRunes;

    /// <summary>Returns whether <paramref name="preset"/> is one of the accepted WHIP presets.</summary>
    public static bool IsValidWhipPreset(string? preset) =>
        string.Equals(preset, PresetBypass, StringComparison.Ordinal)
        || string.Equals(preset, Preset720p30, StringComparison.Ordinal)
        || string.Equals(preset, Preset1080p60, StringComparison.Ordinal);

    /// <summary>Returns whether <paramref name="preset"/> is one of the accepted local screen-share presets.</summary>
    public static bool IsValidScreenSharePreset(string? preset) =>
        string.Equals(preset, Preset720p30, StringComparison.Ordinal)
        || string.Equals(preset, Preset1080p60, StringComparison.Ordinal);
}

/// <summary>
/// Sanitized live stream entry matching <c>ChannelLiveStream</c> in <c>protocol/openapi.yaml</c>.
/// Strictly omits <c>stream_key</c> and <c>whip_url</c>.
/// </summary>
public sealed record LiveStream(
    [property: JsonPropertyName("stream_id")] string StreamId,
    [property: JsonPropertyName("channel_id")] string ChannelId,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("source")] string Source,
    [property: JsonPropertyName("participant_identity")] string ParticipantIdentity,
    [property: JsonPropertyName("status")] string Status,
    [property: JsonPropertyName("has_audio")] bool HasAudio,
    [property: JsonPropertyName("has_video")] bool HasVideo,
    [property: JsonPropertyName("ingress_id")] string? IngressId = null,
    [property: JsonPropertyName("owner_identity")] string? OwnerIdentity = null,
    [property: JsonPropertyName("title")] string? Title = null,
    [property: JsonPropertyName("preset")] string? Preset = null,
    [property: JsonPropertyName("enable_transcoding")] bool? EnableTranscoding = null,
    [property: JsonPropertyName("has_stream_key")] bool? HasStreamKey = null,
    [property: JsonPropertyName("track_sid")] string? TrackSid = null,
    [property: JsonPropertyName("started_at")] string? StartedAt = null,
    [property: JsonPropertyName("updated_at")] string? UpdatedAt = null)
{
    [JsonIgnore]
    public bool IsWhip => string.Equals(Source, LiveStageConstants.SourceWhip, StringComparison.OrdinalIgnoreCase);

    [JsonIgnore]
    public bool IsScreenShare => string.Equals(Source, LiveStageConstants.SourceScreenShare, StringComparison.OrdinalIgnoreCase);

    [JsonIgnore]
    public bool IsActive =>
        string.Equals(Status, "live", StringComparison.OrdinalIgnoreCase)
        || string.Equals(Status, "buffering", StringComparison.OrdinalIgnoreCase)
        || string.Equals(Status, "pending", StringComparison.OrdinalIgnoreCase);

    [JsonIgnore]
    public string SourceBadgeLabel => IsWhip ? "WHIP" : "SCREEN";

    [JsonIgnore]
    public string DisplayTitle =>
        !string.IsNullOrWhiteSpace(Title)
            ? Title.Trim()
            : (!string.IsNullOrWhiteSpace(ParticipantIdentity) ? ParticipantIdentity.Trim() : StreamId);

    /// <summary>Stable key used to match a stream against subscribed tracks.</summary>
    [JsonIgnore]
    public string EffectiveKey => !string.IsNullOrWhiteSpace(TrackSid) ? TrackSid.Trim() : StreamId;
}

/// <summary>
/// Sanitized response payload from <c>GET /api/v1/channels/{id}/live</c>.
/// Strictly omits <c>stream_key</c> and <c>whip_url</c>.
/// </summary>
public sealed record ChannelLiveResponse(
    [property: JsonPropertyName("channel_id")] string ChannelId,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("e2ee_enabled")] bool E2eeEnabled,
    [property: JsonPropertyName("whip_available")] bool WhipAvailable,
    [property: JsonPropertyName("max_concurrent_streams")] int MaxConcurrentStreams,
    [property: JsonPropertyName("active_count")] int ActiveCount,
    [property: JsonPropertyName("streams")] IReadOnlyList<LiveStream> Streams,
    [property: JsonPropertyName("voice_node_id")] string? VoiceNodeId = null,
    [property: JsonPropertyName("stream_node_id")] string? StreamNodeId = null,
    [property: JsonPropertyName("stream_node_region")] string? StreamNodeRegion = null,
    [property: JsonPropertyName("stream_split")] bool StreamSplit = false)
{
    /// <summary>Compact read-only badge label matching Apple <c>ChannelLiveStateResponse.splitBadgeLabel</c>.</summary>
    [JsonIgnore]
    public string? SplitBadgeLabel =>
        StreamRoomStatusSnapshot.FormatSplitBadgeLabel(StreamSplit, StreamNodeRegion, StreamNodeId);
}

/// <summary>Request payload for <c>POST /api/v1/channels/{id}/live/whip</c>.</summary>
public sealed record CreateWhipIngressRequest(
    [property: JsonPropertyName("title"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Title = null,
    [property: JsonPropertyName("preset"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Preset = null,
    [property: JsonPropertyName("password"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Password = null)
{
    public override string ToString() =>
        $"CreateWhipIngressRequest(Title={Title ?? "(none)"}, Preset={Preset ?? "bypass"}, Password={(string.IsNullOrEmpty(Password) ? "(none)" : "[REDACTED]")})";
}

/// <summary>
/// One-time response payload from <c>POST /api/v1/channels/{id}/live/whip</c>.
/// <see cref="ToString"/> strictly redacts <c>whip_url</c> and <c>stream_key</c>.
/// </summary>
public sealed record CreateWhipIngressResponse(
    [property: JsonPropertyName("ingress_id")] string IngressId,
    [property: JsonPropertyName("channel_id")] string ChannelId,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("participant_identity")] string ParticipantIdentity,
    [property: JsonPropertyName("owner_identity")] string OwnerIdentity,
    [property: JsonPropertyName("title")] string Title,
    [property: JsonPropertyName("preset")] string Preset,
    [property: JsonPropertyName("enable_transcoding")] bool EnableTranscoding,
    [property: JsonPropertyName("whip_url")] string WhipUrl,
    [property: JsonPropertyName("stream_key")] string StreamKey,
    [property: JsonPropertyName("has_stream_key")] bool HasStreamKey,
    [property: JsonPropertyName("status")] string Status,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("idle_expires_at")] string? IdleExpiresAt = null)
{
    public override string ToString() =>
        $"CreateWhipIngressResponse(IngressId={IngressId}, ChannelId={ChannelId}, Preset={Preset}, Status={Status}, HasStreamKey={HasStreamKey}, WhipUrl=[REDACTED], StreamKey=[REDACTED])";
}

/// <summary>Response payload from <c>DELETE /api/v1/channels/{id}/live/whip/{ingressID}</c>.</summary>
public sealed record DeleteWhipIngressResponse(
    [property: JsonPropertyName("ingress_id")] string IngressId,
    [property: JsonPropertyName("channel_id")] string ChannelId,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("deleted")] bool Deleted);

/// <summary>
/// In-memory-only holder for a one-time WHIP ingress endpoint and <c>stream_key</c>.
/// Secrets are stored as UTF-8 byte buffers and explicitly zeroized via <see cref="Wipe"/>
/// on stop, reset, dialog close, channel switch, leave, disconnect, server switch, or dispose.
/// Never serialized, logged, toasted, or persisted to disk.
/// </summary>
public sealed class EphemeralWhipSession : IDisposable
{
    private readonly object _sync = new();
    private byte[]? _streamKeyBytes;
    private byte[]? _whipUrlBytes;
    private bool _wiped;

    public EphemeralWhipSession(CreateWhipIngressResponse response)
    {
        ArgumentNullException.ThrowIfNull(response);
        IngressId = response.IngressId;
        ChannelId = response.ChannelId;
        RoomName = response.RoomName;
        ParticipantIdentity = response.ParticipantIdentity;
        OwnerIdentity = response.OwnerIdentity;
        Title = response.Title;
        Preset = response.Preset;
        EnableTranscoding = response.EnableTranscoding;
        HasStreamKey = response.HasStreamKey && !string.IsNullOrEmpty(response.StreamKey);
        Status = response.Status;
        CreatedAt = response.CreatedAt;
        IdleExpiresAt = response.IdleExpiresAt;

        if (!string.IsNullOrEmpty(response.StreamKey))
        {
            _streamKeyBytes = Encoding.UTF8.GetBytes(response.StreamKey);
        }

        if (!string.IsNullOrEmpty(response.WhipUrl))
        {
            _whipUrlBytes = Encoding.UTF8.GetBytes(response.WhipUrl);
        }
    }

    public string IngressId { get; }

    public string ChannelId { get; }

    public string RoomName { get; }

    public string ParticipantIdentity { get; }

    public string OwnerIdentity { get; }

    public string Title { get; }

    public string Preset { get; }

    public bool EnableTranscoding { get; }

    public bool HasStreamKey { get; private set; }

    public string Status { get; }

    public string CreatedAt { get; }

    public string? IdleExpiresAt { get; }

    public bool IsWiped
    {
        get
        {
            lock (_sync)
            {
                return _wiped;
            }
        }
    }

    public bool HasSecretBytes
    {
        get
        {
            lock (_sync)
            {
                return !_wiped
                    && ((_streamKeyBytes is { Length: > 0 }) || (_whipUrlBytes is { Length: > 0 }));
            }
        }
    }

    /// <summary>Returns a fixed-length masked placeholder without revealing secret length or characters.</summary>
    public string MaskedStreamKey => HasStreamKey && !IsWiped
        ? "••••••••••••••••••••••••"
        : string.Empty;

    /// <summary>Reveals the one-time stream key strictly on user interaction, or <c>""</c> once wiped.</summary>
    public string RevealStreamKey()
    {
        lock (_sync)
        {
            if (_wiped || _streamKeyBytes is not { Length: > 0 })
            {
                return string.Empty;
            }

            return Encoding.UTF8.GetString(_streamKeyBytes);
        }
    }

    /// <summary>Returns the ephemeral WHIP endpoint URL, or <c>""</c> once wiped.</summary>
    public string GetWhipUrl()
    {
        lock (_sync)
        {
            if (_wiped || _whipUrlBytes is not { Length: > 0 })
            {
                return string.Empty;
            }

            return Encoding.UTF8.GetString(_whipUrlBytes);
        }
    }

    /// <summary>Cryptographically zeroizes both <c>stream_key</c> and <c>whip_url</c> buffers immediately.</summary>
    public void Wipe()
    {
        lock (_sync)
        {
            if (_streamKeyBytes is not null)
            {
                CryptographicOperations.ZeroMemory(_streamKeyBytes);
                _streamKeyBytes = null;
            }

            if (_whipUrlBytes is not null)
            {
                CryptographicOperations.ZeroMemory(_whipUrlBytes);
                _whipUrlBytes = null;
            }

            HasStreamKey = false;
            _wiped = true;
        }
    }

    public void Dispose() => Wipe();

    public override string ToString() =>
        $"EphemeralWhipSession(IngressId={IngressId}, ChannelId={ChannelId}, Preset={Preset}, Status={Status}, Wiped={IsWiped}, StreamKey=[REDACTED], WhipUrl=[REDACTED])";
}

/// <summary>Optional JSON configuration passed to <c>mumbo_voice_set_screen_share_enabled</c>.</summary>
public sealed record ScreenSharePresetOptions(
    [property: JsonPropertyName("preset")] string Preset = LiveStageConstants.Preset720p30,
    [property: JsonPropertyName("include_cursor")] bool IncludeCursor = true,
    [property: JsonPropertyName("source_id")] ulong? SourceId = null);

/// <summary>Frame metadata returned by <c>mumbo_voice_poll_video_frame_rgba</c>.</summary>
public readonly record struct VideoFrameMetadata(
    uint Width,
    uint Height,
    uint Stride,
    long TimestampUs)
{
    public ulong RequiredByteCount => (ulong)Height * Stride;
}

/// <summary>Normalized outcome of polling a decoded RGBA8888 video frame.</summary>
public enum VideoFramePollStatus
{
    Ok = 0,
    NoFrame = 1,
    BufferTooSmall = -9,
    Error = -1,
}

/// <summary>Local screen-share publishing state matching Rust <c>LocalScreenShareState</c>.</summary>
public sealed record LocalScreenShareSnapshot(
    [property: JsonPropertyName("enabled")] bool Enabled = false,
    [property: JsonPropertyName("preset")] string Preset = LiveStageConstants.Preset720p30,
    [property: JsonPropertyName("width")] uint Width = 1280,
    [property: JsonPropertyName("height")] uint Height = 720,
    [property: JsonPropertyName("fps")] uint Fps = 30,
    [property: JsonPropertyName("max_bitrate_bps")] ulong MaxBitrateBps = 2_500_000,
    [property: JsonPropertyName("track_sid")] string? TrackSid = null,
    [property: JsonPropertyName("last_error")] string? LastError = null)
{
    public static LocalScreenShareSnapshot Default { get; } = new();
}

/// <summary>Remote video track metadata matching Rust <c>LiveVideoTrackInfo</c>.</summary>
public sealed record LiveVideoTrackSnapshot(
    [property: JsonPropertyName("track_sid")] string TrackSid,
    [property: JsonPropertyName("participant_identity")] string ParticipantIdentity,
    [property: JsonPropertyName("participant_name")] string ParticipantName,
    [property: JsonPropertyName("source")] string Source,
    [property: JsonPropertyName("origin")] string Origin,
    [property: JsonPropertyName("subscribed")] bool Subscribed,
    [property: JsonPropertyName("muted")] bool Muted,
    [property: JsonPropertyName("width")] uint Width,
    [property: JsonPropertyName("height")] uint Height,
    [property: JsonPropertyName("simulcasted")] bool Simulcasted,
    [property: JsonPropertyName("has_frame")] bool HasFrame,
    [property: JsonPropertyName("last_timestamp_us")] long LastTimestampUs,
    [property: JsonPropertyName("dropped_frames")] ulong DroppedFrames,
    [property: JsonPropertyName("paired_audio_track_sid")] string? PairedAudioTrackSid = null,
    [property: JsonPropertyName("screen_audio_volume")] float ScreenAudioVolume = LiveStageConstants.DefaultScreenAudioVolume);

/// <summary>Screen/WHIP audio track metadata matching Rust <c>ScreenAudioTrackInfo</c>.</summary>
public sealed record LiveScreenAudioTrackSnapshot(
    [property: JsonPropertyName("track_sid")] string TrackSid,
    [property: JsonPropertyName("participant_identity")] string ParticipantIdentity,
    [property: JsonPropertyName("source")] string Source,
    [property: JsonPropertyName("volume")] float Volume,
    [property: JsonPropertyName("muted")] bool Muted,
    [property: JsonPropertyName("effective_enabled")] bool EffectiveEnabled,
    [property: JsonPropertyName("volume_backend")] string VolumeBackend);

/// <summary>
/// Strictly redacted snapshot returned by <c>mumbo_voice_live_tracks_json</c>.
/// Matches Rust <c>LiveTracksSnapshot</c> verbatim.
/// </summary>
public sealed record LiveTracksSnapshot(
    [property: JsonPropertyName("max_concurrent_streams")] int MaxConcurrentStreams,
    [property: JsonPropertyName("subscribed_video_count")] int SubscribedVideoCount,
    [property: JsonPropertyName("default_screen_audio_volume")] float DefaultScreenAudioVolume,
    [property: JsonPropertyName("local_screen_share")] LocalScreenShareSnapshot LocalScreenShare,
    [property: JsonPropertyName("video_tracks")] IReadOnlyList<LiveVideoTrackSnapshot> VideoTracks,
    [property: JsonPropertyName("screen_audio_tracks")] IReadOnlyList<LiveScreenAudioTrackSnapshot> ScreenAudioTracks,
    [property: JsonPropertyName("stream_split")] bool StreamSplit = false,
    [property: JsonPropertyName("stream_node_id")] string? StreamNodeId = null,
    [property: JsonPropertyName("stream_room_state")] string? StreamRoomState = null)
{
    private static readonly JsonSerializerOptions SnapshotJsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
    };

    public static LiveTracksSnapshot Empty { get; } = new(
        MaxConcurrentStreams: LiveStageConstants.MaxConcurrentStreams,
        SubscribedVideoCount: 0,
        DefaultScreenAudioVolume: LiveStageConstants.DefaultScreenAudioVolume,
        LocalScreenShare: LocalScreenShareSnapshot.Default,
        VideoTracks: [],
        ScreenAudioTracks: []);

    public static bool TryParseJson(string? json, out LiveTracksSnapshot? snapshot)
    {
        snapshot = null;
        if (string.IsNullOrWhiteSpace(json))
        {
            return false;
        }

        try
        {
            LiveTracksSnapshot? parsed = JsonSerializer.Deserialize<LiveTracksSnapshot>(json, SnapshotJsonOptions);
            if (parsed is null)
            {
                return false;
            }

            snapshot = parsed with
            {
                MaxConcurrentStreams = parsed.MaxConcurrentStreams > 0
                    ? parsed.MaxConcurrentStreams
                    : LiveStageConstants.MaxConcurrentStreams,
                DefaultScreenAudioVolume = LiveStageConstants.ClampScreenAudioVolume(parsed.DefaultScreenAudioVolume),
                LocalScreenShare = parsed.LocalScreenShare ?? LocalScreenShareSnapshot.Default,
                VideoTracks = parsed.VideoTracks ?? [],
                ScreenAudioTracks = parsed.ScreenAudioTracks ?? [],
            };
            return true;
        }
        catch (JsonException)
        {
            return false;
        }
    }
}

// ---------------------------------------------------------------------------
// Distributed Media Nodes & Split Live-Stream Routing Models (#773)
// ---------------------------------------------------------------------------

/// <summary>Health status reported by <c>MediaNode.health_status</c> in <c>protocol/openapi.yaml</c>.</summary>
public enum MediaNodeHealthStatus
{
    Unknown = 0,
    Healthy = 1,
    Degraded = 2,
    Unhealthy = 3,
}

/// <summary>
/// Redacted media node entry matching <c>MediaNode</c> in <c>protocol/openapi.yaml</c>.
/// Never contains <c>api_secret</c> or raw <c>api_key</c>.
/// </summary>
public sealed record MediaNode(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("ws_url")] string WsUrl,
    [property: JsonPropertyName("has_api_key")] bool HasApiKey,
    [property: JsonPropertyName("has_api_secret")] bool HasApiSecret,
    [property: JsonPropertyName("capabilities")] IReadOnlyList<string> Capabilities,
    [property: JsonPropertyName("enabled")] bool Enabled,
    [property: JsonPropertyName("is_default")] bool IsDefault,
    [property: JsonPropertyName("priority")] int Priority,
    [property: JsonPropertyName("max_rooms")] int MaxRooms,
    [property: JsonPropertyName("health_status")] string HealthStatus,
    [property: JsonPropertyName("health_latency_ms")] int HealthLatencyMs,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("updated_at")] string UpdatedAt,
    [property: JsonPropertyName("region")] string? Region = null,
    [property: JsonPropertyName("api_url")] string? ApiUrl = null,
    [property: JsonPropertyName("public_whip_url")] string? PublicWhipUrl = null,
    [property: JsonPropertyName("api_key_hint")] string? ApiKeyHint = null,
    [property: JsonPropertyName("last_probe_at")] string? LastProbeAt = null,
    [property: JsonPropertyName("voice_channel_count")] int VoiceChannelCount = 0,
    [property: JsonPropertyName("stream_channel_count")] int StreamChannelCount = 0)
{
    [JsonIgnore]
    public bool SupportsVoice => Capabilities.Any(c => string.Equals(c, "voice", StringComparison.OrdinalIgnoreCase));

    [JsonIgnore]
    public bool SupportsStream => Capabilities.Any(c => string.Equals(c, "stream", StringComparison.OrdinalIgnoreCase));

    [JsonIgnore]
    public MediaNodeHealthStatus HealthStatusKind => ParseHealthStatus(HealthStatus);

    [JsonIgnore]
    public string DisplayLabel =>
        !string.IsNullOrWhiteSpace(Region)
            ? $"{Name} · {Region.Trim()}"
            : Name;

    public static MediaNodeHealthStatus ParseHealthStatus(string? raw) =>
        raw?.Trim().ToLowerInvariant() switch
        {
            "healthy" => MediaNodeHealthStatus.Healthy,
            "degraded" => MediaNodeHealthStatus.Degraded,
            "unhealthy" => MediaNodeHealthStatus.Unhealthy,
            _ => MediaNodeHealthStatus.Unknown,
        };

    public override string ToString() =>
        $"MediaNode(Id={Id}, Name={Name}, Region={Region ?? "(none)"}, WsUrl={StreamRoomStatusSnapshot.RedactUrlForLog(WsUrl)}, Enabled={Enabled}, IsDefault={IsDefault}, Health={HealthStatus}, ApiKeyHint={ApiKeyHint ?? "(none)"})";
}

/// <summary>Response payload from <c>GET /api/v1/admin/nodes</c>.</summary>
public sealed record MediaNodeListResponse(
    [property: JsonPropertyName("items")] IReadOnlyList<MediaNode> Items);

/// <summary>Token role accepted by <c>POST /api/v1/channels/{id}/live/token</c>.</summary>
public enum LiveStreamTokenRole
{
    Viewer = 0,
    Broadcaster = 1,
}

public static class LiveStreamTokenRoleExtensions
{
    public static string ToWireName(this LiveStreamTokenRole role) =>
        role == LiveStreamTokenRole.Broadcaster ? "broadcaster" : "viewer";

    public static LiveStreamTokenRole ParseWireName(string? raw) =>
        string.Equals(raw?.Trim(), "broadcaster", StringComparison.OrdinalIgnoreCase)
            ? LiveStreamTokenRole.Broadcaster
            : LiveStreamTokenRole.Viewer;
}

/// <summary>Request payload for <c>POST /api/v1/channels/{id}/live/token</c>.</summary>
public sealed record LiveTokenRequest(
    [property: JsonPropertyName("role")] string Role = "viewer");

/// <summary>
/// Response payload from <c>POST /api/v1/channels/{id}/live/token</c>.
/// <see cref="ToString"/> strictly redacts the minted JWT and URL query/userinfo.
/// </summary>
public sealed record LiveTokenResponse(
    [property: JsonPropertyName("url")] string Url,
    [property: JsonPropertyName("token")] string Token,
    [property: JsonPropertyName("channel_id")] string ChannelId,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("stream_node_id")] string StreamNodeId,
    [property: JsonPropertyName("role")] string Role,
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("display_name")] string DisplayName,
    [property: JsonPropertyName("expires_at")] string ExpiresAt,
    [property: JsonPropertyName("token_ttl_seconds")] int TokenTtlSeconds,
    [property: JsonPropertyName("server_time")] string ServerTime,
    [property: JsonPropertyName("stream_node_region")] string? StreamNodeRegion = null)
{
    [JsonIgnore]
    public LiveStreamTokenRole RoleKind => LiveStreamTokenRoleExtensions.ParseWireName(Role);

    public override string ToString() =>
        $"LiveTokenResponse(ChannelId={ChannelId}, RoomName={RoomName}, Url={StreamRoomStatusSnapshot.RedactUrlForLog(Url)}, StreamNodeId={StreamNodeId}, StreamNodeRegion={StreamNodeRegion ?? "(none)"}, Role={Role}, Identity={Identity}, Token=[REDACTED])";
}

/// <summary>Connection phase for the secondary Live-Stream room on a split media node.</summary>
public enum StreamRoomConnectionPhase
{
    Disconnected = 0,
    Connecting = 1,
    Connected = 2,
    Reconnecting = 3,
    Failed = 4,
}

public static class StreamRoomConnectionPhaseExtensions
{
    public static string ToWireName(this StreamRoomConnectionPhase phase) => phase switch
    {
        StreamRoomConnectionPhase.Connecting => "connecting",
        StreamRoomConnectionPhase.Connected => "connected",
        StreamRoomConnectionPhase.Reconnecting => "reconnecting",
        StreamRoomConnectionPhase.Failed => "failed",
        _ => "disconnected",
    };
}

/// <summary>
/// Secondary Live-Stream room join payload matching Rust <c>StreamRoomJoinParams</c>
/// (<c>mumbo_voice_connect_stream_room</c>). <see cref="ToString"/> strictly redacts <see cref="Token"/>.
/// </summary>
public sealed record StreamRoomJoinParams(
    [property: JsonPropertyName("url")] string Url,
    [property: JsonPropertyName("token")] string Token,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("channel_id")] string ChannelId = "",
    [property: JsonPropertyName("stream_node_id"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? StreamNodeId = null,
    [property: JsonPropertyName("stream_node_region"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? StreamNodeRegion = null,
    [property: JsonPropertyName("identity")] string Identity = "",
    [property: JsonPropertyName("display_name")] string DisplayName = "",
    [property: JsonPropertyName("role"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Role = null)
{
    public static StreamRoomJoinParams FromLiveTokenResponse(LiveTokenResponse token)
    {
        ArgumentNullException.ThrowIfNull(token);
        return new StreamRoomJoinParams(
            Url: token.Url,
            Token: token.Token,
            RoomName: token.RoomName,
            ChannelId: token.ChannelId,
            StreamNodeId: token.StreamNodeId,
            StreamNodeRegion: token.StreamNodeRegion,
            Identity: token.Identity,
            DisplayName: token.DisplayName,
            Role: token.Role);
    }

    public override string ToString() =>
        $"StreamRoomJoinParams(ChannelId={ChannelId}, RoomName={RoomName}, Url={StreamRoomStatusSnapshot.RedactUrlForLog(Url)}, StreamNodeId={StreamNodeId ?? "(none)"}, StreamNodeRegion={StreamNodeRegion ?? "(none)"}, Identity={Identity}, Role={Role ?? "(none)"}, Token=[REDACTED])";
}

/// <summary>
/// Strictly redacted snapshot matching Rust <c>StreamRoomStatusSnapshot</c>
/// returned by <c>mumbo_voice_stream_room_status_json</c>.
/// </summary>
public sealed record StreamRoomStatusSnapshot(
    StreamRoomConnectionPhase Phase = StreamRoomConnectionPhase.Disconnected,
    bool StreamSplit = false,
    string? StreamNodeId = null,
    string? StreamNodeRegion = null,
    string? RoomName = null,
    string? LastError = null)
{
    public static readonly StreamRoomStatusSnapshot Disconnected = new();

    [JsonIgnore]
    public bool IsConnected => Phase == StreamRoomConnectionPhase.Connected;

    [JsonIgnore]
    public bool IsFailed => Phase == StreamRoomConnectionPhase.Failed;

    [JsonIgnore]
    public string? SplitBadgeLabel =>
        FormatSplitBadgeLabel(StreamSplit, StreamNodeRegion, StreamNodeId);

    public override string ToString() =>
        $"StreamRoomStatusSnapshot(phase={Phase.ToWireName()}, stream_split={StreamSplit}, node={StreamNodeId ?? "(none)"}, region={StreamNodeRegion ?? "(none)"}, room={RoomName ?? "(none)"}, has_error={(LastError is not null)})";

    /// <summary>Formats the read-only split-stream badge matching Apple <c>Stream · &lt;region&gt;</c>.</summary>
    public static string? FormatSplitBadgeLabel(
        bool streamSplit,
        string? streamNodeRegion,
        string? streamNodeId)
    {
        if (!streamSplit)
        {
            return null;
        }

        if (!string.IsNullOrWhiteSpace(streamNodeRegion))
        {
            return $"Stream · {streamNodeRegion.Trim()}";
        }

        if (!string.IsNullOrWhiteSpace(streamNodeId))
        {
            return $"Stream · {streamNodeId.Trim()}";
        }

        return "Split Live";
    }

    /// <summary>Formats the read-only voice node badge (<c>Voice · &lt;region&gt;</c>).</summary>
    public static string? FormatVoiceBadgeLabel(string? voiceNodeRegion, string? voiceNodeId)
    {
        if (!string.IsNullOrWhiteSpace(voiceNodeRegion))
        {
            return $"Voice · {voiceNodeRegion.Trim()}";
        }

        if (!string.IsNullOrWhiteSpace(voiceNodeId))
        {
            return $"Voice · {voiceNodeId.Trim()}";
        }

        return null;
    }

    /// <summary>Formats concise non-secret routing origin metadata for the LiveStage stats HUD.</summary>
    public static string FormatOriginMetadata(
        bool streamSplit,
        string? voiceNodeRegion,
        string? voiceNodeId,
        string? streamNodeRegion,
        string? streamNodeId,
        string? liveRoomName)
    {
        if (!streamSplit)
        {
            string? voiceLabel = FormatVoiceBadgeLabel(voiceNodeRegion, voiceNodeId);
            return voiceLabel is null ? "Single-node" : $"Single-node ({voiceLabel})";
        }

        string voicePart = !string.IsNullOrWhiteSpace(voiceNodeRegion)
            ? voiceNodeRegion.Trim()
            : (!string.IsNullOrWhiteSpace(voiceNodeId) ? voiceNodeId.Trim() : "default");
        string streamPart = !string.IsNullOrWhiteSpace(streamNodeRegion)
            ? streamNodeRegion.Trim()
            : (!string.IsNullOrWhiteSpace(streamNodeId) ? streamNodeId.Trim() : "split");
        return !string.IsNullOrWhiteSpace(liveRoomName)
            ? $"Split · {voicePart} → {streamPart} ({liveRoomName.Trim()})"
            : $"Split · {voicePart} → {streamPart}";
    }

    /// <summary>Strips URL userinfo, query strings, fragments, and JWTs before logging or <c>ToString()</c>.</summary>
    public static string RedactUrlForLog(string? rawUrl)
    {
        if (string.IsNullOrWhiteSpace(rawUrl))
        {
            return "(none)";
        }

        string cleaned = ChannelSwitchStatus.SanitizeError(rawUrl);
        return string.IsNullOrWhiteSpace(cleaned) ? "[redacted]" : cleaned;
    }

    /// <summary>Parses JSON returned by <c>mumbo_voice_stream_room_status_json</c> with strict error redaction.</summary>
    public static bool TryParseJson(string? json, out StreamRoomStatusSnapshot? snapshot)
    {
        snapshot = null;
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

            StreamRoomConnectionPhase phase = StreamRoomConnectionPhase.Disconnected;
            string? failedReason = null;
            if (root.TryGetProperty("state", out JsonElement stateEl))
            {
                if (stateEl.ValueKind == JsonValueKind.String)
                {
                    phase = (stateEl.GetString() ?? string.Empty).Trim().ToLowerInvariant() switch
                    {
                        "connecting" => StreamRoomConnectionPhase.Connecting,
                        "connected" => StreamRoomConnectionPhase.Connected,
                        "reconnecting" => StreamRoomConnectionPhase.Reconnecting,
                        "failed" => StreamRoomConnectionPhase.Failed,
                        _ => StreamRoomConnectionPhase.Disconnected,
                    };
                }
                else if (stateEl.ValueKind == JsonValueKind.Object)
                {
                    if (stateEl.TryGetProperty("Reconnecting", out _)
                        || stateEl.TryGetProperty("reconnecting", out _))
                    {
                        phase = StreamRoomConnectionPhase.Reconnecting;
                    }
                    else if (stateEl.TryGetProperty("Failed", out JsonElement failedEl)
                        || stateEl.TryGetProperty("failed", out failedEl))
                    {
                        phase = StreamRoomConnectionPhase.Failed;
                        if (failedEl.ValueKind == JsonValueKind.Object
                            && failedEl.TryGetProperty("reason", out JsonElement reasonEl)
                            && reasonEl.ValueKind == JsonValueKind.String)
                        {
                            failedReason = reasonEl.GetString();
                        }
                    }
                }
            }

            bool streamSplit = root.TryGetProperty("stream_split", out JsonElement splitEl)
                && splitEl.ValueKind == JsonValueKind.True;
            string? streamNodeId = ReadOptionalNonEmptyString(root, "stream_node_id");
            string? streamNodeRegion = ReadOptionalNonEmptyString(root, "stream_node_region");
            string? roomName = ReadOptionalNonEmptyString(root, "room_name");
            string? rawError = ReadOptionalNonEmptyString(root, "last_error") ?? failedReason;
            string? safeError = string.IsNullOrWhiteSpace(rawError)
                ? null
                : ChannelSwitchStatus.SanitizeError(rawError);

            snapshot = new StreamRoomStatusSnapshot(
                Phase: phase,
                StreamSplit: streamSplit,
                StreamNodeId: streamNodeId,
                StreamNodeRegion: streamNodeRegion,
                RoomName: roomName,
                LastError: safeError);
            return true;
        }
        catch (JsonException)
        {
            return false;
        }
    }

    private static string? ReadOptionalNonEmptyString(JsonElement root, string propertyName)
    {
        if (!root.TryGetProperty(propertyName, out JsonElement el) || el.ValueKind != JsonValueKind.String)
        {
            return null;
        }

        string? value = el.GetString();
        return string.IsNullOrWhiteSpace(value) ? null : value.Trim();
    }
}
public static class VideoFrameSwizzle
{
    /// <summary>
    /// Converts tightly packed or strided RGBA8888 (<c>[R, G, B, A]</c>) pixel data produced by
    /// <c>mumbo_voice_poll_video_frame_rgba</c> into tightly packed BGRA8 (<c>[B, G, R, A]</c>)
    /// required by WinUI 3 <c>WriteableBitmap</c>.
    /// </summary>
    public static int RgbaToBgra(
        ReadOnlySpan<byte> rgbaSource,
        Span<byte> bgraDestination,
        int width,
        int height,
        int sourceStride)
    {
        if (width <= 0 || height <= 0)
        {
            return 0;
        }

        int rowBytes = checked(width * 4);
        if (sourceStride < rowBytes)
        {
            throw new ArgumentOutOfRangeException(nameof(sourceStride), "Source stride must be at least width * 4.");
        }

        int requiredSrc = checked((height - 1) * sourceStride + rowBytes);
        int requiredDst = checked(height * rowBytes);
        if (rgbaSource.Length < requiredSrc)
        {
            throw new ArgumentException("Source buffer is smaller than the frame dimensions and stride.", nameof(rgbaSource));
        }

        if (bgraDestination.Length < requiredDst)
        {
            throw new ArgumentException("Destination buffer is smaller than width * height * 4.", nameof(bgraDestination));
        }

        for (int y = 0; y < height; y++)
        {
            int srcRow = y * sourceStride;
            int dstRow = y * rowBytes;
            for (int x = 0; x < rowBytes; x += 4)
            {
                bgraDestination[dstRow + x] = rgbaSource[srcRow + x + 2];     // B
                bgraDestination[dstRow + x + 1] = rgbaSource[srcRow + x + 1]; // G
                bgraDestination[dstRow + x + 2] = rgbaSource[srcRow + x];     // R
                bgraDestination[dstRow + x + 3] = rgbaSource[srcRow + x + 3]; // A
            }
        }

        return requiredDst;
    }
}

/// <summary>Request payload for POST /api/v1/channels/{id}/participants/{identity}/move.</summary>
public sealed record MoveChannelParticipantRequest(
    [property: JsonPropertyName("target_channel_id")] string TargetChannelId,
    [property: JsonPropertyName("reason")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Reason = null,
    [property: JsonPropertyName("password")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Password = null)
{
    public override string ToString() =>
        $"MoveChannelParticipantRequest {{ TargetChannelId = {TargetChannelId}, Reason = {(Reason is null ? "null" : "[SET]")}, Password = {(Password is null ? "null" : "[REDACTED]")} }}";
}

/// <summary>Request payload for POST /api/v1/admin/rooms/{roomName}/participants/{identity}/move.</summary>
public sealed record AdminMoveRequest(
    [property: JsonPropertyName("target_channel_id")] string TargetChannelId,
    [property: JsonPropertyName("reason")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Reason = null);

/// <summary>
/// Response payload from ACL and admin moderation endpoints (aligned with OpenAPI AdminModerationResponse).
/// </summary>
public sealed record MoveChannelParticipantResponse(
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("action")] string Action,
    [property: JsonPropertyName("ok")] bool Ok,
    [property: JsonPropertyName("reason")] string? Reason = null,
    [property: JsonPropertyName("muted")] bool? Muted = null,
    [property: JsonPropertyName("deafened")] bool? Deafened = null,
    [property: JsonPropertyName("was_muted_before_deafen")] bool? WasMutedBeforeDeafen = null,
    [property: JsonPropertyName("can_subscribe")] bool? CanSubscribe = null,
    [property: JsonPropertyName("muted_track_sids")] IReadOnlyList<string>? MutedTrackSids = null,
    [property: JsonPropertyName("target_channel_id")] string? TargetChannelId = null,
    [property: JsonPropertyName("destination_room")] string? DestinationRoom = null,
    [property: JsonPropertyName("move_mode")] string? MoveMode = null,
    [property: JsonPropertyName("request_id")] string? RequestId = null);

/// <summary>Outcome of a participant move operation surfaced to the UI without exposing secrets.</summary>
public sealed record ParticipantMoveResult(
    bool Succeeded,
    bool RequiresPassword = false,
    bool IsInvalidPassword = false,
    string? ErrorCode = null,
    string? ErrorMessage = null,
    string? MoveMode = null,
    bool UsedAdminFallback = false);

/// <summary>Active <c>@query</c> range located at the composer caret (UTF-16 indices).</summary>
public readonly record struct MentionActiveQuery(
    int StartUtf16Index,
    int EndUtf16Index,
    string Query);

/// <summary>Autocomplete candidate rendered in the floating <c>@</c> mention popover.</summary>
public sealed record MentionCandidate(
    string Identity,
    string DisplayName,
    bool IsAll = false,
    bool IsInActiveChannel = false,
    bool IsOnline = false,
    bool IsRecent = false,
    bool IsIgnored = false,
    string? Alias = null,
    string? AvatarETag = null)
{
    public const string AllIdentity = "all";
    public const string AllDisplayName = "@all";
    public const string AllLocalizedLabel = "@所有人";
}

/// <summary>Kind of inline segment emitted by <see cref="MentionTokenizer"/>.</summary>
public enum MentionSegmentKind
{
    Text = 0,
    All = 1,
    User = 2,
}

/// <summary>Single contiguous segment of a message body (exact concatenation reproduces the original text).</summary>
public readonly record struct MentionSegment(
    MentionSegmentKind Kind,
    string Text,
    string? Identity = null);

/// <summary>
/// Pure UTF-16-safe <c>@</c> mention query parser matching Apple's <c>MumboMentionParser</c> boundary rules.
/// </summary>
public static class MentionQueryParser
{
    public const int MaxQueryLength = 64;

    /// <summary>
    /// Extracts the active <c>@query</c> ending at <paramref name="cursorIndex"/>, or <see langword="null"/>
    /// when the caret is not inside a valid mention trigger (e.g., email addresses like <c>alice@example.com</c>).
    /// </summary>
    public static MentionActiveQuery? ExtractActiveQuery(string? text, int cursorIndex)
    {
        if (string.IsNullOrEmpty(text))
        {
            return null;
        }

        int cursor = Math.Clamp(cursorIndex, 0, text.Length);
        if (cursor == 0)
        {
            return null;
        }

        // Avoid splitting a UTF-16 surrogate pair.
        if (cursor < text.Length && char.IsLowSurrogate(text[cursor]) && char.IsHighSurrogate(text[cursor - 1]))
        {
            return null;
        }

        int pos = cursor - 1;
        while (pos >= 0)
        {
            char c = text[pos];
            if (c == '@')
            {
                if (!IsValidTriggerBoundary(text, pos))
                {
                    return null;
                }

                string query = text[(pos + 1)..cursor];
                if (query.Length > MaxQueryLength)
                {
                    return null;
                }

                return new MentionActiveQuery(pos, cursor, query);
            }

            if (char.IsWhiteSpace(c) || c == '\r' || c == '\n')
            {
                return null;
            }

            if (cursor - pos > MaxQueryLength + 1)
            {
                return null;
            }

            pos--;
        }

        return null;
    }

    /// <summary>
    /// Validates the character immediately preceding <c>@</c>.
    /// Allows start-of-text, whitespace/newline, ASCII/CJK punctuation/brackets, and CJK ideographs.
    /// Rejects email-like prefixes (ASCII letters/digits, <c>.</c>, <c>_</c>, <c>%</c>, <c>+</c>, <c>-</c>).
    /// </summary>
    public static bool IsValidTriggerBoundary(string text, int atIndex)
    {
        if (atIndex <= 0)
        {
            return true;
        }

        char prev = text[atIndex - 1];
        if (IsEmailLocalPartChar(prev))
        {
            return false;
        }

        if (char.IsWhiteSpace(prev) || prev == '\r' || prev == '\n')
        {
            return true;
        }

        if (IsCjkChar(prev))
        {
            return true;
        }

        if (char.IsPunctuation(prev) || char.IsSymbol(prev))
        {
            return true;
        }

        return false;
    }

    private static bool IsEmailLocalPartChar(char c) =>
        (c >= 'a' && c <= 'z')
        || (c >= 'A' && c <= 'Z')
        || (c >= '0' && c <= '9')
        || c == '.'
        || c == '_'
        || c == '%'
        || c == '+'
        || c == '-';

    internal static bool IsCjkChar(char c) =>
        (c >= '\u4E00' && c <= '\u9FFF')
        || (c >= '\u3400' && c <= '\u4DBF')
        || (c >= '\u3040' && c <= '\u30FF')
        || (c >= '\uAC00' && c <= '\uD7AF');
}

/// <summary>Pure deterministic ranking helper for <c>@</c> mention autocomplete candidates.</summary>
public static class MentionCandidateSorter
{
    public static IReadOnlyList<MentionCandidate> Filter(
        string? query,
        IEnumerable<MentionCandidate>? users,
        string? localIdentity,
        bool includeAll,
        bool isDirectMessage,
        int maxResults = 24)
    {
        string q = (query ?? string.Empty).Trim();
        string local = localIdentity?.Trim() ?? string.Empty;
        int cap = Math.Max(1, maxResults);

        var results = new List<MentionCandidate>();
        bool allowAll = includeAll && !isDirectMessage;
        if (allowAll && MatchesAllQuery(q))
        {
            results.Add(new MentionCandidate(
                Identity: MentionCandidate.AllIdentity,
                DisplayName: MentionCandidate.AllDisplayName,
                IsAll: true,
                IsInActiveChannel: true,
                IsOnline: true));
        }

        if (users is null)
        {
            return results;
        }

        var seen = new HashSet<string>(StringComparer.Ordinal);
        var scored = new List<(MentionCandidate Candidate, int Tier, int MatchRank)>();

        foreach (MentionCandidate user in users)
        {
            if (user.IsAll)
            {
                continue;
            }

            string id = user.Identity?.Trim() ?? string.Empty;
            if (id.Length == 0 || (local.Length > 0 && string.Equals(id, local, StringComparison.Ordinal)))
            {
                continue;
            }

            if (!seen.Add(id))
            {
                continue;
            }

            int matchRank = ComputeMatchRank(user, q);
            if (matchRank < 0)
            {
                continue;
            }

            int tier = user.IsInActiveChannel
                ? 0
                : (user.IsOnline ? 1 : (user.IsRecent ? 2 : 3));
            scored.Add((user with { Identity = id }, tier, matchRank));
        }

        scored.Sort(static (lhs, rhs) =>
        {
            int tierCmp = lhs.Tier.CompareTo(rhs.Tier);
            if (tierCmp != 0)
            {
                return tierCmp;
            }

            int rankCmp = lhs.MatchRank.CompareTo(rhs.MatchRank);
            if (rankCmp != 0)
            {
                return rankCmp;
            }

            int nameCi = string.Compare(lhs.Candidate.DisplayName, rhs.Candidate.DisplayName, StringComparison.OrdinalIgnoreCase);
            if (nameCi != 0)
            {
                return nameCi;
            }

            int nameCs = string.Compare(lhs.Candidate.DisplayName, rhs.Candidate.DisplayName, StringComparison.Ordinal);
            if (nameCs != 0)
            {
                return nameCs;
            }

            return string.Compare(lhs.Candidate.Identity, rhs.Candidate.Identity, StringComparison.Ordinal);
        });

        int remaining = Math.Max(0, cap - results.Count);
        for (int i = 0; i < scored.Count && i < remaining; i++)
        {
            results.Add(scored[i].Candidate);
        }

        return results;
    }

    private static bool MatchesAllQuery(string q)
    {
        if (q.Length == 0)
        {
            return true;
        }

        return "all".StartsWith(q, StringComparison.OrdinalIgnoreCase)
            || "所有人".StartsWith(q, StringComparison.OrdinalIgnoreCase)
            || "everyone".StartsWith(q, StringComparison.OrdinalIgnoreCase);
    }

    private static int ComputeMatchRank(MentionCandidate user, string q)
    {
        if (q.Length == 0)
        {
            return 0;
        }

        string name = user.DisplayName ?? string.Empty;
        string alias = user.Alias ?? string.Empty;
        string id = user.Identity ?? string.Empty;

        if (name.StartsWith(q, StringComparison.OrdinalIgnoreCase)
            || alias.StartsWith(q, StringComparison.OrdinalIgnoreCase)
            || id.StartsWith(q, StringComparison.OrdinalIgnoreCase))
        {
            return 0;
        }

        if (name.Contains(q, StringComparison.OrdinalIgnoreCase)
            || alias.Contains(q, StringComparison.OrdinalIgnoreCase)
            || id.Contains(q, StringComparison.OrdinalIgnoreCase))
        {
            return 1;
        }

        return -1;
    }
}

/// <summary>
/// Pure tokenizer and extraction helper for structured <c>@user</c> and <c>@all</c> mentions.
/// Guarantees exact text reconstruction invariant: <c>string.Concat(tokens.Select(t => t.Text)) == body</c>.
/// </summary>
public static class MentionTokenizer
{
    public const int MaxMentionIdentities = 50;
    public const int MaxMentionIdentityLength = 128;

    private static readonly string[] AllTokens = ["@所有人", "@all"];

    /// <summary>Normalizes, deduplicates preserving order, validates, and caps mention identities.</summary>
    public static IReadOnlyList<string>? NormalizeMentionIdentities(IReadOnlyList<string>? raw)
    {
        if (raw is null || raw.Count == 0)
        {
            return null;
        }

        var result = new List<string>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (string item in raw)
        {
            string trimmed = item?.Trim() ?? string.Empty;
            if (trimmed.Length == 0 || trimmed.Length > MaxMentionIdentityLength)
            {
                continue;
            }

            if (ContainsControlChar(trimmed))
            {
                continue;
            }

            if (seen.Add(trimmed))
            {
                result.Add(trimmed);
                if (result.Count >= MaxMentionIdentities)
                {
                    break;
                }
            }
        }

        return result.Count == 0 ? null : result;
    }

    /// <summary>
    /// Extracts structured mentions actually present in <paramref name="text"/> to prevent phantom mentions.
    /// Always forces <c>MentionAll = false</c> when <paramref name="isDirectMessage"/> is <see langword="true"/>.
    /// </summary>
    public static (IReadOnlyList<string>? MentionIdentities, bool MentionAll) ExtractMentions(
        string? text,
        IEnumerable<string>? candidateIdentities,
        bool isDirectMessage = false)
    {
        if (string.IsNullOrEmpty(text))
        {
            return (null, false);
        }

        bool mentionAll = false;
        var sortedIdentities = candidateIdentities is null
            ? []
            : candidateIdentities
                .Where(id => !string.IsNullOrWhiteSpace(id))
                .Select(id => id.Trim())
                .Distinct(StringComparer.Ordinal)
                .OrderByDescending(id => id.Length)
                .ThenBy(id => id, StringComparer.Ordinal)
                .ToArray();

        var found = new List<string>();
        var seen = new HashSet<string>(StringComparer.Ordinal);

        int i = 0;
        while (i < text.Length)
        {
            if (text[i] == '@' && MentionQueryParser.IsValidTriggerBoundary(text, i))
            {
                if (!isDirectMessage && TryMatchAllToken(text, i, out int allLen))
                {
                    mentionAll = true;
                    i += allLen;
                    continue;
                }

                string? matchedId = TryMatchIdentityToken(text, i, sortedIdentities);
                if (matchedId is not null)
                {
                    if (seen.Add(matchedId) && found.Count < MaxMentionIdentities)
                    {
                        found.Add(matchedId);
                    }

                    i += 1 + matchedId.Length;
                    continue;
                }
            }

            i++;
        }

        return (found.Count == 0 ? null : found, mentionAll);
    }

    /// <summary>
    /// Splits <paramref name="body"/> into contiguous plain-text and structured mention segments.
    /// Exact text reconstruction invariant is always preserved.
    /// Only highlights <c>@all</c>/<c>@所有人</c> when <paramref name="mentionAll"/> is <see langword="true"/>.
    /// </summary>
    public static IReadOnlyList<MentionSegment> Tokenize(
        string? body,
        IReadOnlyList<string>? mentionIdentities,
        bool mentionAll)
    {
        if (string.IsNullOrEmpty(body))
        {
            return [];
        }

        bool hasIds = mentionIdentities is { Count: > 0 };
        if (!mentionAll && !hasIds)
        {
            return [new MentionSegment(MentionSegmentKind.Text, body)];
        }

        string[] sortedIdentities = hasIds
            ? mentionIdentities!
                .Where(id => !string.IsNullOrWhiteSpace(id))
                .Select(id => id.Trim())
                .Distinct(StringComparer.Ordinal)
                .OrderByDescending(id => id.Length)
                .ThenBy(id => id, StringComparer.Ordinal)
                .ToArray()
            : [];

        var segments = new List<MentionSegment>();
        int textStart = 0;
        int i = 0;

        while (i < body.Length)
        {
            if (body[i] == '@' && MentionQueryParser.IsValidTriggerBoundary(body, i))
            {
                if (mentionAll && TryMatchAllToken(body, i, out int allLen))
                {
                    if (i > textStart)
                    {
                        segments.Add(new MentionSegment(MentionSegmentKind.Text, body[textStart..i]));
                    }

                    segments.Add(new MentionSegment(MentionSegmentKind.All, body[i..(i + allLen)], MentionCandidate.AllIdentity));
                    i += allLen;
                    textStart = i;
                    continue;
                }

                string? matchedId = TryMatchIdentityToken(body, i, sortedIdentities);
                if (matchedId is not null)
                {
                    if (i > textStart)
                    {
                        segments.Add(new MentionSegment(MentionSegmentKind.Text, body[textStart..i]));
                    }

                    int tokenLen = 1 + matchedId.Length;
                    segments.Add(new MentionSegment(MentionSegmentKind.User, body[i..(i + tokenLen)], matchedId));
                    i += tokenLen;
                    textStart = i;
                    continue;
                }
            }

            i++;
        }

        if (textStart < body.Length)
        {
            segments.Add(new MentionSegment(MentionSegmentKind.Text, body[textStart..]));
        }

        return segments;
    }

    private static bool TryMatchAllToken(string text, int atIndex, out int tokenLength)
    {
        foreach (string token in AllTokens)
        {
            if (text.Length - atIndex >= token.Length
                && string.Compare(text, atIndex, token, 0, token.Length, StringComparison.OrdinalIgnoreCase) == 0
                && IsValidTokenEndBoundary(text, atIndex + token.Length))
            {
                tokenLength = token.Length;
                return true;
            }
        }

        tokenLength = 0;
        return false;
    }

    private static string? TryMatchIdentityToken(string text, int atIndex, string[] sortedIdentities)
    {
        int afterAt = atIndex + 1;
        foreach (string id in sortedIdentities)
        {
            if (text.Length - afterAt >= id.Length
                && string.Compare(text, afterAt, id, 0, id.Length, StringComparison.Ordinal) == 0
                && IsValidTokenEndBoundary(text, afterAt + id.Length))
            {
                return id;
            }
        }

        return null;
    }

    private static bool IsValidTokenEndBoundary(string text, int endIndex)
    {
        if (endIndex >= text.Length)
        {
            return true;
        }

        char next = text[endIndex];
        return char.IsWhiteSpace(next)
            || char.IsPunctuation(next)
            || char.IsSymbol(next)
            || MentionQueryParser.IsCjkChar(next)
            || next == '\r'
            || next == '\n';
    }

    private static bool ContainsControlChar(string value)
    {
        foreach (char c in value)
        {
            if (char.IsControl(c))
            {
                return true;
            }
        }

        return false;
    }
}

/// <summary>Pure predicate determining whether a chat message mentions the local user.</summary>
public static class MentionMatcher
{
    /// <summary>
    /// Returns <see langword="true"/> when <paramref name="msg"/> mentions <paramref name="localIdentity"/>
    /// or <c>@all</c> (in channels only). Always suppresses self-sent messages, system messages,
    /// and <c>mention_all</c> on direct messages.
    /// </summary>
    public static bool IsMentioningUser(ChatMessage? msg, string? localIdentity) =>
        IsMentioningUser(msg, localIdentity, msg?.IsDirectMessage == true);

    /// <summary>Overload with explicit direct-message flag.</summary>
    public static bool IsMentioningUser(ChatMessage? msg, string? localIdentity, bool isDirectMessage)
    {
        if (msg is null || msg.IsSystem || string.IsNullOrWhiteSpace(localIdentity))
        {
            return false;
        }

        string local = localIdentity.Trim();
        if (string.Equals(msg.SenderIdentity?.Trim(), local, StringComparison.Ordinal))
        {
            return false;
        }

        if (!isDirectMessage && !msg.IsDirectMessage && msg.MentionAll)
        {
            return true;
        }

        if (msg.MentionIdentities is { Count: > 0 } ids)
        {
            foreach (string id in ids)
            {
                if (string.Equals(id?.Trim(), local, StringComparison.Ordinal))
                {
                    return true;
                }
            }
        }

        return false;
    }
}
