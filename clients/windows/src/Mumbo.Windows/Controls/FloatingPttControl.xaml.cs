using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Mumbo.Windows.Theme;

namespace Mumbo.Windows.Controls;

/// <summary>
/// Draggable 80x80 circular floating Push-to-Talk overlay button replicating
/// NeoMumble's <c>PTTButton.swift</c>. Guarantees auto-release on pointer release,
/// cancel, capture loss, focus loss, disable, and unload so a hot mic can never stick.
/// </summary>
public sealed partial class FloatingPttControl : UserControl
{
    private const string MicActiveGlyph = "\uE720";
    private const string MicIdleGlyph = "\uEC54";
    private const double PressedScale = 1.1;

    private static readonly global::Windows.UI.Color IdleLightColor = global::Windows.UI.Color.FromArgb(0xFF, 0x00, 0x7A, 0xFF);
    private static readonly global::Windows.UI.Color IdleDarkColor = global::Windows.UI.Color.FromArgb(0xFF, 0x0A, 0x84, 0xFF);
    private static readonly global::Windows.UI.Color ActiveLightColor = global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30);
    private static readonly global::Windows.UI.Color ActiveDarkColor = global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x45, 0x3A);
    private static readonly global::Windows.UI.Color ActiveHaloColor = global::Windows.UI.Color.FromArgb(0x66, 0xFF, 0x3B, 0x30);
    private static readonly global::Windows.UI.Color DisabledColor = global::Windows.UI.Color.FromArgb(0x80, 0x8E, 0x8E, 0x93);

    private bool _isDragging;
    private bool _isPointerCaptured;
    private Pointer? _capturedPointer;
    private global::Windows.Foundation.Point _dragStartPoint;
    private double _dragStartOffsetX;
    private double _dragStartOffsetY;
    private double _baseLeftInParent;
    private double _baseTopInParent;
    private bool _hasParentBoundsOrigin;

    public FloatingPttControl()
    {
        InitializeComponent();

        LostFocus += OnLostFocus;
        Unloaded += OnUnloaded;
        IsEnabledChanged += OnIsEnabledChanged;
        ActualThemeChanged += OnActualThemeChanged;

        G2CornerClipHelper.ApplyContinuousCornerClip(PttCircle, 40.0);
        UpdateVisualState();
    }

    /// <summary>
    /// Raised when the user presses and holds the floating PTT control.
    /// </summary>
    public event EventHandler? PttPressed;

    /// <summary>
    /// Raised when the user releases the control or transmission is safely aborted.
    /// </summary>
    public event EventHandler? PttReleased;

    /// <summary>
    /// Gets whether the PTT button is currently held and transmitting.
    /// </summary>
    public bool IsTransmitting { get; private set; }

    /// <summary>
    /// Gets or sets whether dragging is clamped within the immediate parent's bounds.
    /// </summary>
    public bool ClampToParentBounds { get; set; } = true;

    /// <summary>
    /// Immediately releases transmission and pointer capture if active.
    /// </summary>
    public void ForceRelease()
    {
        EndInteraction(null);
    }

    /// <summary>
    /// Resets the floating button's drag translation back to its layout origin.
    /// </summary>
    public void ResetPosition()
    {
        DragTranslateTransform.X = 0;
        DragTranslateTransform.Y = 0;
    }

    private void PttCircle_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (!IsEnabled)
        {
            return;
        }

        PointerPoint pointInSelf = e.GetCurrentPoint(this);
        if (e.Pointer.PointerDeviceType == PointerDeviceType.Mouse && !pointInSelf.Properties.IsLeftButtonPressed)
        {
            return;
        }

        _capturedPointer = e.Pointer;
        _isPointerCaptured = PttCircle.CapturePointer(e.Pointer);

        FrameworkElement? parent = Parent as FrameworkElement;
        _dragStartPoint = e.GetCurrentPoint(parent ?? (UIElement)this).Position;
        _dragStartOffsetX = DragTranslateTransform.X;
        _dragStartOffsetY = DragTranslateTransform.Y;
        _hasParentBoundsOrigin = TryCaptureParentOrigin(parent);
        _isDragging = true;

        Focus(FocusState.Pointer);
        StartTransmitting();
        e.Handled = true;
    }

    private void PttCircle_PointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!_isDragging)
        {
            return;
        }

        FrameworkElement? parent = Parent as FrameworkElement;
        global::Windows.Foundation.Point currentPoint = e.GetCurrentPoint(parent ?? (UIElement)this).Position;
        double deltaX = currentPoint.X - _dragStartPoint.X;
        double deltaY = currentPoint.Y - _dragStartPoint.Y;

        double nextX = _dragStartOffsetX + deltaX;
        double nextY = _dragStartOffsetY + deltaY;

        if (ClampToParentBounds
            && _hasParentBoundsOrigin
            && parent is { ActualWidth: > 0, ActualHeight: > 0 }
            && ActualWidth > 0
            && ActualHeight > 0)
        {
            double minX = -_baseLeftInParent;
            double maxX = Math.Max(minX, parent.ActualWidth - ActualWidth - _baseLeftInParent);
            double minY = -_baseTopInParent;
            double maxY = Math.Max(minY, parent.ActualHeight - ActualHeight - _baseTopInParent);

            nextX = Math.Clamp(nextX, minX, maxX);
            nextY = Math.Clamp(nextY, minY, maxY);
        }

        DragTranslateTransform.X = nextX;
        DragTranslateTransform.Y = nextY;
        e.Handled = true;
    }

    private void PttCircle_PointerReleased(object sender, PointerRoutedEventArgs e)
    {
        EndInteraction(e.Pointer);
        e.Handled = true;
    }

    private void PttCircle_PointerCanceled(object sender, PointerRoutedEventArgs e)
    {
        EndInteraction(e.Pointer);
        e.Handled = true;
    }

    private void PttCircle_PointerCaptureLost(object sender, PointerRoutedEventArgs e)
    {
        _isPointerCaptured = false;
        EndInteraction(e.Pointer);
    }

    private void OnLostFocus(object sender, RoutedEventArgs e)
    {
        EndInteraction(null);
    }

    private void OnUnloaded(object sender, RoutedEventArgs e)
    {
        EndInteraction(null);
        G2CornerClipHelper.DetachContinuousCornerClip(PttCircle);
    }

    private void OnIsEnabledChanged(object sender, DependencyPropertyChangedEventArgs e)
    {
        if (!IsEnabled)
        {
            EndInteraction(null);
        }

        UpdateVisualState();
    }

    private void OnActualThemeChanged(FrameworkElement sender, object args)
    {
        UpdateVisualState();
    }

    private bool TryCaptureParentOrigin(FrameworkElement? parent)
    {
        if (parent is null || ActualWidth <= 0 || ActualHeight <= 0)
        {
            return false;
        }

        try
        {
            GeneralTransform transform = TransformToVisual(parent);
            global::Windows.Foundation.Point currentTopLeft = transform.TransformPoint(new global::Windows.Foundation.Point(0, 0));
            _baseLeftInParent = currentTopLeft.X - DragTranslateTransform.X;
            _baseTopInParent = currentTopLeft.Y - DragTranslateTransform.Y;
            return true;
        }
        catch (ArgumentException)
        {
            return false;
        }
    }

    private void StartTransmitting()
    {
        if (IsTransmitting)
        {
            return;
        }

        IsTransmitting = true;
        UpdateVisualState();
        PttPressed?.Invoke(this, EventArgs.Empty);
    }

    private void EndInteraction(Pointer? pointer)
    {
        _isDragging = false;
        _hasParentBoundsOrigin = false;

        bool wasCaptured = _isPointerCaptured;
        _isPointerCaptured = false;
        Pointer? toRelease = pointer ?? _capturedPointer;
        _capturedPointer = null;
        if (wasCaptured && toRelease is not null)
        {
            PttCircle.ReleasePointerCapture(toRelease);
        }

        StopTransmitting();
    }

    private void StopTransmitting()
    {
        if (!IsTransmitting)
        {
            return;
        }

        IsTransmitting = false;
        UpdateVisualState();
        PttReleased?.Invoke(this, EventArgs.Empty);
    }

    private void UpdateVisualState()
    {
        bool isLight = ActualTheme == ElementTheme.Light;
        PttCircle.BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
            LiquidGlassSurfaceRole.StaticChrome,
            ActualTheme);

        if (!IsEnabled)
        {
            PttCircle.Background = new SolidColorBrush(DisabledColor);
            PttScaleTransform.ScaleX = 1.0;
            PttScaleTransform.ScaleY = 1.0;
            MicIcon.Glyph = MicIdleGlyph;
            ActiveHalo.Opacity = 0;
            return;
        }

        if (IsTransmitting)
        {
            PttCircle.Background = new SolidColorBrush(isLight ? ActiveLightColor : ActiveDarkColor);
            PttScaleTransform.ScaleX = PressedScale;
            PttScaleTransform.ScaleY = PressedScale;
            MicIcon.Glyph = MicActiveGlyph;
            ActiveHalo.Stroke = new SolidColorBrush(ActiveHaloColor);
            ActiveHalo.Opacity = 1;
        }
        else
        {
            PttCircle.Background = new SolidColorBrush(isLight ? IdleLightColor : IdleDarkColor);
            PttScaleTransform.ScaleX = 1.0;
            PttScaleTransform.ScaleY = 1.0;
            MicIcon.Glyph = MicIdleGlyph;
            ActiveHalo.Opacity = 0;
        }
    }
}
