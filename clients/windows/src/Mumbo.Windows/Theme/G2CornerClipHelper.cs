using System.Runtime.CompilerServices;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Geometry;
using Microsoft.UI.Composition;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Hosting;
using Mumbo.Core.Models;
using Vector2 = System.Numerics.Vector2;

namespace Mumbo.Windows.Theme;

/// <summary>
/// Applies G2 continuous superellipse (squircle) <see cref="CompositionGeometricClip"/> geometry
/// to static floating chrome elements using <see cref="LiquidGlassMaterialPolicy"/> Bézier math.
/// Automatically updates clip geometry on <see cref="FrameworkElement.SizeChanged"/> and
/// deterministically disposes all Win2D/Composition resources on <see cref="FrameworkElement.Unloaded"/>.
/// </summary>
public static class G2CornerClipHelper
{
    private static readonly ConditionalWeakTable<FrameworkElement, ClipController> Controllers = new();

    /// <summary>Applies a uniform G2 continuous rounded-rectangle clip to a static chrome element.</summary>
    public static void ApplyContinuousCornerClip(FrameworkElement element, double uniformRadius)
    {
        ArgumentNullException.ThrowIfNull(element);
        ApplyContinuousCornerClip(element, uniformRadius, uniformRadius, uniformRadius, uniformRadius);
    }

    /// <summary>Applies a per-corner G2 continuous rounded-rectangle clip to a static chrome element.</summary>
    public static void ApplyContinuousCornerClip(
        FrameworkElement element,
        double topLeft,
        double topRight,
        double bottomRight,
        double bottomLeft)
    {
        ArgumentNullException.ThrowIfNull(element);

        if (Controllers.TryGetValue(element, out ClipController? existing))
        {
            existing.UpdateRadii(topLeft, topRight, bottomRight, bottomLeft);
            return;
        }

        var controller = new ClipController(element, topLeft, topRight, bottomRight, bottomLeft);
        Controllers.Add(element, controller);
        controller.Attach();
    }

    /// <summary>Detaches any G2 continuous corner clip and disposes its Composition/Win2D resources.</summary>
    public static void DetachContinuousCornerClip(FrameworkElement element)
    {
        ArgumentNullException.ThrowIfNull(element);

        if (Controllers.TryGetValue(element, out ClipController? controller))
        {
            controller.Detach();
            Controllers.Remove(element);
        }
    }

    private sealed class ClipController
    {
        private readonly FrameworkElement _element;
        private double _topLeft;
        private double _topRight;
        private double _bottomRight;
        private double _bottomLeft;
        private double _lastWidth = -1.0;
        private double _lastHeight = -1.0;
        private bool _attached;
        private CompositionPathGeometry? _pathGeometry;
        private CompositionGeometricClip? _geometricClip;

        public ClipController(
            FrameworkElement element,
            double topLeft,
            double topRight,
            double bottomRight,
            double bottomLeft)
        {
            _element = element;
            _topLeft = topLeft;
            _topRight = topRight;
            _bottomRight = bottomRight;
            _bottomLeft = bottomLeft;
        }

        public void Attach()
        {
            if (_attached)
            {
                return;
            }

            _attached = true;
            _element.SizeChanged += OnElementSizeChanged;
            _element.Loaded += OnElementLoaded;
            _element.Unloaded += OnElementUnloaded;
            RebuildClipIfSized();
        }

        public void UpdateRadii(double topLeft, double topRight, double bottomRight, double bottomLeft)
        {
            if (Math.Abs(_topLeft - topLeft) < 0.01
                && Math.Abs(_topRight - topRight) < 0.01
                && Math.Abs(_bottomRight - bottomRight) < 0.01
                && Math.Abs(_bottomLeft - bottomLeft) < 0.01)
            {
                return;
            }

            _topLeft = topLeft;
            _topRight = topRight;
            _bottomRight = bottomRight;
            _bottomLeft = bottomLeft;
            _lastWidth = -1.0;
            _lastHeight = -1.0;
            RebuildClipIfSized();
        }

        public void Detach()
        {
            if (_attached)
            {
                _element.SizeChanged -= OnElementSizeChanged;
                _element.Loaded -= OnElementLoaded;
                _element.Unloaded -= OnElementUnloaded;
                _attached = false;
            }

            ClearVisualClipAndDispose();
        }

        private void OnElementSizeChanged(object sender, SizeChangedEventArgs e)
        {
            RebuildClipIfSized();
        }

        private void OnElementLoaded(object sender, RoutedEventArgs e)
        {
            RebuildClipIfSized();
        }

        private void OnElementUnloaded(object sender, RoutedEventArgs e)
        {
            ClearVisualClipAndDispose();
            _lastWidth = -1.0;
            _lastHeight = -1.0;
        }

        private void RebuildClipIfSized()
        {
            double width = _element.ActualWidth;
            double height = _element.ActualHeight;
            if (!double.IsFinite(width) || !double.IsFinite(height) || width <= 0.5 || height <= 0.5)
            {
                return;
            }

            if (Math.Abs(width - _lastWidth) < 0.25 && Math.Abs(height - _lastHeight) < 0.25 && _geometricClip is not null)
            {
                return;
            }

            G2CornerPath contour = LiquidGlassMaterialPolicy.BuildContinuousRoundedRectPath(
                width,
                height,
                _topLeft,
                _topRight,
                _bottomRight,
                _bottomLeft);
            if (contour.IsEmpty)
            {
                return;
            }

            try
            {
                Visual visual = ElementCompositionPreview.GetElementVisual(_element);
                Compositor compositor = visual.Compositor;
                CanvasDevice device = CanvasDevice.GetSharedDevice();

                using var pathBuilder = new CanvasPathBuilder(device);
                pathBuilder.BeginFigure(ToVector2(contour.StartPoint));
                foreach (G2CornerCommand cmd in contour.Commands)
                {
                    if (cmd.IsLine)
                    {
                        pathBuilder.AddLine(ToVector2(cmd.EndPoint));
                    }
                    else
                    {
                        pathBuilder.AddCubicBezier(
                            ToVector2(cmd.Control1),
                            ToVector2(cmd.Control2),
                            ToVector2(cmd.EndPoint));
                    }
                }

                pathBuilder.EndFigure(CanvasFigureLoop.Closed);

                using CanvasGeometry canvasGeometry = CanvasGeometry.CreatePath(pathBuilder);
                var compositionPath = new CompositionPath(canvasGeometry);
                CompositionPathGeometry nextGeometry = compositor.CreatePathGeometry(compositionPath);
                CompositionGeometricClip nextClip = compositor.CreateGeometricClip(nextGeometry);

                visual.Clip = nextClip;
                DisposeClipResources();
                _pathGeometry = nextGeometry;
                _geometricClip = nextClip;
                _lastWidth = width;
                _lastHeight = height;
            }
            catch
            {
                // Leave standard XAML CornerRadius fallback intact if Win2D/Composition is unavailable.
            }
        }

        private void ClearVisualClipAndDispose()
        {
            try
            {
                Visual visual = ElementCompositionPreview.GetElementVisual(_element);
                if (ReferenceEquals(visual.Clip, _geometricClip))
                {
                    visual.Clip = null;
                }
            }
            catch
            {
                // Ignore during visual tree teardown.
            }

            DisposeClipResources();
        }

        private void DisposeClipResources()
        {
            _geometricClip?.Dispose();
            _geometricClip = null;

            _pathGeometry?.Dispose();
            _pathGeometry = null;
        }

        private static Vector2 ToVector2(G2Point point) =>
            new((float)point.X, (float)point.Y);
    }
}
