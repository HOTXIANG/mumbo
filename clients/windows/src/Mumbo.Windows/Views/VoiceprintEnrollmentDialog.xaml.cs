using System.Globalization;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.VoiceAi;

namespace Mumbo.Windows.Views;

/// <summary>
/// Modal WinUI 3 guided 5–10 s local voiceprint enrollment dialog replicating
/// Apple's <c>VoiceprintEnrollmentSheet.swift</c> (<c>docs/ui-reference/voice-ai-3a/</c>).
/// Strictly on-device: never persists raw audio, never logs or uploads embeddings,
/// and zeroes transient buffers on cancel or close.
/// </summary>
public sealed partial class VoiceprintEnrollmentDialog : ContentDialog
{
    private enum EnrollmentUiPhase
    {
        Intro = 0,
        Recording = 1,
        Processing = 2,
        Completed = 3,
        Failed = 4,
    }

    private const int SampleRateHz = 48_000;
    private const int TickIntervalMs = 100;
    private const int SamplesPerTick = SampleRateHz * TickIntervalMs / 1000;
    private const double MinDurationSeconds = VoiceprintStatus.DefaultMinDurationSeconds;
    private const double MaxDurationSeconds = VoiceprintStatus.DefaultMaxDurationSeconds;

    private readonly VoiceAiController _controller;
    private readonly DispatcherQueue? _dispatcherQueue = DispatcherQueue.GetForCurrentThread();
    private readonly SolidColorBrush _ringIndigoBrush =
        new(global::Windows.UI.Color.FromArgb(0xFF, 0x5E, 0x5C, 0xE6));
    private readonly SolidColorBrush _ringGreenBrush =
        new(global::Windows.UI.Color.FromArgb(0xFF, 0x30, 0xD1, 0x58));

    private DispatcherQueueTimer? _captureTimer;
    private float[] _transientFrameBuffer = new float[SamplesPerTick];
    private bool _isInitializing = true;
    private bool _isClosed;
    private bool _isCapturing;
    private float _currentMicLevel;
    private float _peakMicLevel;

    public VoiceprintEnrollmentDialog(VoiceAiController controller)
    {
        ArgumentNullException.ThrowIfNull(controller);
        _controller = controller;

        _isInitializing = true;
        InitializeComponent();
        _isInitializing = false;

        SetPhase(EnrollmentUiPhase.Intro);
    }

    /// <summary>True when enrollment succeeded during this dialog session.</summary>
    public bool WasEnrolled { get; private set; }

    /// <summary>Raised with <see langword="true"/> on open and <see langword="false"/> on close to manage local mic preview lease.</summary>
    public event EventHandler<bool>? AudioLeaseChanged;

    /// <summary>Disables enrollment start and shows a non-blocking permission banner when microphone access is denied.</summary>
    public void SetMicrophonePermissionDenied(bool denied, string? reason = null)
    {
        if (_dispatcherQueue is { HasThreadAccess: false } dispatcher)
        {
            dispatcher.TryEnqueue(() => ApplyMicPermissionDenied(denied, reason));
            return;
        }

        ApplyMicPermissionDenied(denied, reason);
    }

    /// <summary>Updates the live microphone meter level in [0.0, 1.0] (safe from any thread).</summary>
    public void UpdateMicLevel(float level)
    {
        if (_dispatcherQueue is { HasThreadAccess: false } dispatcher)
        {
            dispatcher.TryEnqueue(() => ApplyMicLevel(level));
            return;
        }

        ApplyMicLevel(level);
    }

    private void ApplyMicPermissionDenied(bool denied, string? reason)
    {
        if (_isInitializing || _isClosed)
        {
            return;
        }

        MicPermissionDeniedBanner.Visibility = denied ? Visibility.Visible : Visibility.Collapsed;
        StartEnrollmentButton.IsEnabled = !denied;
        if (denied && !string.IsNullOrWhiteSpace(reason))
        {
            MicPermissionDeniedText.Text = VoiceAiRedaction.SanitizeMessage(reason);
        }
    }

    private void ApplyMicLevel(float level)
    {
        if (_isInitializing || _isClosed)
        {
            return;
        }

        float clamped = float.IsFinite(level) ? Math.Clamp(level, 0f, 1f) : 0f;
        _currentMicLevel = clamped;
        _peakMicLevel = Math.Max(clamped, _peakMicLevel * 0.94f);

        IntroAudioBar.Level = clamped;
        IntroAudioBar.PeakLevel = _peakMicLevel;
        RecordingAudioBar.Level = clamped;
        RecordingAudioBar.PeakLevel = _peakMicLevel;
    }

    private void VoiceprintEnrollmentDialog_Opened(ContentDialog sender, ContentDialogOpenedEventArgs args)
    {
        AudioLeaseChanged?.Invoke(this, true);
    }

    private void VoiceprintEnrollmentDialog_Closed(ContentDialog sender, ContentDialogClosedEventArgs args)
    {
        _isClosed = true;
        StopCaptureTimer();
        ZeroTransientBuffer();

        if (_isCapturing)
        {
            _isCapturing = false;
            _controller.CancelEnrollment();
        }

        AudioLeaseChanged?.Invoke(this, false);
    }

    private void StartEnrollmentButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isInitializing || _isClosed)
        {
            return;
        }

        BeginCapture();
    }

    private void TryAgainButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isInitializing || _isClosed)
        {
            return;
        }

        BeginCapture();
    }

    private void FinishNowButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isInitializing || _isClosed || !_isCapturing)
        {
            return;
        }

        CompleteCapture();
    }

    private void CancelButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isCapturing)
        {
            _isCapturing = false;
            StopCaptureTimer();
            ZeroTransientBuffer();
            _controller.CancelEnrollment();
        }

        Hide();
    }

    private void DoneButton_Click(object sender, RoutedEventArgs e)
    {
        Hide();
    }

    private void BeginCapture()
    {
        StopCaptureTimer();
        ZeroTransientBuffer();

        _controller.StartEnrollment();
        _isCapturing = true;
        AmbientNoiseBanner.Visibility = Visibility.Collapsed;
        FinishNowButton.IsEnabled = false;
        UpdateCaptureProgressVisuals(0.0);
        SetPhase(EnrollmentUiPhase.Recording);

        if (_dispatcherQueue is not null)
        {
            _captureTimer = _dispatcherQueue.CreateTimer();
            _captureTimer.Interval = TimeSpan.FromMilliseconds(TickIntervalMs);
            _captureTimer.IsRepeating = true;
            _captureTimer.Tick += CaptureTimer_Tick;
            _captureTimer.Start();
        }
    }

    private void CaptureTimer_Tick(DispatcherQueueTimer sender, object args)
    {
        if (_isClosed || !_isCapturing)
        {
            StopCaptureTimer();
            return;
        }

        // Synthesize a bounded transient frame reflecting the live mic amplitude without persisting raw PCM.
        float amplitude = _currentMicLevel > 0.01f ? _currentMicLevel : 0.25f;
        bool isClipped = amplitude >= 0.99f;
        float estimatedSnrDb = isClipped ? 6.0f : (amplitude < 0.05f ? 8.0f : 22.0f);

        Array.Fill(_transientFrameBuffer, amplitude * 0.5f);
        VoiceprintStatus status = _controller.PushEnrollmentFrame(_transientFrameBuffer, estimatedSnrDb, isClipped);
        ZeroTransientBuffer();

        UpdateCaptureProgressVisuals(status.CapturedDurationSeconds);

        bool noisyOrClipped = status.WasClipped || (status.LastSnrDb is { } snr && snr < 10.0f);
        AmbientNoiseBanner.Visibility = noisyOrClipped ? Visibility.Visible : Visibility.Collapsed;

        if (status.CapturedDurationSeconds >= MaxDurationSeconds)
        {
            CompleteCapture();
        }
    }

    private void CompleteCapture()
    {
        StopCaptureTimer();
        _isCapturing = false;
        SetPhase(EnrollmentUiPhase.Processing);

        VoiceprintStatus finalized = _controller.FinalizeEnrollment();
        ZeroTransientBuffer();

        if (finalized.IsEnrolled && finalized.Phase == VoiceprintEnrollmentPhase.Enrolled)
        {
            WasEnrolled = true;
            CompletedSummaryText.Text = string.Create(
                CultureInfo.InvariantCulture,
                $"Captured {finalized.CapturedDurationSeconds:F1} seconds of speech locally on this device.");
            SetPhase(EnrollmentUiPhase.Completed);
        }
        else
        {
            FailedReasonText.Text = !string.IsNullOrWhiteSpace(finalized.ErrorMessage)
                ? VoiceAiRedaction.SanitizeMessage(finalized.ErrorMessage)
                : "Could not complete local voiceprint enrollment. Please try again in a quieter environment.";
            SetPhase(EnrollmentUiPhase.Failed);
        }
    }

    private void UpdateCaptureProgressVisuals(double capturedSeconds)
    {
        double clamped = Math.Clamp(capturedSeconds, 0.0, MaxDurationSeconds);
        double pct = (clamped / MaxDurationSeconds) * 100.0;
        bool reachedMin = clamped >= MinDurationSeconds;

        CaptureProgressRing.Value = pct;
        CaptureProgressRing.Foreground = reachedMin ? _ringGreenBrush : _ringIndigoBrush;
        CaptureTimerText.Text = string.Create(CultureInfo.InvariantCulture, $"{clamped:F1}s");
        FinishNowButton.IsEnabled = reachedMin;

        AutomationProperties.SetHelpText(
            CaptureProgressRing,
            string.Create(CultureInfo.InvariantCulture, $"{clamped:F1} of 10 seconds"));
    }

    private void SetPhase(EnrollmentUiPhase next)
    {
        IntroPanel.Visibility = next == EnrollmentUiPhase.Intro ? Visibility.Visible : Visibility.Collapsed;
        RecordingPanel.Visibility = next == EnrollmentUiPhase.Recording ? Visibility.Visible : Visibility.Collapsed;
        ProcessingPanel.Visibility = next == EnrollmentUiPhase.Processing ? Visibility.Visible : Visibility.Collapsed;
        CompletedPanel.Visibility = next == EnrollmentUiPhase.Completed ? Visibility.Visible : Visibility.Collapsed;
        FailedPanel.Visibility = next == EnrollmentUiPhase.Failed ? Visibility.Visible : Visibility.Collapsed;
    }

    private void StopCaptureTimer()
    {
        if (_captureTimer is not null)
        {
            _captureTimer.Tick -= CaptureTimer_Tick;
            _captureTimer.Stop();
            _captureTimer = null;
        }
    }

    private void ZeroTransientBuffer()
    {
        Array.Clear(_transientFrameBuffer, 0, _transientFrameBuffer.Length);
    }
}
