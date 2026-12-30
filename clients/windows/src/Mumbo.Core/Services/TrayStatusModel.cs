namespace Mumbo.Core.Services;

/// <summary>
/// Canonical 5-state voice status displayed by the Windows system tray icon,
/// matching <c>docs/ui-reference/tray-speaking-indicator/README.md</c>.
/// Precedence when connected: <see cref="Deafened"/> &gt; <see cref="Muted"/> &gt;
/// <see cref="Talking"/> &gt; <see cref="Idle"/>; otherwise <see cref="Disconnected"/>.
/// </summary>
public enum TrayVoiceStatus
{
    Disconnected = 0,
    Idle = 1,
    Talking = 2,
    Muted = 3,
    Deafened = 4,
}

/// <summary>
/// Color-blind-safe bottom-right slash badge overlaid on the person silhouette.
/// </summary>
public enum TrayIconBadge
{
    None = 0,
    Muted = 1,
    Deafened = 2,
}

/// <summary>
/// Context menu actions exposed by the native Windows system tray icon.
/// </summary>
public enum TrayMenuAction
{
    ShowMumbo = 0,
    ToggleMute = 1,
    ToggleDeafen = 2,
    LeaveChannel = 3,
    Disconnect = 4,
    Settings = 5,
    Quit = 6,
}

/// <summary>
/// Pure value-type input snapshot used to reduce the 5-state tray icon and menu state.
/// </summary>
public readonly record struct TrayStatusInput(
    bool IsConnected,
    bool IsVoiceConnected = false,
    bool IsMuted = false,
    bool IsServerMuted = false,
    bool IsDeafened = false,
    bool IsServerDeafened = false,
    bool IsLocalSpeaking = false,
    string? ServerName = null,
    string? ActiveChannelName = null);

/// <summary>
/// Value-type state for a single tray menu action item.
/// </summary>
public readonly record struct TrayMenuItemState(
    TrayMenuAction Action,
    string Label,
    bool IsEnabled,
    bool IsChecked = false);

/// <summary>
/// Immutable, value-equatable snapshot of the tray icon state, tooltip, and context menu items
/// used to deduplicate <c>Shell_NotifyIconW(NIM_MODIFY, ...)</c> calls and menu updates.
/// </summary>
public readonly record struct TrayMenuSnapshot(
    TrayVoiceStatus Status,
    string StatusHeader,
    string Tooltip,
    string AccessibilityLabel,
    TrayMenuItemState ShowItem,
    TrayMenuItemState MuteItem,
    TrayMenuItemState DeafenItem,
    TrayMenuItemState LeaveChannelItem,
    TrayMenuItemState DisconnectItem,
    TrayMenuItemState SettingsItem,
    TrayMenuItemState QuitItem)
{
    /// <summary>
    /// Returns <see langword="true"/> when the icon silhouette and tooltip string are unchanged,
    /// avoiding redundant <c>Shell_NotifyIconW(NIM_MODIFY, ...)</c> updates.
    /// </summary>
    public bool EqualsVisualState(TrayMenuSnapshot other) =>
        Status == other.Status && string.Equals(Tooltip, other.Tooltip, StringComparison.Ordinal);
}

/// <summary>
/// Pure reducer and canonical Apple-benchmark design tokens for the Windows system tray icon.
/// </summary>
public static class TrayStatusReducer
{
    public const string TalkingRgbHex = "#34C759";
    public const string MutedRgbHex = "#FF9500";
    public const string DeafenedRgbHex = "#FF3B30";
    public const float DisconnectedAlpha = 0.45f;

    /// <summary>Win32 <c>NOTIFYICONDATAW.szTip</c> allows 127 UTF-16 code units plus null terminator.</summary>
    public const int MaxTooltipLength = 127;

    /// <summary>
    /// Returns <see langword="true"/> only when local voice state allows the tray icon to show
    /// <see cref="TrayVoiceStatus.Talking"/>.
    /// </summary>
    public static bool CanLocalSpeak(in TrayStatusInput input) =>
        input.IsConnected
        && input.IsVoiceConnected
        && !input.IsMuted
        && !input.IsServerMuted
        && !input.IsDeafened
        && !input.IsServerDeafened;

    /// <summary>
    /// Resolves the canonical 5-state icon precedence:
    /// <c>!IsConnected</c> -&gt; <see cref="TrayVoiceStatus.Disconnected"/>; otherwise
    /// <see cref="TrayVoiceStatus.Deafened"/> &gt; <see cref="TrayVoiceStatus.Muted"/> &gt;
    /// <see cref="TrayVoiceStatus.Talking"/> &gt; <see cref="TrayVoiceStatus.Idle"/>,
    /// honoring both local and server mute/deafen flags.
    /// </summary>
    public static TrayVoiceStatus ResolveStatus(in TrayStatusInput input)
    {
        if (!input.IsConnected)
        {
            return TrayVoiceStatus.Disconnected;
        }

        if (input.IsDeafened || input.IsServerDeafened)
        {
            return TrayVoiceStatus.Deafened;
        }

        if (input.IsMuted || input.IsServerMuted)
        {
            return TrayVoiceStatus.Muted;
        }

        if (input.IsVoiceConnected && input.IsLocalSpeaking)
        {
            return TrayVoiceStatus.Talking;
        }

        return TrayVoiceStatus.Idle;
    }

    /// <summary>
    /// Returns the color-blind-safe slash badge paired with <paramref name="status"/>.
    /// </summary>
    public static TrayIconBadge ResolveBadge(TrayVoiceStatus status) => status switch
    {
        TrayVoiceStatus.Deafened => TrayIconBadge.Deafened,
        TrayVoiceStatus.Muted => TrayIconBadge.Muted,
        _ => TrayIconBadge.None,
    };

    /// <summary>
    /// Returns the canonical sRGB hex string for semantic states, or <see langword="null"/>
    /// for Light/Dark adaptive neutral states (<see cref="TrayVoiceStatus.Idle"/> and
    /// <see cref="TrayVoiceStatus.Disconnected"/>).
    /// </summary>
    public static string? ResolveSemanticHexColor(TrayVoiceStatus status) => status switch
    {
        TrayVoiceStatus.Deafened => DeafenedRgbHex,
        TrayVoiceStatus.Muted => MutedRgbHex,
        TrayVoiceStatus.Talking => TalkingRgbHex,
        _ => null,
    };

    public static string GetStatusTitle(TrayVoiceStatus status) => status switch
    {
        TrayVoiceStatus.Deafened => "Deafened",
        TrayVoiceStatus.Muted => "Muted",
        TrayVoiceStatus.Talking => "Talking",
        TrayVoiceStatus.Idle => "Connected",
        _ => "Disconnected",
    };

    public static string GetAccessibilityLabel(TrayVoiceStatus status) => status switch
    {
        TrayVoiceStatus.Deafened => "Mumbo — Deafened",
        TrayVoiceStatus.Muted => "Mumbo — Muted",
        TrayVoiceStatus.Talking => "Mumbo — Talking",
        TrayVoiceStatus.Idle => "Mumbo — Connected",
        _ => "Mumbo — Disconnected",
    };

    /// <summary>
    /// Builds a value-equatable <see cref="TrayMenuSnapshot"/> covering status, tooltip,
    /// accessibility label, and all context menu items.
    /// </summary>
    public static TrayMenuSnapshot BuildSnapshot(in TrayStatusInput input)
    {
        TrayVoiceStatus status = ResolveStatus(in input);
        string statusHeader = BuildStatusHeader(in input, status);
        string accessibilityLabel = GetAccessibilityLabel(status);
        string tooltip = ClampTooltip(input.IsConnected ? $"Mumbo: {statusHeader}" : accessibilityLabel);

        bool connected = input.IsConnected;
        bool effectiveDeafened = connected && (input.IsDeafened || input.IsServerDeafened);
        bool effectiveMuted = connected && (input.IsMuted || input.IsServerMuted || effectiveDeafened);
        bool canToggleMute = connected && !input.IsDeafened && !input.IsServerMuted && !input.IsServerDeafened;
        bool canToggleDeafen = connected && !input.IsServerDeafened;
        bool canLeaveChannel = connected && input.IsVoiceConnected;

        return new TrayMenuSnapshot(
            Status: status,
            StatusHeader: statusHeader,
            Tooltip: tooltip,
            AccessibilityLabel: accessibilityLabel,
            ShowItem: new TrayMenuItemState(TrayMenuAction.ShowMumbo, "Show Mumbo", IsEnabled: true),
            MuteItem: new TrayMenuItemState(
                TrayMenuAction.ToggleMute,
                effectiveMuted ? "Unmute" : "Mute",
                IsEnabled: canToggleMute,
                IsChecked: effectiveMuted),
            DeafenItem: new TrayMenuItemState(
                TrayMenuAction.ToggleDeafen,
                effectiveDeafened ? "Undeafen" : "Deafen",
                IsEnabled: canToggleDeafen,
                IsChecked: effectiveDeafened),
            LeaveChannelItem: new TrayMenuItemState(
                TrayMenuAction.LeaveChannel,
                "Leave Channel",
                IsEnabled: canLeaveChannel),
            DisconnectItem: new TrayMenuItemState(
                TrayMenuAction.Disconnect,
                "Disconnect",
                IsEnabled: connected),
            SettingsItem: new TrayMenuItemState(TrayMenuAction.Settings, "Settings…", IsEnabled: true),
            QuitItem: new TrayMenuItemState(TrayMenuAction.Quit, "Quit", IsEnabled: true));
    }

    private static string BuildStatusHeader(in TrayStatusInput input, TrayVoiceStatus status)
    {
        string title = GetStatusTitle(status);
        if (!input.IsConnected)
        {
            return title;
        }

        string? server = TrimToNull(input.ServerName);
        string? channel = TrimToNull(input.ActiveChannelName);

        return (server, channel) switch
        {
            (not null, not null) => $"{server} · #{channel} — {title}",
            (not null, null) => $"{server} — {title}",
            (null, not null) => $"#{channel} — {title}",
            _ => title,
        };
    }

    private static string? TrimToNull(string? value)
    {
        if (string.IsNullOrWhiteSpace(value))
        {
            return null;
        }

        return value.Trim();
    }

    private static string ClampTooltip(string value)
    {
        if (value.Length <= MaxTooltipLength)
        {
            return value;
        }

        int keep = MaxTooltipLength - 1;
        if (keep > 0 && char.IsHighSurrogate(value[keep - 1]))
        {
            keep--;
        }

        return string.Concat(value.AsSpan(0, keep), "…");
    }
}
