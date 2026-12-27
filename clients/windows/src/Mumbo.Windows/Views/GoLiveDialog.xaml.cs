using System.ComponentModel;
using System.Globalization;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Windows.Theme;

namespace Mumbo.Windows.Views;

/// <summary>
/// Two-tab Go Live dialog replicating Apple's <c>GoLiveSheetView.swift</c> (<c>docs/ui-reference/live-stage-whip/</c>).
/// Strictly keeps <c>stream_key</c> and channel passwords in memory only, masks <c>stream_key</c> by default,
/// proactively disables WHIP on E2EE channels, and immediately wipes <see cref="EphemeralWhipSession"/> on close.
/// </summary>
public sealed partial class GoLiveDialog : ContentDialog
{
    private static readonly SolidColorBrush BrushLiveRed = BrushFromArgb(0xFF, 0xEB, 0x38, 0x45);
    private static readonly SolidColorBrush BrushSelectedTabBg = BrushFromArgb(0x38, 0xFF, 0xFF, 0xFF);
    private static readonly SolidColorBrush BrushSelectedTabBorder = BrushFromArgb(0x45, 0xFF, 0xFF, 0xFF);
    private static readonly SolidColorBrush BrushTransparent = new(Colors.Transparent);
    private static readonly SolidColorBrush BrushWhite = new(Colors.White);

    private readonly MumboSessionStore _session;
    private readonly LiquidGlassBrush _dialogGlassBrush;
    private bool _showingWhipTab;
    private bool _isStreamKeyRevealed;
    private bool _isClosed;

    public GoLiveDialog(MumboSessionStore session)
    {
        _session = session ?? throw new ArgumentNullException(nameof(session));
        InitializeComponent();
        _dialogGlassBrush = LiquidGlassBrush.CreateForChrome(
            LiquidGlassSurfaceRole.OnDemandOverlay,
            ActualTheme);
        Background = _dialogGlassBrush;
        BorderThickness = new Thickness(1);
        ApplyDialogGlassTheme();
        ActualThemeChanged += (_, _) => ApplyDialogGlassTheme();

        _session.IsGoLiveDialogOpen = true;
        _session.PropertyChanged += OnSessionPropertyChanged;
        IncludeCursorCheckBox.IsChecked = _session.ScreenShareIncludeCursor;
        RefreshUi();
    }

    private void ApplyDialogGlassTheme()
    {
        _dialogGlassBrush.SetTheme(ActualTheme);
        BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
            LiquidGlassSurfaceRole.OnDemandOverlay,
            ActualTheme,
            _dialogGlassBrush.ActiveTier);
    }

    private void OnSessionPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        if (e.PropertyName is nameof(MumboSessionStore.EphemeralWhipSession)
            or nameof(MumboSessionStore.IsWhipBusy)
            or nameof(MumboSessionStore.WhipError)
            or nameof(MumboSessionStore.IsScreenShareEnabled)
            or nameof(MumboSessionStore.LocalScreenShareError)
            or nameof(MumboSessionStore.LiveStreamsByChannel)
            or nameof(MumboSessionStore.LiveConfigByChannel))
        {
            DispatcherQueue?.TryEnqueue(() =>
            {
                if (!_isClosed)
                {
                    RefreshUi();
                }
            });
        }
    }

    private void RefreshUi()
    {
        if (_isClosed)
        {
            return;
        }

        Channel? channel = _session.ActiveChannel;
        string channelName = channel?.Name ?? "channel";
        ChannelLiveResponse? liveCfg = channel is not null ? _session.GetLiveConfigForChannel(channel.Id) : null;
        bool isE2ee = (channel?.E2eeEnabled ?? false) || (liveCfg?.E2eeEnabled ?? false);
        int activeCount = channel is not null ? _session.GetLiveStreamCountForChannel(channel.Id) : 0;
        int maxCount = liveCfg is { MaxConcurrentStreams: > 0 }
            ? liveCfg.MaxConcurrentStreams
            : LiveStageConstants.MaxConcurrentStreams;

        ChannelSubtitleText.Text = isE2ee
            ? $"Broadcasting to #{channelName} (E2EE)"
            : $"Broadcasting to #{channelName}";
        ActiveCountText.Text = string.Create(CultureInfo.InvariantCulture, $"{activeCount}/{maxCount} active");

        // Tab styling
        QuickSharePanel.Visibility = _showingWhipTab ? Visibility.Collapsed : Visibility.Visible;
        WhipPanel.Visibility = _showingWhipTab ? Visibility.Visible : Visibility.Collapsed;

        QuickShareTabButton.Background = !_showingWhipTab ? BrushSelectedTabBg : BrushTransparent;
        QuickShareTabButton.BorderBrush = !_showingWhipTab ? BrushSelectedTabBorder : BrushTransparent;
        WhipTabButton.Background = _showingWhipTab ? BrushSelectedTabBg : BrushTransparent;
        WhipTabButton.BorderBrush = _showingWhipTab ? BrushSelectedTabBorder : BrushTransparent;

        // Quick Share preset picker & button
        bool is1080 = string.Equals(_session.ScreenSharePreset, LiveStageConstants.Preset1080p60, StringComparison.Ordinal);
        Preset720pButton.Background = !is1080 ? BrushSelectedTabBg : BrushTransparent;
        Preset720pButton.BorderBrush = !is1080 ? BrushSelectedTabBorder : BrushTransparent;
        Preset1080pButton.Background = is1080 ? BrushSelectedTabBg : BrushTransparent;
        Preset1080pButton.BorderBrush = is1080 ? BrushSelectedTabBorder : BrushTransparent;
        PresetDescriptionText.Text = is1080
            ? "Crisp motion (1920×1080 @ 60 fps, up to 6 Mbps)."
            : "Balanced sharpness (1280×720 @ 30 fps, up to 2.5 Mbps).";

        bool isSharing = _session.IsScreenShareEnabled;
        ToggleScreenShareText.Text = isSharing ? "Stop Sharing" : "Start Sharing";
        ToggleScreenShareIcon.Glyph = isSharing ? "\uE71A" : "\uE7F4";
        if (isSharing)
        {
            ToggleScreenShareButton.Background = BrushLiveRed;
            ToggleScreenShareButton.Foreground = BrushWhite;
        }
        else
        {
            ToggleScreenShareButton.ClearValue(BackgroundProperty);
            ToggleScreenShareButton.ClearValue(ForegroundProperty);
        }

        ToggleScreenShareButton.IsEnabled = isSharing || (channel?.AllowScreenShare ?? false);

        if (!string.IsNullOrWhiteSpace(_session.LocalScreenShareError))
        {
            QuickShareErrorText.Text = _session.LocalScreenShareError;
            QuickShareErrorBanner.Visibility = Visibility.Visible;
        }
        else if (channel is { AllowScreenShare: false } && !isSharing)
        {
            QuickShareErrorText.Text = $"#{channelName} does not allow screen sharing.";
            QuickShareErrorBanner.Visibility = Visibility.Visible;
        }
        else
        {
            QuickShareErrorBanner.Visibility = Visibility.Collapsed;
        }

        // WHIP tab
        EphemeralWhipSession? whipSession = _session.EphemeralWhipSession;
        bool hasActiveWhip = whipSession is not null && !whipSession.IsWiped;
        bool isWhipBusy = _session.IsWhipBusy;

        WhipBusyRing.IsActive = isWhipBusy;
        WhipBusyRing.Visibility = isWhipBusy ? Visibility.Visible : Visibility.Collapsed;
        CreateWhipButton.IsEnabled = !isWhipBusy && !isE2ee;
        CreateWhipButtonText.Text = isWhipBusy ? "Creating…" : "Create WHIP Endpoint";
        ResetWhipKeyButton.IsEnabled = !isWhipBusy;
        StopWhipStreamButton.IsEnabled = !isWhipBusy;

        if (isE2ee)
        {
            WhipE2eeDisabledCard.Visibility = Visibility.Visible;
            WhipCreateCard.Visibility = Visibility.Collapsed;
            WhipReadyCard.Visibility = Visibility.Collapsed;
        }
        else
        {
            WhipE2eeDisabledCard.Visibility = Visibility.Collapsed;
            WhipCreateCard.Visibility = hasActiveWhip ? Visibility.Collapsed : Visibility.Visible;
            WhipReadyCard.Visibility = hasActiveWhip ? Visibility.Visible : Visibility.Collapsed;

            if (hasActiveWhip && whipSession is not null)
            {
                WhipReadyPresetText.Text = FormatPresetPill(whipSession.Preset);
                WhipUrlTextBox.Text = whipSession.GetWhipUrl();
                StreamKeyTextBox.Text = _isStreamKeyRevealed
                    ? whipSession.RevealStreamKey()
                    : whipSession.MaskedStreamKey;
                RevealStreamKeyIcon.Glyph = _isStreamKeyRevealed ? "\uED1A" : "\uE7B3";
                AutomationProperties.SetName(
                    RevealStreamKeyButton,
                    _isStreamKeyRevealed ? "Hide stream key" : "Reveal stream key");
                WhipExpiryText.Text = !string.IsNullOrWhiteSpace(whipSession.IdleExpiresAt)
                    ? $"Auto-expires if idle (at {whipSession.IdleExpiresAt})."
                    : "Auto-expires if idle after 15m.";
            }
            else
            {
                WhipUrlTextBox.Text = string.Empty;
                StreamKeyTextBox.Text = string.Empty;
                _isStreamKeyRevealed = false;
            }
        }

        if (!string.IsNullOrWhiteSpace(_session.WhipError))
        {
            WhipErrorText.Text = _session.WhipError;
            WhipErrorBanner.Visibility = Visibility.Visible;
        }
        else
        {
            WhipErrorBanner.Visibility = Visibility.Collapsed;
        }
    }

    private void QuickShareTabButton_Click(object sender, RoutedEventArgs e)
    {
        _showingWhipTab = false;
        RefreshUi();
    }

    private void WhipTabButton_Click(object sender, RoutedEventArgs e)
    {
        _showingWhipTab = true;
        RefreshUi();
    }

    private void SwitchToQuickShareButton_Click(object sender, RoutedEventArgs e)
    {
        _showingWhipTab = false;
        RefreshUi();
    }

    private void Preset720pButton_Click(object sender, RoutedEventArgs e)
    {
        _session.ScreenSharePreset = LiveStageConstants.Preset720p30;
        RefreshUi();
    }

    private void Preset1080pButton_Click(object sender, RoutedEventArgs e)
    {
        _session.ScreenSharePreset = LiveStageConstants.Preset1080p60;
        RefreshUi();
    }

    private void IncludeCursorCheckBox_Changed(object sender, RoutedEventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        _session.ScreenShareIncludeCursor = IncludeCursorCheckBox.IsChecked == true;
    }

    private async void ToggleScreenShareButton_Click(object sender, RoutedEventArgs e)
    {
        bool next = !_session.IsScreenShareEnabled;
        var options = new ScreenSharePresetOptions(
            _session.ScreenSharePreset,
            IncludeCursorCheckBox.IsChecked == true);
        await _session.SetScreenShareEnabledAsync(next, next ? options : null);
        RefreshUi();
    }

    private async void CreateWhipButton_Click(object sender, RoutedEventArgs e)
    {
        string? title = string.IsNullOrWhiteSpace(WhipTitleTextBox.Text)
            ? null
            : WhipTitleTextBox.Text.Trim();
        string preset = SelectedWhipPreset();
        string? password = string.IsNullOrEmpty(WhipPasswordBox.Password)
            ? null
            : WhipPasswordBox.Password;

        _isStreamKeyRevealed = false;
        WhipPasswordBox.Password = string.Empty;
        RefreshUi();

        _ = await _session.CreateWhipIngressAsync(title, preset, password);
        RefreshUi();
    }

    private void RevealStreamKeyButton_Click(object sender, RoutedEventArgs e)
    {
        _isStreamKeyRevealed = !_isStreamKeyRevealed;
        RefreshUi();
    }

    private void CopyWhipUrlButton_Click(object sender, RoutedEventArgs e)
    {
        EphemeralWhipSession? whip = _session.EphemeralWhipSession;
        if (whip is not null && !whip.IsWiped)
        {
            CopyTextToClipboard(whip.GetWhipUrl());
        }
    }

    private void CopyStreamKeyButton_Click(object sender, RoutedEventArgs e)
    {
        EphemeralWhipSession? whip = _session.EphemeralWhipSession;
        if (whip is not null && !whip.IsWiped)
        {
            CopyTextToClipboard(whip.RevealStreamKey());
        }
    }

    private async void ResetWhipKeyButton_Click(object sender, RoutedEventArgs e)
    {
        string? title = string.IsNullOrWhiteSpace(WhipTitleTextBox.Text)
            ? null
            : WhipTitleTextBox.Text.Trim();
        string preset = SelectedWhipPreset();
        _isStreamKeyRevealed = false;
        RefreshUi();

        _ = await _session.ResetWhipIngressAsync(title, preset, password: null);
        RefreshUi();
    }

    private async void StopWhipStreamButton_Click(object sender, RoutedEventArgs e)
    {
        _isStreamKeyRevealed = false;
        await _session.StopWhipIngressAsync();
        RefreshUi();
    }

    private void GoLiveDialog_Closed(ContentDialog sender, ContentDialogClosedEventArgs args)
    {
        _isClosed = true;
        _session.PropertyChanged -= OnSessionPropertyChanged;
        _isStreamKeyRevealed = false;
        WhipPasswordBox.Password = string.Empty;
        WhipUrlTextBox.Text = string.Empty;
        StreamKeyTextBox.Text = string.Empty;
        _session.CloseGoLiveDialog();
    }

    private string SelectedWhipPreset() =>
        (WhipPresetComboBox.SelectedItem as ComboBoxItem)?.Tag as string
        ?? LiveStageConstants.PresetBypass;

    private static string FormatPresetPill(string preset) => preset switch
    {
        LiveStageConstants.Preset720p30 => "720p30",
        LiveStageConstants.Preset1080p60 => "1080p60",
        _ => "Bypass",
    };

    private static void CopyTextToClipboard(string text)
    {
        if (string.IsNullOrEmpty(text))
        {
            return;
        }

        try
        {
            var package = new global::Windows.ApplicationModel.DataTransfer.DataPackage();
            package.SetText(text);
            global::Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(package);
        }
        catch
        {
            // Clipboard access can fail in restricted/headless sessions; ignore gracefully.
        }
    }

    private static SolidColorBrush BrushFromArgb(byte a, byte r, byte g, byte b) =>
        new(global::Windows.UI.Color.FromArgb(a, r, g, b));
}
