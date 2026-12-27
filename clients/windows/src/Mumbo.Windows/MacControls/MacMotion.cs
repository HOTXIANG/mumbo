using System.Numerics;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Hosting;
using UISettings = global::Windows.UI.ViewManagement.UISettings;

namespace Mumbo.Windows.MacControls;

/// <summary>A SwiftUI <c>.spring(response:dampingFraction:)</c> value. Composition springs use the same two numbers.</summary>
public readonly record struct MacSpring(double Response, float DampingFraction);

/// <summary>Spring presets from <c>IMessageMotionTokens</c> and <c>MumboComposerLayout</c>.</summary>
public static class MacMotion
{
    public static readonly MacSpring OutgoingFlyIn = new(0.34, 0.78f);
    public static readonly MacSpring IncomingPopIn = new(0.38, 0.80f);
    public static readonly MacSpring SendButton = new(0.24, 0.80f);

    private static readonly TimeSpan ReducedMotionFade = TimeSpan.FromMilliseconds(150);
    private static readonly UISettings Settings = new();

    /// <summary>
    /// Fades, slides and scales an element into place. With Windows animation effects off it only fades.
    /// </summary>
    /// <param name="anchor">Scale origin as a fraction of the element size, e.g. (1, 1) for bottom right.</param>
    public static void Enter(FrameworkElement element, MacSpring spring, Vector2 offset, float scale, Vector2 anchor)
    {
        ElementCompositionPreview.SetIsTranslationEnabled(element, true);
        Visual visual = ElementCompositionPreview.GetElementVisual(element);
        Compositor compositor = visual.Compositor;

        using ScalarKeyFrameAnimation fade = compositor.CreateScalarKeyFrameAnimation();
        fade.InsertKeyFrame(0f, 0f);
        fade.InsertKeyFrame(1f, 1f);
        fade.Duration = ReducedMotionFade;
        visual.StartAnimation("Opacity", fade);

        if (!Settings.AnimationsEnabled)
        {
            return;
        }

        visual.CenterPoint = new Vector3((float)element.ActualWidth * anchor.X, (float)element.ActualHeight * anchor.Y, 0f);
        Start(visual, "Translation", spring, new Vector3(offset, 0f), Vector3.Zero);
        Start(visual, "Scale", spring, new Vector3(scale, scale, 1f), Vector3.One);
    }

    private static void Start(Visual visual, string property, MacSpring spring, Vector3 from, Vector3 to)
    {
        using SpringVector3NaturalMotionAnimation animation = visual.Compositor.CreateSpringVector3Animation();
        animation.Period = TimeSpan.FromSeconds(spring.Response);
        animation.DampingRatio = spring.DampingFraction;
        animation.InitialValue = from;
        animation.FinalValue = to;
        visual.StartAnimation(property, animation);
    }
}
