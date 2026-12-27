using System.Globalization;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Mumbo.Windows.Theme;

namespace Mumbo.Windows.Views;

/// <summary>
/// Event arguments for per-user audio flyout actions such as Reset or Open in Mixer.
/// </summary>
public sealed class UserAudioFlyoutEventArgs : EventArgs
{
    public UserAudioFlyoutEventArgs(string participantIdentity, string displayName)
    {
        ParticipantIdentity = participantIdentity;
        DisplayName = displayName;
    }

    public string ParticipantIdentity { get; }

    public string DisplayName { get; }
}

/// <summary>
/// Event arguments raised when the per-user volume slider changes.
/// </summary>
public sealed class UserVolumeChangedEventArgs : EventArgs
{
    public UserVolumeChangedEventArgs(string participantIdentity, double volumePercent)
    {
        ParticipantIdentity = participantIdentity;
        VolumePercent = volumePercent;
    }

    public string ParticipantIdentity { get; }

    public double VolumePercent { get; }

    public double VolumeLinear => VolumePercent / 100.0;
}

/// <summary>
/// Event arguments raised when the per-user Local Mute toggle changes.
/// </summary>
public sealed class UserLocalMuteChangedEventArgs : EventArgs
{
    public UserLocalMuteChangedEventArgs(string participantIdentity, bool isLocalMuted)
    {
        ParticipantIdentity = participantIdentity;
        IsLocalMuted = isLocalMuted;
    }

    public string ParticipantIdentity { get; }

    public bool IsLocalMuted { get; }
}

/// <summary>
/// Compact WinUI 3 <see cref="UserControl"/> suitable for <see cref="Flyout.Content"/>,
/// replicating NeoMumble's per-user audio settings popover:
/// display name header, 0–200% volume slider with 100% magnetic snap and percentage label,
/// Local Mute toggle, Reset to 100% button, and Open in Mixer shortcut.
/// </summary>
public sealed partial class UserAudioSettingsFlyout : UserControl
{
    private const double MinVolumePercent = 0.0;
    private const double MaxVolumePercent = 200.0;
    private const double DefaultVolumePercent = 100.0;
    private const double UnitySnapDeltaPercent = 2.5;

    private static readonly SolidColorBrush BrushAppleOrange = BrushFromArgb(0xFF, 0xFF, 0x9F, 0x0A);
    private static readonly SolidColorBrush BrushAppleRed = BrushFromArgb(0xFF, 0xFF, 0x45, 0x3A);
    private static readonly SolidColorBrush BrushAppleRedTint = BrushFromArgb(0x2B, 0xFF, 0x45, 0x3A);

    private string _participantIdentity = string.Empty;
    private string _displayName = "Participant";
    private double _volumePercent = DefaultVolumePercent;
    private bool _isLocalMuted;
    private bool _isUpdating;
    private readonly LiquidGlassBrush _surfaceGlassBrush;

    public UserAudioSettingsFlyout()
    {
        InitializeComponent();
        _surfaceGlassBrush = LiquidGlassBrush.CreateForChrome(
            LiquidGlassSurfaceRole.OnDemandOverlay,
            ActualTheme);
        FlyoutRootBorder.Background = _surfaceGlassBrush;
        G2CornerClipHelper.ApplyContinuousCornerClip(FlyoutRootBorder, 12.0);
        UpdateVisualState();
        ActualThemeChanged += (_, _) => UpdateVisualState();
    }

    public event EventHandler<UserVolumeChangedEventArgs>? VolumeChanged;

    public event EventHandler<UserLocalMuteChangedEventArgs>? LocalMuteChanged;

    public event EventHandler<UserAudioFlyoutEventArgs>? ResetRequested;

    public event EventHandler<UserAudioFlyoutEventArgs>? OpenInMixerRequested;

    public string ParticipantIdentity => _participantIdentity;

    public string DisplayName => _displayName;

    public double VolumePercent => _volumePercent;

    public double VolumeLinear => _volumePercent / 100.0;

    public bool IsLocalMuted => _isLocalMuted;

    /// <summary>
    /// Configures the flyout for a specific remote participant.
    /// </summary>
    public void Configure(
        string participantIdentity,
        string displayName,
        double volumeLinear = 1.0,
        bool isLocalMuted = false)
    {
        _participantIdentity = participantIdentity ?? string.Empty;
        _displayName = string.IsNullOrWhiteSpace(displayName)
            ? (string.IsNullOrWhiteSpace(_participantIdentity) ? "Participant" : _participantIdentity)
            : displayName;
        _volumePercent = SnapVolumePercent(volumeLinear * 100.0);
        _isLocalMuted = isLocalMuted;

        _isUpdating = true;
        try
        {
            DisplayNameText.Text = _displayName;
            VolumeSlider.Value = _volumePercent;
            LocalMuteToggle.IsOn = _isLocalMuted;
            UpdateVisualState();
        }
        finally
        {
            _isUpdating = false;
        }
    }

    /// <summary>
    /// Convenience overload to configure the flyout directly from a <see cref="ParticipantState"/>.
    /// </summary>
    public void Configure(ParticipantState participant)
    {
        ArgumentNullException.ThrowIfNull(participant);
        Configure(participant.Identity, participant.DisplayName, participant.LocalVolume, participant.IsLocalMuted);
    }

    private void VolumeSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_isUpdating)
        {
            return;
        }

        double snapped = SnapVolumePercent(e.NewValue);
        if (Math.Abs(snapped - _volumePercent) < 0.01)
        {
            return;
        }

        _volumePercent = snapped;
        if (Math.Abs(snapped - e.NewValue) > 0.01)
        {
            _isUpdating = true;
            VolumeSlider.Value = snapped;
            _isUpdating = false;
        }

        UpdateVisualState();
        VolumeChanged?.Invoke(this, new UserVolumeChangedEventArgs(_participantIdentity, _volumePercent));
    }

    private void LocalMuteToggle_Toggled(object sender, RoutedEventArgs e)
    {
        if (_isUpdating)
        {
            return;
        }

        _isLocalMuted = LocalMuteToggle.IsOn;
        UpdateVisualState();
        LocalMuteChanged?.Invoke(this, new UserLocalMuteChangedEventArgs(_participantIdentity, _isLocalMuted));
    }

    private void ResetButton_Click(object sender, RoutedEventArgs e)
    {
        bool volumeChanged = Math.Abs(_volumePercent - DefaultVolumePercent) > 0.01;
        bool muteChanged = _isLocalMuted;

        _volumePercent = DefaultVolumePercent;
        _isLocalMuted = false;

        _isUpdating = true;
        try
        {
            VolumeSlider.Value = DefaultVolumePercent;
            LocalMuteToggle.IsOn = false;
            UpdateVisualState();
        }
        finally
        {
            _isUpdating = false;
        }

        if (volumeChanged)
        {
            VolumeChanged?.Invoke(this, new UserVolumeChangedEventArgs(_participantIdentity, _volumePercent));
        }

        if (muteChanged)
        {
            LocalMuteChanged?.Invoke(this, new UserLocalMuteChangedEventArgs(_participantIdentity, _isLocalMuted));
        }

        ResetRequested?.Invoke(this, new UserAudioFlyoutEventArgs(_participantIdentity, _displayName));
    }

    private void OpenInMixerButton_Click(object sender, RoutedEventArgs e)
    {
        OpenInMixerRequested?.Invoke(this, new UserAudioFlyoutEventArgs(_participantIdentity, _displayName));
    }

    private void UpdateVisualState()
    {
        _surfaceGlassBrush.SetTheme(ActualTheme);
        FlyoutRootBorder.BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
            LiquidGlassSurfaceRole.OnDemandOverlay,
            ActualTheme,
            _surfaceGlassBrush.ActiveTier);

        VolumePercentText.Text = string.Create(CultureInfo.InvariantCulture, $"{Math.Round(_volumePercent):0}%");
        VolumePercentText.Foreground = _volumePercent > DefaultVolumePercent + 0.5
            ? BrushAppleOrange
            : ResolveThemeBrush("FlyoutMutedTextBrush");

        UnitySnapLabel.Visibility = Math.Abs(_volumePercent - DefaultVolumePercent) <= 0.5
            ? Visibility.Visible
            : Visibility.Collapsed;

        LocalMuteIcon.Glyph = _isLocalMuted ? "\uE74F" : "\uE767";
        LocalMuteIcon.Foreground = _isLocalMuted
            ? BrushAppleRed
            : ResolveThemeBrush("FlyoutMutedTextBrush");
        LocalMuteContainer.Background = _isLocalMuted
            ? BrushAppleRedTint
            : ResolveThemeBrush("FlyoutPillBgBrush");
    }

    private Brush ResolveThemeBrush(string resourceKey)
    {
        string themeKey = ActualTheme == ElementTheme.Light ? "Light" : "Dark";
        if (Resources.ThemeDictionaries.TryGetValue(themeKey, out object? dictObj) &&
            dictObj is ResourceDictionary themeDict &&
            themeDict.TryGetValue(resourceKey, out object? themedValue) &&
            themedValue is Brush themedBrush)
        {
            return themedBrush;
        }

        if (Resources.TryGetValue(resourceKey, out object? value) && value is Brush brush)
        {
            return brush;
        }

        return new SolidColorBrush(Colors.Transparent);
    }

    private static double SnapVolumePercent(double rawPercent)
    {
        double clamped = Math.Clamp(rawPercent, MinVolumePercent, MaxVolumePercent);
        return Math.Abs(clamped - DefaultVolumePercent) <= UnitySnapDeltaPercent
            ? DefaultVolumePercent
            : Math.Round(clamped);
    }

    private static SolidColorBrush BrushFromArgb(byte a, byte r, byte g, byte b) =>
        new(global::Windows.UI.Color.FromArgb(a, r, g, b));
}
