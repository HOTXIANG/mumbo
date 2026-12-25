using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Mumbo.Core.Services;

namespace Mumbo.Windows.Controls;

/// <summary>
/// WinUI 3 replication of NeoMumble's <c>AudioBarView.swift</c> VU meter with
/// 3-zone red/yellow/green VAD bands, continuous VU gradient mode, peak-hold tick mark,
/// and optional lower/upper threshold marker lines.
/// Level and threshold values use the shared normalized logarithmic dBFS scale
/// (<c>[-60.0 dBFS, 0.0 dBFS]</c> -&gt; <c>[0.0, 1.0]</c>).
/// </summary>
public sealed partial class AudioBarControl : UserControl
{
    public static readonly DependencyProperty LevelProperty =
        DependencyProperty.Register(
            nameof(Level),
            typeof(double),
            typeof(AudioBarControl),
            new PropertyMetadata(0.0, OnVisualPropertyChanged));

    public static readonly DependencyProperty PeakLevelProperty =
        DependencyProperty.Register(
            nameof(PeakLevel),
            typeof(double),
            typeof(AudioBarControl),
            new PropertyMetadata(0.0, OnVisualPropertyChanged));

    public static readonly DependencyProperty LowerThresholdProperty =
        DependencyProperty.Register(
            nameof(LowerThreshold),
            typeof(double),
            typeof(AudioBarControl),
            new PropertyMetadata((double)VadMeterZones.DefaultLowerThreshold, OnVisualPropertyChanged));

    public static readonly DependencyProperty UpperThresholdProperty =
        DependencyProperty.Register(
            nameof(UpperThreshold),
            typeof(double),
            typeof(AudioBarControl),
            new PropertyMetadata((double)VadMeterZones.DefaultUpperThreshold, OnVisualPropertyChanged));

    public static readonly DependencyProperty ShowThresholdsProperty =
        DependencyProperty.Register(
            nameof(ShowThresholds),
            typeof(bool),
            typeof(AudioBarControl),
            new PropertyMetadata(true, OnVisualPropertyChanged));

    public static readonly DependencyProperty ShowPeakTickProperty =
        DependencyProperty.Register(
            nameof(ShowPeakTick),
            typeof(bool),
            typeof(AudioBarControl),
            new PropertyMetadata(true, OnVisualPropertyChanged));

    public static readonly DependencyProperty BarCornerRadiusProperty =
        DependencyProperty.Register(
            nameof(BarCornerRadius),
            typeof(CornerRadius),
            typeof(AudioBarControl),
            new PropertyMetadata(new CornerRadius(4), OnVisualPropertyChanged));

    private readonly RectangleGeometry _meterCanvasClip = new();
    private readonly RectangleGeometry _gradientFillClip = new();
    private bool _isUpdating;

    public AudioBarControl()
    {
        InitializeComponent();
        MeterCanvas.Clip = _meterCanvasClip;
        GradientFillRect.Clip = _gradientFillClip;
        Loaded += (_, _) => UpdateVisuals();
    }

    /// <summary>Normalized audio level in [0, 1].</summary>
    public double Level
    {
        get => (double)GetValue(LevelProperty);
        set => SetValue(LevelProperty, value);
    }

    /// <summary>Normalized peak-hold level in [0, 1].</summary>
    public double PeakLevel
    {
        get => (double)GetValue(PeakLevelProperty);
        set => SetValue(PeakLevelProperty, value);
    }

    /// <summary>Normalized VAD lower/close threshold in [0, 1].</summary>
    public double LowerThreshold
    {
        get => (double)GetValue(LowerThresholdProperty);
        set => SetValue(LowerThresholdProperty, value);
    }

    /// <summary>Normalized VAD upper/open threshold in [0, 1].</summary>
    public double UpperThreshold
    {
        get => (double)GetValue(UpperThresholdProperty);
        set => SetValue(UpperThresholdProperty, value);
    }

    /// <summary>
    /// When true, renders NeoMumble's 3-zone red/yellow/green VAD bands and threshold markers.
    /// When false, renders a continuous green-to-yellow-to-red VU gradient level bar.
    /// </summary>
    public bool ShowThresholds
    {
        get => (bool)GetValue(ShowThresholdsProperty);
        set => SetValue(ShowThresholdsProperty, value);
    }

    /// <summary>When true, displays the 2px peak-hold tick mark when <see cref="PeakLevel"/> is above silence.</summary>
    public bool ShowPeakTick
    {
        get => (bool)GetValue(ShowPeakTickProperty);
        set => SetValue(ShowPeakTickProperty, value);
    }

    /// <summary>Corner radius of the outer meter frame (defaults to 4px per NeoMumble design tokens).</summary>
    public CornerRadius BarCornerRadius
    {
        get => (CornerRadius)GetValue(BarCornerRadiusProperty);
        set => SetValue(BarCornerRadiusProperty, value);
    }

    /// <summary>Applies an <see cref="AudioMeterSnapshot"/> in a single layout pass.</summary>
    public void ApplySnapshot(AudioMeterSnapshot snapshot)
    {
        _isUpdating = true;
        try
        {
            Level = snapshot.Level;
            PeakLevel = snapshot.PeakLevel;
            LowerThreshold = snapshot.LowerThreshold;
            UpperThreshold = snapshot.UpperThreshold;
        }
        finally
        {
            _isUpdating = false;
        }

        UpdateVisuals();
    }

    /// <summary>Applies the current state of an <see cref="AudioMeterModel"/> in a single layout pass.</summary>
    public void ApplyModel(AudioMeterModel model)
    {
        ArgumentNullException.ThrowIfNull(model);
        ApplySnapshot(model.Snapshot);
    }

    private static void OnVisualPropertyChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is AudioBarControl control && !control._isUpdating)
        {
            control.UpdateVisuals();
        }
    }

    private void MeterHost_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateVisuals();

    private void UpdateVisuals()
    {
        RootBorder.CornerRadius = BarCornerRadius;

        double width = MeterHost.ActualWidth;
        double height = MeterHost.ActualHeight;
        if (!double.IsFinite(width) || width <= 0.0 || !double.IsFinite(height) || height <= 0.0)
        {
            return;
        }

        MeterCanvas.Width = width;
        MeterCanvas.Height = height;
        _meterCanvasClip.Rect = new global::Windows.Foundation.Rect(0.0, 0.0, width, height);

        VadMeterZones zones = VadMeterZones.Compute(Level, LowerThreshold, UpperThreshold, width);
        bool showThresholds = ShowThresholds;

        if (showThresholds)
        {
            NeutralTrack.Visibility = Visibility.Collapsed;
            GradientFillRect.Visibility = Visibility.Collapsed;

            RedZoneTrack.Visibility = Visibility.Visible;
            YellowZoneTrack.Visibility = Visibility.Visible;
            GreenZoneTrack.Visibility = Visibility.Visible;
            RedFillRect.Visibility = Visibility.Visible;
            YellowFillRect.Visibility = Visibility.Visible;
            GreenFillRect.Visibility = Visibility.Visible;
            LowerMarkerRect.Visibility = Visibility.Visible;
            UpperMarkerRect.Visibility = Visibility.Visible;

            double yellowTrackWidth = Math.Max(0.0, zones.UpperX - zones.LowerX);
            double greenTrackWidth = Math.Max(0.0, width - zones.UpperX);

            SetBand(RedZoneTrack, 0.0, zones.LowerX, height);
            SetBand(YellowZoneTrack, zones.LowerX, yellowTrackWidth, height);
            SetBand(GreenZoneTrack, zones.UpperX, greenTrackWidth, height);

            SetBand(RedFillRect, 0.0, zones.RedFillWidth, height);
            SetBand(YellowFillRect, zones.LowerX, zones.YellowFillWidth, height);
            SetBand(GreenFillRect, zones.UpperX, zones.GreenFillWidth, height);

            double maxMarkerX = Math.Max(0.0, width - 2.0);
            SetBand(LowerMarkerRect, Math.Clamp(zones.LowerX - 1.0, 0.0, maxMarkerX), 2.0, height);
            SetBand(UpperMarkerRect, Math.Clamp(zones.UpperX - 1.0, 0.0, maxMarkerX), 2.0, height);
        }
        else
        {
            RedZoneTrack.Visibility = Visibility.Collapsed;
            YellowZoneTrack.Visibility = Visibility.Collapsed;
            GreenZoneTrack.Visibility = Visibility.Collapsed;
            RedFillRect.Visibility = Visibility.Collapsed;
            YellowFillRect.Visibility = Visibility.Collapsed;
            GreenFillRect.Visibility = Visibility.Collapsed;
            LowerMarkerRect.Visibility = Visibility.Collapsed;
            UpperMarkerRect.Visibility = Visibility.Collapsed;

            NeutralTrack.Visibility = Visibility.Visible;
            GradientFillRect.Visibility = Visibility.Visible;

            SetBand(NeutralTrack, 0.0, width, height);
            SetBand(GradientFillRect, 0.0, width, height);
            _gradientFillClip.Rect = new global::Windows.Foundation.Rect(0.0, 0.0, zones.LevelX, height);
        }

        double safePeak = double.IsFinite(PeakLevel) ? Math.Clamp(PeakLevel, 0.0, 1.0) : 0.0;
        if (ShowPeakTick && safePeak > AudioMeterModel.SilenceFloor)
        {
            double peakX = Math.Clamp((safePeak * width) - 1.0, 0.0, Math.Max(0.0, width - 2.0));
            PeakTickRect.Visibility = Visibility.Visible;
            SetBand(PeakTickRect, peakX, 2.0, height);
        }
        else
        {
            PeakTickRect.Visibility = Visibility.Collapsed;
        }
    }

    private static void SetBand(FrameworkElement element, double left, double width, double height)
    {
        Canvas.SetLeft(element, left);
        Canvas.SetTop(element, 0.0);
        element.Width = Math.Max(0.0, width);
        element.Height = Math.Max(0.0, height);
    }
}
