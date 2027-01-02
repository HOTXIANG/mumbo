namespace Mumbo.Core.Models;

/// <summary>
/// Canonical Mumbo UI motion tokens replicating Apple's <c>MumboMotionTokens</c>
/// (<c>docs/ui-reference/ui-motion-and-chat-polish/README.md</c>).
/// </summary>
public enum UiMotionTokenKind
{
    FloatingControlAppear = 0,
    BannerSlide = 1,
    BadgePop = 2,
    InteractivePress = 3,
    SelectionHighlight = 4,
    StateCrossfade = 5,
}

/// <summary>Parametric curve class matching Apple's <c>MumboMotionCurveKind</c>.</summary>
public enum UiMotionCurveKind
{
    Spring = 0,
    EaseInOut = 1,
    EaseOut = 2,
}

/// <summary>Slide direction for banner and floating overlay enter/exit transitions.</summary>
public enum BannerSlideEdge
{
    None = 0,
    Top = 1,
    Bottom = 2,
}

/// <summary>Structured metadata for a single canonical motion token.</summary>
public sealed record UiMotionTokenSpec(
    UiMotionTokenKind Kind,
    UiMotionCurveKind NormalCurve,
    int PeriodOrDurationMs,
    float? DampingRatio,
    int FallbackEasingMs,
    int ReducedMotionCrossfadeMs,
    bool AllowsSpatialDisplacementWhenReduced = false);

/// <summary>Resolved animation parameters gated by OS Reduced Motion (<c>UISettings.AnimationsEnabled</c>).</summary>
public readonly record struct ResolvedUiMotion(
    UiMotionTokenKind Kind,
    bool AnimationsEnabled,
    int DurationMs,
    int ReducedMotionCrossfadeMs,
    bool IsSpring,
    float DampingRatio,
    bool AllowsSpatialDisplacement,
    bool IsInstant);

/// <summary>
/// Pure, offline-testable centralized UI motion tokens and Reduced Motion gating matching
/// <c>docs/ui-reference/ui-motion-and-chat-polish/README.md</c>.
/// </summary>
public static class UiMotionTokens
{
    // Canonical spatial constants matching Apple MumboMotionTokens.swift
    public const double FloatingControlScale = 0.85;
    public const double FloatingControlOffsetY = 8.0;
    public const double BannerSlideOffsetY = 8.0;
    public const double AttachmentTileScale = 0.88;
    public const double TypingIndicatorScale = 0.90;
    public const double ToolbarControlScale = 0.82;
    public const double InteractivePressScaleFactor = 0.94;
    public const double InteractivePressOpacity = 0.86;
    public const double HighlightDurationSeconds = 1.5;
    public const double DisclosureCollapsedDegrees = 0.0;
    public const double DisclosureExpandedDegrees = 90.0;

    /// <summary>Jump-to-bottom button, voice toolbar Leave button, and bottom floating overlays.</summary>
    public static UiMotionTokenSpec FloatingControlAppearSpec { get; } = new(
        Kind: UiMotionTokenKind.FloatingControlAppear,
        NormalCurve: UiMotionCurveKind.Spring,
        PeriodOrDurationMs: 280,
        DampingRatio: 0.82f,
        FallbackEasingMs: 260,
        ReducedMotionCrossfadeMs: 140);

    /// <summary>Composer notice pill, mention popover, Guest DM banner, Edit/Reply banner, Toast, and top banners.</summary>
    public static UiMotionTokenSpec BannerSlideSpec { get; } = new(
        Kind: UiMotionTokenKind.BannerSlide,
        NormalCurve: UiMotionCurveKind.Spring,
        PeriodOrDurationMs: 280,
        DampingRatio: 0.86f,
        FallbackEasingMs: 260,
        ReducedMotionCrossfadeMs: 140);

    /// <summary>Unread/@ mention badges, reaction pills, LIVE badge, and pending attachment tiles.</summary>
    public static UiMotionTokenSpec BadgePopSpec { get; } = new(
        Kind: UiMotionTokenKind.BadgePop,
        NormalCurve: UiMotionCurveKind.Spring,
        PeriodOrDurationMs: 260,
        DampingRatio: 0.72f,
        FallbackEasingMs: 240,
        ReducedMotionCrossfadeMs: 120);

    /// <summary>Tactile button press/hover micro-feedback and disclosure chevron rotation (0° <-> 90°).</summary>
    public static UiMotionTokenSpec InteractivePressSpec { get; } = new(
        Kind: UiMotionTokenKind.InteractivePress,
        NormalCurve: UiMotionCurveKind.Spring,
        PeriodOrDurationMs: 200,
        DampingRatio: 0.86f,
        FallbackEasingMs: 160,
        ReducedMotionCrossfadeMs: 100);

    /// <summary>Jump-to-reply highlight border fade, reaction active state, drag-drop target, and selected row tint.</summary>
    public static UiMotionTokenSpec SelectionHighlightSpec { get; } = new(
        Kind: UiMotionTokenKind.SelectionHighlight,
        NormalCurve: UiMotionCurveKind.EaseInOut,
        PeriodOrDurationMs: 220,
        DampingRatio: null,
        FallbackEasingMs: 220,
        ReducedMotionCrossfadeMs: 120);

    /// <summary>Audio-mix route badge swap, footnotes, sticky header handoff, typing indicator, and disclosures.</summary>
    public static UiMotionTokenSpec StateCrossfadeSpec { get; } = new(
        Kind: UiMotionTokenKind.StateCrossfade,
        NormalCurve: UiMotionCurveKind.EaseInOut,
        PeriodOrDurationMs: 180,
        DampingRatio: null,
        FallbackEasingMs: 180,
        ReducedMotionCrossfadeMs: 120);

    /// <summary>All 6 canonical motion specs in declaration order for exhaustive verification.</summary>
    public static IReadOnlyList<UiMotionTokenSpec> AllSpecs { get; } =
    [
        FloatingControlAppearSpec,
        BannerSlideSpec,
        BadgePopSpec,
        InteractivePressSpec,
        SelectionHighlightSpec,
        StateCrossfadeSpec,
    ];

    /// <summary>Looks up the canonical specification for <paramref name="kind"/>.</summary>
    public static UiMotionTokenSpec GetSpec(UiMotionTokenKind kind) => kind switch
    {
        UiMotionTokenKind.FloatingControlAppear => FloatingControlAppearSpec,
        UiMotionTokenKind.BannerSlide => BannerSlideSpec,
        UiMotionTokenKind.BadgePop => BadgePopSpec,
        UiMotionTokenKind.InteractivePress => InteractivePressSpec,
        UiMotionTokenKind.SelectionHighlight => SelectionHighlightSpec,
        UiMotionTokenKind.StateCrossfade => StateCrossfadeSpec,
        _ => StateCrossfadeSpec,
    };

    /// <summary>
    /// Resolves effective timing and displacement allowances for the active <paramref name="animationsEnabled"/> setting.
    /// When <paramref name="animationsEnabled"/> is <see langword="false"/>, spatial displacement is strictly disabled
    /// and <see cref="ResolvedUiMotion.IsInstant"/> is <see langword="true"/> (0 ms instant Windows toggle, while
    /// retaining <see cref="ResolvedUiMotion.ReducedMotionCrossfadeMs"/> metadata <= 140 ms).
    /// </summary>
    public static ResolvedUiMotion Resolve(UiMotionTokenKind kind, bool animationsEnabled)
    {
        UiMotionTokenSpec spec = GetSpec(kind);
        if (!animationsEnabled)
        {
            return new ResolvedUiMotion(
                Kind: spec.Kind,
                AnimationsEnabled: false,
                DurationMs: 0,
                ReducedMotionCrossfadeMs: spec.ReducedMotionCrossfadeMs,
                IsSpring: false,
                DampingRatio: 1.0f,
                AllowsSpatialDisplacement: false,
                IsInstant: true);
        }

        bool isSpring = spec.NormalCurve == UiMotionCurveKind.Spring;
        return new ResolvedUiMotion(
            Kind: spec.Kind,
            AnimationsEnabled: true,
            DurationMs: spec.FallbackEasingMs,
            ReducedMotionCrossfadeMs: spec.ReducedMotionCrossfadeMs,
            IsSpring: isSpring,
            DampingRatio: spec.DampingRatio ?? 1.0f,
            AllowsSpatialDisplacement: true,
            IsInstant: false);
    }

    public static double GetFloatingControlEntryScale(bool animationsEnabled) =>
        animationsEnabled ? FloatingControlScale : 1.0;

    public static double GetFloatingControlEntryOffsetY(bool animationsEnabled) =>
        animationsEnabled ? FloatingControlOffsetY : 0.0;

    public static double GetAttachmentTileEntryScale(bool animationsEnabled) =>
        animationsEnabled ? AttachmentTileScale : 1.0;

    public static double GetTypingIndicatorEntryScale(bool animationsEnabled) =>
        animationsEnabled ? TypingIndicatorScale : 1.0;

    public static double GetToolbarControlEntryScale(bool animationsEnabled) =>
        animationsEnabled ? ToolbarControlScale : 1.0;

    public static double GetPressScale(bool isPressed, bool animationsEnabled) =>
        (isPressed && animationsEnabled) ? InteractivePressScaleFactor : 1.0;

    public static double GetPressOpacity(bool isPressed) =>
        isPressed ? InteractivePressOpacity : 1.0;

    public static double GetDisclosureChevronDegrees(bool isExpanded) =>
        isExpanded ? DisclosureExpandedDegrees : DisclosureCollapsedDegrees;

    public static double GetBannerSlideOffsetY(BannerSlideEdge edge, bool animationsEnabled)
    {
        if (!animationsEnabled)
        {
            return 0.0;
        }

        return edge switch
        {
            BannerSlideEdge.Top => -BannerSlideOffsetY,
            BannerSlideEdge.Bottom => BannerSlideOffsetY,
            _ => 0.0,
        };
    }
}
