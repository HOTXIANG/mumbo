using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Color = global::Windows.UI.Color;

namespace Mumbo.Windows.Theme;

/// <summary>
/// Five-state voice indicator matching NeoMumble's macOS status hierarchy:
/// Deafened (red) &gt; Muted (orange) &gt; Speaking (green) &gt; Idle (secondary) &gt; Disconnected (tertiary).
/// </summary>
public enum VoiceStatusVisualState
{
    Deafened,
    Muted,
    Speaking,
    Idle,
    Disconnected,
}

/// <summary>
/// Toast banner semantic variants matching NeoMumble's <c>ToastView.swift</c>.
/// </summary>
public enum NeoMumbleToastKind
{
    Error,
    Success,
    Info,
    Chat,
}

/// <summary>
/// Static WinUI 3 color and brush helpers replicating NeoMumble's Apple HIG design tokens
/// (<c>docs/ui-reference/neomumble/design-tokens.md</c>).
/// </summary>
public static class NeoMumbleThemeHelper
{
    public const int GoodLatencyMaxMs = 125;
    public const int FairLatencyMaxMs = 250;

    public const string DarkLogoUri = "ms-appx:///Assets/logo-dark-glass.png";
    public const string PurpleLogoUri = "ms-appx:///Assets/logo-purple-glass.png";
    public const string BrightLogoUri = "ms-appx:///Assets/logo-bright-glass.png";

    // Apple HIG Semantic Colors — Light
    private static readonly Color LightGreen = Color.FromArgb(0xFF, 0x34, 0xC7, 0x59);
    private static readonly Color LightYellow = Color.FromArgb(0xFF, 0xFF, 0xCC, 0x00);
    private static readonly Color LightOrange = Color.FromArgb(0xFF, 0xFF, 0x95, 0x00);
    private static readonly Color LightRed = Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30);
    private static readonly Color LightBlue = Color.FromArgb(0xFF, 0x00, 0x7A, 0xFF);
    private static readonly Color LightIndigo = Color.FromArgb(0xFF, 0x58, 0x56, 0xD6);
    private static readonly Color LightCyan = Color.FromArgb(0xFF, 0x32, 0xAD, 0xE6);
    private static readonly Color LightPurple = Color.FromArgb(0xFF, 0xAF, 0x52, 0xDE);
    private static readonly Color LightSecondaryLabel = Color.FromArgb(0x99, 0x3C, 0x3C, 0x43);
    private static readonly Color LightTertiaryLabel = Color.FromArgb(0x4D, 0x3C, 0x3C, 0x43);

    // Apple HIG Semantic Colors — Dark
    private static readonly Color DarkGreen = Color.FromArgb(0xFF, 0x30, 0xD1, 0x58);
    private static readonly Color DarkYellow = Color.FromArgb(0xFF, 0xFF, 0xD6, 0x0A);
    private static readonly Color DarkOrange = Color.FromArgb(0xFF, 0xFF, 0x9F, 0x0A);
    private static readonly Color DarkRed = Color.FromArgb(0xFF, 0xFF, 0x45, 0x3A);
    private static readonly Color DarkBlue = Color.FromArgb(0xFF, 0x0A, 0x84, 0xFF);
    private static readonly Color DarkIndigo = Color.FromArgb(0xFF, 0x5E, 0x5C, 0xE6);
    private static readonly Color DarkCyan = Color.FromArgb(0xFF, 0x64, 0xD2, 0xFF);
    private static readonly Color DarkPurple = Color.FromArgb(0xFF, 0xBF, 0x5A, 0xF2);
    private static readonly Color DarkSecondaryLabel = Color.FromArgb(0x99, 0xEB, 0xEB, 0xF5);
    private static readonly Color DarkTertiaryLabel = Color.FromArgb(0x4D, 0xEB, 0xEB, 0xF5);

    // Cross-platform Neutral Grays (PlatformTypes.swift: base #8E8E93)
    private static readonly Color SystemGray = Color.FromArgb(0xFF, 0x8E, 0x8E, 0x93);
    private static readonly Color SystemGray2 = Color.FromArgb(0xA6, 0x8E, 0x8E, 0x93);
    private static readonly Color SystemGray3 = Color.FromArgb(0x80, 0x8E, 0x8E, 0x93);
    private static readonly Color SystemGray4 = Color.FromArgb(0x59, 0x8E, 0x8E, 0x93);
    private static readonly Color SystemGray5 = Color.FromArgb(0x33, 0x8E, 0x8E, 0x93);

    public static Color GetSemanticGreen(ElementTheme theme = ElementTheme.Dark) =>
        theme == ElementTheme.Light ? LightGreen : DarkGreen;

    public static Color GetSemanticYellow(ElementTheme theme = ElementTheme.Dark) =>
        theme == ElementTheme.Light ? LightYellow : DarkYellow;

    public static Color GetSemanticOrange(ElementTheme theme = ElementTheme.Dark) =>
        theme == ElementTheme.Light ? LightOrange : DarkOrange;

    public static Color GetSemanticRed(ElementTheme theme = ElementTheme.Dark) =>
        theme == ElementTheme.Light ? LightRed : DarkRed;

    public static Color GetSemanticBlue(ElementTheme theme = ElementTheme.Dark) =>
        theme == ElementTheme.Light ? LightBlue : DarkBlue;

    public static Color GetSemanticIndigo(ElementTheme theme = ElementTheme.Dark) =>
        theme == ElementTheme.Light ? LightIndigo : DarkIndigo;

    public static Color GetSemanticCyan(ElementTheme theme = ElementTheme.Dark) =>
        theme == ElementTheme.Light ? LightCyan : DarkCyan;

    public static Color GetSemanticPurple(ElementTheme theme = ElementTheme.Dark) =>
        theme == ElementTheme.Light ? LightPurple : DarkPurple;

    /// <summary>
    /// Returns the cross-platform NeoMumble neutral gray for levels 1..5 (<c>systemGray</c>..<c>systemGray5</c>).
    /// </summary>
    public static Color GetNeutralGray(int level) => level switch
    {
        2 => SystemGray2,
        3 => SystemGray3,
        4 => SystemGray4,
        5 => SystemGray5,
        _ => SystemGray,
    };

    /// <summary>
    /// Maps a round-trip latency in milliseconds to its NeoMumble semantic color:
    /// <c>&lt;= 125 ms</c> green, <c>126–250 ms</c> yellow, <c>&gt; 250 ms</c> red, or neutral gray if unavailable.
    /// </summary>
    public static Color GetLatencyColor(int? latencyMs, ElementTheme theme = ElementTheme.Dark)
    {
        if (latencyMs is null || latencyMs.Value < 0)
        {
            return SystemGray;
        }

        if (latencyMs.Value <= GoodLatencyMaxMs)
        {
            return GetSemanticGreen(theme);
        }

        if (latencyMs.Value <= FairLatencyMaxMs)
        {
            return GetSemanticYellow(theme);
        }

        return GetSemanticRed(theme);
    }

    /// <summary>
    /// Maps a <see cref="LatencyTier"/> to its NeoMumble semantic color.
    /// </summary>
    public static Color GetLatencyColor(LatencyTier tier, ElementTheme theme = ElementTheme.Dark) => tier switch
    {
        LatencyTier.Good => GetSemanticGreen(theme),
        LatencyTier.Fair => GetSemanticYellow(theme),
        LatencyTier.Poor => GetSemanticRed(theme),
        _ => SystemGray,
    };

    public static SolidColorBrush CreateLatencyBrush(int? latencyMs, ElementTheme theme = ElementTheme.Dark) =>
        CreateBrush(GetLatencyColor(latencyMs, theme));

    public static SolidColorBrush CreateLatencyBrush(LatencyTier tier, ElementTheme theme = ElementTheme.Dark) =>
        CreateBrush(GetLatencyColor(tier, theme));

    /// <summary>
    /// Resolves the five-state voice status using NeoMumble's priority order:
    /// Disconnected &lt; Deafened &gt; Muted &gt; Speaking &gt; Idle.
    /// </summary>
    public static VoiceStatusVisualState ResolveVoiceStatus(
        bool isConnected,
        bool isDeafened,
        bool isMuted,
        bool isSpeaking)
    {
        if (!isConnected)
        {
            return VoiceStatusVisualState.Disconnected;
        }

        if (isDeafened)
        {
            return VoiceStatusVisualState.Deafened;
        }

        if (isMuted)
        {
            return VoiceStatusVisualState.Muted;
        }

        return isSpeaking ? VoiceStatusVisualState.Speaking : VoiceStatusVisualState.Idle;
    }

    /// <summary>
    /// Returns the semantic color for a <see cref="VoiceStatusVisualState"/>.
    /// </summary>
    public static Color GetVoiceStatusColor(
        VoiceStatusVisualState status,
        ElementTheme theme = ElementTheme.Dark) => status switch
    {
        VoiceStatusVisualState.Deafened => GetSemanticRed(theme),
        VoiceStatusVisualState.Muted => GetSemanticOrange(theme),
        VoiceStatusVisualState.Speaking => GetSemanticGreen(theme),
        VoiceStatusVisualState.Idle => theme == ElementTheme.Light ? LightSecondaryLabel : DarkSecondaryLabel,
        _ => theme == ElementTheme.Light ? LightTertiaryLabel : DarkTertiaryLabel,
    };

    public static Color GetVoiceStatusColor(
        bool isConnected,
        bool isDeafened,
        bool isMuted,
        bool isSpeaking,
        ElementTheme theme = ElementTheme.Dark) =>
        GetVoiceStatusColor(ResolveVoiceStatus(isConnected, isDeafened, isMuted, isSpeaking), theme);

    public static SolidColorBrush CreateVoiceStatusBrush(
        VoiceStatusVisualState status,
        ElementTheme theme = ElementTheme.Dark) =>
        CreateBrush(GetVoiceStatusColor(status, theme));

    public static SolidColorBrush CreateVoiceStatusBrush(
        bool isConnected,
        bool isDeafened,
        bool isMuted,
        bool isSpeaking,
        ElementTheme theme = ElementTheme.Dark) =>
        CreateBrush(GetVoiceStatusColor(isConnected, isDeafened, isMuted, isSpeaking, theme));

    /// <summary>
    /// Returns the toolbar Mute icon color: red when deafened (matching NeoMumble's linked deafen state),
    /// orange when independently muted, or neutral secondary label when unmuted.
    /// </summary>
    public static Color GetMuteIconColor(
        bool isDeafened,
        bool isMuted,
        ElementTheme theme = ElementTheme.Dark)
    {
        if (isDeafened)
        {
            return GetSemanticRed(theme);
        }

        if (isMuted)
        {
            return GetSemanticOrange(theme);
        }

        return theme == ElementTheme.Light ? LightSecondaryLabel : DarkSecondaryLabel;
    }

    public static Color GetToastColor(NeoMumbleToastKind kind, ElementTheme theme = ElementTheme.Dark) => kind switch
    {
        NeoMumbleToastKind.Error => GetSemanticRed(theme),
        NeoMumbleToastKind.Success => GetSemanticGreen(theme),
        NeoMumbleToastKind.Info => GetSemanticBlue(theme),
        _ => SystemGray,
    };

    public static Color GetToastColor(ToastSeverity severity, ElementTheme theme = ElementTheme.Dark) => severity switch
    {
        ToastSeverity.Error => GetSemanticRed(theme),
        ToastSeverity.Warning => GetSemanticOrange(theme),
        ToastSeverity.Success => GetSemanticGreen(theme),
        _ => GetSemanticBlue(theme),
    };

    public static SolidColorBrush CreateToastBrush(NeoMumbleToastKind kind, ElementTheme theme = ElementTheme.Dark) =>
        CreateBrush(GetToastColor(kind, theme));

    public static SolidColorBrush CreateToastBrush(ToastSeverity severity, ElementTheme theme = ElementTheme.Dark) =>
        CreateBrush(GetToastColor(severity, theme));

    public static string GetHeaderLogoUri(ElementTheme theme = ElementTheme.Dark) =>
        theme == ElementTheme.Light ? BrightLogoUri : DarkLogoUri;

    /// <summary>
    /// Creates a <see cref="SolidColorBrush"/> from a WinUI <see cref="Color"/>.
    /// </summary>
    public static SolidColorBrush CreateBrush(Color color) => new(color);

    /// <summary>
    /// Creates a <see cref="SolidColorBrush"/> from explicit ARGB components.
    /// </summary>
    public static SolidColorBrush CreateBrush(byte a, byte r, byte g, byte b) =>
        new(Color.FromArgb(a, r, g, b));

    /// <summary>
    /// Returns a copy of <paramref name="color"/> with its alpha channel set to <paramref name="opacity"/> (clamped to [0, 1]).
    /// </summary>
    public static Color WithAlpha(Color color, double opacity)
    {
        var clamped = Math.Clamp(opacity, 0.0, 1.0);
        var alpha = (byte)Math.Round(clamped * 255.0);
        return Color.FromArgb(alpha, color.R, color.G, color.B);
    }

    /// <summary>
    /// Creates a <see cref="SolidColorBrush"/> with the given opacity (clamped to [0, 1]).
    /// </summary>
    public static SolidColorBrush CreateBrushWithOpacity(Color color, double opacity) =>
        new(WithAlpha(color, opacity));

    /// <summary>
    /// Safely parses a hex color string (<c>#RRGGBB</c> or <c>#AARRGGBB</c>, with or without leading <c>#</c>)
    /// using pure WinUI/C# integer parsing.
    /// </summary>
    public static bool TryParseHexColor(string? hex, out Color color)
    {
        color = default;
        if (string.IsNullOrWhiteSpace(hex))
        {
            return false;
        }

        var trimmed = hex.Trim();
        if (trimmed.StartsWith('#'))
        {
            trimmed = trimmed[1..];
        }

        if (trimmed.Length == 6 &&
            uint.TryParse(trimmed, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out var rgb))
        {
            color = Color.FromArgb(
                0xFF,
                (byte)((rgb >> 16) & 0xFF),
                (byte)((rgb >> 8) & 0xFF),
                (byte)(rgb & 0xFF));
            return true;
        }

        if (trimmed.Length == 8 &&
            uint.TryParse(trimmed, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out var argb))
        {
            color = Color.FromArgb(
                (byte)((argb >> 24) & 0xFF),
                (byte)((argb >> 16) & 0xFF),
                (byte)((argb >> 8) & 0xFF),
                (byte)(argb & 0xFF));
            return true;
        }

        return false;
    }

    /// <summary>
    /// Safely creates a <see cref="SolidColorBrush"/> from a hex string, falling back to <paramref name="fallback"/> if invalid.
    /// </summary>
    public static SolidColorBrush CreateBrushFromHex(string? hex, Color fallback) =>
        new(TryParseHexColor(hex, out var parsed) ? parsed : fallback);

    /// <summary>
    /// Converts a platform-agnostic <see cref="LiquidGlassColor"/> into a WinUI <see cref="Color"/>.
    /// </summary>
    public static Color ToUiColor(LiquidGlassColor color) =>
        Color.FromArgb(color.A, color.R, color.G, color.B);

    /// <summary>
    /// Resolves the active <see cref="LiquidGlassMaterialTier"/> for a surface role using live OS settings.
    /// </summary>
    public static LiquidGlassMaterialTier GetLiquidGlassTier(
        LiquidGlassSurfaceRole role,
        bool? animationsEnabledOverride = null,
        bool isWindowActive = true) =>
        LiquidGlassMaterialPolicy.ResolveTier(
            role,
            LiquidGlassBrush.ReadEnvironment(animationsEnabledOverride, isWindowActive: isWindowActive));

    /// <summary>
    /// Returns theme-, tier-, and focus-state-aware Liquid Glass material tokens aligned with <c>NeoMumbleTokens.xaml</c>.
    /// </summary>
    public static LiquidGlassMaterialTokens GetLiquidGlassTokens(
        LiquidGlassSurfaceRole role,
        LiquidGlassMaterialTier tier,
        ElementTheme theme = ElementTheme.Dark,
        bool isWindowActive = true) =>
        LiquidGlassMaterialPolicy.GetTokens(role, tier, theme == ElementTheme.Light, isWindowActive);

    /// <summary>
    /// Creates a subtle top-lit specular border brush matching Apple's 0.75–1.0px glass edge highlight.
    /// </summary>
    public static LinearGradientBrush CreateLiquidGlassSpecularBorderBrush(
        LiquidGlassSurfaceRole role,
        ElementTheme theme = ElementTheme.Dark,
        LiquidGlassMaterialTier? tierOverride = null,
        bool isWindowActive = true) =>
        LiquidGlassBrush.CreateSpecularBorderBrush(role, theme, tierOverride, isWindowActive);

    /// <summary>Returns the icon-only red hangup glyph color (<c>#F32E31</c> Light / <c>#FF7272</c> Dark).</summary>
    public static Color GetHangupIconColor(ElementTheme theme = ElementTheme.Dark) =>
        ToUiColor(LiquidGlassMaterialPolicy.GetHangupIconColor(theme == ElementTheme.Light));

    /// <summary>Returns the modal sheet parent dim scrim color (<c>black @ 0.20</c> Light / <c>0.17</c> Dark).</summary>
    public static Color GetModalScrimColor(ElementTheme theme = ElementTheme.Dark) =>
        ToUiColor(LiquidGlassMaterialPolicy.GetModalScrimColor(theme == ElementTheme.Light));

    /// <summary>Returns the hardened WCAG AA unread badge background color (<c>#D70015</c>).</summary>
    public static Color GetUnreadBadgeColor(ElementTheme theme = ElementTheme.Dark) =>
        ToUiColor(LiquidGlassMaterialPolicy.GetUnreadBadgeColor(theme == ElementTheme.Light));

    /// <summary>Returns the Reply accent bar color (<c>#386DB2</c> Light / <c>#78CEFA</c> Dark).</summary>
    public static Color GetReplyAccentColor(ElementTheme theme = ElementTheme.Dark) =>
        ToUiColor(LiquidGlassMaterialPolicy.GetReplyAccentColor(theme == ElementTheme.Light));

    /// <summary>Returns the Edit accent bar color (<c>#EB9641</c> Light / <c>#EC9A46</c> Dark).</summary>
    public static Color GetEditAccentColor(ElementTheme theme = ElementTheme.Dark) =>
        ToUiColor(LiquidGlassMaterialPolicy.GetEditAccentColor(theme == ElementTheme.Light));

    /// <summary>Returns the active sidebar channel row fill color (<c>#AED3F4</c> Light / <c>#246BA1</c> Dark, dimmed when inactive).</summary>
    public static Color GetActiveRowColor(ElementTheme theme = ElementTheme.Dark, bool isWindowActive = true) =>
        ToUiColor(LiquidGlassMaterialPolicy.GetActiveRowColor(theme == ElementTheme.Light, isWindowActive));

    /// <summary>Returns the active sidebar channel row inner specular rim color.</summary>
    public static Color GetActiveRowRimColor(ElementTheme theme = ElementTheme.Dark) =>
        ToUiColor(LiquidGlassMaterialPolicy.GetActiveRowRimColor(theme == ElementTheme.Light));

    /// <summary>Returns the contrast-safe active joined-channel label color (<c>#00602F</c> Light / <c>#7FFFB8</c> Dark).</summary>
    public static Color GetActiveRowTextColor(ElementTheme theme = ElementTheme.Dark) =>
        ToUiColor(LiquidGlassMaterialPolicy.GetActiveRowTextColor(theme == ElementTheme.Light));
}
