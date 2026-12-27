using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Mumbo.Windows.Theme;
using Color = global::Windows.UI.Color;
using Point = global::Windows.Foundation.Point;

namespace Mumbo.Windows.Controls;

/// <summary>Axis on which <see cref="SoftScrollEdgeOverlay"/> renders soft scroll-edge fades.</summary>
public enum SoftScrollEdgeAxis
{
    Vertical = 0,
    Horizontal = 1,
}

/// <summary>
/// Reusable Apple-native soft scroll-edge blur/fade overlay (<c>#549</c> parity) for WinUI 3.
/// Place as a sibling after a <see cref="ScrollViewer"/> inside a shared <see cref="Grid"/>.
/// Edge opacity is strictly <c>0.0</c> at each exact edge and completely hidden when empty
/// (<see cref="HasContent"/> is <see langword="false"/>) or non-scrollable.
/// </summary>
public sealed class SoftScrollEdgeOverlay : Grid
{
    private readonly Border _startEdge;
    private readonly Border _endEdge;
    private readonly LinearGradientBrush _startBrush;
    private readonly LinearGradientBrush _endBrush;
    private readonly GradientStop _startStop0;
    private readonly GradientStop _startStopMid;
    private readonly GradientStop _startStopEnd;
    private readonly GradientStop _endStop0;
    private readonly GradientStop _endStopMid;
    private readonly GradientStop _endStopEnd;

    private ScrollViewer? _attachedScrollViewer;
    private FrameworkElement? _attachedContent;
    private ScrollViewer? _explicitTarget;
    private long _visibilityCallbackToken;
    private long _contentCallbackToken;
    private SoftScrollEdgeAxis _axis = SoftScrollEdgeAxis.Vertical;
    private double _edgeSize = SoftScrollEdgeMath.DefaultEdgeSize;
    private double _fadeDistance = SoftScrollEdgeMath.DefaultFadeDistance;
    private double _maxOpacity = 0.88;
    private bool _hasContent = true;
    private Color? _edgeColorOverride;

    public SoftScrollEdgeOverlay()
    {
        IsHitTestVisible = false;
        HorizontalAlignment = HorizontalAlignment.Stretch;
        VerticalAlignment = VerticalAlignment.Stretch;

        _startStop0 = new GradientStop { Offset = 0.0 };
        _startStopMid = new GradientStop { Offset = 0.45 };
        _startStopEnd = new GradientStop { Offset = 1.0 };
        _startBrush = new LinearGradientBrush
        {
            GradientStops = { _startStop0, _startStopMid, _startStopEnd },
        };

        _endStop0 = new GradientStop { Offset = 0.0 };
        _endStopMid = new GradientStop { Offset = 0.45 };
        _endStopEnd = new GradientStop { Offset = 1.0 };
        _endBrush = new LinearGradientBrush
        {
            GradientStops = { _endStop0, _endStopMid, _endStopEnd },
        };

        _startEdge = new Border
        {
            Background = _startBrush,
            IsHitTestVisible = false,
            Opacity = 0.0,
            Visibility = Visibility.Collapsed,
        };
        _endEdge = new Border
        {
            Background = _endBrush,
            IsHitTestVisible = false,
            Opacity = 0.0,
            Visibility = Visibility.Collapsed,
        };

        Children.Add(_startEdge);
        Children.Add(_endEdge);

        ApplyAxisLayout();
        ApplyEdgeColors();

        Loaded += SoftScrollEdgeOverlay_Loaded;
        Unloaded += SoftScrollEdgeOverlay_Unloaded;
        ActualThemeChanged += SoftScrollEdgeOverlay_ActualThemeChanged;
    }

    /// <summary>Gets or sets whether edge fades appear on top/bottom or left/right edges.</summary>
    public SoftScrollEdgeAxis Axis
    {
        get => _axis;
        set
        {
            if (_axis == value)
            {
                return;
            }

            _axis = value;
            ApplyAxisLayout();
            Refresh();
        }
    }

    /// <summary>Gets or sets the pixel thickness of each edge fade band.</summary>
    public double EdgeSize
    {
        get => _edgeSize;
        set
        {
            double clamped = double.IsFinite(value) && value > 0.0 ? value : SoftScrollEdgeMath.DefaultEdgeSize;
            if (Math.Abs(_edgeSize - clamped) < 0.1)
            {
                return;
            }

            _edgeSize = clamped;
            ApplyAxisLayout();
        }
    }

    /// <summary>Gets or sets the scroll distance over which edge opacity ramps from 0 to <see cref="MaxOpacity"/>.</summary>
    public double FadeDistance
    {
        get => _fadeDistance;
        set
        {
            _fadeDistance = double.IsFinite(value) && value > 0.0 ? value : SoftScrollEdgeMath.DefaultFadeDistance;
            Refresh();
        }
    }

    /// <summary>Gets or sets the peak edge fade opacity (clamped to <c>[0, 1]</c>).</summary>
    public double MaxOpacity
    {
        get => _maxOpacity;
        set
        {
            _maxOpacity = double.IsFinite(value) ? Math.Clamp(value, 0.0, 1.0) : 0.88;
            Refresh();
        }
    }

    /// <summary>Gets or sets whether the target container has content; hides overlays immediately when empty.</summary>
    public bool HasContent
    {
        get => _hasContent;
        set
        {
            if (_hasContent == value)
            {
                return;
            }

            _hasContent = value;
            Refresh();
        }
    }

    /// <summary>Gets or sets an optional explicit tint color matching a custom scroll surface (e.g. black lightbox).</summary>
    public Color? EdgeColor
    {
        get => _edgeColorOverride;
        set
        {
            _edgeColorOverride = value;
            ApplyEdgeColors();
        }
    }

    /// <summary>Gets or sets an explicit target <see cref="ScrollViewer"/>; when null, discovers the sibling in the parent <see cref="Panel"/>.</summary>
    public ScrollViewer? TargetScrollViewer
    {
        get => _explicitTarget;
        set
        {
            _explicitTarget = value;
            AttachToScrollViewer(value ?? FindSiblingScrollViewer());
        }
    }

    /// <summary>Recomputes edge fade opacities from the attached <see cref="ScrollViewer"/>'s current scroll offsets.</summary>
    public void Refresh()
    {
        ScrollViewer? sv = _attachedScrollViewer;
        if (sv is null || !_hasContent || sv.Visibility != Visibility.Visible)
        {
            SetEdgeOpacity(_startEdge, 0.0);
            SetEdgeOpacity(_endEdge, 0.0);
            return;
        }

        double offset = _axis == SoftScrollEdgeAxis.Vertical ? sv.VerticalOffset : sv.HorizontalOffset;
        double scrollable = _axis == SoftScrollEdgeAxis.Vertical ? sv.ScrollableHeight : sv.ScrollableWidth;
        (double startOpacity, double endOpacity) = SoftScrollEdgeMath.ComputeEdgeOpacities(
            offset,
            scrollable,
            _hasContent,
            _fadeDistance,
            _maxOpacity);

        SetEdgeOpacity(_startEdge, startOpacity);
        SetEdgeOpacity(_endEdge, endOpacity);
    }

    private static void SetEdgeOpacity(Border edge, double opacity)
    {
        if (opacity <= 0.001)
        {
            edge.Opacity = 0.0;
            edge.Visibility = Visibility.Collapsed;
        }
        else
        {
            edge.Opacity = opacity;
            edge.Visibility = Visibility.Visible;
        }
    }

    private void ApplyAxisLayout()
    {
        if (_axis == SoftScrollEdgeAxis.Vertical)
        {
            _startEdge.Height = _edgeSize;
            _startEdge.Width = double.NaN;
            _startEdge.HorizontalAlignment = HorizontalAlignment.Stretch;
            _startEdge.VerticalAlignment = VerticalAlignment.Top;
            _startBrush.StartPoint = new Point(0.5, 0.0);
            _startBrush.EndPoint = new Point(0.5, 1.0);

            _endEdge.Height = _edgeSize;
            _endEdge.Width = double.NaN;
            _endEdge.HorizontalAlignment = HorizontalAlignment.Stretch;
            _endEdge.VerticalAlignment = VerticalAlignment.Bottom;
            _endBrush.StartPoint = new Point(0.5, 1.0);
            _endBrush.EndPoint = new Point(0.5, 0.0);
        }
        else
        {
            _startEdge.Width = _edgeSize;
            _startEdge.Height = double.NaN;
            _startEdge.HorizontalAlignment = HorizontalAlignment.Left;
            _startEdge.VerticalAlignment = VerticalAlignment.Stretch;
            _startBrush.StartPoint = new Point(0.0, 0.5);
            _startBrush.EndPoint = new Point(1.0, 0.5);

            _endEdge.Width = _edgeSize;
            _endEdge.Height = double.NaN;
            _endEdge.HorizontalAlignment = HorizontalAlignment.Right;
            _endEdge.VerticalAlignment = VerticalAlignment.Stretch;
            _endBrush.StartPoint = new Point(1.0, 0.5);
            _endBrush.EndPoint = new Point(0.0, 0.5);
        }
    }

    private void ApplyEdgeColors()
    {
        bool isLight = ActualTheme == ElementTheme.Light;
        LiquidGlassMaterialTier tier = NeoMumbleThemeHelper.GetLiquidGlassTier(LiquidGlassSurfaceRole.StaticChrome);
        LiquidGlassMaterialTokens tokens = NeoMumbleThemeHelper.GetLiquidGlassTokens(
            LiquidGlassSurfaceRole.StaticChrome,
            tier,
            ActualTheme);

        Color baseColor = _edgeColorOverride
            ?? (isLight
                ? Color.FromArgb(0xFF, 0xF5, 0xF5, 0xF7)
                : Color.FromArgb(0xFF, 0x16, 0x16, 0x18));

        // Subtle glass sheen lift when RefractiveGlass/FrostedAcrylic is active; stays strictly 0.0 at exact scroll edges.
        byte solidAlpha = tier == LiquidGlassMaterialTier.SolidTranslucent ? (byte)0xF2 : (byte)0xEB;
        byte midAlpha = tier == LiquidGlassMaterialTier.SolidTranslucent
            ? (byte)0x80
            : (byte)Math.Clamp(tokens.TintColor.A * 0.56, 0x60, 0x88);

        Color solid = Color.FromArgb(solidAlpha, baseColor.R, baseColor.G, baseColor.B);
        Color mid = Color.FromArgb(midAlpha, baseColor.R, baseColor.G, baseColor.B);
        Color clear = Color.FromArgb(0x00, baseColor.R, baseColor.G, baseColor.B);

        _startStop0.Color = solid;
        _startStopMid.Color = mid;
        _startStopEnd.Color = clear;

        _endStop0.Color = solid;
        _endStopMid.Color = mid;
        _endStopEnd.Color = clear;
    }

    private void SoftScrollEdgeOverlay_Loaded(object sender, RoutedEventArgs e)
    {
        ApplyEdgeColors();
        AttachToScrollViewer(_explicitTarget ?? FindSiblingScrollViewer());
        Refresh();
    }

    private void SoftScrollEdgeOverlay_Unloaded(object sender, RoutedEventArgs e)
    {
        AttachToScrollViewer(null);
    }

    private void SoftScrollEdgeOverlay_ActualThemeChanged(FrameworkElement sender, object args)
    {
        ApplyEdgeColors();
        Refresh();
    }

    private ScrollViewer? FindSiblingScrollViewer()
    {
        if (VisualTreeHelper.GetParent(this) is not Panel parent)
        {
            return null;
        }

        int myRow = Grid.GetRow(this);
        int myCol = Grid.GetColumn(this);
        ScrollViewer? fallback = null;

        foreach (UIElement child in parent.Children)
        {
            if (ReferenceEquals(child, this))
            {
                continue;
            }

            if (child is ScrollViewer sv)
            {
                if (Grid.GetRow(sv) == myRow && Grid.GetColumn(sv) == myCol)
                {
                    return sv;
                }

                fallback ??= sv;
            }
        }

        return fallback;
    }

    private void AttachToScrollViewer(ScrollViewer? next)
    {
        if (ReferenceEquals(_attachedScrollViewer, next))
        {
            return;
        }

        if (_attachedScrollViewer is { } previous)
        {
            previous.ViewChanged -= ScrollViewer_ViewChanged;
            previous.SizeChanged -= ScrollViewer_SizeChanged;
            if (_visibilityCallbackToken != 0)
            {
                previous.UnregisterPropertyChangedCallback(UIElement.VisibilityProperty, _visibilityCallbackToken);
                _visibilityCallbackToken = 0;
            }

            if (_contentCallbackToken != 0)
            {
                previous.UnregisterPropertyChangedCallback(ContentControl.ContentProperty, _contentCallbackToken);
                _contentCallbackToken = 0;
            }
        }

        AttachToContent(null);
        _attachedScrollViewer = next;

        if (_attachedScrollViewer is { } current)
        {
            current.ViewChanged += ScrollViewer_ViewChanged;
            current.SizeChanged += ScrollViewer_SizeChanged;
            _visibilityCallbackToken = current.RegisterPropertyChangedCallback(
                UIElement.VisibilityProperty,
                (_, _) => Refresh());
            _contentCallbackToken = current.RegisterPropertyChangedCallback(
                ContentControl.ContentProperty,
                (_, _) =>
                {
                    AttachToContent(current.Content as FrameworkElement);
                    Refresh();
                });
            AttachToContent(current.Content as FrameworkElement);
        }

        Refresh();
    }

    private void AttachToContent(FrameworkElement? nextContent)
    {
        if (ReferenceEquals(_attachedContent, nextContent))
        {
            return;
        }

        if (_attachedContent is { } previousContent)
        {
            previousContent.SizeChanged -= ScrollContent_SizeChanged;
        }

        _attachedContent = nextContent;

        if (_attachedContent is { } currentContent)
        {
            currentContent.SizeChanged += ScrollContent_SizeChanged;
        }
    }

    private void ScrollViewer_ViewChanged(object? sender, ScrollViewerViewChangedEventArgs e) => Refresh();

    private void ScrollViewer_SizeChanged(object sender, SizeChangedEventArgs e) => Refresh();

    private void ScrollContent_SizeChanged(object sender, SizeChangedEventArgs e) => Refresh();
}
