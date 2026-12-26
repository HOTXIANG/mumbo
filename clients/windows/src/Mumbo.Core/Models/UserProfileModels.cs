using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace Mumbo.Core.Models;

/// <summary>
/// Server-aligned validation limits for user profiles, bios, and avatars
/// (matches <c>server/internal/profile/store.go</c> and Apple <c>MumboProfileLimits</c>).
/// </summary>
public static class UserProfileLimits
{
    public const int MaxUserIdLength = 128;
    public const int MaxDisplayNameLength = 128;
    public const int MaxBioBytes = 2048;
    public const int DefaultMaxAvatarBytes = 2 * 1024 * 1024;
    public const int MaxAvatarDimension = 512;

    public static IReadOnlySet<string> SupportedAvatarMimeTypes { get; } = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
    {
        "image/png",
        "image/jpeg",
        "image/webp",
    };
}

/// <summary>
/// User profile metadata returned by <c>GET/PATCH /api/v1/users/{id}/profile</c>.
/// </summary>
public sealed record UserProfile(
    [property: JsonPropertyName("user_id")] string UserId,
    [property: JsonPropertyName("display_name")] string? DisplayName = null,
    [property: JsonPropertyName("bio")] string Bio = "",
    [property: JsonPropertyName("has_avatar")] bool HasAvatar = false,
    [property: JsonPropertyName("avatar_etag")] string? AvatarETag = null,
    [property: JsonPropertyName("avatar_mime_type")] string? AvatarMimeType = null,
    [property: JsonPropertyName("avatar_size_bytes")] long? AvatarSizeBytes = null,
    [property: JsonPropertyName("updated_at")] string? UpdatedAt = null);

/// <summary>
/// Partial update payload for <c>PATCH /api/v1/users/{id}/profile</c>.
/// </summary>
public sealed record UpdateUserProfileRequest(
    [property: JsonPropertyName("display_name")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? DisplayName = null,
    [property: JsonPropertyName("bio")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Bio = null);

/// <summary>
/// Response returned by <c>PUT /api/v1/users/{id}/avatar</c>.
/// </summary>
public sealed record AvatarUploadResponse(
    [property: JsonPropertyName("user_id")] string UserId,
    [property: JsonPropertyName("content_type")] string ContentType,
    [property: JsonPropertyName("etag")] string ETag,
    [property: JsonPropertyName("size_bytes")] long SizeBytes,
    [property: JsonPropertyName("updated_at")] string UpdatedAt);

/// <summary>
/// Optional audit payload for <c>DELETE /api/v1/admin/users/{id}/bio</c>.
/// </summary>
public sealed record AdminResetUserBioRequest(
    [property: JsonPropertyName("reason")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Reason = null);

/// <summary>
/// Response returned by <c>DELETE /api/v1/admin/users/{id}/bio</c>.
/// </summary>
public sealed record AdminResetUserBioResponse(
    [property: JsonPropertyName("user_id")] string UserId,
    [property: JsonPropertyName("had_bio")] bool HadBio,
    [property: JsonPropertyName("profile")] UserProfile Profile);

/// <summary>Validation failure categories matching server and Apple profile invariants.</summary>
public enum UserProfileValidationError
{
    None = 0,
    InvalidUserId = 1,
    DisplayNameTooLong = 2,
    BioTooLarge = 3,
    DisallowedRawHtml = 4,
    DisallowedUriScheme = 5,
    EmptyUpdate = 6,
    InvalidAvatarData = 7,
    AvatarTooLarge = 8,
    UnsupportedAvatarMimeType = 9,
}

/// <summary>Structured result returned by pure profile validation helpers.</summary>
public sealed record UserProfileValidationResult(
    bool IsValid,
    UserProfileValidationError Error,
    string? Message,
    string NormalizedValue = "")
{
    public static UserProfileValidationResult Success(string normalizedValue) =>
        new(true, UserProfileValidationError.None, null, normalizedValue);

    public static UserProfileValidationResult Failure(UserProfileValidationError error, string message) =>
        new(false, error, message);
}

/// <summary>Exception thrown when client-side profile, bio, or avatar validation fails.</summary>
public sealed class UserProfileValidationException(UserProfileValidationError error, string message)
    : Exception(message)
{
    public UserProfileValidationError Error { get; } = error;
}

/// <summary>
/// Pure validation, formatting, redaction, and SHA-256 ETag cache key helpers for user profiles.
/// Safe to unit test without WinUI or network dependencies.
/// </summary>
public static partial class UserProfileValidation
{
    private static readonly Regex RawHtmlTagRegex = BuildRawHtmlTagRegex();
    private static readonly Regex DangerousSchemeRegex = BuildDangerousSchemeRegex();
    private static readonly Regex SafeAutoLinkRegex = BuildSafeAutoLinkRegex();

    [GeneratedRegex(
        @"(?i)</?[a-z][a-z0-9-]*(?:[\s/][^>]*)?/?>|<!--|<!doctype\b",
        RegexOptions.CultureInvariant)]
    private static partial Regex BuildRawHtmlTagRegex();

    [GeneratedRegex(
        @"(?i)\b(?:javascript|vbscript)\s*:|\bdata\s*:\s*text/html\b",
        RegexOptions.CultureInvariant)]
    private static partial Regex BuildDangerousSchemeRegex();

    [GeneratedRegex(
        @"(?i)\b(?:https?://|mailto:|mumbo://)[^\s<>""']+",
        RegexOptions.CultureInvariant)]
    private static partial Regex BuildSafeAutoLinkRegex();

    /// <summary>Validates and trims a user ID path parameter.</summary>
    public static UserProfileValidationResult ValidateUserId(string? raw)
    {
        string trimmed = (raw ?? string.Empty).Trim();
        if (trimmed.Length == 0)
        {
            return UserProfileValidationResult.Failure(
                UserProfileValidationError.InvalidUserId,
                "Invalid user ID: user id is required.");
        }

        if (CountRunes(trimmed) > UserProfileLimits.MaxUserIdLength)
        {
            return UserProfileValidationResult.Failure(
                UserProfileValidationError.InvalidUserId,
                $"Invalid user ID: exceeds {UserProfileLimits.MaxUserIdLength} characters.");
        }

        if (trimmed is "." or "..")
        {
            return UserProfileValidationResult.Failure(
                UserProfileValidationError.InvalidUserId,
                "Invalid user ID: disallowed path segment.");
        }

        foreach (char c in trimmed)
        {
            if (char.IsControl(c) || c is '/' or '\\')
            {
                return UserProfileValidationResult.Failure(
                    UserProfileValidationError.InvalidUserId,
                    "Invalid user ID: contains disallowed characters.");
            }
        }

        return UserProfileValidationResult.Success(trimmed);
    }

    /// <summary>Validates and trims a user ID, throwing <see cref="UserProfileValidationException"/> on failure.</summary>
    public static string RequireValidUserId(string? raw)
    {
        UserProfileValidationResult result = ValidateUserId(raw);
        if (!result.IsValid)
        {
            throw new UserProfileValidationException(result.Error, result.Message ?? "Invalid user ID.");
        }

        return result.NormalizedValue;
    }

    /// <summary>Strips control characters, trims, and validates display name length and safety.</summary>
    public static UserProfileValidationResult ValidateDisplayName(string? raw)
    {
        string cleaned = StripControlCharacters(raw).Trim();
        int runeCount = CountRunes(cleaned);
        if (runeCount > UserProfileLimits.MaxDisplayNameLength)
        {
            return UserProfileValidationResult.Failure(
                UserProfileValidationError.DisplayNameTooLong,
                $"Display name must be {UserProfileLimits.MaxDisplayNameLength} characters or fewer.");
        }

        if (ContainsRawHtml(cleaned))
        {
            return UserProfileValidationResult.Failure(
                UserProfileValidationError.DisallowedRawHtml,
                "Raw HTML tags are not permitted in display name.");
        }

        if (ContainsDangerousScheme(cleaned))
        {
            return UserProfileValidationResult.Failure(
                UserProfileValidationError.DisallowedUriScheme,
                "Unsafe URI scheme is not permitted in display name.");
        }

        return UserProfileValidationResult.Success(cleaned);
    }

    /// <summary>Normalizes line endings and validates bio UTF-8 byte length and safety.</summary>
    public static UserProfileValidationResult ValidateBio(string? raw)
    {
        string normalized = NormalizeBioLineEndings(raw);
        int byteCount = Encoding.UTF8.GetByteCount(normalized);
        if (byteCount > UserProfileLimits.MaxBioBytes)
        {
            return UserProfileValidationResult.Failure(
                UserProfileValidationError.BioTooLarge,
                $"Bio exceeds the {UserProfileLimits.MaxBioBytes}-byte limit ({byteCount} bytes).");
        }

        if (ContainsRawHtml(normalized))
        {
            return UserProfileValidationResult.Failure(
                UserProfileValidationError.DisallowedRawHtml,
                "Raw HTML tags are not permitted in bio.");
        }

        if (ContainsDangerousScheme(normalized))
        {
            return UserProfileValidationResult.Failure(
                UserProfileValidationError.DisallowedUriScheme,
                "Unsafe URI scheme is not permitted in bio.");
        }

        return UserProfileValidationResult.Success(normalized);
    }

    /// <summary>Validates raw avatar upload bytes and MIME type header.</summary>
    public static UserProfileValidationResult ValidateAvatarUpload(
        byte[]? data,
        string? contentType,
        int maxBytes = UserProfileLimits.DefaultMaxAvatarBytes)
    {
        if (data is null || data.Length == 0)
        {
            return UserProfileValidationResult.Failure(
                UserProfileValidationError.InvalidAvatarData,
                "Avatar image data must not be empty.");
        }

        if (data.Length > maxBytes)
        {
            string maxText = FormatFileSize(maxBytes);
            string actualText = FormatFileSize(data.Length);
            return UserProfileValidationResult.Failure(
                UserProfileValidationError.AvatarTooLarge,
                $"Avatar exceeds {maxText} ({actualText}).");
        }

        string rawMime = contentType ?? string.Empty;
        if (rawMime.Contains('\r') || rawMime.Contains('\n'))
        {
            return UserProfileValidationResult.Failure(
                UserProfileValidationError.UnsupportedAvatarMimeType,
                "Unsupported avatar image type: invalid header characters.");
        }

        int semiIndex = rawMime.IndexOf(';');
        string cleanedMime = (semiIndex >= 0 ? rawMime[..semiIndex] : rawMime).Trim().ToLowerInvariant();
        if (!UserProfileLimits.SupportedAvatarMimeTypes.Contains(cleanedMime))
        {
            string displayMime = cleanedMime.Length == 0 ? "empty" : cleanedMime;
            return UserProfileValidationResult.Failure(
                UserProfileValidationError.UnsupportedAvatarMimeType,
                $"Unsupported avatar image type: {displayMime}. Use PNG, JPEG, or WebP.");
        }

        return UserProfileValidationResult.Success(cleanedMime);
    }

    /// <summary>Returns the UTF-8 byte count of a bio after CRLF/CR normalization.</summary>
    public static int GetBioUtf8ByteCount(string? raw) =>
        Encoding.UTF8.GetByteCount(NormalizeBioLineEndings(raw));

    /// <summary>Returns the Unicode scalar (rune) count of a sanitized display name.</summary>
    public static int GetDisplayNameCharCount(string? raw) =>
        CountRunes(StripControlCharacters(raw).Trim());

    /// <summary>Normalizes CRLF/CR line endings to LF for accurate byte counting and validation.</summary>
    public static string NormalizeBioLineEndings(string? raw) =>
        (raw ?? string.Empty)
            .Replace("\r\n", "\n", StringComparison.Ordinal)
            .Replace("\r", "\n", StringComparison.Ordinal);

    /// <summary>Returns <see langword="true"/> when <paramref name="text"/> contains raw HTML tags.</summary>
    public static bool ContainsRawHtml(string? text) =>
        !string.IsNullOrEmpty(text) && RawHtmlTagRegex.IsMatch(text);

    /// <summary>Returns <see langword="true"/> when <paramref name="text"/> contains dangerous URI schemes.</summary>
    public static bool ContainsDangerousScheme(string? text) =>
        !string.IsNullOrEmpty(text) && DangerousSchemeRegex.IsMatch(text);

    /// <summary>
    /// Formats a raw or quoted ETag as a strong quoted HTTP ETag (<c>"..."</c>),
    /// or returns <see langword="null"/> when empty.
    /// </summary>
    public static string? FormatStrongETag(string? rawETag)
    {
        if (string.IsNullOrWhiteSpace(rawETag))
        {
            return null;
        }

        string trimmed = rawETag.Trim();
        if (trimmed.StartsWith("W/", StringComparison.OrdinalIgnoreCase))
        {
            trimmed = trimmed[2..].Trim();
        }

        trimmed = trimmed.Trim('"').Trim();
        return trimmed.Length == 0 ? null : $"\"{trimmed}\"";
    }

    /// <summary>
    /// Builds a collision-resistant, privacy-safe length-prefixed SHA-256 hex digest cache key
    /// over <c>(serverKey, identity, userId, versionETag)</c>.
    /// Never contains raw server URLs, usernames, or bearer tokens.
    /// </summary>
    public static string BuildAvatarCacheKey(
        string? serverKey,
        string? identity,
        string? userId,
        string? versionETag = null)
    {
        string normalizedServer = serverKey ?? string.Empty;
        string normalizedIdentity = identity ?? string.Empty;
        string normalizedUser = userId ?? string.Empty;
        string normalizedVersion = FormatStrongETag(versionETag) ?? string.Empty;

        string canonical = string.Create(
            CultureInfo.InvariantCulture,
            $"{Encoding.UTF8.GetByteCount(normalizedServer)}:{normalizedServer}|{Encoding.UTF8.GetByteCount(normalizedIdentity)}:{normalizedIdentity}|{Encoding.UTF8.GetByteCount(normalizedUser)}:{normalizedUser}|{Encoding.UTF8.GetByteCount(normalizedVersion)}:{normalizedVersion}");
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(canonical));
        return Convert.ToHexString(hash).ToLowerInvariant();
    }

    /// <summary>
    /// Returns 1-2 uppercase initials for avatar fallbacks (e.g. <c>"Maya Chen"</c> → <c>"MC"</c>,
    /// <c>"alex"</c> → <c>"A"</c>), falling back to <see cref="AvatarFallbackStyle.GetInitialCharacter"/>.
    /// </summary>
    public static string GetInitials(string? displayName, string? fallbackIdentity = null)
    {
        string source = !string.IsNullOrWhiteSpace(displayName)
            ? displayName.Trim()
            : (fallbackIdentity ?? string.Empty).Trim();

        if (source.Length == 0)
        {
            return AvatarFallbackStyle.GetInitialCharacter(displayName, fallbackIdentity);
        }

        string[] parts = source.Split([' ', '\t', '_', '-', '.'], StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length >= 2)
        {
            Rune first = FirstRune(parts[0]);
            Rune second = FirstRune(parts[1]);
            return (first.ToString() + second.ToString()).ToUpperInvariant();
        }

        return AvatarFallbackStyle.GetInitialCharacter(displayName, fallbackIdentity);
    }

    /// <summary>
    /// Splits bio text into alternating plain-text and allowlisted auto-link segments
    /// (<c>http</c>, <c>https</c>, <c>mailto</c>, <c>mumbo</c>) without executing HTML or scripts.
    /// </summary>
    public static IReadOnlyList<(string Text, Uri? SafeLink)> SplitBioSegments(string? bio)
    {
        string normalized = NormalizeBioLineEndings(bio);
        if (normalized.Length == 0)
        {
            return [];
        }

        var segments = new List<(string Text, Uri? SafeLink)>();
        int cursor = 0;
        foreach (Match match in SafeAutoLinkRegex.Matches(normalized))
        {
            if (match.Index > cursor)
            {
                segments.Add((normalized[cursor..match.Index], null));
            }

            string candidate = match.Value.TrimEnd('.', ',', ';', ')', ']', '!', '?');
            int trimmedLen = candidate.Length;
            if (trimmedLen > 0 && TryParseSafeLinkUri(candidate, out Uri? safeUri))
            {
                segments.Add((candidate, safeUri));
            }
            else
            {
                segments.Add((match.Value[..trimmedLen], null));
            }

            int consumed = match.Index + trimmedLen;
            cursor = consumed;
        }

        if (cursor < normalized.Length)
        {
            segments.Add((normalized[cursor..], null));
        }

        return segments;
    }

    /// <summary>Validates that a URI uses an allowlisted safe scheme (<c>http</c>, <c>https</c>, <c>mailto</c>, <c>mumbo</c>).</summary>
    public static bool TryParseSafeLinkUri(string? raw, out Uri? uri)
    {
        uri = null;
        if (string.IsNullOrWhiteSpace(raw))
        {
            return false;
        }

        if (!Uri.TryCreate(raw.Trim(), UriKind.Absolute, out Uri? parsed))
        {
            return false;
        }

        if (parsed.Scheme.Equals("http", StringComparison.OrdinalIgnoreCase)
            || parsed.Scheme.Equals("https", StringComparison.OrdinalIgnoreCase)
            || parsed.Scheme.Equals("mailto", StringComparison.OrdinalIgnoreCase)
            || parsed.Scheme.Equals("mumbo", StringComparison.OrdinalIgnoreCase))
        {
            uri = parsed;
            return true;
        }

        return false;
    }

    /// <summary>Redacts any occurrences of non-empty secret strings with <c>[redacted]</c>.</summary>
    public static string RedactSecrets(string? text, params string?[] secrets)
    {
        if (string.IsNullOrEmpty(text))
        {
            return text ?? string.Empty;
        }

        string result = text;
        foreach (string? secret in secrets)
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
                    result = result.Replace(bare, "[redacted]", StringComparison.Ordinal);
                }
            }

            result = result.Replace(trimmed, "[redacted]", StringComparison.Ordinal);
        }

        return result;
    }

    /// <summary>Formats a byte count into a compact human-readable label.</summary>
    public static string FormatFileSize(long bytes)
    {
        if (bytes < 0)
        {
            return "0 B";
        }

        if (bytes < 1024)
        {
            return string.Create(CultureInfo.InvariantCulture, $"{bytes} B");
        }

        if (bytes < 1024 * 1024)
        {
            double kb = bytes / 1024.0;
            return string.Create(CultureInfo.InvariantCulture, $"{kb:0.#} KB");
        }

        double mb = bytes / (1024.0 * 1024.0);
        return string.Create(CultureInfo.InvariantCulture, $"{mb:0.0} MB");
    }

    private static string StripControlCharacters(string? raw)
    {
        if (string.IsNullOrEmpty(raw))
        {
            return string.Empty;
        }

        var sb = new StringBuilder(raw.Length);
        foreach (Rune rune in raw.EnumerateRunes())
        {
            if (!Rune.IsControl(rune))
            {
                sb.Append(rune);
            }
        }

        return sb.ToString();
    }

    private static int CountRunes(string value)
    {
        int count = 0;
        foreach (Rune _ in value.EnumerateRunes())
        {
            count++;
        }

        return count;
    }

    private static Rune FirstRune(string value)
    {
        foreach (Rune rune in value.EnumerateRunes())
        {
            return rune;
        }

        return new Rune('?');
    }
}
