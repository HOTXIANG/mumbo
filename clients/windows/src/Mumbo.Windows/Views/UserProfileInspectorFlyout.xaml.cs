using System.Globalization;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Mumbo.Core.Models;
using Mumbo.Windows.Services;
using Mumbo.Windows.Theme;

namespace Mumbo.Windows.Views;

/// <summary>Snapshot describing the user rendered in <see cref="UserProfileInspectorFlyout"/>.</summary>
public sealed record UserProfileInspectorTarget(
    string UserId,
    string DisplayName,
    bool IsSelf = false,
    bool IsTalking = false,
    bool IsPrioritySpeaker = false,
    bool IsMuted = false,
    bool IsDeafened = false,
    double VolumeLinear = 1.0,
    bool IsLocalMuted = false,
    string? AvatarETag = null,
    UserProfile? InitialProfile = null);

/// <summary>
/// WinUI 3 replication of Apple's <c>UserProfileInspectorPopover</c>:
/// 56×56 avatar with initials fallback &amp; speaking ring, display name, @identity,
/// role/status badges, safe scrollable bio (zero WebView / zero raw HTML),
/// per-user audio controls, and moderator Reset User Bio trigger.
/// </summary>
public sealed partial class UserProfileInspectorFlyout : UserControl
{
    private const double UnitySnapDeltaPercent = 2.5;

    private UserProfileInspectorTarget? _target;
    private UserProfile? _profile;
    private double _volumePercent = 100.0;
    private bool _isLocalMuted;
    private bool _isUpdating = true;
    private int _loadGeneration;
    private readonly LiquidGlassBrush _surfaceGlassBrush;

    public UserProfileInspectorFlyout()
    {
        InitializeComponent();
        _surfaceGlassBrush = LiquidGlassBrush.CreateForChrome(
            LiquidGlassSurfaceRole.OnDemandOverlay,
            ActualTheme);
        InspectorRootBorder.Background = _surfaceGlassBrush;
        ApplySurfaceTheme();
        G2CornerClipHelper.ApplyContinuousCornerClip(InspectorRootBorder, 14.0);
        ActualThemeChanged += (_, _) =>
        {
            ApplySurfaceTheme();
            RebuildBadgesAndThemeState();
        };
        _isUpdating = false;
    }

    private void ApplySurfaceTheme()
    {
        _surfaceGlassBrush.SetTheme(ActualTheme);
        InspectorRootBorder.BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
            LiquidGlassSurfaceRole.OnDemandOverlay,
            ActualTheme,
            _surfaceGlassBrush.ActiveTier);
    }

    /// <summary>Async callback to fetch the latest user profile.</summary>
    public Func<string, CancellationToken, Task<UserProfile?>>? LoadProfileAsync { get; set; }

    /// <summary>Async callback to load avatar image bytes (with optional known ETag).</summary>
    public Func<string, string?, CancellationToken, Task<byte[]?>>? LoadAvatarAsync { get; set; }

    /// <summary>Raised when the user adjusts the inline volume slider (0.0 to 2.0).</summary>
    public event EventHandler<UserVolumeChangedEventArgs>? VolumeChanged;

    /// <summary>Raised when the user toggles inline Local Mute.</summary>
    public event EventHandler<UserLocalMuteChangedEventArgs>? LocalMuteChanged;

    /// <summary>Raised when the user clicks Audio Mixer.</summary>
    public event EventHandler<UserAudioFlyoutEventArgs>? OpenInMixerRequested;

    /// <summary>Raised when the user clicks Message.</summary>
    public event EventHandler<UserAudioFlyoutEventArgs>? MessageRequested;

    /// <summary>Raised when the user clicks Reset User Bio… (target userId, displayName).</summary>
    public event EventHandler<UserAudioFlyoutEventArgs>? ResetBioRequested;

    /// <summary>Whether to display the Message button when inspecting another user.</summary>
    public bool ShowMessageAction { get; set; }

    /// <summary>Whether to display the Audio Mixer shortcut when inspecting another user.</summary>
    public bool ShowMixerAction { get; set; } = true;

    /// <summary>Whether to display the Admin/Moderator Reset User Bio trigger when inspecting another user.</summary>
    public bool ShowResetBioAction { get; set; }

    /// <summary>Configures the inspector for the given target and triggers async profile/avatar loading.</summary>
    public void Configure(UserProfileInspectorTarget target)
    {
        ArgumentNullException.ThrowIfNull(target);
        _target = target;
        _profile = target.InitialProfile;
        _volumePercent = SnapVolumePercent(target.VolumeLinear * 100.0);
        _isLocalMuted = target.IsLocalMuted;
        int gen = ++_loadGeneration;

        _isUpdating = true;
        try
        {
            ApplyHeaderAndFallback();
            ResetStatusText.Visibility = Visibility.Collapsed;
            ResetStatusText.Text = string.Empty;

            AudioSection.Visibility = target.IsSelf ? Visibility.Collapsed : Visibility.Visible;
            VolumeSlider.Value = _volumePercent;
            LocalMuteToggle.IsOn = _isLocalMuted;
            UpdateVolumeAndMuteVisuals();

            bool showMessage = !target.IsSelf && ShowMessageAction;
            bool showMixer = !target.IsSelf && ShowMixerAction;
            bool showReset = !target.IsSelf && ShowResetBioAction;
            MessageButton.Visibility = showMessage ? Visibility.Visible : Visibility.Collapsed;
            OpenInMixerButton.Visibility = showMixer ? Visibility.Visible : Visibility.Collapsed;
            ResetBioButton.Visibility = showReset ? Visibility.Visible : Visibility.Collapsed;
            ActionsSection.Visibility = (showMessage || showMixer || showReset)
                ? Visibility.Visible
                : Visibility.Collapsed;

            RenderBioFromCurrentProfile(isLoading: _profile is null && LoadProfileAsync is not null, errorMessage: null);
        }
        finally
        {
            _isUpdating = false;
        }

        _ = LoadProfileAndAvatarAsync(gen, target);
    }

    /// <summary>Updates the displayed profile after an external mutation (for example, admin bio reset).</summary>
    public void ApplyUpdatedProfile(UserProfile profile, string? statusNotice = null)
    {
        ArgumentNullException.ThrowIfNull(profile);
        _profile = profile;
        ApplyHeaderAndFallback();
        RenderBioFromCurrentProfile(isLoading: false, errorMessage: null);

        if (!string.IsNullOrWhiteSpace(statusNotice))
        {
            ResetStatusText.Text = statusNotice;
            ResetStatusText.Visibility = Visibility.Visible;
        }
    }

    private async Task LoadProfileAndAvatarAsync(int generation, UserProfileInspectorTarget target)
    {
        string? initialETag = UserProfileValidation.FormatStrongETag(_profile?.AvatarETag)
            ?? UserProfileValidation.FormatStrongETag(target.AvatarETag);
        _ = LoadAvatarInternalAsync(generation, target.UserId, initialETag);

        if (LoadProfileAsync is null)
        {
            return;
        }

        try
        {
            UserProfile? loaded = await LoadProfileAsync(target.UserId, CancellationToken.None);
            if (generation != _loadGeneration)
            {
                return;
            }

            if (loaded is not null)
            {
                _profile = loaded;
                ApplyHeaderAndFallback();
                RenderBioFromCurrentProfile(isLoading: false, errorMessage: null);

                string? refreshedETag = UserProfileValidation.FormatStrongETag(loaded.AvatarETag);
                if (!string.Equals(refreshedETag, initialETag, StringComparison.OrdinalIgnoreCase))
                {
                    _ = LoadAvatarInternalAsync(generation, target.UserId, refreshedETag);
                }
            }
            else if (_profile is null)
            {
                RenderBioFromCurrentProfile(isLoading: false, errorMessage: null);
            }
        }
        catch (Exception ex)
        {
            if (generation != _loadGeneration)
            {
                return;
            }

            if (_profile is null)
            {
                RenderBioFromCurrentProfile(isLoading: false, errorMessage: ex.Message);
            }
        }
    }

    private async Task LoadAvatarInternalAsync(int generation, string userId, string? knownETag)
    {
        if (LoadAvatarAsync is null)
        {
            return;
        }

        try
        {
            byte[]? bytes = await LoadAvatarAsync(userId, knownETag, CancellationToken.None);
            if (generation != _loadGeneration)
            {
                return;
            }

            if (bytes is not { Length: > 0 })
            {
                AvatarImageEllipse.Visibility = Visibility.Collapsed;
                AvatarFallbackCircle.Visibility = Visibility.Visible;
                return;
            }

            BitmapImage bitmap = await WindowsImageCompressor.DecodeBitmapImageAsync(bytes);
            if (generation != _loadGeneration)
            {
                return;
            }

            AvatarImageEllipse.Fill = new ImageBrush
            {
                ImageSource = bitmap,
                Stretch = Stretch.UniformToFill,
            };
            AvatarImageEllipse.Visibility = Visibility.Visible;
            AvatarFallbackCircle.Visibility = Visibility.Collapsed;
        }
        catch
        {
            if (generation == _loadGeneration)
            {
                AvatarImageEllipse.Visibility = Visibility.Collapsed;
                AvatarFallbackCircle.Visibility = Visibility.Visible;
            }
        }
    }

    private void ApplyHeaderAndFallback()
    {
        if (_target is null)
        {
            return;
        }

        string effectiveName = !string.IsNullOrWhiteSpace(_profile?.DisplayName)
            ? _profile.DisplayName!.Trim()
            : (!string.IsNullOrWhiteSpace(_target.DisplayName) ? _target.DisplayName.Trim() : _target.UserId);

        DisplayNameText.Text = effectiveName;
        IdentityText.Text = $"@{_target.UserId}";
        AutomationProperties.SetName(AvatarFallbackCircle, $"{effectiveName} avatar");
        AutomationProperties.SetName(AvatarImageEllipse, $"{effectiveName} avatar");
        AutomationProperties.SetName(ResetBioButton, $"Reset bio for {effectiveName}");

        (byte r, byte g, byte b) = AvatarFallbackStyle.GetColorForSeed(_target.UserId.Length > 0 ? _target.UserId : effectiveName);
        AvatarFallbackCircle.Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, r, g, b));
        AvatarInitialsText.Text = UserProfileValidation.GetInitials(effectiveName, _target.UserId);
        SpeakingRing.Visibility = _target.IsTalking ? Visibility.Visible : Visibility.Collapsed;

        RebuildBadgesAndThemeState();
    }

    private void RebuildBadgesAndThemeState()
    {
        BadgesPanel.Children.Clear();
        if (_target is null)
        {
            return;
        }

        if (_target.IsSelf)
        {
            BadgesPanel.Children.Add(CreateBadgePill(
                "You",
                ResolveBrush("InspectorCyanTextBrush"),
                ResolveBrush("InspectorCyanBgBrush")));
        }

        if (_target.IsPrioritySpeaker)
        {
            BadgesPanel.Children.Add(CreateBadgePill(
                "Priority",
                ResolveBrush("InspectorYellowTextBrush"),
                ResolveBrush("InspectorYellowBgBrush")));
        }

        if (_target.IsDeafened)
        {
            BadgesPanel.Children.Add(CreateBadgePill(
                "Deafened",
                ResolveBrush("InspectorRedTextBrush"),
                ResolveBrush("InspectorRedBgBrush")));
        }
        else if (_target.IsMuted)
        {
            BadgesPanel.Children.Add(CreateBadgePill(
                "Muted",
                ResolveBrush("InspectorYellowTextBrush"),
                ResolveBrush("InspectorYellowBgBrush")));
        }

        BadgesPanel.Visibility = BadgesPanel.Children.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void RenderBioFromCurrentProfile(bool isLoading, string? errorMessage)
    {
        BioLoadingPanel.Visibility = isLoading ? Visibility.Visible : Visibility.Collapsed;
        BioLoadingRing.IsActive = isLoading;

        if (isLoading)
        {
            BioErrorPanel.Visibility = Visibility.Collapsed;
            BioContentContainer.Visibility = Visibility.Collapsed;
            BioEmptyText.Visibility = Visibility.Collapsed;
            return;
        }

        if (!string.IsNullOrWhiteSpace(errorMessage))
        {
            BioErrorText.Text = errorMessage;
            BioErrorPanel.Visibility = Visibility.Visible;
            BioContentContainer.Visibility = Visibility.Collapsed;
            BioEmptyText.Visibility = Visibility.Collapsed;
            return;
        }

        BioErrorPanel.Visibility = Visibility.Collapsed;
        string bio = (_profile?.Bio ?? string.Empty).Trim();
        if (bio.Length == 0)
        {
            BioContentContainer.Visibility = Visibility.Collapsed;
            BioEmptyText.Visibility = Visibility.Visible;
            return;
        }

        BioRichText.Blocks.Clear();
        var paragraph = new Paragraph();
        foreach ((string text, Uri? safeLink) in UserProfileValidation.SplitBioSegments(bio))
        {
            if (safeLink is not null)
            {
                var link = new Hyperlink { NavigateUri = safeLink };
                link.Inlines.Add(new Run { Text = text });
                paragraph.Inlines.Add(link);
            }
            else
            {
                paragraph.Inlines.Add(new Run { Text = text });
            }
        }

        BioRichText.Blocks.Add(paragraph);
        BioContentContainer.Visibility = Visibility.Visible;
        BioEmptyText.Visibility = Visibility.Collapsed;
    }

    private void UpdateVolumeAndMuteVisuals()
    {
        VolumePercentText.Text = string.Create(CultureInfo.InvariantCulture, $"{Math.Round(_volumePercent):0}%");
        VolumePercentText.Foreground = _volumePercent > 100.5
            ? new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x9F, 0x0A))
            : ResolveBrush("InspectorMutedTextBrush");

        MuteIcon.Glyph = _isLocalMuted ? "\uE74F" : "\uE767";
        MuteIcon.Foreground = _isLocalMuted
            ? ResolveBrush("InspectorRedTextBrush")
            : ResolveBrush("InspectorMutedTextBrush");
    }

    private void VolumeSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_isUpdating || _target is null)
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

        UpdateVolumeAndMuteVisuals();
        VolumeChanged?.Invoke(this, new UserVolumeChangedEventArgs(_target.UserId, _volumePercent));
    }

    private void LocalMuteToggle_Toggled(object sender, RoutedEventArgs e)
    {
        if (_isUpdating || _target is null)
        {
            return;
        }

        _isLocalMuted = LocalMuteToggle.IsOn;
        UpdateVolumeAndMuteVisuals();
        LocalMuteChanged?.Invoke(this, new UserLocalMuteChangedEventArgs(_target.UserId, _isLocalMuted));
    }

    private void RetryProfileButton_Click(object sender, RoutedEventArgs e)
    {
        if (_target is null)
        {
            return;
        }

        int gen = ++_loadGeneration;
        RenderBioFromCurrentProfile(isLoading: true, errorMessage: null);
        _ = LoadProfileAndAvatarAsync(gen, _target);
    }

    private void MessageButton_Click(object sender, RoutedEventArgs e)
    {
        if (_target is null)
        {
            return;
        }

        MessageRequested?.Invoke(this, new UserAudioFlyoutEventArgs(_target.UserId, DisplayNameText.Text));
    }

    private void OpenInMixerButton_Click(object sender, RoutedEventArgs e)
    {
        if (_target is null)
        {
            return;
        }

        OpenInMixerRequested?.Invoke(this, new UserAudioFlyoutEventArgs(_target.UserId, DisplayNameText.Text));
    }

    private void ResetBioButton_Click(object sender, RoutedEventArgs e)
    {
        if (_target is null)
        {
            return;
        }

        ResetBioRequested?.Invoke(this, new UserAudioFlyoutEventArgs(_target.UserId, DisplayNameText.Text));
    }

    private static Border CreateBadgePill(string text, Brush foreground, Brush background) =>
        new()
        {
            CornerRadius = new CornerRadius(999),
            Padding = new Thickness(6, 1, 6, 2),
            Background = background,
            Child = new TextBlock
            {
                Text = text,
                FontSize = 10,
                FontWeight = FontWeights.SemiBold,
                Foreground = foreground,
            },
        };

    private Brush ResolveBrush(string resourceKey)
    {
        string themeKey = ActualTheme == ElementTheme.Light ? "Light" : "Dark";
        if (Resources.ThemeDictionaries.TryGetValue(themeKey, out object? dictObj)
            && dictObj is ResourceDictionary dict
            && dict.TryGetValue(resourceKey, out object? themedValue)
            && themedValue is Brush themedBrush)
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
        double clamped = Math.Clamp(rawPercent, 0.0, 200.0);
        return Math.Abs(clamped - 100.0) <= UnitySnapDeltaPercent ? 100.0 : Math.Round(clamped);
    }
}
