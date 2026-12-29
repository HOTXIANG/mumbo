using System.Globalization;
using System.Security.Cryptography;
using System.Text;

namespace Mumbo.Core.Models;

/// <summary>Supported SFrame end-to-end encryption modes matching <c>protocol/openapi.yaml</c>.</summary>
public enum E2eeMode
{
    None = 0,
    SframeSharedKey = 1,
    SframeRatchet = 2,
}

/// <summary>Transient user input format for SFrame E2EE key material.</summary>
public enum E2eeKeyInputMode
{
    Passphrase = 0,
    RawHex = 1,
    RawBase64 = 2,
}

/// <summary>Redacted SFrame E2EE runtime state mirroring Apple <c>E2EEStatus.State</c>.</summary>
public enum E2eeStatusState
{
    Disabled = 0,
    Active = 1,
    KeyMismatch = 2,
    Error = 3,
}

/// <summary>
/// Strictly redacted SFrame E2EE status snapshot safe for UI display and logging.
/// Never carries raw keys, passphrases, or secret material.
/// </summary>
public sealed record E2eeStatusSnapshot(
    bool Enabled = false,
    E2eeStatusState State = E2eeStatusState.Disabled,
    E2eeMode Mode = E2eeMode.None,
    string Kdf = "none",
    int KeyIndex = 0,
    int Epoch = 0,
    string? EpochId = null,
    string? ErrorCode = null,
    string? Error = null,
    bool RequiresE2ee = false)
{
    public static readonly E2eeStatusSnapshot Disabled = new();

    /// <summary>Redacted summary that never exposes key bytes, passphrases, or raw error text.</summary>
    public override string ToString() =>
        string.Create(
            CultureInfo.InvariantCulture,
            $"E2eeStatus(enabled={Enabled}, state={State}, mode={Mode.ToWireName()}, kdf={Kdf}, keyIndex={KeyIndex}, epoch={Epoch}, requiresE2ee={RequiresE2ee}, errorCode={ErrorCode ?? "none"})");
}

/// <summary>Validation outcome for transient E2EE key/passphrase inputs (never contains secret text).</summary>
public sealed record E2eeKeyValidationResult(
    bool IsValid,
    string? ErrorMessage = null,
    int ByteCount = 0)
{
    public static E2eeKeyValidationResult Valid(int byteCount) => new(true, null, byteCount);

    public static E2eeKeyValidationResult Invalid(string errorMessage) => new(false, errorMessage, 0);
}

/// <summary>Validation outcome for transient channel password inputs (never contains password text).</summary>
public sealed record PasswordValidationResult(
    bool IsValid,
    string? ErrorMessage = null)
{
    public static readonly PasswordValidationResult Valid = new(true, null);

    public static PasswordValidationResult Invalid(string errorMessage) => new(false, errorMessage);
}

/// <summary>
/// Pure offline-testable conversion helpers for <see cref="E2eeMode"/> and <see cref="E2eeKeyInputMode"/>.
/// </summary>
public static class E2eeModeExtensions
{
    public static string ToWireName(this E2eeMode mode) => mode switch
    {
        E2eeMode.SframeSharedKey => "sframe_shared_key",
        E2eeMode.SframeRatchet => "sframe_ratchet",
        _ => "none",
    };

    public static E2eeMode ParseMode(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return E2eeMode.None;
        }

        return raw.Trim().ToLowerInvariant() switch
        {
            "sframe_shared_key" or "shared_key" or "sharedkey" => E2eeMode.SframeSharedKey,
            "sframe_ratchet" or "ratchet" => E2eeMode.SframeRatchet,
            _ => E2eeMode.None,
        };
    }

    public static string ToDisplayName(this E2eeMode mode) => mode switch
    {
        E2eeMode.SframeSharedKey => "SFrame Shared Key (PBKDF2)",
        E2eeMode.SframeRatchet => "SFrame Ratchet (HKDF)",
        _ => "Disabled",
    };

    public static string ToKdfName(this E2eeMode mode) => mode switch
    {
        E2eeMode.SframeSharedKey => "pbkdf2",
        E2eeMode.SframeRatchet => "hkdf",
        _ => "none",
    };

    public static int ToNativeInputMode(this E2eeKeyInputMode inputMode) => inputMode switch
    {
        E2eeKeyInputMode.RawHex or E2eeKeyInputMode.RawBase64 => Interop.MumboVoiceNative.E2eeInputRawBytes,
        _ => Interop.MumboVoiceNative.E2eeInputPassphrase,
    };

    public static string ToDisplayName(this E2eeKeyInputMode inputMode) => inputMode switch
    {
        E2eeKeyInputMode.RawHex => "Raw Hex",
        E2eeKeyInputMode.RawBase64 => "Raw Base64",
        _ => "Passphrase",
    };
}

/// <summary>
/// Pure offline-testable validation, decoding, and redacted formatting helpers for SFrame E2EE settings.
/// Zeroizes intermediate key buffers on failure and never includes secrets in error messages.
/// </summary>
public static class E2eeKeyValidator
{
    public const int MinPassphraseBytes = 16;
    public const int MinRawKeyBytes = 32;
    public const int MinKeyIndex = 0;
    public const int MaxKeyIndex = 15;

    public const string IncompatibleGrantCode = "incompatible_grant";
    public const string AgentForbiddenCode = "e2ee_agent_forbidden";
    public const string RecordingForbiddenCode = "e2ee_recording_forbidden";

    public static int ClampKeyIndex(int keyIndex) =>
        Math.Clamp(keyIndex, MinKeyIndex, MaxKeyIndex);

    public static bool IsValidKeyIndex(int keyIndex) =>
        keyIndex >= MinKeyIndex && keyIndex <= MaxKeyIndex;

    public static string FormatStatusBadgeLabel(E2eeStatusState state) => state switch
    {
        E2eeStatusState.Active => "Active (Encrypted)",
        E2eeStatusState.KeyMismatch => "Key Mismatch / Missing Key",
        E2eeStatusState.Error => "Error",
        _ => "Disabled",
    };

    public static string FormatKdfBadgeLabel(string? kdf) =>
        string.IsNullOrWhiteSpace(kdf) ? "NONE" : kdf.Trim().ToUpperInvariant();

    public static string FormatRedactedError(string? rawError, string? errorCode = null)
    {
        if (string.IsNullOrWhiteSpace(rawError))
        {
            return string.IsNullOrWhiteSpace(errorCode)
                ? "E2EE operation failed."
                : $"E2EE error ({errorCode.Trim()}).";
        }

        string redacted = ChannelSwitchStatus.SanitizeError(rawError);
        return string.Equals(redacted, "Unable to switch channels.", StringComparison.Ordinal)
            ? "E2EE operation failed."
            : redacted;
    }

    public static string FormatPolicyErrorDescription(string code) => code switch
    {
        IncompatibleGrantCode => "Privileged agent/recorder tokens cannot join E2EE channels.",
        AgentForbiddenCode => "AI agent dispatch is blocked on E2EE channels.",
        RecordingForbiddenCode => "Egress recording is blocked on E2EE channels.",
        _ => "Operation blocked by fail-closed E2EE server policy.",
    };

    public static E2eeKeyValidationResult ValidateKeyIndex(int keyIndex) =>
        IsValidKeyIndex(keyIndex)
            ? E2eeKeyValidationResult.Valid(0)
            : E2eeKeyValidationResult.Invalid(
                string.Create(
                    CultureInfo.InvariantCulture,
                    $"Key index must be between {MinKeyIndex} and {MaxKeyIndex}."));

    /// <summary>
    /// Validates and decodes transient key material according to <paramref name="inputMode"/>.
    /// Caller owns and MUST zeroize <paramref name="keyBytes"/> with
    /// <see cref="CryptographicOperations.ZeroMemory"/> immediately after use.
    /// </summary>
    public static E2eeKeyValidationResult TryValidateAndDecode(
        string? rawInput,
        E2eeMode mode,
        E2eeKeyInputMode inputMode,
        out byte[] keyBytes)
    {
        keyBytes = [];

        if (mode == E2eeMode.None)
        {
            return E2eeKeyValidationResult.Valid(0);
        }

        if (string.IsNullOrWhiteSpace(rawInput))
        {
            return E2eeKeyValidationResult.Invalid(
                inputMode == E2eeKeyInputMode.Passphrase
                    ? "Enter a passphrase before applying E2EE."
                    : "Enter a raw key before applying E2EE.");
        }

        string trimmed = rawInput.Trim();
        byte[]? decoded = null;
        try
        {
            switch (inputMode)
            {
                case E2eeKeyInputMode.Passphrase:
                    decoded = Encoding.UTF8.GetBytes(trimmed);
                    if (decoded.Length < MinPassphraseBytes)
                    {
                        CryptographicOperations.ZeroMemory(decoded);
                        decoded = null;
                        return E2eeKeyValidationResult.Invalid(
                            string.Create(
                                CultureInfo.InvariantCulture,
                                $"Passphrase must be at least {MinPassphraseBytes} UTF-8 bytes."));
                    }

                    keyBytes = decoded;
                    decoded = null;
                    return E2eeKeyValidationResult.Valid(keyBytes.Length);

                case E2eeKeyInputMode.RawHex:
                    if (!TryDecodeHex(trimmed, out decoded) || decoded is null)
                    {
                        return E2eeKeyValidationResult.Invalid(
                            "Invalid hex key. Provide an even number of hexadecimal characters.");
                    }

                    if (decoded.Length < MinRawKeyBytes)
                    {
                        CryptographicOperations.ZeroMemory(decoded);
                        decoded = null;
                        return E2eeKeyValidationResult.Invalid(
                            string.Create(
                                CultureInfo.InvariantCulture,
                                $"Raw hex key must decode to at least {MinRawKeyBytes} bytes."));
                    }

                    keyBytes = decoded;
                    decoded = null;
                    return E2eeKeyValidationResult.Valid(keyBytes.Length);

                case E2eeKeyInputMode.RawBase64:
                    if (!TryDecodeBase64(trimmed, out decoded) || decoded is null)
                    {
                        return E2eeKeyValidationResult.Invalid("Invalid Base64 key material.");
                    }

                    if (decoded.Length < MinRawKeyBytes)
                    {
                        CryptographicOperations.ZeroMemory(decoded);
                        decoded = null;
                        return E2eeKeyValidationResult.Invalid(
                            string.Create(
                                CultureInfo.InvariantCulture,
                                $"Raw Base64 key must decode to at least {MinRawKeyBytes} bytes."));
                    }

                    keyBytes = decoded;
                    decoded = null;
                    return E2eeKeyValidationResult.Valid(keyBytes.Length);

                default:
                    return E2eeKeyValidationResult.Invalid("Unsupported key input format.");
            }
        }
        finally
        {
            if (decoded is not null)
            {
                CryptographicOperations.ZeroMemory(decoded);
            }
        }
    }

    /// <summary>Decodes hexadecimal key text (ignoring ASCII spaces). Wipes partial bytes on failure.</summary>
    public static bool TryDecodeHex(string? hex, out byte[]? bytes)
    {
        bytes = null;
        if (string.IsNullOrWhiteSpace(hex))
        {
            return false;
        }

        string clean = hex.Replace(" ", string.Empty, StringComparison.Ordinal);
        if (clean.Length == 0 || (clean.Length & 1) != 0)
        {
            return false;
        }

        byte[] buffer = new byte[clean.Length / 2];
        for (int i = 0; i < buffer.Length; i++)
        {
            int hi = HexDigitValue(clean[i * 2]);
            int lo = HexDigitValue(clean[(i * 2) + 1]);
            if (hi < 0 || lo < 0)
            {
                CryptographicOperations.ZeroMemory(buffer);
                return false;
            }

            buffer[i] = (byte)((hi << 4) | lo);
        }

        bytes = buffer;
        return true;
    }

    /// <summary>Decodes Base64 key text into a fresh byte buffer. Wipes buffer on failure.</summary>
    public static bool TryDecodeBase64(string? base64, out byte[]? bytes)
    {
        bytes = null;
        if (string.IsNullOrWhiteSpace(base64))
        {
            return false;
        }

        string trimmed = base64.Trim();
        int maxLen = (trimmed.Length * 3) / 4 + 3;
        byte[] scratch = new byte[maxLen];
        if (!Convert.TryFromBase64String(trimmed, scratch, out int written) || written == 0)
        {
            CryptographicOperations.ZeroMemory(scratch);
            return false;
        }

        byte[] exact = new byte[written];
        Buffer.BlockCopy(scratch, 0, exact, 0, written);
        CryptographicOperations.ZeroMemory(scratch);
        bytes = exact;
        return true;
    }

    /// <summary>Generates a 256-bit cryptographically random RAM-only key buffer.</summary>
    public static byte[] GenerateEphemeralKeyBytes()
    {
        byte[] buffer = new byte[MinRawKeyBytes];
        RandomNumberGenerator.Fill(buffer);
        return buffer;
    }

    /// <summary>Returns a user-facing label for a native <c>mumbo_voice</c> E2EE status code.</summary>
    public static string FormatNativeResultError(int nativeStatusCode) => nativeStatusCode switch
    {
        Interop.MumboVoiceNative.ErrNull => "Voice transport is not initialized.",
        Interop.MumboVoiceNative.ErrInvalidArg => "Invalid E2EE key or mode parameters.",
        Interop.MumboVoiceNative.ErrTransport => "E2EE operation is unavailable on the current transport.",
        Interop.MumboVoiceNative.ErrInternal => "Internal E2EE engine error.",
        _ => string.Create(CultureInfo.InvariantCulture, $"E2EE operation failed (code {nativeStatusCode})."),
    };

    private static int HexDigitValue(char c)
    {
        if (c >= '0' && c <= '9')
        {
            return c - '0';
        }

        if (c >= 'a' && c <= 'f')
        {
            return c - 'a' + 10;
        }

        if (c >= 'A' && c <= 'F')
        {
            return c - 'A' + 10;
        }

        return -1;
    }
}

/// <summary>
/// Pure offline-testable validation and error-classification helpers for transient channel passwords.
/// Never trims, persists, logs, or echoes password values.
/// </summary>
public static class ChannelPasswordPromptValidator
{
    public static PasswordValidationResult ValidatePassword(string? password)
    {
        if (string.IsNullOrEmpty(password))
        {
            return PasswordValidationResult.Invalid("Enter the channel password to continue.");
        }

        return PasswordValidationResult.Valid;
    }

    public static bool IsPasswordChallengeError(int statusCode, string? errorCode)
    {
        if (statusCode is not (401 or 403))
        {
            return false;
        }

        string normalized = errorCode?.Trim().ToLowerInvariant() ?? string.Empty;
        return normalized is
            "channel_password_required"
            or "invalid_channel_password"
            or "password_required"
            or "incorrect_password"
            or "invalid_password";
    }

    public static bool IsInvalidPasswordError(int statusCode, string? errorCode)
    {
        if (statusCode is not (401 or 403))
        {
            return false;
        }

        string normalized = errorCode?.Trim().ToLowerInvariant() ?? string.Empty;
        return normalized is
            "invalid_channel_password"
            or "incorrect_password"
            or "invalid_password";
    }

    public static string FormatChallengeMessage(int statusCode, string? errorCode, string? channelName)
    {
        string target = string.IsNullOrWhiteSpace(channelName) ? "this channel" : $"\"{channelName.Trim()}\"";
        if (IsInvalidPasswordError(statusCode, errorCode))
        {
            return $"Incorrect password for {target}. Please try again.";
        }

        if (IsPasswordChallengeError(statusCode, errorCode))
        {
            return $"A password is required to join {target}.";
        }

        return $"Unable to join {target}.";
    }
}

/// <summary>
/// Pure offline-testable formatting helpers for <c>ChannelInfoDialog</c>.
/// Mirrors <c>ChannelInfoSheet.swift</c> without duplicating <see cref="WorkspaceFormatting.GetE2eeStatusLabel"/>.
/// </summary>
public static class ChannelInfoFormatter
{
    private const int MaxPathDepth = 32;

    /// <summary>Builds a human-readable channel breadcrumb path (e.g. <c>Root / Gaming / Squad</c>).</summary>
    public static string BuildChannelPath(Channel channel, IReadOnlyList<Channel>? allChannels)
    {
        ArgumentNullException.ThrowIfNull(channel);
        if (allChannels is null || allChannels.Count == 0 || string.IsNullOrWhiteSpace(channel.ParentId))
        {
            return channel.Name;
        }

        var byId = new Dictionary<string, Channel>(allChannels.Count, StringComparer.Ordinal);
        foreach (Channel item in allChannels)
        {
            byId.TryAdd(item.Id, item);
        }

        var segments = new List<string>(8);
        var visited = new HashSet<string>(StringComparer.Ordinal);
        Channel? current = channel;
        int depth = 0;

        while (current is not null && depth < MaxPathDepth && visited.Add(current.Id))
        {
            segments.Add(current.Name);
            depth++;
            if (string.IsNullOrWhiteSpace(current.ParentId)
                || !byId.TryGetValue(current.ParentId, out Channel? parent))
            {
                break;
            }

            current = parent;
        }

        segments.Reverse();
        return string.Join(" / ", segments);
    }

    public static string FormatOccupancy(int participantCount, int maxUsers)
    {
        int safeCount = Math.Max(0, participantCount);
        return maxUsers > 0
            ? string.Create(CultureInfo.InvariantCulture, $"{safeCount} / {maxUsers}")
            : string.Create(CultureInfo.InvariantCulture, $"{safeCount} (unlimited)");
    }

    public static string FormatAudioProfileSummary(AudioQualityProfile profile, uint bitrateBps, bool hiResAudio)
    {
        string profileLabel = profile switch
        {
            AudioQualityProfile.LowBandwidth => hiResAudio ? "Low Bandwidth (Hi-Res)" : "Low Bandwidth",
            AudioQualityProfile.Voice => hiResAudio ? "Voice (Hi-Res)" : "Voice",
            AudioQualityProfile.MusicHiFi => hiResAudio ? "Music Hi-Fi (Hi-Res)" : "Music Hi-Fi",
            AudioQualityProfile.Custom => hiResAudio ? "Custom (Hi-Res)" : "Custom",
            _ => hiResAudio ? "Standard (Hi-Res)" : "Standard",
        };

        uint effectiveBps = bitrateBps == 0 ? AudioQualityDefaults.DefaultBitrateBps : bitrateBps;
        double kbps = Math.Round(effectiveBps / 1000.0);
        return string.Create(CultureInfo.InvariantCulture, $"{profileLabel} · {kbps:0} kbps");
    }

    public static string FormatMediaPermissionsSummary(Channel channel)
    {
        ArgumentNullException.ThrowIfNull(channel);
        var parts = new List<string>(3) { "Audio" };
        if (channel.AllowScreenShare)
        {
            parts.Add("Screen Share");
        }

        if (channel.AllowVideo)
        {
            parts.Add("Video");
        }

        return string.Join(" · ", parts);
    }

    public static string FormatChannelType(Channel channel)
    {
        ArgumentNullException.ThrowIfNull(channel);
        return string.IsNullOrWhiteSpace(channel.ParentId) ? "Root" : "Subchannel";
    }

    public static string FormatDescriptionOrFallback(string? description) =>
        string.IsNullOrWhiteSpace(description) ? "No description provided." : description.Trim();

    public static string FormatE2eeBadgeLabel(Channel channel) =>
        WorkspaceFormatting.GetE2eeStatusLabel(channel);

    public static string FormatParticipantSummary(ParticipantState participant) =>
        WorkspaceFormatting.FormatParticipantStatusLabel(participant);
}

/// <summary>Extension helpers for <see cref="ChannelPresentationKind"/> matching Apple benchmarks.</summary>
public static class ChannelPresentationKindExtensions
{
    public static bool IsEnterable(this ChannelPresentationKind kind) =>
        kind is ChannelPresentationKind.Channel or ChannelPresentationKind.PasswordChannel;

    public static bool IsCategoryFolder(this ChannelPresentationKind kind) =>
        kind == ChannelPresentationKind.CategoryFolder;

    public static bool ShowsJoinAction(this ChannelPresentationKind kind) =>
        kind.IsEnterable();

    public static string GetAccessibilityLabel(this ChannelPresentationKind kind) => kind switch
    {
        ChannelPresentationKind.PasswordChannel => "Password-protected channel",
        ChannelPresentationKind.CategoryFolder => "Category folder",
        ChannelPresentationKind.RestrictedChannel => "Restricted channel",
        _ => "Channel",
    };
}

/// <summary>Tap outcome emitted by <c>ChannelTreePane</c> after applying presentation-kind gating.</summary>
public enum ChannelRowTapAction
{
    Select = 0,
    SelectAndJoin = 1,
    ToggleCollapse = 2,
}

/// <summary>Result of resolving a single pointer tap on a channel tree row.</summary>
public readonly record struct ChannelRowTapDecision(
    ChannelRowTapAction Action,
    string? NextLastTapChannelId,
    long NextLastTapTimestampMs);

/// <summary>
/// Canonical visual and interaction tokens for Windows sidebar channel rows across all 4 presentation kinds.
/// Faithfully replicates Apple <c>MumboChannelRowPresentation</c> (<c>docs/ui-reference/channel-tree-categories/README.md</c>).
/// </summary>
public sealed record ChannelRowPresentation(
    ChannelPresentationKind Kind,
    bool UsesHashGlyph,
    string LeadingGlyph,
    double LeadingIconFontSize,
    double LeadingIconOpacity,
    double TitleFontSize,
    bool UsesSemiBoldTitle,
    bool UsesRegularTitle,
    bool UsesSecondaryTitle,
    bool UsesRowSurfaceWhenUnselected,
    bool ShowsTrailingPasswordBadge,
    bool ShowsTrailingRestrictedBadge,
    bool ShowsJoinMenuAction,
    double RestingRowOpacity,
    double TopMargin,
    string LeadingIconAccessibilityLabel,
    string LeadingIconToolTip)
{
    /// <summary>Segoe Fluent / MDL2 <c>Folder</c> outline glyph (expanded category folder).</summary>
    public const string FolderExpandedGlyph = "\uE8B7";

    /// <summary>Segoe Fluent / MDL2 <c>FolderFill</c> glyph (collapsed category folder).</summary>
    public const string FolderCollapsedGlyph = "\uE8D5";

    /// <summary>Segoe Fluent / MDL2 <c>Blocked</c> glyph (restricted leaf channel).</summary>
    public const string RestrictedLeafGlyph = "\uE733";

    public static ChannelRowPresentation Resolve(ChannelPresentationKind kind, bool isCollapsed = false) => kind switch
    {
        ChannelPresentationKind.PasswordChannel => new ChannelRowPresentation(
            Kind: ChannelPresentationKind.PasswordChannel,
            UsesHashGlyph: true,
            LeadingGlyph: "#",
            LeadingIconFontSize: 15.0,
            LeadingIconOpacity: 1.0,
            TitleFontSize: 13.0,
            UsesSemiBoldTitle: false,
            UsesRegularTitle: false,
            UsesSecondaryTitle: false,
            UsesRowSurfaceWhenUnselected: true,
            ShowsTrailingPasswordBadge: true,
            ShowsTrailingRestrictedBadge: false,
            ShowsJoinMenuAction: true,
            RestingRowOpacity: 1.0,
            TopMargin: 0.0,
            LeadingIconAccessibilityLabel: string.Empty,
            LeadingIconToolTip: string.Empty),
        ChannelPresentationKind.CategoryFolder => new ChannelRowPresentation(
            Kind: ChannelPresentationKind.CategoryFolder,
            UsesHashGlyph: false,
            LeadingGlyph: isCollapsed ? FolderCollapsedGlyph : FolderExpandedGlyph,
            LeadingIconFontSize: 13.5,
            LeadingIconOpacity: 0.88,
            TitleFontSize: 13.0,
            UsesSemiBoldTitle: true,
            UsesRegularTitle: false,
            UsesSecondaryTitle: true,
            UsesRowSurfaceWhenUnselected: false,
            ShowsTrailingPasswordBadge: false,
            ShowsTrailingRestrictedBadge: false,
            ShowsJoinMenuAction: false,
            RestingRowOpacity: 1.0,
            TopMargin: 2.0,
            LeadingIconAccessibilityLabel: "Category folder",
            LeadingIconToolTip: string.Empty),
        ChannelPresentationKind.RestrictedChannel => new ChannelRowPresentation(
            Kind: ChannelPresentationKind.RestrictedChannel,
            UsesHashGlyph: false,
            LeadingGlyph: RestrictedLeafGlyph,
            LeadingIconFontSize: 13.5,
            LeadingIconOpacity: 0.76,
            TitleFontSize: 13.0,
            UsesSemiBoldTitle: false,
            UsesRegularTitle: true,
            UsesSecondaryTitle: true,
            UsesRowSurfaceWhenUnselected: false,
            ShowsTrailingPasswordBadge: false,
            ShowsTrailingRestrictedBadge: false,
            ShowsJoinMenuAction: false,
            RestingRowOpacity: 0.78,
            TopMargin: 0.0,
            LeadingIconAccessibilityLabel: "Restricted channel",
            LeadingIconToolTip: "Restricted: enter permission denied"),
        _ => new ChannelRowPresentation(
            Kind: ChannelPresentationKind.Channel,
            UsesHashGlyph: true,
            LeadingGlyph: "#",
            LeadingIconFontSize: 15.0,
            LeadingIconOpacity: 1.0,
            TitleFontSize: 13.0,
            UsesSemiBoldTitle: false,
            UsesRegularTitle: false,
            UsesSecondaryTitle: false,
            UsesRowSurfaceWhenUnselected: true,
            ShowsTrailingPasswordBadge: false,
            ShowsTrailingRestrictedBadge: false,
            ShowsJoinMenuAction: true,
            RestingRowOpacity: 1.0,
            TopMargin: 0.0,
            LeadingIconAccessibilityLabel: string.Empty,
            LeadingIconToolTip: string.Empty),
    };

    /// <summary>
    /// Resolves single/double-tap behavior for a channel tree row.
    /// Category folders always toggle collapse and never join; restricted leaves only select and never join.
    /// <paramref name="isSystemDoubleTap"/> marks a tap that the platform already recognized as the second
    /// click of a double-click, so it joins an enterable channel whatever the tracked timing says.
    /// </summary>
    public static ChannelRowTapDecision ResolveTap(
        ChannelPresentationKind kind,
        string channelId,
        string? lastTapChannelId,
        long lastTapTimestampMs,
        long timestampMs,
        long systemIntervalMs,
        bool isSystemDoubleTap = false)
    {
        switch (kind)
        {
            case ChannelPresentationKind.CategoryFolder:
                return new ChannelRowTapDecision(ChannelRowTapAction.ToggleCollapse, null, 0);
            case ChannelPresentationKind.RestrictedChannel:
                return new ChannelRowTapDecision(ChannelRowTapAction.Select, null, 0);
            default:
                long clampedInterval = Math.Clamp(systemIntervalMs, 250, 600);
                bool shouldJoin = isSystemDoubleTap
                    || (string.Equals(lastTapChannelId, channelId, StringComparison.Ordinal)
                        && timestampMs >= lastTapTimestampMs
                        && (timestampMs - lastTapTimestampMs) <= clampedInterval);
                return shouldJoin
                    ? new ChannelRowTapDecision(ChannelRowTapAction.SelectAndJoin, null, timestampMs)
                    : new ChannelRowTapDecision(ChannelRowTapAction.Select, channelId, timestampMs);
        }
    }

    public double GetEffectiveOpacity(bool isHidden = false) =>
        isHidden ? Math.Min(RestingRowOpacity, 0.55) : RestingRowOpacity;

    public string FormatRowToolTip(string channelName, string? description, bool isCollapsed)
    {
        string baseTooltip = string.IsNullOrWhiteSpace(description)
            ? channelName
            : $"{channelName}\n{description}";

        return Kind switch
        {
            ChannelPresentationKind.CategoryFolder =>
                $"{baseTooltip}\nCategory folder — click to {(isCollapsed ? "expand" : "collapse")}",
            ChannelPresentationKind.RestrictedChannel =>
                $"{baseTooltip}\nRestricted: enter permission denied",
            _ => $"{baseTooltip}\nDouble-click or press Enter to join",
        };
    }

    public string FormatRowAccessibilityName(string channelName) =>
        Kind is ChannelPresentationKind.Channel or ChannelPresentationKind.PasswordChannel
            ? $"Channel {channelName}"
            : $"{Kind.GetAccessibilityLabel()} {channelName}";
}
