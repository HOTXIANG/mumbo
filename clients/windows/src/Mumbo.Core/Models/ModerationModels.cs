using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using Mumbo.Core.Services;

namespace Mumbo.Core.Models;

// ---------------------------------------------------------------------------
// Admin Operator Auth & Roles
// ---------------------------------------------------------------------------

/// <summary>Operator role returned by <c>/api/v1/admin/auth/login</c> and <c>/api/v1/admin/auth/me</c>.</summary>
public enum AdminRole
{
    Viewer = 0,
    Moderator = 1,
    Admin = 2,
}

/// <summary>Wire-format and capability helpers for <see cref="AdminRole"/>.</summary>
public static class AdminRoleExtensions
{
    public static string ToWireValue(this AdminRole role) => role switch
    {
        AdminRole.Admin => "admin",
        AdminRole.Moderator => "moderator",
        _ => "viewer",
    };

    public static string DisplayName(this AdminRole role) => role switch
    {
        AdminRole.Admin => "Admin",
        AdminRole.Moderator => "Moderator",
        _ => "Viewer",
    };

    public static AdminRole ParseOrDefault(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return AdminRole.Viewer;
        }

        return raw.Trim().ToLowerInvariant() switch
        {
            "admin" or "owner" => AdminRole.Admin,
            "moderator" => AdminRole.Moderator,
            _ => AdminRole.Viewer,
        };
    }

    public static bool CanModerate(this AdminRole role) => role is AdminRole.Moderator or AdminRole.Admin;

    public static bool CanManageIpBans(this AdminRole role) => role == AdminRole.Admin;

    public static bool CanManageRegisteredUsers(this AdminRole role) => role == AdminRole.Admin;

    public static bool CanManageRoles(this AdminRole role) => role == AdminRole.Admin;

    public static bool CanManageChannelAcl(this AdminRole role) => role == AdminRole.Admin;
}

/// <summary>Payload for <c>POST /api/v1/admin/auth/login</c>.</summary>
public sealed record AdminLoginRequest(
    [property: JsonPropertyName("token")] string Token)
{
    public override string ToString() => "AdminLoginRequest { Token = [REDACTED] }";
}

/// <summary>Operator session payload from <c>/api/v1/admin/auth/login</c> and <c>/api/v1/admin/auth/me</c>.</summary>
public sealed record AdminSessionResponse(
    [property: JsonPropertyName("subject")] string Subject,
    [property: JsonPropertyName("role")] string Role,
    [property: JsonPropertyName("auth_method")] string AuthMethod,
    [property: JsonPropertyName("csrf_token")] string? CsrfToken = null,
    [property: JsonPropertyName("expires_at")] string? ExpiresAt = null)
{
    [JsonIgnore]
    public AdminRole ParsedRole => AdminRoleExtensions.ParseOrDefault(Role);

    public override string ToString() =>
        $"AdminSessionResponse {{ Subject = {Subject}, Role = {Role}, AuthMethod = {AuthMethod}, CsrfToken = {(CsrfToken is null ? "null" : "[REDACTED]")}, ExpiresAt = {ExpiresAt ?? "null"} }}";
}

// ---------------------------------------------------------------------------
// Rooms & Participant Moderation
// ---------------------------------------------------------------------------

public sealed record AdminRoomSummary(
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("channel_id")] string? ChannelId = null,
    [property: JsonPropertyName("channel_name")] string? ChannelName = null,
    [property: JsonPropertyName("num_participants")] int NumParticipants = 0,
    [property: JsonPropertyName("max_participants")] int MaxParticipants = 0,
    [property: JsonPropertyName("active")] bool Active = false,
    [property: JsonPropertyName("metadata")] string? Metadata = null,
    [property: JsonPropertyName("started_at")] string? StartedAt = null);

public sealed record AdminRoomsResponse(
    [property: JsonPropertyName("rooms")] IReadOnlyList<AdminRoomSummary> Rooms,
    [property: JsonPropertyName("active_count")] int ActiveCount = 0,
    [property: JsonPropertyName("total_users")] int TotalUsers = 0,
    [property: JsonPropertyName("source")] string? Source = null,
    [property: JsonPropertyName("last_updated_at")] string? LastUpdatedAt = null,
    [property: JsonPropertyName("stale")] bool Stale = false,
    [property: JsonPropertyName("warning")] string? Warning = null);

public sealed record AdminParticipantSummary(
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("display_name")] string DisplayName,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("channel_id")] string? ChannelId = null,
    [property: JsonPropertyName("is_muted")] bool IsMuted = false,
    [property: JsonPropertyName("is_deafened")] bool IsDeafened = false,
    [property: JsonPropertyName("was_muted_before_deafen")] bool WasMutedBeforeDeafen = false,
    [property: JsonPropertyName("can_subscribe")] bool? CanSubscribe = null,
    [property: JsonPropertyName("can_publish")] bool? CanPublish = null,
    [property: JsonPropertyName("joined_at")] string? JoinedAt = null);

public sealed record AdminRoomParticipantsResponse(
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("participants")] IReadOnlyList<AdminParticipantSummary> Participants,
    [property: JsonPropertyName("channel_id")] string? ChannelId = null,
    [property: JsonPropertyName("source")] string? Source = null,
    [property: JsonPropertyName("last_updated_at")] string? LastUpdatedAt = null,
    [property: JsonPropertyName("stale")] bool Stale = false,
    [property: JsonPropertyName("warning")] string? Warning = null);

public sealed record AdminKickRequest(
    [property: JsonPropertyName("reason")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Reason = null);

public sealed record AdminMuteRequest(
    [property: JsonPropertyName("muted")] bool Muted,
    [property: JsonPropertyName("reason")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Reason = null);

public sealed record AdminDeafenRequest(
    [property: JsonPropertyName("deafened")] bool Deafened,
    [property: JsonPropertyName("reason")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Reason = null);

/// <summary>Response returned by admin kick, mute, deafen, and move endpoints.</summary>
public sealed record AdminModerationResponse(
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

// ---------------------------------------------------------------------------
// Bans & Strict IPv4/IPv6 CIDR Validation
// ---------------------------------------------------------------------------

public sealed record AdminBan(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("reason")] string Reason,
    [property: JsonPropertyName("version")] long Version,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("updated_at")] string UpdatedAt,
    [property: JsonPropertyName("identity")] string? Identity = null,
    [property: JsonPropertyName("ip_cidr")] string? IpCidr = null,
    [property: JsonPropertyName("expires_at")] string? ExpiresAt = null,
    [property: JsonPropertyName("created_by")] string? CreatedBy = null,
    [property: JsonPropertyName("disconnected_count")] int? DisconnectedCount = null)
{
    [JsonIgnore]
    public bool IsPermanent => string.IsNullOrWhiteSpace(ExpiresAt);

    [JsonIgnore]
    public bool IsIpMasked => MumboCidrValidator.IsMasked(IpCidr);
}

public sealed record AdminBanListResponse(
    [property: JsonPropertyName("bans")] IReadOnlyList<AdminBan> Bans);

public sealed record AdminCreateBanRequest(
    [property: JsonPropertyName("identity")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Identity = null,
    [property: JsonPropertyName("ip_cidr")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? IpCidr = null,
    [property: JsonPropertyName("reason")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Reason = null,
    [property: JsonPropertyName("expires_at")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? ExpiresAt = null,
    [property: JsonPropertyName("disconnect_active")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    bool? DisconnectActive = null);

/// <summary>Represents the tri-state expiry patch for <c>PATCH /api/v1/admin/bans/{id}</c>.</summary>
public enum AdminBanExpiryPatchKind
{
    Unchanged = 0,
    Set = 1,
    ClearPermanent = 2,
}

public readonly record struct AdminBanExpiryPatch(AdminBanExpiryPatchKind Kind, string? Iso8601)
{
    public static AdminBanExpiryPatch Unchanged => new(AdminBanExpiryPatchKind.Unchanged, null);

    public static AdminBanExpiryPatch ClearPermanent => new(AdminBanExpiryPatchKind.ClearPermanent, null);

    public static AdminBanExpiryPatch Set(string iso8601) =>
        new(AdminBanExpiryPatchKind.Set, string.IsNullOrWhiteSpace(iso8601)
            ? throw new ArgumentException("Expiry timestamp must not be empty.", nameof(iso8601))
            : iso8601.Trim());
}

/// <summary>
/// Patch payload for <c>PATCH /api/v1/admin/bans/{id}</c>.
/// Serializes explicit <c>"expires_at": null</c> when <see cref="Expiry"/> is
/// <see cref="AdminBanExpiryPatch.ClearPermanent"/> and omits it when <see cref="AdminBanExpiryPatch.Unchanged"/>.
/// </summary>
[JsonConverter(typeof(AdminUpdateBanRequestJsonConverter))]
public sealed record AdminUpdateBanRequest(
    string? Identity = null,
    string? IpCidr = null,
    string? Reason = null,
    AdminBanExpiryPatch Expiry = default,
    long? Version = null);

public sealed class AdminUpdateBanRequestJsonConverter : JsonConverter<AdminUpdateBanRequest>
{
    public override AdminUpdateBanRequest? Read(
        ref Utf8JsonReader reader,
        Type typeToConvert,
        JsonSerializerOptions options)
    {
        if (reader.TokenType == JsonTokenType.Null)
        {
            return null;
        }

        using JsonDocument doc = JsonDocument.ParseValue(ref reader);
        JsonElement root = doc.RootElement;
        string? identity = root.TryGetProperty("identity", out JsonElement idEl) && idEl.ValueKind == JsonValueKind.String
            ? idEl.GetString()
            : null;
        string? ipCidr = root.TryGetProperty("ip_cidr", out JsonElement ipEl) && ipEl.ValueKind == JsonValueKind.String
            ? ipEl.GetString()
            : null;
        string? reason = root.TryGetProperty("reason", out JsonElement rEl) && rEl.ValueKind == JsonValueKind.String
            ? rEl.GetString()
            : null;
        AdminBanExpiryPatch expiry = AdminBanExpiryPatch.Unchanged;
        if (root.TryGetProperty("expires_at", out JsonElement expEl))
        {
            expiry = expEl.ValueKind == JsonValueKind.Null
                ? AdminBanExpiryPatch.ClearPermanent
                : expEl.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(expEl.GetString())
                    ? AdminBanExpiryPatch.Set(expEl.GetString()!)
                    : AdminBanExpiryPatch.Unchanged;
        }

        long? version = root.TryGetProperty("version", out JsonElement verEl) && verEl.TryGetInt64(out long v)
            ? v
            : null;

        return new AdminUpdateBanRequest(identity, ipCidr, reason, expiry, version);
    }

    public override void Write(
        Utf8JsonWriter writer,
        AdminUpdateBanRequest value,
        JsonSerializerOptions options)
    {
        writer.WriteStartObject();
        if (value.Identity is not null)
        {
            writer.WriteString("identity", value.Identity);
        }

        if (value.IpCidr is not null)
        {
            writer.WriteString("ip_cidr", value.IpCidr);
        }

        if (value.Reason is not null)
        {
            writer.WriteString("reason", value.Reason);
        }

        switch (value.Expiry.Kind)
        {
            case AdminBanExpiryPatchKind.Set when value.Expiry.Iso8601 is not null:
                writer.WriteString("expires_at", value.Expiry.Iso8601);
                break;
            case AdminBanExpiryPatchKind.ClearPermanent:
                writer.WriteNull("expires_at");
                break;
        }

        if (value.Version is long version)
        {
            writer.WriteNumber("version", version);
        }

        writer.WriteEndObject();
    }
}

public enum BanDurationPreset
{
    FifteenMinutes = 0,
    OneHour = 1,
    OneDay = 2,
    SevenDays = 3,
    Permanent = 4,
}

public static class BanDurationPresetExtensions
{
    public static IReadOnlyList<BanDurationPreset> All { get; } =
    [
        BanDurationPreset.FifteenMinutes,
        BanDurationPreset.OneHour,
        BanDurationPreset.OneDay,
        BanDurationPreset.SevenDays,
        BanDurationPreset.Permanent,
    ];

    public static string DisplayName(this BanDurationPreset preset) => preset switch
    {
        BanDurationPreset.FifteenMinutes => "15 minutes",
        BanDurationPreset.OneHour => "1 hour",
        BanDurationPreset.OneDay => "24 hours",
        BanDurationPreset.SevenDays => "7 days",
        _ => "Permanent",
    };

    public static string? ComputeExpiresAtIso8601(this BanDurationPreset preset, DateTimeOffset? now = null)
    {
        TimeSpan? offset = preset switch
        {
            BanDurationPreset.FifteenMinutes => TimeSpan.FromMinutes(15),
            BanDurationPreset.OneHour => TimeSpan.FromHours(1),
            BanDurationPreset.OneDay => TimeSpan.FromHours(24),
            BanDurationPreset.SevenDays => TimeSpan.FromDays(7),
            _ => null,
        };

        if (offset is null)
        {
            return null;
        }

        DateTimeOffset target = (now ?? DateTimeOffset.UtcNow).ToUniversalTime().Add(offset.Value);
        return target.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture);
    }
}

public enum CidrAddressFamily
{
    IPv4 = 0,
    IPv6 = 1,
}

public sealed record ValidatedCidr(
    CidrAddressFamily Family,
    string CanonicalCidr,
    int PrefixLength);

public enum CidrValidationError
{
    None = 0,
    Empty = 1,
    ZoneIdentifierNotAllowed = 2,
    MalformedAddress = 3,
    InvalidPrefixLength = 4,
    WildcardPrefixNotAllowed = 5,
    Ipv4MappedPrefixTooShort = 6,
}

public sealed record CidrValidationResult(
    bool IsValid,
    CidrValidationError Error,
    ValidatedCidr? Value,
    string? Message)
{
    public static CidrValidationResult Success(ValidatedCidr value) =>
        new(true, CidrValidationError.None, value, null);

    public static CidrValidationResult Failure(CidrValidationError error, string message) =>
        new(false, error, null, message);
}

/// <summary>
/// Pure, strict IPv4/IPv6 CIDR validator matching the server's <c>net/netip</c> rules.
/// Uses <see cref="IPAddress.TryParse(string?, out IPAddress?)"/> with strict dotted-quad IPv4 checks,
/// prefix bounds (<c>0..32</c> / <c>0..128</c>), host-bit masking, and IPv4-mapped IPv6 unmapping.
/// Never collapses malformed input to <c>0.0.0.0</c> or <c>::</c>.
/// </summary>
public static class MumboCidrValidator
{
    /// <summary>Returns <see langword="true"/> when the server returned a masked CIDR value.</summary>
    public static bool IsMasked(string? raw) =>
        !string.IsNullOrEmpty(raw) && raw.Contains('*', StringComparison.Ordinal);

    /// <summary>
    /// Validates and canonicalizes an IPv4 or IPv6 address or CIDR prefix.
    /// Rejects wildcard <c>/0</c> prefixes by default to match server policy rules.
    /// </summary>
    public static CidrValidationResult Validate(string? raw, bool allowWildcard = false)
    {
        string trimmed = (raw ?? string.Empty).Trim();
        if (trimmed.Length == 0)
        {
            return CidrValidationResult.Failure(
                CidrValidationError.Empty,
                "IP address or CIDR prefix cannot be empty.");
        }

        if (trimmed.Contains('%', StringComparison.Ordinal))
        {
            return CidrValidationResult.Failure(
                CidrValidationError.ZoneIdentifierNotAllowed,
                "IPv6 zone identifiers (e.g. %en0) are not allowed.");
        }

        if (trimmed.Any(char.IsWhiteSpace))
        {
            return CidrValidationResult.Failure(
                CidrValidationError.MalformedAddress,
                $"Invalid IPv4 or IPv6 address: \"{trimmed}\".");
        }

        string[] parts = trimmed.Split('/');
        if (parts.Length is < 1 or > 2)
        {
            return CidrValidationResult.Failure(
                CidrValidationError.MalformedAddress,
                $"Invalid IPv4 or IPv6 address: \"{trimmed}\".");
        }

        string addressText = parts[0];
        if (addressText.Length == 0)
        {
            return CidrValidationResult.Failure(
                CidrValidationError.MalformedAddress,
                $"Invalid IPv4 or IPv6 address: \"{trimmed}\".");
        }

        int? explicitPrefix = null;
        if (parts.Length == 2)
        {
            string prefixText = parts[1];
            if (prefixText.Length == 0
                || !prefixText.All(c => c is >= '0' and <= '9')
                || (prefixText.Length > 1 && prefixText[0] == '0')
                || !int.TryParse(prefixText, NumberStyles.None, CultureInfo.InvariantCulture, out int parsedPrefix))
            {
                return CidrValidationResult.Failure(
                    CidrValidationError.InvalidPrefixLength,
                    $"Invalid CIDR prefix length: \"{prefixText}\".");
            }

            explicitPrefix = parsedPrefix;
        }

        return addressText.Contains(':', StringComparison.Ordinal)
            ? ValidateIPv6(addressText, explicitPrefix, allowWildcard)
            : ValidateIPv4(addressText, explicitPrefix, allowWildcard);
    }

    private static CidrValidationResult ValidateIPv4(
        string addressText,
        int? explicitPrefix,
        bool allowWildcard)
    {
        // Strict dotted-quad check: 4 decimal octets, no leading zeros (e.g. 010), no shorthand (e.g. 10.1).
        string[] octets = addressText.Split('.');
        if (octets.Length != 4)
        {
            return CidrValidationResult.Failure(
                CidrValidationError.MalformedAddress,
                $"Invalid IPv4 or IPv6 address: \"{addressText}\".");
        }

        foreach (string octet in octets)
        {
            if (octet.Length is 0 or > 3
                || !octet.All(c => c is >= '0' and <= '9')
                || (octet.Length > 1 && octet[0] == '0')
                || !int.TryParse(octet, NumberStyles.None, CultureInfo.InvariantCulture, out int val)
                || val is < 0 or > 255)
            {
                return CidrValidationResult.Failure(
                    CidrValidationError.MalformedAddress,
                    $"Invalid IPv4 or IPv6 address: \"{addressText}\".");
            }
        }

        if (!IPAddress.TryParse(addressText, out IPAddress? parsed)
            || parsed.AddressFamily != AddressFamily.InterNetwork)
        {
            return CidrValidationResult.Failure(
                CidrValidationError.MalformedAddress,
                $"Invalid IPv4 or IPv6 address: \"{addressText}\".");
        }

        int bits = explicitPrefix ?? 32;
        if (bits is < 0 or > 32)
        {
            return CidrValidationResult.Failure(
                CidrValidationError.InvalidPrefixLength,
                $"Invalid CIDR prefix length: \"{bits}\" (expected 0..32 for IPv4).");
        }

        if (bits == 0 && !allowWildcard)
        {
            return CidrValidationResult.Failure(
                CidrValidationError.WildcardPrefixNotAllowed,
                "Wildcard /0 prefixes are not allowed.");
        }

        byte[] bytes = parsed.GetAddressBytes();
        MaskBytes(bytes, bits);
        var masked = new IPAddress(bytes);
        return CidrValidationResult.Success(
            new ValidatedCidr(CidrAddressFamily.IPv4, $"{masked}/{bits}", bits));
    }

    private static CidrValidationResult ValidateIPv6(
        string addressText,
        int? explicitPrefix,
        bool allowWildcard)
    {
        if (addressText.Contains('[', StringComparison.Ordinal)
            || addressText.Contains(']', StringComparison.Ordinal))
        {
            return CidrValidationResult.Failure(
                CidrValidationError.MalformedAddress,
                $"Invalid IPv4 or IPv6 address: \"{addressText}\".");
        }

        if (!IPAddress.TryParse(addressText, out IPAddress? parsed)
            || parsed.AddressFamily != AddressFamily.InterNetworkV6)
        {
            return CidrValidationResult.Failure(
                CidrValidationError.MalformedAddress,
                $"Invalid IPv4 or IPv6 address: \"{addressText}\".");
        }

        int bits = explicitPrefix ?? 128;
        if (bits is < 0 or > 128)
        {
            return CidrValidationResult.Failure(
                CidrValidationError.InvalidPrefixLength,
                $"Invalid CIDR prefix length: \"{bits}\" (expected 0..128 for IPv6).");
        }

        if (bits == 0 && !allowWildcard)
        {
            return CidrValidationResult.Failure(
                CidrValidationError.WildcardPrefixNotAllowed,
                "Wildcard /0 prefixes are not allowed.");
        }

        byte[] bytes = parsed.GetAddressBytes();
        if (parsed.IsIPv4MappedToIPv6)
        {
            if (bits < 96)
            {
                return CidrValidationResult.Failure(
                    CidrValidationError.Ipv4MappedPrefixTooShort,
                    $"IPv4-mapped IPv6 prefix length /{bits} must be at least /96.");
            }

            int v4Bits = bits - 96;
            if (v4Bits == 0 && !allowWildcard)
            {
                return CidrValidationResult.Failure(
                    CidrValidationError.WildcardPrefixNotAllowed,
                    "Wildcard /0 prefixes are not allowed.");
            }

            byte[] v4Bytes = new byte[4];
            Array.Copy(bytes, 12, v4Bytes, 0, 4);
            MaskBytes(v4Bytes, v4Bits);
            var maskedV4 = new IPAddress(v4Bytes);
            return CidrValidationResult.Success(
                new ValidatedCidr(CidrAddressFamily.IPv4, $"{maskedV4}/{v4Bits}", v4Bits));
        }

        MaskBytes(bytes, bits);
        var maskedV6 = new IPAddress(bytes);
        return CidrValidationResult.Success(
            new ValidatedCidr(CidrAddressFamily.IPv6, $"{maskedV6}/{bits}", bits));
    }

    private static void MaskBytes(byte[] bytes, int prefixBits)
    {
        int fullBytes = prefixBits / 8;
        int remainingBits = prefixBits % 8;
        if (fullBytes >= bytes.Length)
        {
            return;
        }

        if (remainingBits > 0)
        {
            byte mask = (byte)(0xFF << (8 - remainingBits));
            bytes[fullBytes] &= mask;
            for (int i = fullBytes + 1; i < bytes.Length; i++)
            {
                bytes[i] = 0;
            }
        }
        else
        {
            for (int i = fullBytes; i < bytes.Length; i++)
            {
                bytes[i] = 0;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// RBAC Roles & Channel Role/ACL Overrides
// ---------------------------------------------------------------------------

/// <summary>Canonical server ACL permission names (matches <c>server/internal/acl/acl.go</c>).</summary>
public static class AclPermissionNames
{
    public const string Traverse = "traverse";
    public const string Enter = "enter";
    public const string Speak = "speak";
    public const string TextMessage = "text_message";
    public const string ScreenShare = "screen_share";
    public const string ScreenShareAudio = "screen_share_audio";
    public const string Camera = "camera";
    public const string WriteAcl = "write_acl";
    public const string Move = "move";
    public const string ManageMessages = "manage_messages";
    public const string CreateInvite = "create_invite";

    public static IReadOnlyList<string> All { get; } =
    [
        Traverse,
        Enter,
        Speak,
        TextMessage,
        ScreenShare,
        ScreenShareAudio,
        Camera,
        WriteAcl,
        Move,
        ManageMessages,
        CreateInvite,
    ];

    private static readonly HashSet<string> ValidSet = new(All, StringComparer.Ordinal);

    public static bool IsValid(string? permission) =>
        !string.IsNullOrEmpty(permission) && ValidSet.Contains(permission);

    public static string DisplayName(string permission) => permission switch
    {
        Traverse => "Traverse",
        Enter => "Enter Channel",
        Speak => "Speak",
        TextMessage => "Send Messages",
        ScreenShare => "Screen Share",
        ScreenShareAudio => "Share System Audio",
        Camera => "Camera Video",
        WriteAcl => "Manage ACL",
        Move => "Move Participants",
        ManageMessages => "Manage Messages",
        CreateInvite => "Create Invites",
        _ => permission,
    };
}

public sealed record AclSyncError(
    [property: JsonPropertyName("channel_id")] string ChannelId,
    [property: JsonPropertyName("room_name")] string RoomName,
    [property: JsonPropertyName("action")] string Action,
    [property: JsonPropertyName("error")] string Error,
    [property: JsonPropertyName("identity")] string? Identity = null);

public sealed record RbacRole(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("rank")] int Rank,
    [property: JsonPropertyName("is_system")] bool IsSystem,
    [property: JsonPropertyName("version")] long Version,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("updated_at")] string UpdatedAt,
    [property: JsonPropertyName("description")] string? Description = null,
    [property: JsonPropertyName("allow")] IReadOnlyList<string>? Allow = null,
    [property: JsonPropertyName("deny")] IReadOnlyList<string>? Deny = null);

public sealed record RbacRoleListResponse(
    [property: JsonPropertyName("roles")] IReadOnlyList<RbacRole> Roles);

public sealed record CreateRbacRoleRequest(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("rank")] int Rank,
    [property: JsonPropertyName("description")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Description = null,
    [property: JsonPropertyName("allow")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    IReadOnlyList<string>? Allow = null,
    [property: JsonPropertyName("deny")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    IReadOnlyList<string>? Deny = null);

public sealed record UpdateRbacRoleRequest(
    [property: JsonPropertyName("name")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Name = null,
    [property: JsonPropertyName("description")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Description = null,
    [property: JsonPropertyName("rank")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    int? Rank = null,
    [property: JsonPropertyName("allow")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    IReadOnlyList<string>? Allow = null,
    [property: JsonPropertyName("deny")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    IReadOnlyList<string>? Deny = null,
    [property: JsonPropertyName("version")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    long? Version = null);

public sealed record RbacRoleMutationResponse(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("rank")] int Rank,
    [property: JsonPropertyName("is_system")] bool IsSystem,
    [property: JsonPropertyName("version")] long Version,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("updated_at")] string UpdatedAt,
    [property: JsonPropertyName("synced_participants")] int SyncedParticipants = 0,
    [property: JsonPropertyName("sync_errors")] IReadOnlyList<AclSyncError>? SyncErrors = null,
    [property: JsonPropertyName("description")] string? Description = null,
    [property: JsonPropertyName("allow")] IReadOnlyList<string>? Allow = null,
    [property: JsonPropertyName("deny")] IReadOnlyList<string>? Deny = null)
{
    public RbacRole ToRole() => new(Id, Name, Rank, IsSystem, Version, CreatedAt, UpdatedAt, Description, Allow, Deny);
}

public sealed record DeleteRbacRoleResponse(
    [property: JsonPropertyName("deleted")] bool Deleted,
    [property: JsonPropertyName("role_id")] string RoleId,
    [property: JsonPropertyName("synced_participants")] int SyncedParticipants = 0,
    [property: JsonPropertyName("sync_errors")] IReadOnlyList<AclSyncError>? SyncErrors = null);

public sealed record ChannelRoleOverride(
    [property: JsonPropertyName("role_id")] string RoleId,
    [property: JsonPropertyName("inherit_to_children")] bool InheritToChildren = true,
    [property: JsonPropertyName("allow")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    IReadOnlyList<string>? Allow = null,
    [property: JsonPropertyName("deny")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    IReadOnlyList<string>? Deny = null);

public sealed record InheritedChannelRoleOverride(
    [property: JsonPropertyName("source_channel_id")] string SourceChannelId,
    [property: JsonPropertyName("override")] ChannelRoleOverride Override);

public sealed record ChannelRoleOverridesResponse(
    [property: JsonPropertyName("channel_id")] string ChannelId,
    [property: JsonPropertyName("inherit_parent")] bool InheritParent,
    [property: JsonPropertyName("overrides")] IReadOnlyList<ChannelRoleOverride> Overrides,
    [property: JsonPropertyName("inherited_overrides")] IReadOnlyList<InheritedChannelRoleOverride> InheritedOverrides,
    [property: JsonPropertyName("version")] long Version,
    [property: JsonPropertyName("updated_at")] string UpdatedAt);

public sealed record PutChannelRoleOverridesRequest(
    [property: JsonPropertyName("overrides")] IReadOnlyList<ChannelRoleOverride> Overrides,
    [property: JsonPropertyName("inherit_parent")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    bool? InheritParent = null,
    [property: JsonPropertyName("version")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    long? Version = null);

public sealed record PutChannelRoleOverridesResponse(
    [property: JsonPropertyName("channel_id")] string ChannelId,
    [property: JsonPropertyName("inherit_parent")] bool InheritParent,
    [property: JsonPropertyName("overrides")] IReadOnlyList<ChannelRoleOverride> Overrides,
    [property: JsonPropertyName("inherited_overrides")] IReadOnlyList<InheritedChannelRoleOverride> InheritedOverrides,
    [property: JsonPropertyName("version")] long Version,
    [property: JsonPropertyName("updated_at")] string UpdatedAt,
    [property: JsonPropertyName("affected_channel_ids")] IReadOnlyList<string>? AffectedChannelIds = null,
    [property: JsonPropertyName("synced_participants")] int SyncedParticipants = 0,
    [property: JsonPropertyName("sync_errors")] IReadOnlyList<AclSyncError>? SyncErrors = null)
{
    public ChannelRoleOverridesResponse ToOverridesResponse() =>
        new(ChannelId, InheritParent, Overrides, InheritedOverrides, Version, UpdatedAt);
}

public enum AclPermissionTriState
{
    Inherit = 0,
    Allow = 1,
    Deny = 2,
}

/// <summary>Pure helpers for hierarchical RBAC roles and ACL permission checks.</summary>
public static partial class RbacPermissionHelper
{
    [GeneratedRegex(@"^[a-z0-9][a-z0-9_-]{0,63}$", RegexOptions.CultureInvariant)]
    private static partial Regex RoleIdRegex();

    public static string NormalizeRoleId(string? raw) => (raw ?? string.Empty).Trim().ToLowerInvariant();

    public static bool IsValidRoleId(string? raw) => RoleIdRegex().IsMatch(NormalizeRoleId(raw));

    public static IReadOnlyList<RbacRole> SortByRankDescending(IEnumerable<RbacRole> roles)
    {
        ArgumentNullException.ThrowIfNull(roles);
        return roles
            .OrderByDescending(r => r.Rank)
            .ThenBy(r => r.Name, StringComparer.OrdinalIgnoreCase)
            .ThenBy(r => r.Id, StringComparer.Ordinal)
            .ToList();
    }

    public static AclPermissionTriState NextTriState(AclPermissionTriState current) => current switch
    {
        AclPermissionTriState.Inherit => AclPermissionTriState.Allow,
        AclPermissionTriState.Allow => AclPermissionTriState.Deny,
        _ => AclPermissionTriState.Inherit,
    };

    /// <summary>
    /// Evaluates whether <paramref name="role"/> explicitly allows or denies <paramref name="permission"/>.
    /// Deny takes precedence over Allow when both lists contain the same permission.
    /// </summary>
    public static AclPermissionTriState GetRolePermissionState(RbacRole role, string permission)
    {
        ArgumentNullException.ThrowIfNull(role);
        if (role.Deny is not null && role.Deny.Contains(permission, StringComparer.Ordinal))
        {
            return AclPermissionTriState.Deny;
        }

        if (role.Allow is not null && role.Allow.Contains(permission, StringComparer.Ordinal))
        {
            return AclPermissionTriState.Allow;
        }

        return AclPermissionTriState.Inherit;
    }

    /// <summary>
    /// Computes effective permissions across assigned roles ordered by descending rank.
    /// For each permission, higher-rank explicit deny/allow entries override lower-rank entries,
    /// and deny wins over allow at equal rank.
    /// </summary>
    public static IReadOnlyDictionary<string, bool> ComputeEffectivePermissions(IEnumerable<RbacRole> assignedRoles)
    {
        ArgumentNullException.ThrowIfNull(assignedRoles);
        var result = new Dictionary<string, bool>(StringComparer.Ordinal);
        foreach (string perm in AclPermissionNames.All)
        {
            result[perm] = false;
        }

        // Group by rank ascending so higher ranks overwrite lower ranks cleanly.
        foreach (IGrouping<int, RbacRole> rankGroup in assignedRoles.GroupBy(r => r.Rank).OrderBy(g => g.Key))
        {
            var rankAllows = new HashSet<string>(StringComparer.Ordinal);
            var rankDenies = new HashSet<string>(StringComparer.Ordinal);
            foreach (RbacRole role in rankGroup)
            {
                if (role.Allow is not null)
                {
                    foreach (string p in role.Allow)
                    {
                        if (AclPermissionNames.IsValid(p))
                        {
                            rankAllows.Add(p);
                        }
                    }
                }

                if (role.Deny is not null)
                {
                    foreach (string p in role.Deny)
                    {
                        if (AclPermissionNames.IsValid(p))
                        {
                            rankDenies.Add(p);
                        }
                    }
                }
            }

            foreach (string allow in rankAllows)
            {
                result[allow] = true;
            }

            foreach (string deny in rankDenies)
            {
                result[deny] = false;
            }
        }

        return result;
    }

    public static string FormatPermissionSummary(IReadOnlyList<string>? allow, IReadOnlyList<string>? deny)
    {
        var parts = new List<string>();
        if (allow is { Count: > 0 })
        {
            parts.Add($"+{allow.Count} allow");
        }

        if (deny is { Count: > 0 })
        {
            parts.Add($"-{deny.Count} deny");
        }

        return parts.Count > 0 ? string.Join(" · ", parts) : "Inherited defaults";
    }
}

/// <summary>Isolated editable entry inside <see cref="ChannelRoleOverrideDraft"/>.</summary>
public sealed class RoleOverrideDraftEntry
{
    private readonly Dictionary<string, AclPermissionTriState> _permissions;

    public RoleOverrideDraftEntry(
        string roleId,
        bool inheritToChildren = true,
        IDictionary<string, AclPermissionTriState>? permissions = null)
    {
        RoleId = roleId;
        InheritToChildren = inheritToChildren;
        _permissions = permissions is not null
            ? new Dictionary<string, AclPermissionTriState>(permissions, StringComparer.Ordinal)
            : new Dictionary<string, AclPermissionTriState>(StringComparer.Ordinal);
    }

    public string RoleId { get; }

    public bool InheritToChildren { get; set; }

    public static RoleOverrideDraftEntry FromOverride(ChannelRoleOverride item)
    {
        ArgumentNullException.ThrowIfNull(item);
        var map = new Dictionary<string, AclPermissionTriState>(StringComparer.Ordinal);
        if (item.Allow is not null)
        {
            foreach (string perm in item.Allow)
            {
                map[perm] = AclPermissionTriState.Allow;
            }
        }

        if (item.Deny is not null)
        {
            foreach (string perm in item.Deny)
            {
                map[perm] = AclPermissionTriState.Deny;
            }
        }

        return new RoleOverrideDraftEntry(item.RoleId, item.InheritToChildren, map);
    }

    public AclPermissionTriState GetState(string permission) =>
        _permissions.TryGetValue(permission, out AclPermissionTriState state)
            ? state
            : AclPermissionTriState.Inherit;

    public void SetState(string permission, AclPermissionTriState state)
    {
        if (state == AclPermissionTriState.Inherit)
        {
            _permissions.Remove(permission);
        }
        else
        {
            _permissions[permission] = state;
        }
    }

    public RoleOverrideDraftEntry Clone() => new(RoleId, InheritToChildren, _permissions);

    public bool ContentEquals(RoleOverrideDraftEntry other)
    {
        if (!string.Equals(RoleId, other.RoleId, StringComparison.Ordinal)
            || InheritToChildren != other.InheritToChildren
            || _permissions.Count != other._permissions.Count)
        {
            return false;
        }

        foreach ((string key, AclPermissionTriState value) in _permissions)
        {
            if (!other._permissions.TryGetValue(key, out AclPermissionTriState otherValue) || otherValue != value)
            {
                return false;
            }
        }

        return true;
    }

    public ChannelRoleOverride ToOverride()
    {
        var allow = AclPermissionNames.All.Where(p => GetState(p) == AclPermissionTriState.Allow).ToList();
        var deny = AclPermissionNames.All.Where(p => GetState(p) == AclPermissionTriState.Deny).ToList();
        return new ChannelRoleOverride(
            RoleId,
            InheritToChildren,
            allow.Count > 0 ? allow : null,
            deny.Count > 0 ? deny : null);
    }
}

/// <summary>
/// Isolated draft model for editing a channel's RBAC role overrides.
/// All mutations stay local until <see cref="ToPutRequest"/> is submitted.
/// </summary>
public sealed class ChannelRoleOverrideDraft
{
    private readonly bool _originalInheritParent;
    private readonly List<RoleOverrideDraftEntry> _originalEntries;

    public ChannelRoleOverrideDraft(ChannelRoleOverridesResponse response)
    {
        ArgumentNullException.ThrowIfNull(response);
        ChannelId = response.ChannelId;
        BaseVersion = response.Version;
        InheritedOverrides = response.InheritedOverrides ?? [];
        InheritParent = response.InheritParent;
        _originalInheritParent = response.InheritParent;
        Entries = (response.Overrides ?? []).Select(RoleOverrideDraftEntry.FromOverride).ToList();
        _originalEntries = Entries.Select(e => e.Clone()).ToList();
    }

    public string ChannelId { get; }

    public long BaseVersion { get; }

    public IReadOnlyList<InheritedChannelRoleOverride> InheritedOverrides { get; }

    public bool InheritParent { get; set; }

    public List<RoleOverrideDraftEntry> Entries { get; private set; }

    public bool IsDirty
    {
        get
        {
            if (InheritParent != _originalInheritParent || Entries.Count != _originalEntries.Count)
            {
                return true;
            }

            for (int i = 0; i < Entries.Count; i++)
            {
                if (!Entries[i].ContentEquals(_originalEntries[i]))
                {
                    return true;
                }
            }

            return false;
        }
    }

    public void DiscardChanges()
    {
        InheritParent = _originalInheritParent;
        Entries = _originalEntries.Select(e => e.Clone()).ToList();
    }

    public bool AddRoleOverride(string roleId)
    {
        string normalized = RbacPermissionHelper.NormalizeRoleId(roleId);
        if (normalized.Length == 0 || Entries.Any(e => string.Equals(e.RoleId, normalized, StringComparison.Ordinal)))
        {
            return false;
        }

        Entries.Add(new RoleOverrideDraftEntry(normalized, inheritToChildren: true));
        return true;
    }

    public bool RemoveRoleOverride(string roleId) =>
        Entries.RemoveAll(e => string.Equals(e.RoleId, roleId, StringComparison.OrdinalIgnoreCase)) > 0;

    public PutChannelRoleOverridesRequest ToPutRequest() =>
        new(
            Overrides: Entries.Select(e => e.ToOverride()).ToList(),
            InheritParent: InheritParent,
            Version: BaseVersion > 0 ? BaseVersion : null);
}

// ---------------------------------------------------------------------------
// Registered Users
// ---------------------------------------------------------------------------

public static class RegisteredUserStatusValues
{
    public const string Active = "active";
    public const string Deactivated = "deactivated";

    public static IReadOnlyList<string> All { get; } = [Active, Deactivated];

    public static string? Normalize(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return null;
        }

        return raw.Trim().ToLowerInvariant() switch
        {
            Active => Active,
            Deactivated => Deactivated,
            _ => null,
        };
    }

    public static string DisplayName(string? status) =>
        string.Equals(status, Deactivated, StringComparison.OrdinalIgnoreCase)
            ? "Deactivated"
            : "Active";
}

public sealed record RegisteredUser(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("display_name")] string DisplayName,
    [property: JsonPropertyName("roles")] IReadOnlyList<string> Roles,
    [property: JsonPropertyName("status")] string Status,
    [property: JsonPropertyName("version")] long Version,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("updated_at")] string UpdatedAt)
{
    [JsonIgnore]
    public bool IsDeactivated =>
        string.Equals(Status, RegisteredUserStatusValues.Deactivated, StringComparison.OrdinalIgnoreCase);
}

public sealed record RegisteredUserListResponse(
    [property: JsonPropertyName("users")] IReadOnlyList<RegisteredUser> Users,
    [property: JsonPropertyName("total")] int Total);

public sealed record CreateRegisteredUserRequest(
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("id")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Id = null,
    [property: JsonPropertyName("display_name")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? DisplayName = null,
    [property: JsonPropertyName("roles")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    IReadOnlyList<string>? Roles = null);

public sealed record UpdateRegisteredUserRequest(
    [property: JsonPropertyName("display_name")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? DisplayName = null,
    [property: JsonPropertyName("roles")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    IReadOnlyList<string>? Roles = null,
    [property: JsonPropertyName("status")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Status = null,
    [property: JsonPropertyName("reason")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Reason = null,
    [property: JsonPropertyName("version")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    long? Version = null);

public sealed record RegisteredUserMutationResponse(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("display_name")] string DisplayName,
    [property: JsonPropertyName("roles")] IReadOnlyList<string> Roles,
    [property: JsonPropertyName("status")] string Status,
    [property: JsonPropertyName("version")] long Version,
    [property: JsonPropertyName("created_at")] string CreatedAt,
    [property: JsonPropertyName("updated_at")] string UpdatedAt,
    [property: JsonPropertyName("revoked_sessions")] int RevokedSessions = 0,
    [property: JsonPropertyName("disconnected_rooms")] IReadOnlyList<string>? DisconnectedRooms = null,
    [property: JsonPropertyName("synced_rooms")] int SyncedRooms = 0,
    [property: JsonPropertyName("sync_errors")] IReadOnlyList<AclSyncError>? SyncErrors = null)
{
    public RegisteredUser ToRegisteredUser() =>
        new(Id, Identity, DisplayName, Roles, Status, Version, CreatedAt, UpdatedAt);
}

public sealed record DeleteRegisteredUserResponse(
    [property: JsonPropertyName("deleted")] bool Deleted,
    [property: JsonPropertyName("user_id")] string UserId,
    [property: JsonPropertyName("identity")] string Identity,
    [property: JsonPropertyName("revoked_sessions")] int RevokedSessions = 0,
    [property: JsonPropertyName("disconnected_rooms")] IReadOnlyList<string>? DisconnectedRooms = null,
    [property: JsonPropertyName("sync_errors")] IReadOnlyList<AclSyncError>? SyncErrors = null);

// ---------------------------------------------------------------------------
// Token Redaction, Path Validation & Error Formatting
// ---------------------------------------------------------------------------

/// <summary>Pure token-redacted error formatting and path segment validation helpers.</summary>
public static partial class ModerationErrorFormatter
{
    [GeneratedRegex(@"(?i)\bBearer\s+[^\s""',;)}\]]+", RegexOptions.CultureInvariant)]
    private static partial Regex BearerHeaderPattern();

    [GeneratedRegex(@"(?i)(""token""\s*:\s*"")[^""]*("")", RegexOptions.CultureInvariant)]
    private static partial Regex JsonTokenFieldPattern();

    /// <summary>Formats a strong quoted HTTP ETag (<c>"N"</c>) for optimistic concurrency.</summary>
    public static string FormatStrongETag(long version) =>
        string.Create(CultureInfo.InvariantCulture, $"\"{version}\"");

    /// <summary>
    /// Validates a single URL path segment used in admin routes (channel ID, role ID, ban ID, user ID, room, identity).
    /// Rejects empty values, traversal segments (<c>.</c>, <c>..</c>), slashes, and control characters.
    /// </summary>
    public static string ValidatePathSegment(string? raw, string paramName)
    {
        string trimmed = (raw ?? string.Empty).Trim();
        if (trimmed.Length == 0)
        {
            throw new ArgumentException($"{paramName} must not be empty.", paramName);
        }

        if (trimmed is "." or "..")
        {
            throw new ArgumentException($"{paramName} must not be a path traversal segment.", paramName);
        }

        foreach (char c in trimmed)
        {
            if (char.IsControl(c) || c is '/' or '\\')
            {
                throw new ArgumentException($"{paramName} contains disallowed path characters.", paramName);
            }
        }

        return trimmed;
    }

    /// <summary>
    /// Redacts explicit secrets as well as generic <c>Bearer &lt;token&gt;</c> and JSON <c>"token":"..."</c>
    /// values so operator credentials never surface in errors, banners, or logs.
    /// </summary>
    public static string RedactTokens(string? text, params string?[] explicitSecrets)
    {
        if (string.IsNullOrEmpty(text))
        {
            return text ?? string.Empty;
        }

        string result = text;
        foreach (string? secret in explicitSecrets)
        {
            if (string.IsNullOrWhiteSpace(secret))
            {
                continue;
            }

            string trimmed = secret.Trim();
            if (trimmed.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
            {
                string bare = trimmed["Bearer ".Length..].Trim();
                if (bare.Length > 0)
                {
                    result = result.Replace(bare, "[REDACTED]", StringComparison.Ordinal);
                }
            }

            result = result.Replace(trimmed, "[REDACTED]", StringComparison.Ordinal);
        }

        result = BearerHeaderPattern().Replace(result, "Bearer [REDACTED]");
        result = JsonTokenFieldPattern().Replace(result, "$1[REDACTED]$2");
        return result;
    }

    /// <summary>Formats an exception message safely with all bearer tokens and explicit secrets redacted.</summary>
    public static string FormatError(Exception? exception, params string?[] explicitSecrets)
    {
        if (exception is null)
        {
            return "Unknown error.";
        }

        if (exception is MumboApiException apiEx)
        {
            string message = RedactTokens(apiEx.Message, explicitSecrets);
            if (apiEx.IsVersionConflict)
            {
                return $"Version conflict (409): this item was modified elsewhere. Reload latest and try again. ({message})";
            }

            return message;
        }

        return RedactTokens(exception.Message, explicitSecrets);
    }
}
