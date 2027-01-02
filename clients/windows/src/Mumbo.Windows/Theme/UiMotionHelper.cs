using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Mumbo.Core.Models;

namespace Mumbo.Windows.Theme;

/// <summary>
/// Centralized WinUI 3 native animation helpers implementing <see cref="UiMotionTokens"/>
/// (<c>docs/ui-reference/ui-motion-and-chat-polish/README.md</c>).
/// Strictly value-scoped, cancellable per element, zero always-running idle loops,
/// zero per-row live blur/refraction shaders, and strictly gated by <c>animationsEnabled</c>.
/// </summary>
public static class UiMotionHelper
{
    private sealed class VisibilityMotionState
    {
        public int Generation;
        public bool? TargetVisible;
        public Storyboard? ActiveStoryboard;
    }

    private sealed class PressFeedbackState
    {
        public Func<bool> IsAnimationsEnabled = static () => true;
        public bool IsPressed;
        public Storyboard? ActiveStoryboard;
    }

    private sealed class HighlightBrushState
    {
        public Storyboard? ActiveStoryboard;
        public SolidColorBrush? AnimatedBrush;
    }

    private static readonly ConditionalWeakTable<FrameworkElement, VisibilityMotionState> VisibilityStates = new();
    private static readonly ConditionalWeakTable<FrameworkElement, Storyboard> AuxiliaryStoryboards = new();
    private static readonly ConditionalWeakTable<FrameworkElement, PressFeedbackState> PressStates = new();
    private static readonly ConditionalWeakTable<Border, HighlightBrushState> HighlightStates = new();

    /// <summary>
    /// Animates a control's <see cref="UIElement.Visibility"/> enter/exit using the specified
    /// <see cref="UiMotionTokenKind"/>. Performs an instant visibility swap with neutral transform
    /// when <paramref name="animationsEnabled"/> is <see langword="false"/>.
    /// </summary>
    public static void AnimateVisibility(
        FrameworkElement element,
        bool visible,
        UiMotionTokenKind token,
        bool animationsEnabled,
        BannerSlideEdge edge = BannerSlideEdge.None,
        double initialScale = 1.0,
        global::Windows.Foundation.Point? renderTransformOrigin = null,
        double targetVisibleOpacity = 1.0,
        Action? onExitCompleted = null)
    {
        ArgumentNullException.ThrowIfNull(element);

        VisibilityMotionState state = VisibilityStates.GetOrCreateValue(element);
        bool currentlyVisible = element.Visibility == Visibility.Visible;

        if (state.TargetVisible == visible && currentlyVisible == visible && state.ActiveStoryboard is null)
        {
            if (visible && Math.Abs(element.Opacity - targetVisibleOpacity) > 0.001)
            {
                element.Opacity = targetVisibleOpacity;
            }

            return;
        }

        if (state.TargetVisible == visible && state.ActiveStoryboard is not null)
        {
            return;
        }

        state.TargetVisible = visible;
        int generation = ++state.Generation;
        StopAndClear(ref state.ActiveStoryboard);

        ResolvedUiMotion resolved = UiMotionTokens.Resolve(token, animationsEnabled);
        bool useScale = Math.Abs(initialScale - 1.0) > 0.001;
        double hiddenOffsetY = UiMotionTokens.GetBannerSlideOffsetY(edge, animationsEnabled);
        bool useTranslate = Math.Abs(hiddenOffsetY) > 0.001;

        if (!animationsEnabled || resolved.IsInstant)
        {
            if (element.RenderTransform is CompositeTransform existingCt)
            {
                existingCt.ScaleX = 1.0;
                existingCt.ScaleY = 1.0;
                existingCt.TranslateY = 0.0;
            }

            element.Opacity = visible ? targetVisibleOpacity : 0.0;
            element.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
            if (!visible)
            {
                onExitCompleted?.Invoke();
            }

            return;
        }

        if (!visible && !currentlyVisible)
        {
            element.Opacity = 0.0;
            onExitCompleted?.Invoke();
            return;
        }

        CompositeTransform? transform = (useScale || useTranslate)
            ? EnsureCompositeTransform(element, renderTransformOrigin)
            : null;

        if (visible)
        {
            if (!currentlyVisible)
            {
                element.Opacity = 0.0;
                if (transform is not null)
                {
                    if (useScale)
                    {
                        transform.ScaleX = initialScale;
                        transform.ScaleY = initialScale;
                    }

                    if (useTranslate)
                    {
                        transform.TranslateY = hiddenOffsetY;
                    }
                }
            }

            element.Visibility = Visibility.Visible;
        }

        int durationMs = visible ? resolved.DurationMs : Math.Max(110, (int)Math.Round(resolved.DurationMs * 0.72));
        var duration = new Duration(TimeSpan.FromMilliseconds(durationMs));
        EasingFunctionBase easing = CreateEasing(token, isEntering: visible);

        var sb = new Storyboard();

        var opacityAnim = new DoubleAnimation
        {
            To = visible ? targetVisibleOpacity : 0.0,
            Duration = new Duration(TimeSpan.FromMilliseconds(visible ? Math.Min(durationMs, 180) : durationMs)),
            EasingFunction = new CubicEase { EasingMode = visible ? EasingMode.EaseOut : EasingMode.EaseIn },
        };
        Storyboard.SetTarget(opacityAnim, element);
        Storyboard.SetTargetProperty(opacityAnim, "Opacity");
        sb.Children.Add(opacityAnim);

        if (transform is not null && useScale)
        {
            double targetScale = visible ? 1.0 : initialScale;
            var sx = new DoubleAnimation { To = targetScale, Duration = duration, EasingFunction = easing };
            Storyboard.SetTarget(sx, transform);
            Storyboard.SetTargetProperty(sx, "ScaleX");
            sb.Children.Add(sx);

            var sy = new DoubleAnimation { To = targetScale, Duration = duration, EasingFunction = easing };
            Storyboard.SetTarget(sy, transform);
            Storyboard.SetTargetProperty(sy, "ScaleY");
            sb.Children.Add(sy);
        }

        if (transform is not null && useTranslate)
        {
            double targetY = visible ? 0.0 : hiddenOffsetY;
            var ty = new DoubleAnimation { To = targetY, Duration = duration, EasingFunction = easing };
            Storyboard.SetTarget(ty, transform);
            Storyboard.SetTargetProperty(ty, "TranslateY");
            sb.Children.Add(ty);
        }

        sb.Completed += (_, _) =>
        {
            if (state.Generation != generation)
            {
                return;
            }

            state.ActiveStoryboard = null;
            if (!visible)
            {
                element.Visibility = Visibility.Collapsed;
                if (transform is not null)
                {
                    transform.ScaleX = 1.0;
                    transform.ScaleY = 1.0;
                    transform.TranslateY = 0.0;
                }

                onExitCompleted?.Invoke();
            }
        };

        state.ActiveStoryboard = sb;
        sb.Begin();
    }

    /// <summary>
    /// Plays a tactile spring pop-in animation (<see cref="UiMotionTokenKind.BadgePop"/>) for
    /// unread badges, reaction pills, LIVE badges, and newly added pending attachment tiles.
    /// </summary>
    public static void PlayBadgePop(
        FrameworkElement element,
        bool animationsEnabled,
        double fromScale = UiMotionTokens.AttachmentTileScale,
        bool animateOpacity = false)
    {
        ArgumentNullException.ThrowIfNull(element);
        StopAuxiliaryStoryboard(element);

        if (!animationsEnabled)
        {
            if (element.RenderTransform is CompositeTransform ct)
            {
                ct.ScaleX = 1.0;
                ct.ScaleY = 1.0;
            }

            if (animateOpacity)
            {
                element.Opacity = 1.0;
            }

            return;
        }

        ResolvedUiMotion resolved = UiMotionTokens.Resolve(UiMotionTokenKind.BadgePop, animationsEnabled: true);
        CompositeTransform transform = EnsureCompositeTransform(element, new global::Windows.Foundation.Point(0.5, 0.5));
        transform.ScaleX = fromScale;
        transform.ScaleY = fromScale;

        var duration = new Duration(TimeSpan.FromMilliseconds(resolved.DurationMs));
        EasingFunctionBase ease = CreateEasing(UiMotionTokenKind.BadgePop, isEntering: true);
        var sb = new Storyboard();

        var sx = new DoubleAnimation { From = fromScale, To = 1.0, Duration = duration, EasingFunction = ease };
        Storyboard.SetTarget(sx, transform);
        Storyboard.SetTargetProperty(sx, "ScaleX");
        sb.Children.Add(sx);

        var sy = new DoubleAnimation { From = fromScale, To = 1.0, Duration = duration, EasingFunction = ease };
        Storyboard.SetTarget(sy, transform);
        Storyboard.SetTargetProperty(sy, "ScaleY");
        sb.Children.Add(sy);

        if (animateOpacity)
        {
            element.Opacity = 0.0;
            var fade = new DoubleAnimation
            {
                From = 0.0,
                To = 1.0,
                Duration = new Duration(TimeSpan.FromMilliseconds(Math.Min(resolved.DurationMs, 160))),
                EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut },
            };
            Storyboard.SetTarget(fade, element);
            Storyboard.SetTargetProperty(fade, "Opacity");
            sb.Children.Add(fade);
        }

        RunAuxiliaryStoryboard(element, sb);
    }

    /// <summary>
    /// Plays a crisp opacity crossfade (<see cref="UiMotionTokenKind.StateCrossfade"/>) for
    /// audio-mix route badge swaps, footnote updates, disclosure reveals, and sticky header handoff.
    /// Does not modify any external <see cref="TranslateTransform"/> used for live scroll offsets.
    /// </summary>
    public static void PlayCrossfade(
        FrameworkElement element,
        bool animationsEnabled,
        UiMotionTokenKind token = UiMotionTokenKind.StateCrossfade,
        double fromOpacity = 0.0,
        double toOpacity = 1.0,
        double fromOffsetY = 0.0)
    {
        ArgumentNullException.ThrowIfNull(element);
        StopAuxiliaryStoryboard(element);

        if (!animationsEnabled)
        {
            element.Opacity = toOpacity;
            if (Math.Abs(fromOffsetY) > 0.001 && element.RenderTransform is CompositeTransform ct)
            {
                ct.TranslateY = 0.0;
            }

            return;
        }

        ResolvedUiMotion resolved = UiMotionTokens.Resolve(token, animationsEnabled: true);
        var duration = new Duration(TimeSpan.FromMilliseconds(resolved.DurationMs));
        var ease = new CubicEase { EasingMode = EasingMode.EaseInOut };
        var sb = new Storyboard();

        element.Opacity = fromOpacity;
        var fade = new DoubleAnimation { From = fromOpacity, To = toOpacity, Duration = duration, EasingFunction = ease };
        Storyboard.SetTarget(fade, element);
        Storyboard.SetTargetProperty(fade, "Opacity");
        sb.Children.Add(fade);

        if (Math.Abs(fromOffsetY) > 0.001)
        {
            CompositeTransform ct = EnsureCompositeTransform(element, null);
            ct.TranslateY = fromOffsetY;
            var slide = new DoubleAnimation
            {
                From = fromOffsetY,
                To = 0.0,
                Duration = duration,
                EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut },
            };
            Storyboard.SetTarget(slide, ct);
            Storyboard.SetTargetProperty(slide, "TranslateY");
            sb.Children.Add(slide);
        }

        RunAuxiliaryStoryboard(element, sb);
    }

    /// <summary>
    /// Animates a disclosure chevron's <see cref="RotateTransform.Angle"/> between <c>0°</c> and <c>90°</c>
    /// using <see cref="UiMotionTokenKind.InteractivePress"/>.
    /// </summary>
    public static void AnimateChevronRotation(
        FrameworkElement chevronElement,
        double fromDegrees,
        double toDegrees,
        bool animationsEnabled)
    {
        ArgumentNullException.ThrowIfNull(chevronElement);
        StopAuxiliaryStoryboard(chevronElement);

        chevronElement.RenderTransformOrigin = new global::Windows.Foundation.Point(0.5, 0.5);
        RotateTransform rotate = chevronElement.RenderTransform as RotateTransform ?? new RotateTransform();
        chevronElement.RenderTransform = rotate;

        if (!animationsEnabled || Math.Abs(fromDegrees - toDegrees) < 0.01)
        {
            rotate.Angle = toDegrees;
            return;
        }

        ResolvedUiMotion resolved = UiMotionTokens.Resolve(UiMotionTokenKind.InteractivePress, animationsEnabled: true);
        rotate.Angle = fromDegrees;
        var anim = new DoubleAnimation
        {
            From = fromDegrees,
            To = toDegrees,
            Duration = new Duration(TimeSpan.FromMilliseconds(resolved.DurationMs)),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut },
        };
        var sb = new Storyboard();
        Storyboard.SetTarget(anim, rotate);
        Storyboard.SetTargetProperty(anim, "Angle");
        sb.Children.Add(anim);
        RunAuxiliaryStoryboard(chevronElement, sb);
    }

    /// <summary>
    /// Smoothly fades a <see cref="Border.BorderBrush"/> highlight in or out
    /// (<see cref="UiMotionTokenKind.SelectionHighlight"/>, 220 ms) for jump-to-reply focus rings
    /// and drag-drop highlights.
    /// </summary>
    public static void AnimateBorderHighlight(
        Border border,
        global::Windows.UI.Color highlightColor,
        bool highlighted,
        bool animationsEnabled,
        double targetOpacity = 0.85)
    {
        ArgumentNullException.ThrowIfNull(border);
        HighlightBrushState state = HighlightStates.GetOrCreateValue(border);
        StopAndClear(ref state.ActiveStoryboard);

        if (state.AnimatedBrush is null || state.AnimatedBrush.Color != highlightColor)
        {
            state.AnimatedBrush = new SolidColorBrush(highlightColor)
            {
                Opacity = highlighted ? 0.0 : targetOpacity,
            };
        }

        border.BorderBrush = state.AnimatedBrush;
        double destinationOpacity = highlighted ? targetOpacity : 0.0;

        if (!animationsEnabled)
        {
            state.AnimatedBrush.Opacity = destinationOpacity;
            return;
        }

        ResolvedUiMotion resolved = UiMotionTokens.Resolve(UiMotionTokenKind.SelectionHighlight, animationsEnabled: true);
        var anim = new DoubleAnimation
        {
            To = destinationOpacity,
            Duration = new Duration(TimeSpan.FromMilliseconds(resolved.DurationMs)),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseInOut },
            EnableDependentAnimation = true,
        };
        var sb = new Storyboard();
        Storyboard.SetTarget(anim, state.AnimatedBrush);
        Storyboard.SetTargetProperty(anim, "Opacity");
        sb.Children.Add(anim);
        sb.Completed += (_, _) => state.ActiveStoryboard = null;
        state.ActiveStoryboard = sb;
        sb.Begin();
    }

    /// <summary>
    /// Attaches subtle Apple-HIG tactile press feedback (<c>scale = 0.94</c>, <c>opacity = 0.86</c>)
    /// to compact buttons and pills. Strictly neutral (<c>scale = 1.0</c>) when animations are disabled.
    /// </summary>
    public static void AttachPressFeedback(FrameworkElement element, Func<bool> isAnimationsEnabled)
    {
        ArgumentNullException.ThrowIfNull(element);
        ArgumentNullException.ThrowIfNull(isAnimationsEnabled);

        if (PressStates.TryGetValue(element, out PressFeedbackState? existing))
        {
            existing.IsAnimationsEnabled = isAnimationsEnabled;
            return;
        }

        var state = new PressFeedbackState { IsAnimationsEnabled = isAnimationsEnabled };
        PressStates.Add(element, state);

        void ApplyPress(bool pressed)
        {
            if (state.IsPressed == pressed)
            {
                return;
            }

            state.IsPressed = pressed;
            bool animOn = state.IsAnimationsEnabled();
            double targetScale = UiMotionTokens.GetPressScale(pressed, animOn);
            double targetOpacity = UiMotionTokens.GetPressOpacity(pressed);
            StopAndClear(ref state.ActiveStoryboard);

            if (!animOn)
            {
                if (element.RenderTransform is CompositeTransform ct)
                {
                    ct.ScaleX = 1.0;
                    ct.ScaleY = 1.0;
                }

                element.Opacity = targetOpacity;
                return;
            }

            CompositeTransform transform = EnsureCompositeTransform(element, new global::Windows.Foundation.Point(0.5, 0.5));
            ResolvedUiMotion resolved = UiMotionTokens.Resolve(UiMotionTokenKind.InteractivePress, animationsEnabled: true);
            var duration = new Duration(TimeSpan.FromMilliseconds(resolved.DurationMs));
            var ease = new CubicEase { EasingMode = EasingMode.EaseOut };

            var sb = new Storyboard();
            var sx = new DoubleAnimation { To = targetScale, Duration = duration, EasingFunction = ease };
            Storyboard.SetTarget(sx, transform);
            Storyboard.SetTargetProperty(sx, "ScaleX");
            sb.Children.Add(sx);

            var sy = new DoubleAnimation { To = targetScale, Duration = duration, EasingFunction = ease };
            Storyboard.SetTarget(sy, transform);
            Storyboard.SetTargetProperty(sy, "ScaleY");
            sb.Children.Add(sy);

            var op = new DoubleAnimation { To = targetOpacity, Duration = duration, EasingFunction = ease };
            Storyboard.SetTarget(op, element);
            Storyboard.SetTargetProperty(op, "Opacity");
            sb.Children.Add(op);

            sb.Completed += (_, _) => state.ActiveStoryboard = null;
            state.ActiveStoryboard = sb;
            sb.Begin();
        }

        element.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler((_, _) => ApplyPress(true)), true);
        element.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler((_, _) => ApplyPress(false)), true);
        element.AddHandler(UIElement.PointerCanceledEvent, new PointerEventHandler((_, _) => ApplyPress(false)), true);
        element.AddHandler(UIElement.PointerCaptureLostEvent, new PointerEventHandler((_, _) => ApplyPress(false)), true);
        element.AddHandler(UIElement.PointerExitedEvent, new PointerEventHandler((_, _) => ApplyPress(false)), true);
    }

    private static CompositeTransform EnsureCompositeTransform(
        FrameworkElement element,
        global::Windows.Foundation.Point? origin)
    {
        if (origin.HasValue)
        {
            element.RenderTransformOrigin = origin.Value;
        }

        if (element.RenderTransform is CompositeTransform existing)
        {
            return existing;
        }

        var created = new CompositeTransform();
        element.RenderTransform = created;
        return created;
    }

    private static EasingFunctionBase CreateEasing(UiMotionTokenKind token, bool isEntering)
    {
        if (!isEntering)
        {
            return new CubicEase { EasingMode = EasingMode.EaseIn };
        }

        return token switch
        {
            UiMotionTokenKind.BadgePop => new BackEase { EasingMode = EasingMode.EaseOut, Amplitude = 0.30 },
            UiMotionTokenKind.FloatingControlAppear => new BackEase { EasingMode = EasingMode.EaseOut, Amplitude = 0.16 },
            UiMotionTokenKind.InteractivePress => new CubicEase { EasingMode = EasingMode.EaseOut },
            UiMotionTokenKind.BannerSlide => new CubicEase { EasingMode = EasingMode.EaseOut },
            _ => new CubicEase { EasingMode = EasingMode.EaseInOut },
        };
    }

    private static void StopAndClear(ref Storyboard? storyboard)
    {
        if (storyboard is not null)
        {
            storyboard.Stop();
            storyboard = null;
        }
    }

    private static void StopAuxiliaryStoryboard(FrameworkElement element)
    {
        if (AuxiliaryStoryboards.TryGetValue(element, out Storyboard? existing))
        {
            existing.Stop();
            AuxiliaryStoryboards.Remove(element);
        }
    }

    private static void RunAuxiliaryStoryboard(FrameworkElement element, Storyboard storyboard)
    {
        AuxiliaryStoryboards.AddOrUpdate(element, storyboard);
        storyboard.Completed += (_, _) =>
        {
            if (AuxiliaryStoryboards.TryGetValue(element, out Storyboard? current)
                && ReferenceEquals(current, storyboard))
            {
                AuxiliaryStoryboards.Remove(element);
            }
        };
        storyboard.Begin();
    }
}
