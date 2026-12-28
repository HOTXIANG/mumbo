using System.Globalization;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Mumbo.Core.VoiceAi;

namespace Mumbo.Windows.Views;

/// <summary>
/// WinUI 3 replication of Apple's <c>VoiceEnhancementSettingsSection.swift</c>
/// (<c>docs/ui-reference/voice-ai-3a/</c>): 5-tier selector with semantic status pills,
/// Hi-Res auto-bypass banner, <c>RTF &gt; 0.5</c> non-blocking fallback banner,
/// local voiceprint enrollment/clear controls, and on-demand SHA-256 model download manager.
/// </summary>
public sealed partial class VoiceEnhancementSettingsCard : UserControl
{
    private readonly DispatcherQueue? _dispatcherQueue = DispatcherQueue.GetForCurrentThread();

    // Instance-scoped WinUI 3 brushes bound to this control's UI thread.
    private readonly SolidColorBrush _badgeNeutralFg = new(global::Windows.UI.Color.FromArgb(0xFF, 0x8E, 0x8E, 0x93));
    private readonly SolidColorBrush _badgeNeutralBg = new(global::Windows.UI.Color.FromArgb(0x24, 0x8E, 0x8E, 0x93));
    private readonly SolidColorBrush _badgeGreenFg = new(global::Windows.UI.Color.FromArgb(0xFF, 0x30, 0xD1, 0x58));
    private readonly SolidColorBrush _badgeGreenBg = new(global::Windows.UI.Color.FromArgb(0x29, 0x30, 0xD1, 0x58));
    private readonly SolidColorBrush _badgeBlueFg = new(global::Windows.UI.Color.FromArgb(0xFF, 0x0A, 0x84, 0xFF));
    private readonly SolidColorBrush _badgeBlueBg = new(global::Windows.UI.Color.FromArgb(0x24, 0x0A, 0x84, 0xFF));
    private readonly SolidColorBrush _badgeOrangeFg = new(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x9F, 0x0A));
    private readonly SolidColorBrush _badgeOrangeBg = new(global::Windows.UI.Color.FromArgb(0x2E, 0xFF, 0x9F, 0x0A));
    private readonly SolidColorBrush _badgeIndigoFg = new(global::Windows.UI.Color.FromArgb(0xFF, 0x5E, 0x5C, 0xE6));
    private readonly SolidColorBrush _badgeIndigoBg = new(global::Windows.UI.Color.FromArgb(0x29, 0x5E, 0x5C, 0xE6));
    private readonly SolidColorBrush _badgeRedFg = new(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x45, 0x3A));
    private readonly SolidColorBrush _dotIdleBrush = new(global::Windows.UI.Color.FromArgb(0xFF, 0x98, 0x98, 0x9D));
    private readonly SolidColorBrush _dotSelectedBrush = new(global::Windows.UI.Color.FromArgb(0xFF, 0x0A, 0x84, 0xFF));
    private readonly SolidColorBrush _rowIdleBg = new(global::Windows.UI.Color.FromArgb(0x0A, 0x8E, 0x8E, 0x93));
    private readonly SolidColorBrush _rowIdleBorder = new(global::Windows.UI.Color.FromArgb(0x18, 0x8E, 0x8E, 0x93));
    private readonly SolidColorBrush _rowSelectedBg = new(global::Windows.UI.Color.FromArgb(0x14, 0x0A, 0x84, 0xFF));
    private readonly SolidColorBrush _rowSelectedBorder = new(global::Windows.UI.Color.FromArgb(0x59, 0x0A, 0x84, 0xFF));

    private bool _isInitializing = true;
    private bool _isUpdating;
    private bool _ownsBackend;
    private IVoiceAiBackend _backend;
    private IVoiceAiPreferenceStore _preferenceStore;
    private VoiceAiController _controller;
    private VoiceprintEnrollmentDialog? _activeEnrollmentDialog;

    public VoiceEnhancementSettingsCard()
    {
        _isInitializing = true;
        InitializeComponent();

        // Keep the picker in VoiceEnhancementTier order and share the card labels.
        TierPicker.ItemsSource = new[]
        {
            TierOffTitle.Text, TierStandardTitle.Text, TierStudioAiTitle.Text,
            TierVoiceLockTitle.Text, TierVoiceProTitle.Text,
        };

        var nativeBackend = new NativeVoiceAiBackend();
        _ownsBackend = true;
        _backend = nativeBackend;
        _preferenceStore = new VoiceAiPreferenceStore();
        _controller = new VoiceAiController(_backend, _preferenceStore);
        _controller.StatusChanged += Controller_StatusChanged;

        VoiceAiPreferences prefs = _controller.Preferences;
        if (prefs.MirrorUrls is { Count: > 0 } mirrors)
        {
            nativeBackend.SetCustomMirrorUrls(mirrors);
            MirrorUrlTextBox.Text = mirrors[0];
        }

        _isInitializing = false;
        RefreshAllVisuals();
    }

    /// <summary>Raised when the underlying <see cref="VoiceAiController"/> emits a new runtime status.</summary>
    public event EventHandler<VoiceAiRuntimeStatus>? RuntimeStatusChanged;

    /// <summary>Raised with <see langword="true"/> while the voiceprint enrollment dialog needs a local mic preview lease.</summary>
    public event EventHandler<bool>? EnrollmentAudioLeaseRequested;

    /// <summary>Rebinds this card to a host-managed <see cref="VoiceAiController"/> and <see cref="IVoiceAiBackend"/>.</summary>
    public void BindController(
        VoiceAiController controller,
        IVoiceAiBackend backend,
        IVoiceAiPreferenceStore? preferenceStore = null)
    {
        ArgumentNullException.ThrowIfNull(controller);
        ArgumentNullException.ThrowIfNull(backend);

        _controller.StatusChanged -= Controller_StatusChanged;
        DisposeOwnedBackend();

        _ownsBackend = false;
        _backend = backend;
        _preferenceStore = preferenceStore ?? new InMemoryVoiceAiPreferenceStore(controller.Preferences);
        _controller = controller;
        _controller.StatusChanged += Controller_StatusChanged;

        _isUpdating = true;
        try
        {
            MirrorUrlTextBox.Text = _controller.Preferences.MirrorUrls is { Count: > 0 } mirrors
                ? mirrors[0]
                : string.Empty;
            MirrorValidationText.Visibility = Visibility.Collapsed;
        }
        finally
        {
            _isUpdating = false;
        }

        RefreshAllVisuals();
    }

    /// <summary>Synchronizes Hi-Res / Music Hi-Fi bypass state from Preferences without overwriting persisted tier.</summary>
    public void SetHiResMode(bool enabled)
    {
        _controller.SetHiResOrMusicMode(enabled);
        RefreshAllVisuals();
    }

    /// <summary>Synchronizes the Post-VAD AGC preference from Preferences.</summary>
    public void SetPostVadAgcEnabled(bool enabled)
    {
        _controller.SetPostVadAgcEnabled(enabled);
        RefreshAllVisuals();
    }

    /// <summary>Forwards live microphone meter level updates to an active voiceprint enrollment dialog.</summary>
    public void UpdateMicLevel(float level)
    {
        _activeEnrollmentDialog?.UpdateMicLevel(level);
    }

    private void Controller_StatusChanged(object? sender, VoiceAiRuntimeStatus status)
    {
        RuntimeStatusChanged?.Invoke(this, status);
        if (_dispatcherQueue is { HasThreadAccess: false } dispatcher)
        {
            dispatcher.TryEnqueue(RefreshAllVisuals);
            return;
        }

        RefreshAllVisuals();
    }

    private void VoiceEnhancementSettingsCard_Unloaded(object sender, RoutedEventArgs e)
    {
        _controller.StatusChanged -= Controller_StatusChanged;
        DisposeOwnedBackend();
    }

    private void DisposeOwnedBackend()
    {
        if (_ownsBackend && _backend is IDisposable disposable)
        {
            disposable.Dispose();
            _ownsBackend = false;
        }
    }

    private void TierPicker_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_isInitializing && !_isUpdating && TierPicker.SelectedIndex >= 0)
        {
            _controller.SetRequestedTier((VoiceEnhancementTier)TierPicker.SelectedIndex);
            RefreshAllVisuals();
        }
    }

    private void TierButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isInitializing || _isUpdating)
        {
            return;
        }

        if (sender is Button { Tag: string wire } && VoiceEnhancementTierExtensions.TryParseWireName(wire, out VoiceEnhancementTier tier))
        {
            _controller.SetRequestedTier(tier);
            RefreshAllVisuals();
        }
    }

    private void RetryTierButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isInitializing || _isUpdating)
        {
            return;
        }

        _controller.RetryRequestedTier();
        RefreshAllVisuals();
    }

    private void KeepStandardButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isInitializing || _isUpdating)
        {
            return;
        }

        _controller.SetRequestedTier(VoiceEnhancementTier.Standard);
        RefreshAllVisuals();
    }

    private async void EnrollVoiceprintButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isInitializing || _isUpdating || XamlRoot is null)
        {
            return;
        }

        var dialog = new VoiceprintEnrollmentDialog(_controller)
        {
            XamlRoot = XamlRoot,
        };
        dialog.AudioLeaseChanged += (_, active) => EnrollmentAudioLeaseRequested?.Invoke(this, active);

        _activeEnrollmentDialog = dialog;
        try
        {
            await dialog.ShowAsync();
        }
        finally
        {
            _activeEnrollmentDialog = null;
        }

        RefreshAllVisuals();
    }

    private async void ClearVoiceprintButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isInitializing || _isUpdating || XamlRoot is null)
        {
            return;
        }

        var confirm = new ContentDialog
        {
            Title = "Clear Local Voiceprint?",
            Content = "This permanently removes your local voiceprint from this device. Voiceprints are stored on this device only and are never uploaded.",
            PrimaryButtonText = "Clear Voiceprint",
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = XamlRoot,
        };

        ContentDialogResult result = await confirm.ShowAsync();
        if (result == ContentDialogResult.Primary)
        {
            _controller.DeleteVoiceprint();
            RefreshAllVisuals();
        }
    }

    private async void ClearCacheButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isInitializing || _isUpdating || XamlRoot is null)
        {
            return;
        }

        var confirm = new ContentDialog
        {
            Title = "Clear Downloaded Voice Models?",
            Content = "Removes all downloaded on-demand neural voice models from the local cache. Built-in RNNoise remains available.",
            PrimaryButtonText = "Clear Cache",
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = XamlRoot,
        };

        ContentDialogResult result = await confirm.ShowAsync();
        if (result == ContentDialogResult.Primary)
        {
            IReadOnlyList<VoiceModelEntry> models = _backend.GetAvailableModels();
            for (int i = 0; i < models.Count; i++)
            {
                if (!models[i].Capabilities.BundledBuiltin)
                {
                    _backend.DeleteModel(models[i].Id);
                }
            }

            RefreshAllVisuals();
        }
    }

    private void MirrorUrlTextBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (_isInitializing || _isUpdating)
        {
            return;
        }

        MirrorValidationText.Visibility = Visibility.Collapsed;
    }

    private void ApplyMirrorButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isInitializing || _isUpdating)
        {
            return;
        }

        string candidate = MirrorUrlTextBox.Text?.Trim() ?? string.Empty;
        if (string.IsNullOrEmpty(candidate))
        {
            SaveMirrorUrls([]);
            ShowMirrorFeedback("Cleared custom mirror URL; using default HTTPS mirrors.", isError: false);
            return;
        }

        if (!VoiceModelManifestValidator.IsValidHttpsMirrorUrl(candidate))
        {
            ShowMirrorFeedback(
                "Mirror URL must use https:// with no embedded credentials (user:pass@) and a valid port.",
                isError: true);
            return;
        }

        SaveMirrorUrls([candidate]);
        ShowMirrorFeedback("Saved HTTPS mirror URL.", isError: false);
    }

    private void ResetMirrorButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isInitializing || _isUpdating)
        {
            return;
        }

        _isUpdating = true;
        try
        {
            MirrorUrlTextBox.Text = string.Empty;
        }
        finally
        {
            _isUpdating = false;
        }

        SaveMirrorUrls([]);
        ShowMirrorFeedback("Reset to default HTTPS mirrors.", isError: false);
    }

    private void SaveMirrorUrls(IReadOnlyList<string> mirrors)
    {
        VoiceAiPreferences updated = (_controller.Preferences with { MirrorUrls = mirrors }).Normalize();
        _preferenceStore.Save(updated);
        if (_backend is NativeVoiceAiBackend nativeBackend)
        {
            nativeBackend.SetCustomMirrorUrls(mirrors);
        }
    }

    private void ShowMirrorFeedback(string message, bool isError)
    {
        MirrorValidationText.Text = message;
        MirrorValidationText.Foreground = isError ? _badgeRedFg : _badgeGreenFg;
        MirrorValidationText.Visibility = Visibility.Visible;
    }

    private void RefreshAllVisuals()
    {
        if (_isInitializing)
        {
            return;
        }

        _isUpdating = true;
        try
        {
            VoiceAiRuntimeStatus status = _controller.GetStatus();
            IReadOnlyList<VoiceModelEntry> models = _backend.GetAvailableModels();
            var statesById = new Dictionary<string, VoiceModelDownloadState>(StringComparer.Ordinal);
            foreach (VoiceModelDownloadState state in _backend.GetDownloadStates())
            {
                statesById[state.ModelId] = state;
            }

            UpdateBanners(status);
            TierPicker.IsEnabled = !status.HiResBypassActive;
            TierPicker.SelectedIndex = (int)status.RequestedTier;
            UpdateTierCards(status, statesById);
            UpdateVoiceprintSection(status.Voiceprint);
            UpdateModelManagerSection(models, statesById);
        }
        finally
        {
            _isUpdating = false;
        }
    }

    private void UpdateBanners(VoiceAiRuntimeStatus status)
    {
        HiResBypassBanner.Visibility = status.HiResBypassActive ? Visibility.Visible : Visibility.Collapsed;

        bool showRtfBanner = !status.HiResBypassActive
            && status.FallbackReason == VoiceAiFallbackReason.RtfBudgetExceeded
            && status.DegradationBanner is not null;

        RtfDegradationBanner.Visibility = showRtfBanner ? Visibility.Visible : Visibility.Collapsed;
        if (showRtfBanner && status.DegradationBanner is { } banner)
        {
            RtfDegradationHeadlineText.Text = $"Switched to {banner.ActiveTier.DisplayName()} (RTF > 0.5)";
            RtfDegradationReasonText.Text = banner.Message;
            RetryTierButton.Content = $"Retry {banner.RequestedTier.DisplayName()}";
            RetryTierButton.Visibility = banner.CanRetry ? Visibility.Visible : Visibility.Collapsed;
        }
    }

    private void UpdateTierCards(
        VoiceAiRuntimeStatus status,
        Dictionary<string, VoiceModelDownloadState> statesById)
    {
        UpdateSingleTierRow(
            VoiceEnhancementTier.Off,
            "Off",
            TierOffButton,
            TierOffDot,
            TierOffTitle,
            TierOffBadge,
            TierOffBadgeText,
            status,
            statesById);

        UpdateSingleTierRow(
            VoiceEnhancementTier.Standard,
            "Standard",
            TierStandardButton,
            TierStandardDot,
            TierStandardTitle,
            TierStandardBadge,
            TierStandardBadgeText,
            status,
            statesById);

        UpdateSingleTierRow(
            VoiceEnhancementTier.StudioAi,
            "Studio AI",
            TierStudioAiButton,
            TierStudioAiDot,
            TierStudioAiTitle,
            TierStudioAiBadge,
            TierStudioAiBadgeText,
            status,
            statesById);

        UpdateSingleTierRow(
            VoiceEnhancementTier.VoiceLockBvc,
            "Voice Lock BVC",
            TierVoiceLockButton,
            TierVoiceLockDot,
            TierVoiceLockTitle,
            TierVoiceLockBadge,
            TierVoiceLockBadgeText,
            status,
            statesById);

        UpdateSingleTierRow(
            VoiceEnhancementTier.VoiceIsolationProTse,
            "Voice Isolation Pro TSE",
            TierVoiceProButton,
            TierVoiceProDot,
            TierVoiceProTitle,
            TierVoiceProBadge,
            TierVoiceProBadgeText,
            status,
            statesById);
    }

    private void UpdateSingleTierRow(
        VoiceEnhancementTier tier,
        string tierLabel,
        Button button,
        Ellipse dot,
        TextBlock title,
        Border badgeBorder,
        TextBlock badgeText,
        VoiceAiRuntimeStatus status,
        Dictionary<string, VoiceModelDownloadState> statesById)
    {
        bool isSelected = status.RequestedTier == tier;
        button.IsEnabled = !status.HiResBypassActive;
        button.Background = isSelected ? _rowSelectedBg : _rowIdleBg;
        button.BorderBrush = isSelected ? _rowSelectedBorder : _rowIdleBorder;
        dot.Stroke = isSelected ? _dotSelectedBrush : _dotIdleBrush;
        dot.Fill = isSelected ? _dotSelectedBrush : null;
        title.FontWeight = isSelected ? FontWeights.SemiBold : FontWeights.Normal;

        (string text, SolidColorBrush fg, SolidColorBrush bg) = ResolveTierBadge(tier, status, statesById);
        if (badgeBorder.Child is StackPanel panel && panel.Children[0] is FontIcon icon)
        {
            icon.Foreground = fg;
            icon.Glyph = text switch
            {
                "Not Downloaded" => "\uE896",
                "Built-in" or "Ready" => "\uE73E",
                _ => "\uE946",
            };
        }
        badgeText.Text = text;
        badgeText.Foreground = fg;
        badgeBorder.Background = bg;

        string selectedNote = isSelected ? ", Selected" : string.Empty;
        AutomationProperties.SetName(button, $"{tierLabel}, {text}{selectedNote}");
    }

    private (string Label, SolidColorBrush Foreground, SolidColorBrush Background) ResolveTierBadge(
        VoiceEnhancementTier tier,
        VoiceAiRuntimeStatus status,
        Dictionary<string, VoiceModelDownloadState> statesById)
    {
        if (status.HiResBypassActive && tier != VoiceEnhancementTier.Off)
        {
            return ("Bypassed (Hi-Res)", _badgeIndigoFg, _badgeIndigoBg);
        }

        if (status.RequestedTier == tier
            && status.FallbackReason == VoiceAiFallbackReason.RtfBudgetExceeded
            && status.ActiveTier != tier)
        {
            return ("Standard Fallback", _badgeOrangeFg, _badgeOrangeBg);
        }

        if (tier == VoiceEnhancementTier.Standard
            && _backend is NativeVoiceAiBackend nativeBackend)
        {
            NoiseSuppressionStatusSnapshot ns = nativeBackend.LastNoiseSuppressionStatus;
            if (ns.IsRnnoiseActive)
            {
                return ("RNNoise Active", _badgeGreenFg, _badgeGreenBg);
            }

            if (string.Equals(ns.ActiveBackend, "webrtc", StringComparison.OrdinalIgnoreCase))
            {
                return (ns.DescribeForUi(), _badgeOrangeFg, _badgeOrangeBg);
            }

            if (string.Equals(ns.BypassReason, "music_mode", StringComparison.OrdinalIgnoreCase))
            {
                return ("Bypassed (Hi-Res)", _badgeIndigoFg, _badgeIndigoBg);
            }

            if (string.Equals(ns.BypassReason, "disabled", StringComparison.OrdinalIgnoreCase))
            {
                return ("Disabled", _badgeNeutralFg, _badgeNeutralBg);
            }
        }

        if (tier is VoiceEnhancementTier.Off or VoiceEnhancementTier.Standard)
        {
            return ("Built-in", _badgeNeutralFg, _badgeNeutralBg);
        }

        bool allModelsInstalled = true;
        IReadOnlyList<string> requiredIds = tier.RequiredModelIds();
        for (int i = 0; i < requiredIds.Count; i++)
        {
            if (!statesById.TryGetValue(requiredIds[i], out VoiceModelDownloadState? state)
                || state.Phase != VoiceModelDownloadPhase.Installed)
            {
                allModelsInstalled = false;
                break;
            }
        }

        if (!allModelsInstalled)
        {
            return ("Not Downloaded", _badgeBlueFg, _badgeBlueBg);
        }

        if (tier.RequiresVoiceprint() && !status.Voiceprint.IsEnrolled)
        {
            return ("Voiceprint Required", _badgeOrangeFg, _badgeOrangeBg);
        }

        return ("Ready", _badgeGreenFg, _badgeGreenBg);
    }

    private void UpdateVoiceprintSection(VoiceprintStatus voiceprint)
    {
        if (voiceprint.IsEnrolled)
        {
            string updatedText = voiceprint.EnrolledAt is { } ts
                ? ts.ToLocalTime().ToString("g", CultureInfo.CurrentCulture)
                : "recently";
            VoiceprintSummaryText.Text = string.Create(
                CultureInfo.InvariantCulture,
                $"Enrolled ({voiceprint.CapturedDurationSeconds:F1}s speech) · Updated {updatedText}. Stored on this device only.");
            EnrollVoiceprintButton.Content = "Re-Enroll Voiceprint";
            ClearVoiceprintButton.Visibility = Visibility.Visible;
        }
        else
        {
            VoiceprintSummaryText.Text =
                "Not enrolled · Stored on this device only, never uploaded";
            EnrollVoiceprintButton.Content = "Enroll Voiceprint (5–10s)";
            ClearVoiceprintButton.Visibility = Visibility.Collapsed;
        }
    }

    private void UpdateModelManagerSection(
        IReadOnlyList<VoiceModelEntry> models,
        Dictionary<string, VoiceModelDownloadState> statesById)
    {
        long installedOnDemandBytes = 0;
        ModelRowsPanel.Children.Clear();

        for (int i = 0; i < models.Count; i++)
        {
            VoiceModelEntry model = models[i];
            VoiceModelDownloadState state = statesById.TryGetValue(model.Id, out VoiceModelDownloadState? found)
                ? found
                : VoiceModelDownloadState.NotInstalled(model.Id, model.SizeBytes);

            if (!model.Capabilities.BundledBuiltin && state.Phase == VoiceModelDownloadPhase.Installed)
            {
                installedOnDemandBytes += model.SizeBytes;
            }

            ModelRowsPanel.Children.Add(BuildModelRowElement(model, state));
        }

        CacheUsageText.Text = $"Cache usage: {FormatBytes(installedOnDemandBytes)}";
        ClearCacheButton.IsEnabled = installedOnDemandBytes > 0;
    }

    private Border BuildModelRowElement(VoiceModelEntry model, VoiceModelDownloadState state)
    {
        var container = new StackPanel { Spacing = 6 };

        var headerGrid = new Grid { ColumnSpacing = 10 };
        headerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        headerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var infoStack = new StackPanel { Spacing = 2 };
        infoStack.Children.Add(new TextBlock
        {
            Text = model.DisplayName,
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
        });

        string statusLine = FormatModelStatusLine(model, state);
        infoStack.Children.Add(new TextBlock
        {
            Text = statusLine,
            FontSize = 11,
            FontFamily = new FontFamily("Cascadia Mono, Consolas"),
            Foreground = state.Phase switch
            {
                VoiceModelDownloadPhase.Installed => _badgeGreenFg,
                VoiceModelDownloadPhase.Failed => _badgeRedFg,
                VoiceModelDownloadPhase.Downloading or VoiceModelDownloadPhase.Verifying => _badgeBlueFg,
                _ => _badgeNeutralFg,
            },
            TextWrapping = TextWrapping.Wrap,
        });

        Grid.SetColumn(infoStack, 0);
        headerGrid.Children.Add(infoStack);

        if (!model.Capabilities.BundledBuiltin)
        {
            var actionButton = new Button
            {
                CornerRadius = new CornerRadius(8),
                Padding = new Thickness(10, 4, 10, 4),
                FontSize = 11.5,
                VerticalAlignment = VerticalAlignment.Center,
            };

            switch (state.Phase)
            {
                case VoiceModelDownloadPhase.Queued:
                case VoiceModelDownloadPhase.Downloading:
                case VoiceModelDownloadPhase.Verifying:
                    actionButton.Content = "Cancel";
                    actionButton.Click += (_, _) =>
                    {
                        _backend.CancelDownload(model.Id);
                        RefreshAllVisuals();
                    };
                    break;
                case VoiceModelDownloadPhase.Installed:
                    actionButton.Content = "Delete";
                    actionButton.Click += (_, _) =>
                    {
                        _backend.DeleteModel(model.Id);
                        RefreshAllVisuals();
                    };
                    break;
                case VoiceModelDownloadPhase.Failed:
                    actionButton.Content = "Retry";
                    actionButton.Click += (_, _) => StartModelDownload(model.Id);
                    break;
                default:
                    actionButton.Content = "Download";
                    actionButton.Click += (_, _) => StartModelDownload(model.Id);
                    break;
            }

            Grid.SetColumn(actionButton, 1);
            headerGrid.Children.Add(actionButton);
        }

        container.Children.Add(headerGrid);

        if (state.Phase is VoiceModelDownloadPhase.Queued or VoiceModelDownloadPhase.Downloading or VoiceModelDownloadPhase.Verifying)
        {
            var bar = new ProgressBar
            {
                Minimum = 0,
                Maximum = 100,
                Value = Math.Clamp(state.Progress * 100.0, 0.0, 100.0),
                IsIndeterminate = state.Phase == VoiceModelDownloadPhase.Verifying,
            };
            container.Children.Add(bar);
        }

        return new Border
        {
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(10, 8, 10, 8),
            Background = _rowIdleBg,
            BorderBrush = _rowIdleBorder,
            BorderThickness = new Thickness(1),
            Child = container,
        };
    }

    private async void StartModelDownload(string modelId)
    {
        var progress = new Progress<VoiceModelDownloadState>(_ =>
        {
            if (_dispatcherQueue is { HasThreadAccess: false } dispatcher)
            {
                dispatcher.TryEnqueue(RefreshAllVisuals);
            }
            else
            {
                RefreshAllVisuals();
            }
        });

        try
        {
            await _backend.StartDownloadAsync(modelId, progress);
        }
        catch (Exception)
        {
            // NativeVoiceAiBackend catches and reports sanitized download errors into state.
        }

        RefreshAllVisuals();
    }

    private static string FormatModelStatusLine(VoiceModelEntry model, VoiceModelDownloadState state)
    {
        string sizeText = FormatBytes(model.SizeBytes);
        if (model.Capabilities.BundledBuiltin)
        {
            return $"{sizeText} · Built-in";
        }

        return state.Phase switch
        {
            VoiceModelDownloadPhase.Installed => $"{sizeText} · Ready (SHA-256 Verified)",
            VoiceModelDownloadPhase.Queued => $"{sizeText} · Queued…",
            VoiceModelDownloadPhase.Downloading => string.Create(
                CultureInfo.InvariantCulture,
                $"{FormatBytes(state.BytesDownloaded)} / {FormatBytes(state.TotalBytes > 0 ? state.TotalBytes : model.SizeBytes)} · Downloading {(int)Math.Round(Math.Clamp(state.Progress, 0.0, 1.0) * 100.0)}%"),
            VoiceModelDownloadPhase.Verifying => $"{sizeText} · Verifying SHA-256…",
            VoiceModelDownloadPhase.Failed => string.IsNullOrWhiteSpace(state.ErrorMessage)
                ? $"{sizeText} · Download Failed"
                : $"{sizeText} · Download Failed ({VoiceAiRedaction.SanitizeMessage(state.ErrorMessage)})",
            VoiceModelDownloadPhase.Cancelled => $"{sizeText} · Cancelled",
            _ => $"{sizeText} · Not Downloaded",
        };
    }

    private static string FormatBytes(long bytes)
    {
        if (bytes < 1024)
        {
            return string.Create(CultureInfo.InvariantCulture, $"{Math.Max(0, bytes)} B");
        }

        double kb = bytes / 1024.0;
        if (kb < 1024.0)
        {
            return string.Create(CultureInfo.InvariantCulture, $"{kb:F1} KB");
        }

        double mb = kb / 1024.0;
        if (mb < 1024.0)
        {
            return string.Create(CultureInfo.InvariantCulture, $"{mb:F1} MB");
        }

        return string.Create(CultureInfo.InvariantCulture, $"{mb / 1024.0:F2} GB");
    }
}
