using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Mumbo.Core.Models;
using Path = Microsoft.UI.Xaml.Shapes.Path;
using Point = global::Windows.Foundation.Point;

namespace Mumbo.Windows.MacControls;

/// <summary>
/// Background shape shared by every macOS-style control: Apple's continuous corner, an outline, an inner
/// highlight, an optional bubble tail and an optional colored glow. It is plain vector drawing with no blur,
/// so it is safe inside scrolling lists.
/// </summary>
public sealed partial class MacSurface : Grid
{
    public static readonly DependencyProperty FillProperty = Register<Brush>(nameof(Fill), null);
    public static readonly DependencyProperty StrokeProperty = Register<Brush>(nameof(Stroke), null);
    public static readonly DependencyProperty RimProperty = Register<Brush>(nameof(Rim), null);
    public static readonly DependencyProperty GlowProperty = Register<Brush>(nameof(Glow), null);
    public static readonly DependencyProperty RadiusProperty = Register<double>(nameof(Radius), 12.0);
    public static readonly DependencyProperty StrokeWidthProperty = Register<double>(nameof(StrokeWidth), 1.0);
    public static readonly DependencyProperty TailProperty = Register<MacBubbleTail>(nameof(Tail), MacBubbleTail.None);

    // Stacked wide strokes approximate SwiftUI's blurred shadow (radius 7, y 2).
    private static readonly double[] GlowWidths = [14, 10, 6, 3];

    private readonly Canvas _canvas = new() { IsHitTestVisible = false };
    private readonly Path[] _glow;
    private readonly Path _fill = new();
    private readonly Path _stroke = new();
    private readonly Path _rim = new() { StrokeThickness = 1 };

    public MacSurface()
    {
        _glow = [.. GlowWidths.Select(w => new Path
        {
            StrokeThickness = w,
            StrokeLineJoin = PenLineJoin.Round,
            RenderTransform = new TranslateTransform { Y = 2 },
        })];
        foreach (Path path in (Path[])[.. _glow, _fill, _rim, _stroke])
        {
            _canvas.Children.Add(path);
        }

        // A Canvas reports no size, so old geometry never keeps the control from shrinking.
        Children.Add(_canvas);
        SizeChanged += (_, _) => Redraw();
    }

    public Brush? Fill { get => (Brush?)GetValue(FillProperty); set => SetValue(FillProperty, value); }
    public Brush? Stroke { get => (Brush?)GetValue(StrokeProperty); set => SetValue(StrokeProperty, value); }

    /// <summary>Inner highlight just inside the outline.</summary>
    public Brush? Rim { get => (Brush?)GetValue(RimProperty); set => SetValue(RimProperty, value); }
    public Brush? Glow { get => (Brush?)GetValue(GlowProperty); set => SetValue(GlowProperty, value); }
    public double Radius { get => (double)GetValue(RadiusProperty); set => SetValue(RadiusProperty, value); }
    public double StrokeWidth { get => (double)GetValue(StrokeWidthProperty); set => SetValue(StrokeWidthProperty, value); }
    public MacBubbleTail Tail { get => (MacBubbleTail)GetValue(TailProperty); set => SetValue(TailProperty, value); }

    private static DependencyProperty Register<T>(string name, object? defaultValue) => DependencyProperty.Register(
        name, typeof(T), typeof(MacSurface), new PropertyMetadata(defaultValue, (d, _) => ((MacSurface)d).Redraw()));

    private void Redraw()
    {
        if (ActualWidth <= 0 || ActualHeight <= 0)
        {
            return;
        }

        _fill.Fill = Fill;
        _fill.Data = Contour(0);
        _stroke.Stroke = Stroke;
        _stroke.StrokeThickness = StrokeWidth;
        _stroke.Data = Stroke is null ? null : Contour(StrokeWidth / 2);
        _rim.Stroke = Rim;
        _rim.Data = Rim is null ? null : Contour(StrokeWidth + 0.5);
        foreach (Path path in _glow)
        {
            path.Stroke = Glow;
            path.Data = Glow is null ? null : Contour(0);
        }
    }

    private PathGeometry? Contour(double inset)
    {
        G2CornerPath path = MacBubbleGeometry.Build(ActualWidth, ActualHeight, Radius, Tail, inset);
        if (path.IsEmpty)
        {
            return null;
        }

        var figure = new PathFigure { StartPoint = ToPoint(path.StartPoint), IsClosed = true };
        foreach (G2CornerCommand command in path.Commands)
        {
            figure.Segments.Add(command.IsLine
                ? new LineSegment { Point = ToPoint(command.EndPoint) }
                : new BezierSegment
                {
                    Point1 = ToPoint(command.Control1),
                    Point2 = ToPoint(command.Control2),
                    Point3 = ToPoint(command.EndPoint),
                });
        }

        return new PathGeometry { Figures = { figure } };
    }

    private static Point ToPoint(G2Point point) => new(point.X, point.Y);
}
