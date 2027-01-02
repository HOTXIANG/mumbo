using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Mumbo.Windows.Theme;

namespace Mumbo.Windows.Services;

/// <summary>
/// Tier 3 scroll-safe flat alpha route badge factory replicating Apple's <c>MumboAudioMixRouteBadge</c>
/// (<c>docs/ui-reference/server-mixed-audio-splitout/README.md</c> §2.1).
/// Strictly uses flat <see cref="SolidColorBrush"/> alpha tints and a <c>0.75px</c> hairline border —
/// NEVER mounts <c>LiquidGlassBrush</c>, <c>BackdropBrush</c>, or composition blur shaders inside rows.
/// </summary>
public static class AudioMixBadgeFactory
{
    public const string ServerMixGlyph = "\uE8D6";        // Waveform / Audio
    public const string SplitTrackGlyph = "\uE9E9";       // Sliders / Equalizer
    public const string E2eeLockGlyph = "\uE72E";         // Lock
    public const string WarningGlyph = "\uE7BA";          // Warning

    /// <summary>
    /// Applies Apple-benchmark <see cref="UiMotionTokenKind.StateCrossfade"/> motion when a badge transitions
    /// between <c>Server Mix</c> and <c>Split Track · Local FX</c> (or pending state).
    /// </summary>
    public static void AnimateRouteTransition(FrameworkElement badge, bool animationsEnabled) =>
        UiMotionHelper.PlayCrossfade(badge, animationsEnabled, UiMotionTokenKind.StateCrossfade);

    public static Border CreateBadge(
        AudioMixBadgeKind kind,
        ElementTheme theme,
        bool isPending = false,
        bool isOnAccentBackground = false)
    {
        (SolidColorBrush fg, SolidColorBrush bg, SolidColorBrush stroke) = ResolvePalette(
            kind,
            theme,
            isOnAccentBackground);

        var contentStack = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 4,
            VerticalAlignment = VerticalAlignment.Center,
        };

        if (isPending)
        {
            var ring = new ProgressRing
            {
                Width = 10,
                Height = 10,
                IsActive = true,
                Foreground = fg,
                VerticalAlignment = VerticalAlignment.Center,
            };
            contentStack.Children.Add(ring);
        }
        else
        {
            var icon = new FontIcon
            {
                Glyph = kind == AudioMixBadgeKind.SplitTrackLocalFx ? SplitTrackGlyph : ServerMixGlyph,
                FontSize = 10,
                Foreground = fg,
                VerticalAlignment = VerticalAlignment.Center,
            };
            contentStack.Children.Add(icon);
        }

        string label = kind == AudioMixBadgeKind.SplitTrackLocalFx
            ? AudioMixLocalization.Get("AudioMixBadgeSplitTrackLocalFx")
            : AudioMixLocalization.Get("AudioMixBadgeServerMix");

        var text = new TextBlock
        {
            Text = label,
            FontSize = 10.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = fg,
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        };
        contentStack.Children.Add(text);

        var badge = new Border
        {
            CornerRadius = new CornerRadius(999),
            Padding = new Thickness(8, 3, 8, 3),
            BorderThickness = new Thickness(0.75),
            Background = bg,
            BorderBrush = stroke,
            VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = HorizontalAlignment.Left,
            Child = contentStack,
        };

        string a11yValue = kind == AudioMixBadgeKind.SplitTrackLocalFx
            ? AudioMixLocalization.Get("AudioMixA11ySplitTrackLocalFx")
            : AudioMixLocalization.Get("AudioMixA11yServerMix");
        AutomationProperties.SetName(badge, AudioMixLocalization.Get("AudioMixSectionTitle"));
        AutomationProperties.SetHelpText(badge, a11yValue);
        return badge;
    }

    public static (SolidColorBrush Foreground, SolidColorBrush Background, SolidColorBrush Border) ResolvePalette(
        AudioMixBadgeKind kind,
        ElementTheme theme,
        bool isOnAccentBackground)
    {
        if (isOnAccentBackground)
        {
            return (
                new SolidColorBrush(Colors.White),
                BrushFromArgb(0x38, 0xFF, 0xFF, 0xFF), // 22% white
                BrushFromArgb(0x6B, 0xFF, 0xFF, 0xFF)); // 42% white
        }

        bool isLight = theme == ElementTheme.Light;
        if (kind == AudioMixBadgeKind.SplitTrackLocalFx)
        {
            return isLight
                ? (
                    BrushFromArgb(0xFF, 0x00, 0x7A, 0xFF),
                    BrushFromArgb(0x24, 0x00, 0x7A, 0xFF), // 14% accent
                    BrushFromArgb(0x52, 0x00, 0x7A, 0xFF)) // 32% accent
                : (
                    BrushFromArgb(0xFF, 0x0A, 0x84, 0xFF),
                    BrushFromArgb(0x38, 0x0A, 0x84, 0xFF), // 22% accent
                    BrushFromArgb(0x6B, 0x0A, 0x84, 0xFF)); // 42% accent
        }

        return isLight
            ? (
                BrushFromArgb(0xFF, 0x6E, 0x6E, 0x73),
                BrushFromArgb(0x14, 0x00, 0x00, 0x00), // 8% primary
                BrushFromArgb(0x24, 0x00, 0x00, 0x00)) // 14% primary
            : (
                BrushFromArgb(0xFF, 0xA6, 0xA6, 0xAA),
                BrushFromArgb(0x1C, 0xFF, 0xFF, 0xFF), // 11% white
                BrushFromArgb(0x2E, 0xFF, 0xFF, 0xFF)); // 18% white
    }

    public static SolidColorBrush CreateOrangeWarningBrush() =>
        BrushFromArgb(0xFF, 0xFF, 0x9F, 0x0A);

    public static SolidColorBrush CreateAccentBrush(ElementTheme theme) =>
        theme == ElementTheme.Light
            ? BrushFromArgb(0xFF, 0x00, 0x7A, 0xFF)
            : BrushFromArgb(0xFF, 0x0A, 0x84, 0xFF);

    private static SolidColorBrush BrushFromArgb(byte a, byte r, byte g, byte b) =>
        new(global::Windows.UI.Color.FromArgb(a, r, g, b));
}
