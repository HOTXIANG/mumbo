using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace Mumbo.Core.Services;

/// <summary>
/// Defense-in-depth redactor for crash logs, breadcrumbs, and diagnostic bundles.
/// Extends <see cref="AppUpdateRedaction.RedactUrl"/> to scrub auth headers, JWTs,
/// cookies, API keys, secrets, passwords, stream keys, DM bodies, and peer IDs while
/// preserving non-secret diagnostic fields such as <c>channel_id</c>, <c>token_count</c>,
/// and <c>identity</c>. Operations are idempotent and never throw on malformed input.
/// </summary>
public static partial class DiagnosticRedactor
{
    public const string RedactedValue = "<redacted>";
    public const int DefaultMaxExceptionTextBytes = 4 * 1024;

    private static readonly HashSet<string> SensitiveKeySet = new(StringComparer.Ordinal)
    {
        "token",
        "jwt",
        "password",
        "passphrase",
        "channel_password",
        "server_password",
        "secret",
        "client_secret",
        "authorization",
        "bearer",
        "api_key",
        "apikey",
        "x_api_key",
        "access_token",
        "refresh_token",
        "session_token",
        "auth_token",
        "id_token",
        "cookie",
        "set_cookie",
        "stream_key",
        "livekit_api_secret",
        "mumbo_mcp_auth_token",
        "mumbo_admin_bootstrap_token",
        "peer_id",
        "dm_body",
        "message_body",
        "body",
        "content",
    };

    [GeneratedRegex(@"(?:https?|wss?)://[^\s'""<>]+", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex UrlRegex();

    [GeneratedRegex(@"(?i)\b(Bearer|Basic)\s+([^\s,;""'<>\])]+)", RegexOptions.CultureInvariant)]
    private static partial Regex AuthSchemeRegex();

    [GeneratedRegex(@"(?im)(?<![A-Za-z0-9_-])(Set-Cookie|Cookie)([ \t]*:[ \t]*)([^\r\n]+)", RegexOptions.CultureInvariant)]
    private static partial Regex CookieHeaderRegex();

    [GeneratedRegex(@"(?im)(?<![A-Za-z0-9_-])(Authorization)((?>[ \t]*:[ \t]*))(?!(?:Bearer|Basic)(?:\s|$))([^\r\n]+)", RegexOptions.CultureInvariant)]
    private static partial Regex AuthorizationHeaderRegex();

    [GeneratedRegex(@"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]+={0,2}\.[A-Za-z0-9_-]+={0,2}\.[A-Za-z0-9_-]+={0,2}(?![A-Za-z0-9_=-])", RegexOptions.CultureInvariant)]
    private static partial Regex JwtRegex();

    [GeneratedRegex(
        @"(?i)(?<![A-Za-z0-9_])(mumbo[_-]admin[_-]bootstrap[_-]token|livekit[_-]api[_-]secret|mumbo[_-]mcp[_-]auth[_-]token|channel[_-]password|server[_-]password|client[_-]secret|session[_-]token|refresh[_-]token|access[_-]token|auth[_-]token|message[_-]body|x[_-]api[_-]key|set[_-]cookie|stream[_-]key|id[_-]token|passphrase|dm[_-]body|api[_-]?key|password|peer[_-]id|content|cookie|secret|token|jwt|body|authorization|bearer)(\s*=\s*)(""(?:\\.|[^""\\])*""|'(?:\\.|[^'\\])*'|[^\s&,;""'<>\])]+)",
        RegexOptions.CultureInvariant)]
    private static partial Regex EqualsKeyValueRegex();

    [GeneratedRegex(
        @"(?i)(?<![A-Za-z0-9_])([""']?(?:mumbo[_-]admin[_-]bootstrap[_-]token|livekit[_-]api[_-]secret|mumbo[_-]mcp[_-]auth[_-]token|channel[_-]password|server[_-]password|client[_-]secret|session[_-]token|refresh[_-]token|access[_-]token|auth[_-]token|message[_-]body|x[_-]api[_-]key|set[_-]cookie|stream[_-]key|id[_-]token|passphrase|dm[_-]body|api[_-]?key|password|peer[_-]id|content|cookie|secret|token|jwt|body)[""']?)(\s*:\s*)(""(?:\\.|[^""\\])*""|'(?:\\.|[^'\\])*'|[^\s&,;""'<>\])]+)",
        RegexOptions.CultureInvariant)]
    private static partial Regex ColonKeyValueRegex();

    /// <summary>Returns <see langword="true"/> when <paramref name="key"/> is a sensitive field name.</summary>
    public static bool IsSensitiveKey(string? key)
    {
        if (string.IsNullOrWhiteSpace(key))
        {
            return false;
        }

        string normalized = key.Trim().Replace('-', '_').ToLowerInvariant();
        return SensitiveKeySet.Contains(normalized);
    }

    /// <summary>Strips query strings, fragments, and embedded URL userinfo across HTTP(S) and WS(S) URLs.</summary>
    public static string StripUrls(string? input)
    {
        if (string.IsNullOrEmpty(input))
        {
            return string.Empty;
        }

        return UrlRegex().Replace(input, static match => AppUpdateRedaction.RedactUrl(match.Value));
    }

    /// <summary>
    /// Scrubs secrets, credentials, cookies, URL query strings/fragments/userinfo, JWTs,
    /// DM message bodies, and peer IDs from arbitrary diagnostic text. Idempotent.
    /// </summary>
    public static string Redact(string? input)
    {
        if (string.IsNullOrEmpty(input))
        {
            return string.Empty;
        }

        string value = StripUrls(input);
        value = CookieHeaderRegex().Replace(value, static match => ReplaceHeaderValue(match));
        value = AuthSchemeRegex().Replace(value, static match =>
            IsAlreadyRedacted(match.Groups[2].Value)
                ? match.Value
                : $"{match.Groups[1].Value} {RedactedValue}");
        value = AuthorizationHeaderRegex().Replace(value, static match => ReplaceHeaderValue(match));
        value = JwtRegex().Replace(value, RedactedValue);
        value = EqualsKeyValueRegex().Replace(value, static match => ReplaceKeyValue(match));
        value = ColonKeyValueRegex().Replace(value, static match => ReplaceKeyValue(match));
        return value;
    }

    /// <summary>Applies two independent redaction passes as defense-in-depth for exports.</summary>
    public static string DoubleRedact(string? input) => Redact(Redact(input));

    /// <summary>
    /// Formats and redacts an exception (type, HResult, message, stack trace, and inner chain)
    /// into a bounded UTF-8 string safe for crash logs and recovery summaries.
    /// </summary>
    public static string FormatRedactedException(
        string? context,
        Exception? exception,
        string? fallbackMessage = null,
        int maxBytes = DefaultMaxExceptionTextBytes)
    {
        var sb = new StringBuilder();
        string safeContext = Redact(string.IsNullOrWhiteSpace(context) ? "UnhandledException" : context.Trim());
        sb.Append(safeContext);

        if (exception is null)
        {
            string safeFallback = Redact(string.IsNullOrWhiteSpace(fallbackMessage) ? "Unknown error" : fallbackMessage.Trim());
            sb.Append(": ").Append(safeFallback);
            return TruncateUtf8(sb.ToString(), maxBytes);
        }

        string typeName = exception.GetType().FullName ?? exception.GetType().Name;
        string safeMessage = Redact(string.IsNullOrWhiteSpace(exception.Message) ? "(no message)" : exception.Message.Trim());
        sb.Append(string.Create(CultureInfo.InvariantCulture, $": {typeName} (0x{exception.HResult:X8}): {safeMessage}"));

        if (!string.IsNullOrWhiteSpace(exception.StackTrace))
        {
            sb.Append('\n').Append(Redact(exception.StackTrace.TrimEnd()));
        }

        Exception? inner = exception.InnerException;
        int depth = 0;
        while (inner is not null && depth < 3)
        {
            depth++;
            string innerType = inner.GetType().FullName ?? inner.GetType().Name;
            string innerMessage = Redact(string.IsNullOrWhiteSpace(inner.Message) ? "(no message)" : inner.Message.Trim());
            sb.Append(string.Create(CultureInfo.InvariantCulture, $"\n---> {innerType} (0x{inner.HResult:X8}): {innerMessage}"));
            if (!string.IsNullOrWhiteSpace(inner.StackTrace))
            {
                sb.Append('\n').Append(Redact(inner.StackTrace.TrimEnd()));
            }

            inner = inner.InnerException;
        }

        return TruncateUtf8(sb.ToString(), maxBytes);
    }

    /// <summary>
    /// Redacts a metadata dictionary, scrubbing values of sensitive keys and redacting
    /// inline secrets inside non-sensitive string values.
    /// </summary>
    public static Dictionary<string, string> RedactMetadata(IReadOnlyDictionary<string, string> metadata)
    {
        ArgumentNullException.ThrowIfNull(metadata);
        var sanitized = new Dictionary<string, string>(metadata.Count, StringComparer.Ordinal);
        foreach (KeyValuePair<string, string> pair in metadata)
        {
            sanitized[pair.Key] = IsSensitiveKey(pair.Key)
                ? RedactedValue
                : DoubleRedact(pair.Value);
        }

        return sanitized;
    }

    /// <summary>Truncates <paramref name="value"/> to at most <paramref name="maxBytes"/> UTF-8 bytes safely.</summary>
    public static string TruncateUtf8(string value, int maxBytes)
    {
        if (string.IsNullOrEmpty(value) || maxBytes <= 0)
        {
            return string.Empty;
        }

        if (Encoding.UTF8.GetByteCount(value) <= maxBytes)
        {
            return value;
        }

        const string suffix = "…[truncated]";
        int suffixBytes = Encoding.UTF8.GetByteCount(suffix);
        if (maxBytes <= suffixBytes)
        {
            return TakePrefixUtf8(value, maxBytes);
        }

        return TakePrefixUtf8(value, maxBytes - suffixBytes) + suffix;
    }

    private static string TakePrefixUtf8(string value, int maxBytes)
    {
        int used = 0;
        int endIndex = 0;
        while (endIndex < value.Length)
        {
            int charLen = char.IsHighSurrogate(value[endIndex])
                && endIndex + 1 < value.Length
                && char.IsLowSurrogate(value[endIndex + 1])
                ? 2
                : 1;
            int byteCount = Encoding.UTF8.GetByteCount(value.AsSpan(endIndex, charLen));
            if (used + byteCount > maxBytes)
            {
                break;
            }

            used += byteCount;
            endIndex += charLen;
        }

        return value[..endIndex];
    }

    private static string ReplaceHeaderValue(Match match)
    {
        string rawValue = match.Groups[3].Value.Trim();
        if (IsAlreadyRedacted(rawValue))
        {
            return match.Value;
        }

        return $"{match.Groups[1].Value}{match.Groups[2].Value}{RedactedValue}";
    }

    private static string ReplaceKeyValue(Match match)
    {
        string rawValue = match.Groups[3].Value;
        if (IsAlreadyRedacted(rawValue))
        {
            return match.Value;
        }

        if (rawValue.Length >= 2 && rawValue[0] == '"' && rawValue[^1] == '"')
        {
            return $"{match.Groups[1].Value}{match.Groups[2].Value}\"{RedactedValue}\"";
        }

        if (rawValue.Length >= 2 && rawValue[0] == '\'' && rawValue[^1] == '\'')
        {
            return $"{match.Groups[1].Value}{match.Groups[2].Value}'{RedactedValue}'";
        }

        return $"{match.Groups[1].Value}{match.Groups[2].Value}{RedactedValue}";
    }

    private static bool IsAlreadyRedacted(string rawValue)
    {
        string trimmed = rawValue.Trim();
        if (trimmed.Equals(RedactedValue, StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        if (trimmed.Length >= 2
            && ((trimmed[0] == '"' && trimmed[^1] == '"') || (trimmed[0] == '\'' && trimmed[^1] == '\'')))
        {
            return trimmed[1..^1].Trim().Equals(RedactedValue, StringComparison.OrdinalIgnoreCase);
        }

        return false;
    }
}
