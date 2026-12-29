namespace Mumbo.Core.Models;

/// <summary>
/// Material fidelity tiers for Windows Liquid Glass surfaces (<c>docs/ui-reference/liquid-glass-materials/</c>).
/// </summary>
public enum LiquidGlassMaterialTier
{
    /// <summary>
    /// Flat solid/translucent tint with zero live backdrop blur or composition effect graph.
    /// Mandatory for scrolling list rows and reduced-transparency, software/WARP, energy-saver, or high-contrast modes.
    /// </summary>
    SolidTranslucent = 0,

    /// <summary>
    /// Lightweight frosted acrylic fallback (single-pass blur + tint without saturation/optical rim passes).
    /// Used when OS animations are disabled (<c>UISettings.AnimationsEnabled == false</c>) on eligible static chrome.
    /// </summary>
    FrostedAcrylic = 1,

    /// <summary>
    /// Full Composition/Win2D Liquid Glass surface (blur + saturation + translucent tint + specular edge highlight).
    /// Strictly limited to static floating chrome and on-demand overlays.
    /// </summary>
    RefractiveGlass = 2,
}

/// <summary>
/// Classification of UI surface roles enforcing Mumbo's scroll-performance red line.
/// </summary>
public enum LiquidGlassSurfaceRole
{
    /// <summary>Tier 1 stationary floating chrome anchored outside scrolling lists (toolbar pill, composer capsule, search host).</summary>
    StaticChrome = 0,

    /// <summary>Tier 2 transient overlay presented above the canvas (popovers, flyouts, dialogs, toast banner, jump pill).</summary>
    OnDemandOverlay = 1,

    /// <summary>Tier 3 repeating item inside a virtualized scrolling list. Hard-denied from live backdrop shaders.</summary>
    ScrollingRow = 2,
}

/// <summary>
/// Platform-agnostic ARGB color value used by <see cref="LiquidGlassMaterialPolicy"/> so unit tests
/// run cleanly on cross-platform <c>net8.0</c>.
/// </summary>
public readonly record struct LiquidGlassColor(byte A, byte R, byte G, byte B)
{
    /// <summary>Formats the color as an uppercase <c>#AARRGGBB</c> hex string.</summary>
    public string ToArgbHex() => $"#{A:X2}{R:X2}{G:X2}{B:X2}";

    /// <summary>Alpha-composites this color (foreground) over an opaque background color.</summary>
    public LiquidGlassColor CompositeOver(LiquidGlassColor background)
    {
        double srcA = A / 255.0;
        double dstA = background.A / 255.0;
        double outA = srcA + dstA * (1.0 - srcA);
        if (outA <= 0.0)
        {
            return new LiquidGlassColor(0, 0, 0, 0);
        }

        byte r = (byte)Math.Clamp(Math.Round((R * srcA + background.R * dstA * (1.0 - srcA)) / outA), 0, 255);
        byte g = (byte)Math.Clamp(Math.Round((G * srcA + background.G * dstA * (1.0 - srcA)) / outA), 0, 255);
        byte b = (byte)Math.Clamp(Math.Round((B * srcA + background.B * dstA * (1.0 - srcA)) / outA), 0, 255);
        byte a = (byte)Math.Clamp(Math.Round(outA * 255.0), 0, 255);
        return new LiquidGlassColor(a, r, g, b);
    }
}

/// <summary>
/// Explicit OS/runtime capability inputs used for deterministic Liquid Glass tier resolution.
/// </summary>
public readonly record struct LiquidGlassEnvironment(
    bool TransparencyEnabled,
    bool AnimationsEnabled,
    bool IsSoftwareRendering,
    bool IsEnergySaverActive,
    bool IsHighContrast = false,
    bool IsWindowActive = true)
{
    /// <summary>Baseline desktop GPU environment with transparency, animations, and active key-window focus enabled.</summary>
    public static LiquidGlassEnvironment FullCapability { get; } = new(
        TransparencyEnabled: true,
        AnimationsEnabled: true,
        IsSoftwareRendering: false,
        IsEnergySaverActive: false,
        IsHighContrast: false,
        IsWindowActive: true);
}

/// <summary>
/// Light/Dark material tokens for a resolved <see cref="LiquidGlassSurfaceRole"/> and <see cref="LiquidGlassMaterialTier"/>.
/// </summary>
public sealed record LiquidGlassMaterialTokens(
    LiquidGlassMaterialTier Tier,
    LiquidGlassSurfaceRole Role,
    bool IsLightTheme,
    LiquidGlassColor TintColor,
    LiquidGlassColor FallbackColor,
    LiquidGlassColor BorderColor,
    LiquidGlassColor SpecularTopColor,
    LiquidGlassColor SpecularBottomColor,
    LiquidGlassColor ForegroundColor,
    float BlurRadius,
    float Saturation,
    double BorderThickness,
    double SpecularThickness,
    bool HasAmbientShadow,
    bool IsWindowActive = true);

/// <summary>2D point emitted by <see cref="LiquidGlassMaterialPolicy"/> G2 continuous corner geometry math.</summary>
public readonly record struct G2Point(double X, double Y);

/// <summary>Single cubic Bézier curve segment inside a <see cref="G2CornerPath"/>.</summary>
public readonly record struct G2CubicSegment(G2Point Control1, G2Point Control2, G2Point EndPoint);

/// <summary>
/// Closed continuous rounded-rectangle path composed of cubic Bézier corner arcs matching Apple's
/// <c>RoundedRectangle(cornerRadius:style:.continuous)</c> (<c>IMessageBubbleShape.swift</c>).
/// Straight edges connect consecutive corner segments implicitly from the previous segment's endpoint
/// to the next corner's start point (or via <see cref="CornerStartPoint"/>).
/// </summary>
public sealed record G2CornerCommand(bool IsLine, G2Point Control1, G2Point Control2, G2Point EndPoint)
{
    /// <summary>Creates a straight line segment to <paramref name="endPoint"/>.</summary>
    public static G2CornerCommand LineTo(G2Point endPoint) =>
        new(IsLine: true, endPoint, endPoint, endPoint);

    /// <summary>Creates a cubic Bézier curve segment.</summary>
    public static G2CornerCommand CubicTo(G2Point control1, G2Point control2, G2Point endPoint) =>
        new(IsLine: false, control1, control2, endPoint);
}

/// <summary>Closed G2 continuous rounded-rectangle contour safe to feed directly to Win2D <c>CanvasPathBuilder</c>.</summary>
public sealed record G2CornerPath(
    G2Point StartPoint,
    IReadOnlyList<G2CornerCommand> Commands,
    double Width,
    double Height,
    double TopLeftRadius,
    double TopRightRadius,
    double BottomRightRadius,
    double BottomLeftRadius)
{
    /// <summary>Gets whether the path contains a valid drawable closed contour.</summary>
    public bool IsEmpty => Commands.Count == 0 || Width <= 0.0 || Height <= 0.0;
}

/// <summary>
/// Deterministic, pure-<c>net8.0</c> policy resolver and G2 continuous superellipse geometry generator
/// for WinUI 3 Liquid Glass surfaces (<c>#678</c>, <c>docs/ui-reference/liquid-glass-materials/</c>).
/// </summary>
public static class LiquidGlassMaterialPolicy
{
    /// <summary>
    /// Apple's canonical continuous-corner reach ratio (<c>IMessageBubbleShape.swift:437</c>):
    /// straight edges give way to the 3-segment superellipse starting at <c>1.5286649466 * r</c>.
    /// </summary>
    public const double ContinuousCornerMaxReach = 1.5286649466;

    /// <summary>Minimum WCAG 2.1 AA contrast ratio for normal text on Liquid Glass surfaces.</summary>
    public const double MinWcagContrastRatio = 4.5;

    /// <summary>Static chrome blur sigma/radius aligned with <c>--glass-blur: blur(22px)</c>.</summary>
    public const float StaticChromeBlurRadius = 22.0f;

    /// <summary>Static chrome saturation multiplier aligned with <c>saturate(180%)</c>.</summary>
    public const float StaticChromeSaturation = 1.8f;

    /// <summary>On-demand overlay blur sigma/radius aligned with <c>--chat-glass-blur: blur(18px)</c>.</summary>
    public const float OverlayBlurRadius = 18.0f;

    /// <summary>On-demand overlay saturation multiplier aligned with <c>saturate(160%)</c>.</summary>
    public const float OverlaySaturation = 1.6f;

    /// <summary>Reduced-motion / lightweight frosted acrylic blur radius.</summary>
    public const float FrostedAcrylicBlurRadius = 12.0f;

    /// <summary>Reduced-motion / lightweight frosted acrylic saturation multiplier.</summary>
    public const float FrostedAcrylicSaturation = 1.2f;

    /// <summary>Desaturated multiplier applied to unfocused / inactive window chrome (<c>#746</c> / <c>#942</c>).</summary>
    public const float InactiveWindowSaturation = 1.0f;

    /// <summary>Opacity applied to static floating chrome capsules when the host window is deactivated.</summary>
    public const double InactiveChromeOpacity = 0.90;

    /// <summary>Canonical focused-window active modal scrims measured from macOS <c>Go Live</c> sheet captures (<c>#942</c>).</summary>
    public static readonly LiquidGlassColor LightModalScrimColor = new(0x33, 0x00, 0x00, 0x00); // black @ 0.20
    public static readonly LiquidGlassColor DarkModalScrimColor = new(0x2B, 0x00, 0x00, 0x00);  // black @ 0.17

    /// <summary>Canonical active sidebar row, rim, and joined-channel text tokens (<c>#942</c>).</summary>
    public static readonly LiquidGlassColor LightActiveRowColor = new(0xFF, 0xAE, 0xD3, 0xF4);         // #AED3F4
    public static readonly LiquidGlassColor DarkActiveRowColor = new(0xFF, 0x24, 0x6B, 0xA1);          // #246BA1
    public static readonly LiquidGlassColor LightInactiveActiveRowColor = new(0xFF, 0xA7, 0xB6, 0xC3); // #A7B6C3
    public static readonly LiquidGlassColor DarkInactiveActiveRowColor = new(0xFF, 0x1E, 0x3A, 0x4F);  // #1E3A4F
    public static readonly LiquidGlassColor LightActiveRowRimColor = new(0xFF, 0xC4, 0xF3, 0xFF);      // #C4F3FF
    public static readonly LiquidGlassColor DarkActiveRowRimColor = new(0xFF, 0x48, 0xA0, 0xE5);       // #48A0E5
    public static readonly LiquidGlassColor LightActiveRowTextColor = new(0xFF, 0x00, 0x60, 0x2F);     // #00602F (4.95:1 vs #AED3F4)
    public static readonly LiquidGlassColor DarkActiveRowTextColor = new(0xFF, 0x7F, 0xFF, 0xB8);      // #7FFFB8 (4.58:1 vs #246BA1)

    /// <summary>Hardened WCAG AA unread badge background (<c>#D70015</c>, 5.38:1 vs white).</summary>
    public static readonly LiquidGlassColor UnreadBadgeColor = new(0xFF, 0xD7, 0x00, 0x15);

    /// <summary>Icon-only red hangup glyph colors (<c>#F32E31</c> Light / <c>#FF7272</c> Dark, <c>#942</c>).</summary>
    public static readonly LiquidGlassColor LightHangupIconColor = new(0xFF, 0xF3, 0x2E, 0x31);
    public static readonly LiquidGlassColor DarkHangupIconColor = new(0xFF, 0xFF, 0x72, 0x72);

    /// <summary>Reply &amp; Edit accent bar colors (<c>#942</c> / <c>aud-1</c> screen 9).</summary>
    public static readonly LiquidGlassColor LightReplyAccentColor = new(0xFF, 0x38, 0x6D, 0xB2); // #386DB2
    public static readonly LiquidGlassColor DarkReplyAccentColor = new(0xFF, 0x78, 0xCE, 0xFA);  // #78CEFA
    public static readonly LiquidGlassColor LightEditAccentColor = new(0xFF, 0xEB, 0x96, 0x41);  // #EB9641
    public static readonly LiquidGlassColor DarkEditAccentColor = new(0xFF, 0xEC, 0x9A, 0x46);   // #EC9A46

    /// <summary>Mixer active track selection highlight (<c>#4B7EF7</c>, <c>aud-1</c> screen 8).</summary>
    public static readonly LiquidGlassColor MixerActiveTrackColor = new(0xFF, 0x4B, 0x7E, 0xF7);

    /// <summary>Photo Stack <c>overPhoto</c> hairline border (<c>white @ 0.24</c>, <c>IMessagePhotoStackView.swift</c>).</summary>
    public static readonly LiquidGlassColor OverPhotoBorderColor = new(0x3D, 0xFF, 0xFF, 0xFF);

    // Canonical surface tokens aligned with NeoMumbleTokens.xaml and recalibrated #746 / #942 liquid-glass-materials/README.md.
    private static readonly LiquidGlassColor LightStaticTint = new(0xC2, 0xFF, 0xFF, 0xFF);              // white @ 0.76
    private static readonly LiquidGlassColor LightStaticFallback = new(0xEB, 0xFF, 0xFF, 0xFF);          // white @ 0.92
    private static readonly LiquidGlassColor LightOverlayTint = new(0xDB, 0xFF, 0xFF, 0xFF);             // white @ 0.86
    private static readonly LiquidGlassColor LightOverlayFallback = new(0xF2, 0xFF, 0xFF, 0xFF);         // white @ 0.95
    private static readonly LiquidGlassColor LightInactiveStaticTint = new(0xE0, 0xF2, 0xF2, 0xF4);      // #F2F2F4 @ 0.88
    private static readonly LiquidGlassColor LightInactiveOverlayTint = new(0xEB, 0xF2, 0xF2, 0xF4);     // #F2F2F4 @ 0.92
    private static readonly LiquidGlassColor LightSolidTint = new(0xF2, 0xF5, 0xF5, 0xF7);
    private static readonly LiquidGlassColor LightSolidInactiveTint = new(0xF5, 0xF2, 0xF2, 0xF4);
    private static readonly LiquidGlassColor LightSolidFallback = new(0xFF, 0xF5, 0xF5, 0xF7);
    private static readonly LiquidGlassColor LightBorder = new(0x14, 0x00, 0x00, 0x00);                  // black @ 0.08
    private static readonly LiquidGlassColor LightInactiveBorder = new(0x1F, 0x00, 0x00, 0x00);          // black @ 0.12
    private static readonly LiquidGlassColor LightSpecularTop = new(0xD9, 0xFF, 0xFF, 0xFF);             // white @ 0.85 (--glass-specular-highlight)
    private static readonly LiquidGlassColor LightInactiveSpecularTop = new(0x66, 0xFF, 0xFF, 0xFF);     // white @ 0.40
    private static readonly LiquidGlassColor LightSpecularBottom = new(0x14, 0xFF, 0xFF, 0xFF);          // white @ 0.08
    private static readonly LiquidGlassColor LightInactiveSpecularBottom = new(0x0A, 0xFF, 0xFF, 0xFF);  // white @ 0.04
    private static readonly LiquidGlassColor LightForeground = new(0xFF, 0x1C, 0x1C, 0x1E);

    private static readonly LiquidGlassColor DarkStaticTint = new(0xB8, 0x2C, 0x2C, 0x2E);               // #2C2C2E @ 0.72
    private static readonly LiquidGlassColor DarkStaticFallback = new(0xE6, 0x2C, 0x2C, 0x30);           // #2C2C30 @ 0.90
    private static readonly LiquidGlassColor DarkOverlayTint = new(0xDB, 0x36, 0x36, 0x3A);              // #36363A @ 0.86
    private static readonly LiquidGlassColor DarkOverlayFallback = new(0xF2, 0x2C, 0x2C, 0x30);          // #2C2C30 @ 0.95
    private static readonly LiquidGlassColor DarkInactiveStaticTint = new(0xD6, 0x28, 0x28, 0x2A);       // #28282A @ 0.84
    private static readonly LiquidGlassColor DarkInactiveOverlayTint = new(0xE6, 0x30, 0x30, 0x33);      // #303033 @ 0.90
    private static readonly LiquidGlassColor DarkSolidTint = new(0xEB, 0x2C, 0x2C, 0x30);
    private static readonly LiquidGlassColor DarkSolidInactiveTint = new(0xF0, 0x28, 0x28, 0x2A);
    private static readonly LiquidGlassColor DarkSolidFallback = new(0xFF, 0x2C, 0x2C, 0x30);
    private static readonly LiquidGlassColor DarkBorder = new(0x24, 0xFF, 0xFF, 0xFF);                   // white @ 0.14 (--glass-specular-hairline)
    private static readonly LiquidGlassColor DarkInactiveBorder = new(0x1A, 0xFF, 0xFF, 0xFF);           // white @ 0.10
    private static readonly LiquidGlassColor DarkSpecularTop = new(0x3D, 0xFF, 0xFF, 0xFF);              // white @ 0.24 (#942 +45..+50 RGB lift)
    private static readonly LiquidGlassColor DarkInactiveSpecularTop = new(0x1A, 0xFF, 0xFF, 0xFF);      // white @ 0.10
    private static readonly LiquidGlassColor DarkSpecularBottom = new(0x0D, 0xFF, 0xFF, 0xFF);           // white @ 0.05
    private static readonly LiquidGlassColor DarkInactiveSpecularBottom = new(0x05, 0xFF, 0xFF, 0xFF);   // white @ 0.02
    private static readonly LiquidGlassColor DarkForeground = new(0xFF, 0xF5, 0xF5, 0xF7);

    /// <summary>Returns the modal sheet parent dim scrim color for the given theme.</summary>
    public static LiquidGlassColor GetModalScrimColor(bool isLightTheme) =>
        isLightTheme ? LightModalScrimColor : DarkModalScrimColor;

    /// <summary>Returns the icon-only red hangup glyph color for the given theme.</summary>
    public static LiquidGlassColor GetHangupIconColor(bool isLightTheme) =>
        isLightTheme ? LightHangupIconColor : DarkHangupIconColor;

    /// <summary>Returns the hardened WCAG AA unread badge background color.</summary>
    public static LiquidGlassColor GetUnreadBadgeColor(bool isLightTheme)
    {
        _ = isLightTheme;
        return UnreadBadgeColor;
    }

    /// <summary>Returns the Reply accent bar color for the given theme.</summary>
    public static LiquidGlassColor GetReplyAccentColor(bool isLightTheme) =>
        isLightTheme ? LightReplyAccentColor : DarkReplyAccentColor;

    /// <summary>Returns the Edit accent bar color for the given theme.</summary>
    public static LiquidGlassColor GetEditAccentColor(bool isLightTheme) =>
        isLightTheme ? LightEditAccentColor : DarkEditAccentColor;

    /// <summary>Returns the active sidebar channel row fill color, desaturated when the window is inactive.</summary>
    public static LiquidGlassColor GetActiveRowColor(bool isLightTheme, bool isWindowActive = true) =>
        isLightTheme
            ? (isWindowActive ? LightActiveRowColor : LightInactiveActiveRowColor)
            : (isWindowActive ? DarkActiveRowColor : DarkInactiveActiveRowColor);

    /// <summary>Returns the active sidebar channel row inner specular rim color.</summary>
    public static LiquidGlassColor GetActiveRowRimColor(bool isLightTheme) =>
        isLightTheme ? LightActiveRowRimColor : DarkActiveRowRimColor;

    /// <summary>Returns the contrast-safe active joined-channel label color.</summary>
    public static LiquidGlassColor GetActiveRowTextColor(bool isLightTheme) =>
        isLightTheme ? LightActiveRowTextColor : DarkActiveRowTextColor;

    /// <summary>
    /// Deterministically resolves the material tier for a surface role and environment.
    /// Hard invariant: <see cref="LiquidGlassSurfaceRole.ScrollingRow"/> ALWAYS resolves to
    /// <see cref="LiquidGlassMaterialTier.SolidTranslucent"/>.
    /// Inactive windows gracefully step down from <see cref="LiquidGlassMaterialTier.RefractiveGlass"/>
    /// to single-pass <see cref="LiquidGlassMaterialTier.FrostedAcrylic"/> without saturation boost.
    /// </summary>
    public static LiquidGlassMaterialTier ResolveTier(
        LiquidGlassSurfaceRole surfaceRole,
        LiquidGlassEnvironment environment)
    {
        // Scroll-performance red line (#638 / #676 / #678): never attach live backdrop effects to scrolling rows.
        if (surfaceRole == LiquidGlassSurfaceRole.ScrollingRow)
        {
            return LiquidGlassMaterialTier.SolidTranslucent;
        }

        if (!environment.TransparencyEnabled
            || environment.IsSoftwareRendering
            || environment.IsEnergySaverActive
            || environment.IsHighContrast)
        {
            return LiquidGlassMaterialTier.SolidTranslucent;
        }

        if (!environment.AnimationsEnabled || !environment.IsWindowActive)
        {
            return LiquidGlassMaterialTier.FrostedAcrylic;
        }

        return LiquidGlassMaterialTier.RefractiveGlass;
    }

    /// <summary>
    /// Returns theme-, tier-, and focus-state-appropriate Liquid Glass tokens.
    /// Passing <see cref="LiquidGlassSurfaceRole.ScrollingRow"/> forces zero blur regardless of <paramref name="tier"/>.
    /// </summary>
    public static LiquidGlassMaterialTokens GetTokens(
        LiquidGlassSurfaceRole role,
        LiquidGlassMaterialTier tier,
        bool isLightTheme,
        bool isWindowActive = true)
    {
        LiquidGlassMaterialTier effectiveTier = role == LiquidGlassSurfaceRole.ScrollingRow
            ? LiquidGlassMaterialTier.SolidTranslucent
            : tier;

        bool isOverlay = role == LiquidGlassSurfaceRole.OnDemandOverlay;
        bool activeChrome = isWindowActive && role != LiquidGlassSurfaceRole.ScrollingRow;

        LiquidGlassColor tint;
        LiquidGlassColor fallback;
        float blur;
        float saturation;

        if (effectiveTier == LiquidGlassMaterialTier.SolidTranslucent)
        {
            tint = isLightTheme
                ? (activeChrome || role == LiquidGlassSurfaceRole.ScrollingRow
                    ? LightSolidTint
                    : LightSolidInactiveTint)
                : (activeChrome || role == LiquidGlassSurfaceRole.ScrollingRow
                    ? DarkSolidTint
                    : DarkSolidInactiveTint);
            fallback = isLightTheme ? LightSolidFallback : DarkSolidFallback;
            blur = 0.0f;
            saturation = InactiveWindowSaturation;
        }
        else if (effectiveTier == LiquidGlassMaterialTier.FrostedAcrylic)
        {
            tint = isLightTheme
                ? (isOverlay
                    ? (isWindowActive ? LightOverlayTint : LightInactiveOverlayTint)
                    : (isWindowActive ? LightStaticTint : LightInactiveStaticTint))
                : (isOverlay
                    ? (isWindowActive ? DarkOverlayTint : DarkInactiveOverlayTint)
                    : (isWindowActive ? DarkStaticTint : DarkInactiveStaticTint));
            fallback = isLightTheme
                ? (isOverlay ? LightOverlayFallback : LightStaticFallback)
                : (isOverlay ? DarkOverlayFallback : DarkStaticFallback);
            blur = FrostedAcrylicBlurRadius;
            saturation = isWindowActive ? FrostedAcrylicSaturation : InactiveWindowSaturation;
        }
        else
        {
            tint = isLightTheme
                ? (isOverlay
                    ? (isWindowActive ? LightOverlayTint : LightInactiveOverlayTint)
                    : (isWindowActive ? LightStaticTint : LightInactiveStaticTint))
                : (isOverlay
                    ? (isWindowActive ? DarkOverlayTint : DarkInactiveOverlayTint)
                    : (isWindowActive ? DarkStaticTint : DarkInactiveStaticTint));
            fallback = isLightTheme
                ? (isOverlay ? LightOverlayFallback : LightStaticFallback)
                : (isOverlay ? DarkOverlayFallback : DarkStaticFallback);
            blur = isOverlay ? OverlayBlurRadius : StaticChromeBlurRadius;
            saturation = isWindowActive
                ? (isOverlay ? OverlaySaturation : StaticChromeSaturation)
                : InactiveWindowSaturation;
        }

        LiquidGlassColor borderColor = isLightTheme
            ? (isWindowActive ? LightBorder : LightInactiveBorder)
            : (isWindowActive ? DarkBorder : DarkInactiveBorder);
        LiquidGlassColor specularTopColor = isLightTheme
            ? (isWindowActive ? LightSpecularTop : LightInactiveSpecularTop)
            : (isWindowActive ? DarkSpecularTop : DarkInactiveSpecularTop);
        LiquidGlassColor specularBottomColor = isLightTheme
            ? (isWindowActive ? LightSpecularBottom : LightInactiveSpecularBottom)
            : (isWindowActive ? DarkSpecularBottom : DarkInactiveSpecularBottom);

        return new LiquidGlassMaterialTokens(
            Tier: effectiveTier,
            Role: role,
            IsLightTheme: isLightTheme,
            TintColor: tint,
            FallbackColor: fallback,
            BorderColor: borderColor,
            SpecularTopColor: specularTopColor,
            SpecularBottomColor: specularBottomColor,
            ForegroundColor: isLightTheme ? LightForeground : DarkForeground,
            BlurRadius: blur,
            Saturation: saturation,
            BorderThickness: 1.0,
            SpecularThickness: 0.75,
            HasAmbientShadow: isLightTheme && isWindowActive && role != LiquidGlassSurfaceRole.ScrollingRow,
            IsWindowActive: isWindowActive);
    }

    /// <summary>Computes WCAG 2.1 relative luminance for an sRGB color (ignoring alpha).</summary>
    public static double ComputeRelativeLuminance(LiquidGlassColor color)
    {
        static double Linearize(byte channel)
        {
            double s = channel / 255.0;
            return s <= 0.04045 ? s / 12.92 : Math.Pow((s + 0.055) / 1.055, 2.4);
        }

        return 0.2126 * Linearize(color.R)
               + 0.7152 * Linearize(color.G)
               + 0.0722 * Linearize(color.B);
    }

    /// <summary>Computes WCAG 2.1 contrast ratio between two opaque colors (result in <c>[1, 21]</c>).</summary>
    public static double ComputeContrastRatio(LiquidGlassColor foreground, LiquidGlassColor background)
    {
        double l1 = ComputeRelativeLuminance(foreground);
        double l2 = ComputeRelativeLuminance(background);
        double lighter = Math.Max(l1, l2);
        double darker = Math.Min(l1, l2);
        return (lighter + 0.05) / (darker + 0.05);
    }

    /// <summary>
    /// Computes the smooth continuous-corner blend factor <c>t in [0, 1]</c> matching Apple's
    /// <c>IMessageBubbleShape.continuousBlendFactor</c>: <c>0</c> at <c>reach &lt;= r</c>,
    /// <c>1</c> at <c>reach &gt;= 1.5286649466 * r</c>, linearly interpolated in between.
    /// </summary>
    public static double ComputeContinuousBlendFactor(
        double radius,
        double availableIn,
        double availableOut)
    {
        if (!double.IsFinite(radius) || radius <= 0.0
            || !double.IsFinite(availableIn) || availableIn <= 0.0
            || !double.IsFinite(availableOut) || availableOut <= 0.0)
        {
            return 0.0;
        }

        double ratio = Math.Min(availableIn, availableOut) / radius;
        if (!double.IsFinite(ratio))
        {
            return 0.0;
        }

        double t = (ratio - 1.0) / (ContinuousCornerMaxReach - 1.0);
        return Math.Clamp(t, 0.0, 1.0);
    }

    /// <summary>Maps a blend factor <c>t in [0, 1]</c> to its corner edge reach multiplier.</summary>
    public static double ComputeContinuousReach(double blend)
    {
        double clamped = double.IsFinite(blend) ? Math.Clamp(blend, 0.0, 1.0) : 0.0;
        return 1.0 + (ContinuousCornerMaxReach - 1.0) * clamped;
    }

    /// <summary>Builds a G2 continuous rounded rectangle with uniform corner radius.</summary>
    public static G2CornerPath BuildContinuousRoundedRectPath(
        double width,
        double height,
        double uniformRadius) =>
        BuildContinuousRoundedRectPath(width, height, uniformRadius, uniformRadius, uniformRadius, uniformRadius);

    /// <summary>
    /// Builds Apple's exact 3-segment cubic Bézier continuous rounded rectangle (squircle) contour.
    /// Degenerate, negative, NaN, or infinite inputs produce a safe empty or clamped path without throwing.
    /// </summary>
    public static G2CornerPath BuildContinuousRoundedRectPath(
        double width,
        double height,
        double topLeft,
        double topRight,
        double bottomRight,
        double bottomLeft)
    {
        if (!double.IsFinite(width) || !double.IsFinite(height) || width <= 0.0 || height <= 0.0)
        {
            return new G2CornerPath(new G2Point(0.0, 0.0), [], 0.0, 0.0, 0.0, 0.0, 0.0, 0.0);
        }

        double tl = SanitizeRadius(topLeft);
        double tr = SanitizeRadius(topRight);
        double br = SanitizeRadius(bottomRight);
        double bl = SanitizeRadius(bottomLeft);

        // CSS / SwiftUI proportional clamping so adjacent corner arcs never overlap.
        double scale = 1.0;
        if (tl + tr > width && tl + tr > 0.0)
        {
            scale = Math.Min(scale, width / (tl + tr));
        }

        if (bl + br > width && bl + br > 0.0)
        {
            scale = Math.Min(scale, width / (bl + br));
        }

        if (tl + bl > height && tl + bl > 0.0)
        {
            scale = Math.Min(scale, height / (tl + bl));
        }

        if (tr + br > height && tr + br > 0.0)
        {
            scale = Math.Min(scale, height / (tr + br));
        }

        tl *= scale;
        tr *= scale;
        br *= scale;
        bl *= scale;

        double halfW = width * 0.5;
        double halfH = height * 0.5;

        // Compute straight-edge budget per corner so reach smoothly blends between circular (1.0)
        // and Apple superellipse (1.5286649466) as aspect ratio tightens.
        double trBlend = ComputeContinuousBlendFactor(
            tr,
            AvailableBudget(width, tr, tl, halfW),
            AvailableBudget(height, tr, br, halfH));
        double brBlend = ComputeContinuousBlendFactor(
            br,
            AvailableBudget(height, br, tr, halfH),
            AvailableBudget(width, br, bl, halfW));
        double blBlend = ComputeContinuousBlendFactor(
            bl,
            AvailableBudget(width, bl, br, halfW),
            AvailableBudget(height, bl, tl, halfH));
        double tlBlend = ComputeContinuousBlendFactor(
            tl,
            AvailableBudget(height, tl, bl, halfH),
            AvailableBudget(width, tl, tr, halfW));

        double trReach = tr > 0.0 ? Math.Min(tr * ComputeContinuousReach(trBlend), AvailableBudget(width, tr, tl, halfW)) : 0.0;
        double trOutReach = tr > 0.0 ? Math.Min(tr * ComputeContinuousReach(trBlend), AvailableBudget(height, tr, br, halfH)) : 0.0;
        double brInReach = br > 0.0 ? Math.Min(br * ComputeContinuousReach(brBlend), AvailableBudget(height, br, tr, halfH)) : 0.0;
        double brOutReach = br > 0.0 ? Math.Min(br * ComputeContinuousReach(brBlend), AvailableBudget(width, br, bl, halfW)) : 0.0;
        double blInReach = bl > 0.0 ? Math.Min(bl * ComputeContinuousReach(blBlend), AvailableBudget(width, bl, br, halfW)) : 0.0;
        double blOutReach = bl > 0.0 ? Math.Min(bl * ComputeContinuousReach(blBlend), AvailableBudget(height, bl, tl, halfH)) : 0.0;
        double tlInReach = tl > 0.0 ? Math.Min(tl * ComputeContinuousReach(tlBlend), AvailableBudget(height, tl, bl, halfH)) : 0.0;
        double tlOutReach = tl > 0.0 ? Math.Min(tl * ComputeContinuousReach(tlBlend), AvailableBudget(width, tl, tr, halfW)) : 0.0;

        // Reconcile symmetric shared edges so opposite corners meet cleanly.
        double topStart = tlOutReach;
        double topEnd = width - trReach;
        if (topEnd < topStart)
        {
            double mid = (topStart + topEnd) * 0.5;
            topStart = mid;
            topEnd = mid;
        }

        double rightStart = trOutReach;
        double rightEnd = height - brInReach;
        if (rightEnd < rightStart)
        {
            double mid = (rightStart + rightEnd) * 0.5;
            rightStart = mid;
            rightEnd = mid;
        }

        double bottomStart = width - brOutReach;
        double bottomEnd = blInReach;
        if (bottomStart < bottomEnd)
        {
            double mid = (bottomStart + bottomEnd) * 0.5;
            bottomStart = mid;
            bottomEnd = mid;
        }

        double leftStart = height - blOutReach;
        double leftEnd = tlInReach;
        if (leftStart < leftEnd)
        {
            double mid = (leftStart + leftEnd) * 0.5;
            leftStart = mid;
            leftEnd = mid;
        }

        var commands = new List<G2CornerCommand>(16);
        var startPoint = new G2Point(topStart, 0.0);

        // Top edge -> Top-right corner
        commands.Add(G2CornerCommand.LineTo(new G2Point(topEnd, 0.0)));
        if (tr > 0.0)
        {
            AppendContinuousCorner(
                commands,
                vertex: new G2Point(width, 0.0),
                inDir: new G2Point(-1.0, 0.0),
                outDir: new G2Point(0.0, 1.0),
                radius: tr,
                blend: trBlend,
                maxWidth: width,
                maxHeight: height);
        }

        // Right edge -> Bottom-right corner
        commands.Add(G2CornerCommand.LineTo(new G2Point(width, rightEnd)));
        if (br > 0.0)
        {
            AppendContinuousCorner(
                commands,
                vertex: new G2Point(width, height),
                inDir: new G2Point(0.0, -1.0),
                outDir: new G2Point(-1.0, 0.0),
                radius: br,
                blend: brBlend,
                maxWidth: width,
                maxHeight: height);
        }

        // Bottom edge -> Bottom-left corner
        commands.Add(G2CornerCommand.LineTo(new G2Point(bottomEnd, height)));
        if (bl > 0.0)
        {
            AppendContinuousCorner(
                commands,
                vertex: new G2Point(0.0, height),
                inDir: new G2Point(1.0, 0.0),
                outDir: new G2Point(0.0, -1.0),
                radius: bl,
                blend: blBlend,
                maxWidth: width,
                maxHeight: height);
        }

        // Left edge -> Top-left corner
        commands.Add(G2CornerCommand.LineTo(new G2Point(0.0, leftEnd)));
        if (tl > 0.0)
        {
            AppendContinuousCorner(
                commands,
                vertex: new G2Point(0.0, 0.0),
                inDir: new G2Point(0.0, 1.0),
                outDir: new G2Point(1.0, 0.0),
                radius: tl,
                blend: tlBlend,
                maxWidth: width,
                maxHeight: height);
        }

        return new G2CornerPath(startPoint, commands, width, height, tl, tr, br, bl);
    }

    private static double SanitizeRadius(double radius) =>
        double.IsFinite(radius) && radius > 0.0 ? radius : 0.0;

    private static double AvailableBudget(double edgeLength, double cornerRadius, double oppositeRadius, double halfEdge)
    {
        if (oppositeRadius <= 0.0)
        {
            return edgeLength;
        }

        double sum = cornerRadius + oppositeRadius;
        return sum > 0.0 ? edgeLength * (cornerRadius / sum) : halfEdge;
    }

    /// <summary>
    /// Appends Apple's exact 3-segment continuous superellipse (squircle) corner matching
    /// <c>IMessageBubbleShape.addContinuousCorner</c>.
    /// </summary>
    private static void AppendContinuousCorner(
        List<G2CornerCommand> commands,
        G2Point vertex,
        G2Point inDir,
        G2Point outDir,
        double radius,
        double blend,
        double maxWidth,
        double maxHeight)
    {
        double Lerp(double a, double b) => a + (b - a) * blend;

        G2Point Pt(double u, double v)
        {
            double x = vertex.X + (inDir.X * u + outDir.X * v) * radius;
            double y = vertex.Y + (inDir.Y * u + outDir.Y * v) * radius;
            return new G2Point(Math.Clamp(x, 0.0, maxWidth), Math.Clamp(y, 0.0, maxHeight));
        }

        // Normalized 3-segment cubic Bézier points in local (u = incoming edge, v = outgoing edge):
        //   t = 0: 3-segment circular arc (reach = 1.0 * r)
        //   t = 1: Apple continuous rounded-rect superellipse (reach = 1.5286649466 * r)
        G2Point c1 = Pt(Lerp(0.8734, 1.0884900093), 0.0);
        G2Point c2 = Pt(Lerp(0.7479, 0.8684070110), Lerp(0.0241, 0.0));
        G2Point p1 = Pt(Lerp(0.6303, 0.6314939857), Lerp(0.0709, 0.0749114007));

        G2Point c3 = Pt(Lerp(0.3750, 0.3728240132), Lerp(0.1725, 0.1690600067));
        G2Point c4 = Pt(Lerp(0.1725, 0.1690600067), Lerp(0.3750, 0.3728240132));
        G2Point p2 = Pt(Lerp(0.0709, 0.0749114007), Lerp(0.6303, 0.6314939857));

        G2Point c5 = Pt(Lerp(0.0241, 0.0), Lerp(0.7479, 0.8684070110));
        G2Point c6 = Pt(0.0, Lerp(0.8734, 1.0884900093));
        G2Point p3 = Pt(0.0, Lerp(1.0, ContinuousCornerMaxReach));

        commands.Add(G2CornerCommand.CubicTo(c1, c2, p1));
        commands.Add(G2CornerCommand.CubicTo(c3, c4, p2));
        commands.Add(G2CornerCommand.CubicTo(c5, c6, p3));
    }
}
