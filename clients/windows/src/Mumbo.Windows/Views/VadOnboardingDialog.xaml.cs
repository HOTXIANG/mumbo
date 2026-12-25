using System.ComponentModel;
using System.Globalization;
using Microsoft.UI;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Mumbo.Core.Services;

namespace Mumbo.Windows.Views;

/// <summary>Voice activity detection mode matching NeoMumble VADOnboardingSplashView.</summary>
public enum VadDetectionMode
{
    Amplitude = 0,
    SignalToNoise = 1,
}

/// <summary>Result payload produced when the user saves microphone calibration settings.</summary>
public sealed record VadOnboardingResult(
    float LowerThreshold,
    float UpperThreshold,
    int SilenceHoldMs,
    VadDetectionMode DetectionMode);

/// <summary>
/// NeoMumble-inspired microphone VAD calibration dialog with a self-contained
/// 3-zone live level meter, lower/upper threshold sliders, and speaking state pill.
/// </summary>
public sealed partial class VadOnboardingDialog : ContentDialog
{
    private const int MinSilenceHoldMs = 0;
    private const int MaxSilenceHoldMs = 300;
    private const int DefaultSilenceHoldMs = 100;

    private readonly SolidColorBrush _activeSegmentBackground =
        new(global::Windows.UI.Color.FromArgb(0xFF, 0x5E, 0x5C, 0xE6));
    private readonly SolidColorBrush _activeSegmentForeground =
        new(Colors.White);
    private readonly SolidColorBrush _inactiveSegmentBackground =
        new(Colors.Transparent);
    private readonly SolidColorBrush _inactiveSegmentForeground =
        new(global::Windows.UI.Color.FromArgb(0xFF, 0x8E, 0x8E, 0x93));

    private readonly SolidColorBrush _speakingBgBrush =
        new(global::Windows.UI.Color.FromArgb(0x26, 0x30, 0xD1, 0x58));
    private readonly SolidColorBrush _speakingBorderBrush =
        new(global::Windows.UI.Color.FromArgb(0x66, 0x30, 0xD1, 0x58));
    private readonly SolidColorBrush _speakingAccentBrush =
        new(global::Windows.UI.Color.FromArgb(0xFF, 0x30, 0xD1, 0x58));

    private readonly SolidColorBrush _transitionBgBrush =
        new(global::Windows.UI.Color.FromArgb(0x26, 0xFF, 0xD6, 0x0A));
    private readonly SolidColorBrush _transitionBorderBrush =
        new(global::Windows.UI.Color.FromArgb(0x66, 0xFF, 0xD6, 0x0A));
    private readonly SolidColorBrush _transitionAccentBrush =
        new(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0xD6, 0x0A));

    private readonly SolidColorBrush _silentBgBrush =
        new(global::Windows.UI.Color.FromArgb(0x26, 0xFF, 0x45, 0x3A));
    private readonly SolidColorBrush _silentBorderBrush =
        new(global::Windows.UI.Color.FromArgb(0x55, 0xFF, 0x45, 0x3A));
    private readonly SolidColorBrush _silentAccentBrush =
        new(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x45, 0x3A));

    private readonly DispatcherQueue? _dispatcherQueue = DispatcherQueue.GetForCurrentThread();
    private bool _isInitialized;
    private bool _isClosed;
    private bool _isUpdatingControls = true;
    private float _currentLevel;
    private bool _isSpeakingState;
    private volatile bool _useExternalMeterFeed;
    private MumboSessionStore? _boundStore;

    public VadOnboardingDialog()
        : this(
            VadMeterZones.DefaultLowerThreshold,
            VadMeterZones.DefaultUpperThreshold,
            DefaultSilenceHoldMs,
            VadDetectionMode.Amplitude)
    {
    }

    public VadOnboardingDialog(
        float initialLowerThreshold,
        float initialUpperThreshold,
        int initialSilenceHoldMs = DefaultSilenceHoldMs,
        VadDetectionMode initialMode = VadDetectionMode.Amplitude)
    {
        InitializeComponent();
        _isInitialized = true;

        (float normalizedLower, float normalizedUpper) =
            VadMeterZones.NormalizeThresholds(initialLowerThreshold, initialUpperThreshold);
        LowerThreshold = normalizedLower;
        UpperThreshold = normalizedUpper;
        SilenceHoldMs = Math.Clamp(initialSilenceHoldMs, MinSilenceHoldMs, MaxSilenceHoldMs);
        DetectionMode = initialMode;

        SyncControlsFromState();
        UpdateDetectionModeVisuals();
        RenderMeter();
        UpdateSpeakingPill(isSpeakingOverride: null);
    }

    /// <summary>Lower VAD threshold in [0.0, 0.95] ("Silence Below").</summary>
    public float LowerThreshold { get; private set; }

    /// <summary>Upper VAD threshold in [0.05, 1.0] ("Speech Above").</summary>
    public float UpperThreshold { get; private set; }

    /// <summary>Silence hold duration in milliseconds [0, 300].</summary>
    public int SilenceHoldMs { get; private set; }

    /// <summary>Selected VAD detection mode.</summary>
    public VadDetectionMode DetectionMode { get; private set; }

    /// <summary>True when the user clicked Save; false when skipped or dismissed.</summary>
    public bool WasSaved { get; private set; }

    /// <summary>Current calibration values packaged as an immutable result.</summary>
    public VadOnboardingResult Result => new(LowerThreshold, UpperThreshold, SilenceHoldMs, DetectionMode);

    /// <summary>Raised whenever thresholds, silence hold, or detection mode change.</summary>
    public event EventHandler<VadOnboardingResult>? ThresholdsChanged;

    /// <summary>
    /// Binds live audio level updates from <see cref="MumboSessionStore"/> while the dialog is open.
    /// Does not mutate store thresholds on Cancel/Skip; caller applies <see cref="Result"/> if <see cref="WasSaved"/> is true.
    /// </summary>
    public void BindToStore(MumboSessionStore store)
    {
        ArgumentNullException.ThrowIfNull(store);
        UnbindStore();

        _boundStore = store;
        _useExternalMeterFeed = false;
        (float normalizedLower, float normalizedUpper) =
            VadMeterZones.NormalizeThresholds(store.VadLowerThreshold, store.VadUpperThreshold);
        LowerThreshold = normalizedLower;
        UpperThreshold = normalizedUpper;
        SyncControlsFromState();

        _boundStore.PropertyChanged += BoundStore_PropertyChanged;
        UpdateAudioLevel(store.LocalAudioLevel, store.IsTransmitting);
    }

    /// <summary>Updates the live input level meter and speaking pill (safe to call from any thread).</summary>
    public void UpdateAudioLevel(float level, bool? isSpeakingOverride = null)
    {
        if (_dispatcherQueue is { HasThreadAccess: false } dispatcher)
        {
            dispatcher.TryEnqueue(() => ApplyAudioLevel(level, isSpeakingOverride));
            return;
        }

        ApplyAudioLevel(level, isSpeakingOverride);
    }

    /// <summary>Applies a smoothed <see cref="AudioMeterSnapshot"/> to the live meter and speaking pill (safe from any thread).</summary>
    public void ApplyMeterSnapshot(AudioMeterSnapshot snapshot, bool? isSpeakingOverride = null)
    {
        _useExternalMeterFeed = true;
        bool? speaking = isSpeakingOverride ?? (snapshot.IsSuppressed ? false : null);
        UpdateAudioLevel(snapshot.Level, speaking);
    }

    /// <summary>Shows or hides a non-blocking microphone permission/device warning banner (safe from any thread).</summary>
    public void SetMicPermissionWarning(string? message)
    {
        if (_dispatcherQueue is { HasThreadAccess: false } dispatcher)
        {
            dispatcher.TryEnqueue(() => ApplyMicPermissionWarning(message));
            return;
        }

        ApplyMicPermissionWarning(message);
    }

    private void ApplyMicPermissionWarning(string? message)
    {
        bool hasWarning = !string.IsNullOrWhiteSpace(message);
        MicPermissionWarningBanner.Visibility = hasWarning ? Visibility.Visible : Visibility.Collapsed;
        MicPermissionWarningText.Text = hasWarning ? message : string.Empty;
    }

    private void ApplyAudioLevel(float level, bool? isSpeakingOverride)
    {
        if (!_isInitialized || _isClosed)
        {
            return;
        }

        _currentLevel = float.IsFinite(level) ? Math.Clamp(level, 0f, 1f) : 0f;
        RenderMeter();
        UpdateSpeakingPill(isSpeakingOverride);
    }

    private void SyncControlsFromState()
    {
        if (!_isInitialized)
        {
            return;
        }

        _isUpdatingControls = true;
        try
        {
            int lowerPct = (int)Math.Round(LowerThreshold * 100f);
            int upperPct = (int)Math.Round(UpperThreshold * 100f);

            LowerThresholdSlider.Value = lowerPct;
            UpperThresholdSlider.Value = upperPct;
            SilenceHoldSlider.Value = SilenceHoldMs;

            LowerThresholdText.Text = string.Create(CultureInfo.InvariantCulture, $"{lowerPct}%");
            UpperThresholdText.Text = string.Create(CultureInfo.InvariantCulture, $"{upperPct}%");
            SilenceHoldText.Text = string.Create(CultureInfo.InvariantCulture, $"{SilenceHoldMs} ms");
        }
        finally
        {
            _isUpdatingControls = false;
        }
    }

    private void UpdateDetectionModeVisuals()
    {
        if (!_isInitialized)
        {
            return;
        }

        bool isAmplitude = DetectionMode == VadDetectionMode.Amplitude;

        AmplitudeModeButton.Background = isAmplitude ? _activeSegmentBackground : _inactiveSegmentBackground;
        AmplitudeModeButton.Foreground = isAmplitude ? _activeSegmentForeground : _inactiveSegmentForeground;

        SnrModeButton.Background = isAmplitude ? _inactiveSegmentBackground : _activeSegmentBackground;
        SnrModeButton.Foreground = isAmplitude ? _inactiveSegmentForeground : _activeSegmentForeground;

        DetectionModeDescriptionText.Text = isAmplitude
            ? "Amplitude: detects speech by raw input loudness. Simpler and usually more responsive in quiet environments."
            : "Signal to Noise: compares voice energy against background noise floor. Better for fans or keyboard noise.";
    }

    private void RenderMeter()
    {
        if (!_isInitialized || _isClosed)
        {
            return;
        }

        double availableWidth = MeterCanvas.ActualWidth;
        if (!double.IsFinite(availableWidth) || availableWidth <= 0)
        {
            availableWidth = Math.Max(0, MeterContainer.ActualWidth - 2);
        }

        if (!double.IsFinite(availableWidth))
        {
            availableWidth = 0;
        }

        VadMeterZones zones = VadMeterZones.Compute(_currentLevel, LowerThreshold, UpperThreshold, availableWidth);
        LiveLevelPercentText.Text = string.Create(CultureInfo.InvariantCulture, $"{zones.Percentage}%");

        if (availableWidth <= 0)
        {
            return;
        }

        double yellowBgWidth = Math.Max(0, zones.UpperX - zones.LowerX);
        double greenBgWidth = Math.Max(0, availableWidth - zones.UpperX);

        Canvas.SetLeft(RedBgRect, 0);
        RedBgRect.Width = zones.LowerX;

        Canvas.SetLeft(YellowBgRect, zones.LowerX);
        YellowBgRect.Width = yellowBgWidth;

        Canvas.SetLeft(GreenBgRect, zones.UpperX);
        GreenBgRect.Width = greenBgWidth;

        Canvas.SetLeft(RedFillRect, 0);
        RedFillRect.Width = zones.RedFillWidth;

        Canvas.SetLeft(YellowFillRect, zones.LowerX);
        YellowFillRect.Width = zones.YellowFillWidth;

        Canvas.SetLeft(GreenFillRect, zones.UpperX);
        GreenFillRect.Width = zones.GreenFillWidth;

        double maxMarkerX = Math.Max(0, availableWidth - 2);
        Canvas.SetLeft(LowerMarkerRect, Math.Clamp(zones.LowerX - 1, 0, maxMarkerX));
        Canvas.SetLeft(UpperMarkerRect, Math.Clamp(zones.UpperX - 1, 0, maxMarkerX));
    }

    private void UpdateSpeakingPill(bool? isSpeakingOverride)
    {
        if (!_isInitialized || _isClosed)
        {
            return;
        }

        if (isSpeakingOverride.HasValue)
        {
            _isSpeakingState = isSpeakingOverride.Value;
        }
        else if (_currentLevel >= UpperThreshold)
        {
            _isSpeakingState = true;
        }
        else if (_currentLevel < LowerThreshold)
        {
            _isSpeakingState = false;
        }

        if (_isSpeakingState)
        {
            SpeakingStatePill.Background = _speakingBgBrush;
            SpeakingStatePill.BorderBrush = _speakingBorderBrush;
            SpeakingStateDot.Fill = _speakingAccentBrush;
            SpeakingStateText.Foreground = _speakingAccentBrush;
            SpeakingStateText.Text = "Speaking";
        }
        else if (_currentLevel >= LowerThreshold)
        {
            SpeakingStatePill.Background = _transitionBgBrush;
            SpeakingStatePill.BorderBrush = _transitionBorderBrush;
            SpeakingStateDot.Fill = _transitionAccentBrush;
            SpeakingStateText.Foreground = _transitionAccentBrush;
            SpeakingStateText.Text = "Transition";
        }
        else
        {
            SpeakingStatePill.Background = _silentBgBrush;
            SpeakingStatePill.BorderBrush = _silentBorderBrush;
            SpeakingStateDot.Fill = _silentAccentBrush;
            SpeakingStateText.Foreground = _silentAccentBrush;
            SpeakingStateText.Text = "Silent";
        }
    }

    private void AmplitudeModeButton_Click(object sender, RoutedEventArgs e)
    {
        if (!_isInitialized || DetectionMode == VadDetectionMode.Amplitude)
        {
            return;
        }

        DetectionMode = VadDetectionMode.Amplitude;
        UpdateDetectionModeVisuals();
        ThresholdsChanged?.Invoke(this, Result);
    }

    private void SnrModeButton_Click(object sender, RoutedEventArgs e)
    {
        if (!_isInitialized || DetectionMode == VadDetectionMode.SignalToNoise)
        {
            return;
        }

        DetectionMode = VadDetectionMode.SignalToNoise;
        UpdateDetectionModeVisuals();
        ThresholdsChanged?.Invoke(this, Result);
    }

    private void LowerThresholdSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (!_isInitialized || _isUpdatingControls)
        {
            return;
        }

        float requestedLower = (float)(e.NewValue / 100.0);
        float adjustedUpper = Math.Max(UpperThreshold, requestedLower + VadMeterZones.MinThresholdGap);
        (float normalizedLower, float normalizedUpper) =
            VadMeterZones.NormalizeThresholds(requestedLower, adjustedUpper);

        LowerThreshold = normalizedLower;
        UpperThreshold = normalizedUpper;

        SyncControlsFromState();
        RenderMeter();
        UpdateSpeakingPill(isSpeakingOverride: null);
        ThresholdsChanged?.Invoke(this, Result);
    }

    private void UpperThresholdSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (!_isInitialized || _isUpdatingControls)
        {
            return;
        }

        float requestedUpper = (float)(e.NewValue / 100.0);
        float adjustedLower = Math.Min(LowerThreshold, requestedUpper - VadMeterZones.MinThresholdGap);
        (float normalizedLower, float normalizedUpper) =
            VadMeterZones.NormalizeThresholds(adjustedLower, requestedUpper);

        LowerThreshold = normalizedLower;
        UpperThreshold = normalizedUpper;

        SyncControlsFromState();
        RenderMeter();
        UpdateSpeakingPill(isSpeakingOverride: null);
        ThresholdsChanged?.Invoke(this, Result);
    }

    private void SilenceHoldSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (!_isInitialized || _isUpdatingControls)
        {
            return;
        }

        SilenceHoldMs = Math.Clamp((int)Math.Round(e.NewValue), MinSilenceHoldMs, MaxSilenceHoldMs);
        SilenceHoldText.Text = string.Create(CultureInfo.InvariantCulture, $"{SilenceHoldMs} ms");
        ThresholdsChanged?.Invoke(this, Result);
    }

    private void MeterContainer_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (!_isInitialized || _isClosed)
        {
            return;
        }

        RenderMeter();
    }

    private void VadOnboardingDialog_PrimaryButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        WasSaved = true;
    }

    private void VadOnboardingDialog_Closed(ContentDialog sender, ContentDialogClosedEventArgs args)
    {
        _isClosed = true;
        UnbindStore();
    }

    private void BoundStore_PropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (_useExternalMeterFeed)
        {
            return;
        }

        MumboSessionStore? store = _boundStore;
        if (store is null)
        {
            return;
        }

        try
        {
            if (string.Equals(e.PropertyName, nameof(MumboSessionStore.LocalAudioLevel), StringComparison.Ordinal) ||
                string.Equals(e.PropertyName, nameof(MumboSessionStore.IsTransmitting), StringComparison.Ordinal))
            {
                UpdateAudioLevel(store.LocalAudioLevel, store.IsTransmitting);
            }
        }
        catch
        {
            // Swallow transient teardown/cross-thread errors from background notifications.
        }
    }

    public void UnbindStore()
    {
        _useExternalMeterFeed = false;
        if (_boundStore is not null)
        {
            _boundStore.PropertyChanged -= BoundStore_PropertyChanged;
            _boundStore = null;
        }
    }
}
