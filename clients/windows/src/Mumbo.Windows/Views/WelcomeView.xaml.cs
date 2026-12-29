using System.Globalization;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Windows.Services;
using Mumbo.Windows.Theme;
using Color = global::Windows.UI.Color;
using VirtualKey = global::Windows.System.VirtualKey;

namespace Mumbo.Windows.Views;

/// <summary>
/// Payload raised when the user submits the Quick-Connect card in <see cref="WelcomeView"/>.
/// Redacts <see cref="Password"/> in <see cref="ToString"/>.
/// </summary>
public sealed record QuickConnectRequest(
    string BaseUrl,
    string DisplayName,
    string Identity,
    string AuthMode = BookmarkAuthModes.Guest,
    string? Username = null,
    string? Password = null,
    bool? RememberPassword = null)
{
    public override string ToString() =>
        $"QuickConnectRequest(BaseUrl={BaseUrl}, DisplayName={DisplayName}, AuthMode={AuthMode}, Password={(Password is null ? "(none)" : "[REDACTED]")}, RememberPassword={RememberPassword})";
}

/// <summary>
/// View-state descriptor for a favourite or recent server glass card in <see cref="WelcomeView"/>.
/// </summary>
public sealed record WelcomeServerItem(
    ServerBookmark Bookmark,
    long? LatencyMs = null,
    int? UserCount = null,
    int? MaxUsers = null,
    string? DefaultChannel = null,
    bool PingFailed = false);

/// <summary>
/// Apple/NeoMumble-inspired Welcome screen replicating <c>WelcomeView.swift</c> and
/// <c>FavouriteServerListView.swift</c> in WinUI 3 with responsive wide/narrow layout,
/// section navigation, glass server cards with RTT badges, quick-connect form,
/// and VAD onboarding / Preferences shortcuts.
/// </summary>
public sealed partial class WelcomeView : UserControl
{
    // Apple HIG semantic palette (Dark / Light)
    private static readonly SolidColorBrush GreenDark = new(Color.FromArgb(0xFF, 0x30, 0xD1, 0x58));
    private static readonly SolidColorBrush GreenLight = new(Color.FromArgb(0xFF, 0x13, 0xBA, 0x39));
    private static readonly SolidColorBrush YellowDark = new(Color.FromArgb(0xFF, 0xFF, 0xD6, 0x0A));
    private static readonly SolidColorBrush YellowLight = new(Color.FromArgb(0xFF, 0xFF, 0xCC, 0x00));
    private static readonly SolidColorBrush RedDark = new(Color.FromArgb(0xFF, 0xFF, 0x45, 0x3A));
    private static readonly SolidColorBrush RedLight = new(Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30));
    private static readonly SolidColorBrush BlueDark = new(Color.FromArgb(0xFF, 0x0A, 0x84, 0xFF));
    private static readonly SolidColorBrush BlueLight = new(Color.FromArgb(0xFF, 0x00, 0x7A, 0xFF));
    private static readonly SolidColorBrush SystemGray = new(Color.FromArgb(0xFF, 0x8E, 0x8E, 0x93));

    // Recalibrated Welcome surfaces matching focused macOS 27.3.1 #942 captures (aud-1 screen 1).
    private static readonly SolidColorBrush LightSidebarBg = new(Color.FromArgb(0xFF, 0xED, 0xED, 0xED));
    private static readonly SolidColorBrush DarkSidebarBg = new(Color.FromArgb(0xFF, 0x26, 0x26, 0x27));
    private static readonly SolidColorBrush LightDetailBg = new(Color.FromArgb(0xFF, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush DarkDetailBg = new(Color.FromArgb(0xFF, 0x1E, 0x1E, 0x1E));
    private static readonly SolidColorBrush LightCardBg = new(Color.FromArgb(0xFF, 0xFD, 0xFD, 0xFD));
    private static readonly SolidColorBrush DarkCardBg = new(Color.FromArgb(0xFF, 0x3C, 0x3D, 0x3C));
    private static readonly SolidColorBrush LightRowBg = new(Color.FromArgb(0xFF, 0xE5, 0xE5, 0xEA));
    private static readonly SolidColorBrush DarkSubtleBg = new(Color.FromArgb(0xFF, 0x2F, 0x30, 0x2F));
    private static readonly SolidColorBrush LightSelectedNavBg = new(Color.FromArgb(0x1A, 0x00, 0x00, 0x00));
    private static readonly SolidColorBrush DarkSelectedNavBg = new(Color.FromArgb(0x24, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush TransparentBrush = new(Microsoft.UI.Colors.Transparent);

    // Online user count pill tokens (flat scroll-safe tints matching Apple welcome-server-status spec).
    private static readonly SolidColorBrush DarkUserPillBg = new(Color.FromArgb(0x1A, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush LightUserPillBg = new(Color.FromArgb(0x1A, 0x00, 0x00, 0x00));
    private static readonly SolidColorBrush DarkUserPillFg = new(Color.FromArgb(0xB3, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush LightUserPillFg = new(Color.FromArgb(0x99, 0x00, 0x00, 0x00));
    private static readonly SolidColorBrush DarkUserPillFullBg = new(Color.FromArgb(0x24, 0xFF, 0x45, 0x3A));
    private static readonly SolidColorBrush LightUserPillFullBg = new(Color.FromArgb(0x24, 0xFF, 0x3B, 0x30));

    private readonly List<WelcomeServerItem> _favourites = [];
    private readonly List<WelcomeServerItem> _recents = [];
    private readonly Dictionary<string, List<Action<WelcomeServerItem>>> _favouritePingVisuals = new(StringComparer.Ordinal);
    private readonly Dictionary<string, List<Action<WelcomeServerItem>>> _recentPingVisuals = new(StringComparer.Ordinal);
    private readonly Dictionary<string, ResolvedIdentitySummary> _savedIdentitiesByUrl = new(StringComparer.Ordinal);
    private readonly HashSet<string> _rememberedPasswordUrls = new(StringComparer.Ordinal);
    private ResolvedIdentitySummary? _primarySavedIdentity;
    private bool _quickIsAccountMode;
    private bool _sectionSeeded;
    private bool _isBusy;
    private bool _sidebarHidden;
    private bool _isWindowActive = true;
    private readonly LiquidGlassBrush _favouriteActionsGlassBrush;
    private readonly LiquidGlassBrush _hideSidebarGlassBrush;
    private readonly LiquidGlassBrush _showSidebarGlassBrush;
    private string? _quickProbeUrl;
    private long? _quickLatencyMs;
    private bool _quickPingFailed;
    private bool _quickIsProbing;
    private int? _quickActiveUsers;
    private int? _quickMaxUsers;

    public WelcomeView()
    {
        InitializeComponent();

        _favouriteActionsGlassBrush = LiquidGlassBrush.CreateForChrome(
            LiquidGlassSurfaceRole.StaticChrome, ActualTheme, isWindowActive: _isWindowActive);
        _hideSidebarGlassBrush = LiquidGlassBrush.CreateForChrome(
            LiquidGlassSurfaceRole.StaticChrome, ActualTheme, isWindowActive: _isWindowActive);
        _showSidebarGlassBrush = LiquidGlassBrush.CreateForChrome(
            LiquidGlassSurfaceRole.StaticChrome, ActualTheme, isWindowActive: _isWindowActive);
        FavouriteActions.Background = _favouriteActionsGlassBrush;
        HideSidebarButton.Background = _hideSidebarGlassBrush;
        ShowSidebarButton.Background = _showSidebarGlassBrush;
        G2CornerClipHelper.ApplyContinuousCornerClip(FavouriteActions, 18.0);
        G2CornerClipHelper.ApplyContinuousCornerClip(HideSidebarButton, 18.0);
        G2CornerClipHelper.ApplyContinuousCornerClip(ShowSidebarButton, 18.0);

        QuickConnectUsernameBox.Text = Environment.UserName;
        ApplyLocalizationCopy();
        ApplyQuickConnectModeUi();
        SizeChanged += OnWelcomeViewSizeChanged;
        ActualThemeChanged += OnActualThemeChanged;
        Unloaded += OnWelcomeViewUnloaded;

        ApplyThemeBrushes();
        ApplyResponsiveLayout(ActualWidth);
        SelectSection(1);
        RebuildFavouriteCards();
        RebuildRecentCards();
    }

    /// <summary>Updates active vs. inactive window chrome state for Welcome toolbar capsules and cards.</summary>
    public void SetWindowActive(bool isWindowActive)
    {
        if (_isWindowActive == isWindowActive)
        {
            return;
        }

        _isWindowActive = isWindowActive;
        ApplyThemeBrushes();
        RebuildFavouriteCards();
        RebuildRecentCards();
    }

    private void OnWelcomeViewUnloaded(object sender, RoutedEventArgs e)
    {
        QuickConnectPasswordBox.Password = string.Empty;
        G2CornerClipHelper.DetachContinuousCornerClip(FavouriteActions);
        G2CornerClipHelper.DetachContinuousCornerClip(HideSidebarButton);
        G2CornerClipHelper.DetachContinuousCornerClip(ShowSidebarButton);
    }

    private void ApplyLocalizationCopy()
    {
        QuickModeGuestButton.Content = AccountAuthLocalization.Get("AuthModeGuest");
        QuickModeAccountButton.Content = AccountAuthLocalization.Get("AuthModeAccount");
        QuickConnectAccountUsernameLabel.Text = AccountAuthLocalization.Get("AuthUsername");
        QuickConnectPasswordLabel.Text = AccountAuthLocalization.Get("AuthPassword");
        QuickConnectAccountDisplayNameLabel.Text = AccountAuthLocalization.Get("AuthDisplayNameOptional");
        QuickConnectRememberPasswordCheckBox.Content = AccountAuthLocalization.Get("AuthRememberAccountPassword");
        QuickConnectPasswordNoteText.Text = AccountAuthLocalization.Get("AuthPasswordStorageNote");
        WelcomeIdentitySignOutButton.Content = AccountAuthLocalization.Get("AuthSignOutAndClear");
        AutomationProperties.SetName(QuickModeGuestButton, AccountAuthLocalization.Get("AuthModeGuest"));
        AutomationProperties.SetName(QuickModeAccountButton, AccountAuthLocalization.Get("AuthModeAccount"));
        AutomationProperties.SetName(WelcomeIdentitySignOutButton, AccountAuthLocalization.Get("AuthSignOutAndClear"));
        AutomationProperties.SetName(WelcomeFooterSignOutButton, AccountAuthLocalization.Get("AuthSignOutAndClear"));
        ToolTipService.SetToolTip(WelcomeFooterSignOutButton, AccountAuthLocalization.Get("AuthSignOutAndClear"));
        UpdateSavedIdentityChrome();
    }

    /// <summary>Updates hydrated secret-free saved identity badges and footer state without prompts or secrets.</summary>
    public void SetSavedIdentities(
        IEnumerable<ResolvedIdentitySummary> summaries,
        IEnumerable<string>? rememberedPasswordUrls = null)
    {
        ArgumentNullException.ThrowIfNull(summaries);
        _savedIdentitiesByUrl.Clear();
        _primarySavedIdentity = null;
        foreach (ResolvedIdentitySummary summary in summaries)
        {
            if (!string.IsNullOrWhiteSpace(summary.CanonicalServerUrl))
            {
                _savedIdentitiesByUrl[summary.CanonicalServerUrl] = summary;
            }

            if (_primarySavedIdentity is null && summary.IsSignedInAccount)
            {
                _primarySavedIdentity = summary;
            }
        }

        _rememberedPasswordUrls.Clear();
        if (rememberedPasswordUrls is not null)
        {
            foreach (string url in rememberedPasswordUrls)
            {
                if (ServerUrlNormalizer.TryCredentialScopeKey(url, out string canonical))
                {
                    _rememberedPasswordUrls.Add(canonical);
                }
            }
        }

        UpdateSavedIdentityChrome();
        RebuildFavouriteCards();
        RebuildRecentCards();
    }

    private void UpdateSavedIdentityChrome()
    {
        bool isLight = ActualTheme == ElementTheme.Light;
        ResolvedIdentitySummary? primary = _primarySavedIdentity;
        if (primary is null)
        {
            WelcomeFooterIdentityIcon.Glyph = "\uE77B";
            WelcomeFooterIdentityIcon.Foreground = SystemGray;
            WelcomeFooterIdentityText.Text = AccountAuthLocalization.Get("AuthNotSignedIn");
            WelcomeFooterIdentityTypeText.Visibility = Visibility.Collapsed;
            WelcomeFooterSignOutButton.Visibility = Visibility.Collapsed;
            WelcomeIdentitySummaryCard.Visibility = Visibility.Collapsed;
            return;
        }

        WelcomeFooterIdentityIcon.Glyph = primary.IsCredentialStoreLocked ? "\uE72E" : "\uEA18";
        WelcomeFooterIdentityIcon.Foreground = primary.IsCredentialStoreLocked
            ? new SolidColorBrush(Color.FromArgb(0xFF, 0xFF, 0x95, 0x00))
            : (isLight ? BlueLight : BlueDark);
        WelcomeFooterIdentityText.Text = primary.PreferredDisplayLabel;
        WelcomeFooterIdentityTypeText.Text = primary.IdentityTypeLabel;
        WelcomeFooterIdentityTypeText.Visibility = Visibility.Visible;
        WelcomeFooterSignOutButton.Visibility = Visibility.Visible;

        WelcomeIdentityTitleText.Text = primary.PreferredDisplayLabel;
        string? handle = primary.PreferredHandle;
        if (handle is not null && !string.Equals(handle, primary.PreferredDisplayLabel, StringComparison.OrdinalIgnoreCase))
        {
            WelcomeIdentityHandleText.Text = $"@{handle}";
            WelcomeIdentityHandleText.Visibility = Visibility.Visible;
        }
        else
        {
            WelcomeIdentityHandleText.Visibility = Visibility.Collapsed;
        }

        bool hasSavedPassword = _rememberedPasswordUrls.Contains(primary.CanonicalServerUrl);
        WelcomeIdentityMetaText.Text = hasSavedPassword
            ? $"{primary.IdentityTypeLabel} · {primary.CanonicalServerUrl} · {AccountAuthLocalization.Get("AuthSavedInVault")}"
            : $"{primary.IdentityTypeLabel} · {primary.CanonicalServerUrl}";
        WelcomeIdentitySummaryCard.Visibility = Visibility.Visible;
    }

    /// <summary>Raised when the user clicks Connect on a saved or recent server card.</summary>
    public event EventHandler<ServerBookmark>? ConnectServerRequested;

    /// <summary>Raised when the user submits the Quick-Connect form with a valid URL.</summary>
    public event EventHandler<QuickConnectRequest>? QuickConnectRequested;

    /// <summary>Raised when the user requests to add a new favourite server.</summary>
    public event EventHandler? AddFavouriteRequested;

    /// <summary>Raised when the user asks to measure the saved, recent, and Quick Connect servers again.</summary>
    public event EventHandler? RefreshPingRequested;

    /// <summary>Raised when the Quick Connect Server URL input text changes.</summary>
    public event EventHandler<string>? QuickConnectUrlChanged;

    /// <summary>Raised when the user requests to edit an existing favourite server.</summary>
    public event EventHandler<ServerBookmark>? EditFavouriteRequested;

    /// <summary>Raised when the user requests to delete an existing favourite server.</summary>
    public event EventHandler<ServerBookmark>? DeleteFavouriteRequested;

    /// <summary>Raised when the user requests to remove a recent connection entry.</summary>
    public event EventHandler<ServerBookmark>? DeleteRecentRequested;

    /// <summary>Raised when the user clicks the VAD Mic Setup button.</summary>
    public event EventHandler? LaunchVadOnboardingRequested;

    /// <summary>Raised when the user clicks the Preferences button.</summary>
    public event EventHandler? OpenPreferencesRequested;

    /// <summary>Raised when the user clicks Sign Out &amp; Clear Credentials on a saved account row or summary card.</summary>
    public event EventHandler<ResolvedIdentitySummary>? SignOutRequested;

    /// <summary>Current Quick-Connect Server URL text.</summary>
    public string QuickConnectUrl
    {
        get => QuickConnectUrlBox.Text;
        set => QuickConnectUrlBox.Text = value ?? string.Empty;
    }

    /// <summary>Current Quick-Connect Username / Display Name text.</summary>
    public string QuickConnectUsername
    {
        get => QuickConnectUsernameBox.Text;
        set => QuickConnectUsernameBox.Text = value ?? string.Empty;
    }

    /// <summary>Indicates whether a connection attempt is in progress.</summary>
    public bool IsBusy
    {
        get => _isBusy;
        set => SetBusy(value);
    }

    /// <summary>Seeds the Quick-Connect inputs without triggering an error state.</summary>
    public void SetQuickConnectDefaults(string? baseUrl, string? displayName)
    {
        if (!string.IsNullOrWhiteSpace(baseUrl))
        {
            QuickConnectUrlBox.Text = baseUrl.Trim();
        }

        if (!string.IsNullOrWhiteSpace(displayName))
        {
            QuickConnectUsernameBox.Text = displayName.Trim();
        }
    }

    /// <summary>Updates the busy/connecting state of the Quick-Connect controls.</summary>
    public void SetBusy(bool isBusy, string? buttonLabel = null)
    {
        if (_isBusy != isBusy)
        {
            _isBusy = isBusy;
            RebuildFavouriteCards();
            RebuildRecentCards();
        }

        QuickConnectButton.IsEnabled = !isBusy;
        QuickConnectUrlBox.IsEnabled = !isBusy;
        QuickConnectUsernameBox.IsEnabled = !isBusy;
        QuickModeGuestButton.IsEnabled = !isBusy;
        QuickModeAccountButton.IsEnabled = !isBusy;
        QuickConnectAccountUsernameBox.IsEnabled = !isBusy;
        QuickConnectPasswordBox.IsEnabled = !isBusy;
        QuickConnectAccountDisplayNameBox.IsEnabled = !isBusy;
        QuickConnectRememberPasswordCheckBox.IsEnabled = !isBusy;
        WelcomeIdentitySignOutButton.IsEnabled = !isBusy;
        WelcomeFooterSignOutButton.IsEnabled = !isBusy;
        QuickConnectProgress.IsActive = isBusy;
        QuickConnectProgress.Visibility = isBusy ? Visibility.Visible : Visibility.Collapsed;
        QuickConnectIcon.Visibility = isBusy ? Visibility.Collapsed : Visibility.Visible;
        QuickConnectButtonText.Text = string.IsNullOrWhiteSpace(buttonLabel)
            ? (isBusy ? "Connecting..." : "Connect")
            : buttonLabel;
    }

    /// <summary>Displays an inline validation or connection error banner in the Quick-Connect card.</summary>
    public void ShowError(string? message)
    {
        if (string.IsNullOrWhiteSpace(message))
        {
            ClearError();
            return;
        }

        ErrorBannerText.Text = message.Trim();
        ErrorBanner.Visibility = Visibility.Visible;
        DetailScroll.ChangeView(null, 0, null, true);
    }

    /// <summary>Clears and hides the inline error banner.</summary>
    public void ClearError()
    {
        ErrorBannerText.Text = string.Empty;
        ErrorBanner.Visibility = Visibility.Collapsed;
    }

    /// <summary>Replaces the favourite server cards from plain <see cref="ServerBookmark"/> models.</summary>
    public void SetFavouriteServers(IEnumerable<ServerBookmark> bookmarks)
    {
        ArgumentNullException.ThrowIfNull(bookmarks);
        SetFavouriteServers(bookmarks.Select(b => new WelcomeServerItem(b)));
    }

    /// <summary>Replaces the favourite server cards with rich latency/user metadata.</summary>
    public void SetFavouriteServers(IEnumerable<WelcomeServerItem> items)
    {
        ArgumentNullException.ThrowIfNull(items);
        _favourites.Clear();
        _favourites.AddRange(items);
        if (!_sectionSeeded)
        {
            SelectSection(_favourites.Count > 0 ? 0 : 1);
            _sectionSeeded = true;
        }
        RebuildFavouriteCards();
    }

    /// <summary>Returns the validated canonical Quick Connect URL, or null when empty or invalid.</summary>
    public string? GetValidatedQuickConnectUrl()
    {
        if (!FavouriteServerDialog.TryValidateServerUrl(QuickConnectUrlBox.Text, out string normalizedUrl, out _))
        {
            return null;
        }

        return ServerLatencyBoard.TryNormalizeProbeBaseUrl(normalizedUrl, out string? canonicalUrl)
            ? canonicalUrl
            : null;
    }

    /// <summary>Updates the ping and optional online user count of one saved server in place.</summary>
    public void UpdateServerPing(
        string bookmarkId,
        long? latencyMs,
        bool pingFailed,
        int? activeUsers = null,
        int? maxUsers = null,
        bool preserveUserCounts = false)
    {
        int index = _favourites.FindIndex(i => string.Equals(i.Bookmark.Id, bookmarkId, StringComparison.Ordinal));
        if (index < 0)
        {
            return;
        }

        WelcomeServerItem existing = _favourites[index];
        bool keepCounts = preserveUserCounts && !pingFailed && activeUsers is null && maxUsers is null;
        WelcomeServerItem item = existing with
        {
            LatencyMs = latencyMs,
            PingFailed = pingFailed,
            UserCount = pingFailed ? null : (keepCounts ? existing.UserCount : activeUsers),
            MaxUsers = pingFailed ? null : (keepCounts ? existing.MaxUsers : maxUsers),
        };
        _favourites[index] = item;
        if (_favouritePingVisuals.TryGetValue(bookmarkId, out List<Action<WelcomeServerItem>>? visuals))
        {
            visuals.ForEach(apply => apply(item));
        }
    }

    /// <summary>Updates the ping and optional online user count of one recent server card in place.</summary>
    public void UpdateRecentServerPing(
        ServerBookmark bookmark,
        long? latencyMs,
        bool pingFailed,
        int? activeUsers = null,
        int? maxUsers = null,
        bool preserveUserCounts = false)
    {
        ArgumentNullException.ThrowIfNull(bookmark);
        string key = BuildRecentVisualKey(bookmark);
        int index = _recents.FindIndex(i => string.Equals(BuildRecentVisualKey(i.Bookmark), key, StringComparison.Ordinal));
        if (index < 0)
        {
            return;
        }

        WelcomeServerItem existing = _recents[index];
        bool keepCounts = preserveUserCounts && !pingFailed && activeUsers is null && maxUsers is null;
        WelcomeServerItem item = existing with
        {
            LatencyMs = latencyMs,
            PingFailed = pingFailed,
            UserCount = pingFailed ? null : (keepCounts ? existing.UserCount : activeUsers),
            MaxUsers = pingFailed ? null : (keepCounts ? existing.MaxUsers : maxUsers),
        };
        _recents[index] = item;
        if (_recentPingVisuals.TryGetValue(key, out List<Action<WelcomeServerItem>>? visuals))
        {
            visuals.ForEach(apply => apply(item));
        }
    }

    /// <summary>Updates the Quick Connect header status pill and latency indicator if the URL still matches.</summary>
    public void UpdateQuickConnectStatus(
        string? probedUrl,
        long? latencyMs,
        bool pingFailed,
        bool isProbing,
        int? activeUsers = null,
        int? maxUsers = null,
        bool preserveUserCounts = false)
    {
        string? currentCanonical = GetValidatedQuickConnectUrl();
        if (currentCanonical is null
            || string.IsNullOrWhiteSpace(probedUrl)
            || !ServerLatencyBoard.TryNormalizeProbeBaseUrl(probedUrl, out string? probedCanonical)
            || !string.Equals(currentCanonical, probedCanonical, StringComparison.Ordinal))
        {
            return;
        }

        bool sameProbedUrl = string.Equals(_quickProbeUrl, probedCanonical, StringComparison.Ordinal);
        bool keepCounts = sameProbedUrl && preserveUserCounts && !pingFailed && activeUsers is null && maxUsers is null;
        _quickProbeUrl = probedCanonical;
        _quickLatencyMs = latencyMs;
        _quickPingFailed = pingFailed;
        _quickIsProbing = isProbing;
        _quickActiveUsers = pingFailed ? null : (keepCounts ? _quickActiveUsers : activeUsers);
        _quickMaxUsers = pingFailed ? null : (keepCounts ? _quickMaxUsers : maxUsers);
        ApplyQuickConnectStatusVisuals();
    }

    /// <summary>Clears and hides the Quick Connect header status pill and latency indicator.</summary>
    public void ClearQuickConnectStatus()
    {
        _quickProbeUrl = null;
        _quickLatencyMs = null;
        _quickPingFailed = false;
        _quickIsProbing = false;
        _quickActiveUsers = null;
        _quickMaxUsers = null;
        ApplyQuickConnectStatusVisuals();
    }

    /// <summary>Shows the microphone setup as recommended until the user has calibrated it once.</summary>
    public void SetMicrophoneCalibrated(bool calibrated)
    {
        Visibility recommended = calibrated ? Visibility.Collapsed : Visibility.Visible;
        AudioSetupDot.Visibility = recommended;
        VadRecommendedPill.Visibility = recommended;
        VadOnboardingTitle.Text = calibrated ? "Show VAD Tutorial Again" : "Set Up Microphone";
        AutomationProperties.SetName(VadOnboardingButton, VadOnboardingTitle.Text);
    }

    /// <summary>Replaces the recent connections list from plain <see cref="ServerBookmark"/> models.</summary>
    public void SetRecentServers(IEnumerable<ServerBookmark> bookmarks)
    {
        ArgumentNullException.ThrowIfNull(bookmarks);
        SetRecentServers(bookmarks.Select(b => new WelcomeServerItem(b)));
    }

    /// <summary>Replaces the recent connections list with rich latency/user metadata.</summary>
    public void SetRecentServers(IEnumerable<WelcomeServerItem> items)
    {
        ArgumentNullException.ThrowIfNull(items);
        _recents.Clear();
        _recents.AddRange(items);
        RebuildRecentCards();
    }

    private void OnWelcomeViewSizeChanged(object sender, SizeChangedEventArgs e)
    {
        ApplyResponsiveLayout(e.NewSize.Width);
    }

    private void ApplyResponsiveLayout(double availableWidth)
    {
        bool roomForSidebar = availableWidth >= 660;
        bool wide = roomForSidebar && !_sidebarHidden;
        NavigationColumn.Width = new GridLength(wide ? Math.Clamp(availableWidth * 0.24, 220, 260) : 0);
        NavigationPane.Visibility = wide ? Visibility.Visible : Visibility.Collapsed;
        CompactNavigation.Visibility = wide ? Visibility.Collapsed : Visibility.Visible;
        ShowSidebarButton.Visibility = roomForSidebar && _sidebarHidden ? Visibility.Visible : Visibility.Collapsed;
        DetailToolbar.Height = roomForSidebar ? 52 : double.NaN;
        DetailPanel.Padding = roomForSidebar ? new Thickness(28, 8, 28, 24) : new Thickness(12, 0, 12, 12);
    }

    private void OnToggleSidebarClicked(object sender, RoutedEventArgs e)
    {
        _sidebarHidden = !_sidebarHidden;
        ApplyResponsiveLayout(ActualWidth);
        (_sidebarHidden ? ShowSidebarButton : HideSidebarButton).Focus(FocusState.Programmatic);
    }

    private void Navigate(object sender, RoutedEventArgs args)
    {
        if (sender is Button { Tag: string tag } && int.TryParse(tag, out int index))
        {
            SelectSection(index);
        }
    }

    private void CompactNavigationChanged(object sender, SelectionChangedEventArgs args)
    {
        if (CompactNavigation.SelectedIndex >= 0)
        {
            SelectSection(CompactNavigation.SelectedIndex);
        }
    }

    private void SelectSection(int index)
    {
        if (CompactNavigation.SelectedIndex != index)
        {
            CompactNavigation.SelectedIndex = index;
            return;
        }

        SectionTitle.Text = (string)CompactNavigation.Items[index];
        SectionHint.Text = index switch
        {
            0 => "Select a saved server to join, or add a new one.",
            1 => "Connect directly to any Mumbo server address.",
            2 => "Rejoin servers you connected to recently.",
            _ => "Calibrate voice activation and adjust app preferences.",
        };
        Button[] buttons = [FavouritesNav, QuickNav, RecentNav, AudioNav];
        for (int i = 0; i < buttons.Length; i++)
        {
            buttons[i].FontWeight = i == index ? FontWeights.SemiBold : FontWeights.Normal;
        }

        ApplyNavigationSelection();

        FavouriteActions.Visibility = index is 0 or 1 or 2 ? Visibility.Visible : Visibility.Collapsed;
        AddFavouriteButton.Visibility = index == 0 ? Visibility.Visible : Visibility.Collapsed;
        FavouritesPanel.Visibility = index == 0 ? Visibility.Visible : Visibility.Collapsed;
        QuickConnectCard.Visibility = index == 1 ? Visibility.Visible : Visibility.Collapsed;
        AudioPanel.Visibility = index == 3 ? Visibility.Visible : Visibility.Collapsed;
        RebuildRecentCards();
        DetailScroll.ChangeView(null, 0, null, true);
    }

    /// <summary>The selected section is a neutral grey row that keeps its blue icon, like the macOS sidebar.</summary>
    private void ApplyNavigationSelection()
    {
        bool isLight = ActualTheme == ElementTheme.Light;
        Button[] buttons = [FavouritesNav, QuickNav, RecentNav, AudioNav];
        for (int i = 0; i < buttons.Length; i++)
        {
            bool selected = i == CompactNavigation.SelectedIndex;
            buttons[i].Background = selected ? (isLight ? LightSelectedNavBg : DarkSelectedNavBg) : TransparentBrush;
            foreach (UIElement child in ((Grid)buttons[i].Content).Children)
            {
                if (child is IconElement icon)
                {
                    icon.Foreground = isLight ? BlueLight : BlueDark;
                }
            }
        }
    }

    private void OnActualThemeChanged(FrameworkElement sender, object args)
    {
        ApplyThemeBrushes();
        RebuildFavouriteCards();
        RebuildRecentCards();
    }

    private void ApplyThemeBrushes()
    {
        ElementTheme theme = ActualTheme;
        bool isLight = theme == ElementTheme.Light;
        LiquidGlassMaterialTier chromeTier = NeoMumbleThemeHelper.GetLiquidGlassTier(
            LiquidGlassSurfaceRole.StaticChrome, isWindowActive: _isWindowActive);
        LiquidGlassMaterialTokens chromeTokens = NeoMumbleThemeHelper.GetLiquidGlassTokens(
            LiquidGlassSurfaceRole.StaticChrome, chromeTier, theme, _isWindowActive);
        LinearGradientBrush specularBorder = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
            LiquidGlassSurfaceRole.StaticChrome, theme, chromeTier, _isWindowActive);
        LinearGradientBrush cardSpecularBorder = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
            LiquidGlassSurfaceRole.StaticChrome, theme, LiquidGlassMaterialTier.SolidTranslucent, _isWindowActive);
        SolidColorBrush cardBg = isLight ? LightCardBg : DarkCardBg;
        SolidColorBrush fallbackSurfaceBg = NeoMumbleThemeHelper.CreateBrush(
            NeoMumbleThemeHelper.ToUiColor(chromeTokens.FallbackColor));
        double chromeOpacity = _isWindowActive ? 1.0 : LiquidGlassMaterialPolicy.InactiveChromeOpacity;

        NavigationPane.Background = isLight ? LightSidebarBg : DarkSidebarBg;
        DetailArea.Background = isLight ? LightDetailBg : DarkDetailBg;
        ApplyNavigationSelection();

        QuickConnectCard.Background = isLight ? cardBg : fallbackSurfaceBg;
        QuickConnectCard.BorderBrush = cardSpecularBorder;
        QuickConnectButton.Background = isLight ? BlueLight : BlueDark;
        WelcomeIdentitySummaryCard.Background = isLight ? cardBg : fallbackSurfaceBg;
        WelcomeIdentitySummaryCard.BorderBrush = cardSpecularBorder;
        ApplyQuickConnectModeUi();
        UpdateSavedIdentityChrome();

        VadOnboardingButton.Background = cardBg;
        VadOnboardingButton.BorderBrush = cardSpecularBorder;
        PreferencesButton.Background = cardBg;
        PreferencesButton.BorderBrush = cardSpecularBorder;

        RecentPanel.Background = isLight ? cardBg : fallbackSurfaceBg;
        RecentPanel.BorderBrush = cardSpecularBorder;

        _favouriteActionsGlassBrush.SetTheme(theme);
        _favouriteActionsGlassBrush.SetWindowActive(_isWindowActive);
        FavouriteActions.BorderBrush = specularBorder;
        FavouriteActions.Opacity = chromeOpacity;

        _hideSidebarGlassBrush.SetTheme(theme);
        _hideSidebarGlassBrush.SetWindowActive(_isWindowActive);
        HideSidebarButton.BorderBrush = specularBorder;
        HideSidebarButton.Opacity = chromeOpacity;

        _showSidebarGlassBrush.SetTheme(theme);
        _showSidebarGlassBrush.SetWindowActive(_isWindowActive);
        ShowSidebarButton.BorderBrush = specularBorder;
        ShowSidebarButton.Opacity = chromeOpacity;

        // Dark #C2C1FF on #265E5CE6 over #3C3D3C (#414255) = 5.79:1; Light #4B49C8 on #E2E2F7 = 5.33:1.
        VadRecommendedText.Foreground = new SolidColorBrush(isLight
            ? Color.FromArgb(0xFF, 0x4B, 0x49, 0xC8)
            : Color.FromArgb(0xFF, 0xC2, 0xC1, 0xFF));
        // Light #B40012 on #24FF3B30 over #FFFFFF (#FFE3E2) = 5.88:1; Dark #FF6961 on #472523 = 4.78:1.
        ErrorBannerText.Foreground = new SolidColorBrush(isLight
            ? Color.FromArgb(0xFF, 0xB4, 0x00, 0x12)
            : Color.FromArgb(0xFF, 0xFF, 0x69, 0x61));
        FavouritesEmptyCard.Background = cardBg;
        FavouritesEmptyCard.BorderBrush = cardSpecularBorder;
        ApplyQuickConnectStatusVisuals();
    }

    private void RebuildFavouriteCards()
    {
        FavouritesListPanel.Children.Clear();
        _favouritePingVisuals.Clear();
        UpdateRefreshButtonsEnabled();
        bool hasItems = _favourites.Count > 0;
        FavouritesEmptyCard.Visibility = hasItems ? Visibility.Collapsed : Visibility.Visible;
        FavouritesCount.Text = _favourites.Count.ToString(CultureInfo.InvariantCulture);
        FavouritesCountPill.Visibility = hasItems ? Visibility.Visible : Visibility.Collapsed;
        SavedGroup.Visibility = hasItems ? Visibility.Visible : Visibility.Collapsed;
        SavedServers.Children.Clear();
        foreach (WelcomeServerItem item in _favourites)
        {
            var bookmark = item.Bookmark;
            var button = new Button
            {
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Stretch,
                Background = TransparentBrush,
                BorderThickness = new Thickness(0),
                Padding = new Thickness(10, 6, 10, 6),
                ContextFlyout = BuildCardContextFlyout(bookmark, false),
                Content = BuildSavedServerRow(item),
            };
            button.Click += (_, _) => ConnectServerRequested?.Invoke(this, bookmark);
            ToolTipService.SetToolTip(button, bookmark.BaseUrl);
            SavedServers.Children.Add(button);
            FavouritesListPanel.Children.Add(BuildServerCard(item, isRecent: false));
        }
    }

    private void RebuildRecentCards()
    {
        RecentsListPanel.Children.Clear();
        _recentPingVisuals.Clear();
        UpdateRefreshButtonsEnabled();
        bool hasItems = _recents.Count > 0;
        RecentsEmptyText.Visibility = hasItems ? Visibility.Collapsed : Visibility.Visible;

        RecentCount.Text = _recents.Count.ToString(CultureInfo.InvariantCulture);
        RecentCountPill.Visibility = hasItems ? Visibility.Visible : Visibility.Collapsed;
        bool quick = CompactNavigation.SelectedIndex == 1;
        RecentPanel.Visibility = CompactNavigation.SelectedIndex == 2 || (quick && hasItems)
            ? Visibility.Visible : Visibility.Collapsed;
        foreach (WelcomeServerItem item in _recents.Take(quick ? 3 : _recents.Count))
        {
            RecentsListPanel.Children.Add(BuildServerCard(item, isRecent: true));
        }
    }

    private void UpdateRefreshButtonsEnabled()
    {
        bool canRefresh = _favourites.Count > 0 || _recents.Count > 0 || GetValidatedQuickConnectUrl() is not null;
        RefreshPingButton.IsEnabled = canRefresh;
        RecentRefreshButton.IsEnabled = canRefresh;
    }

    private FrameworkElement BuildServerCard(WelcomeServerItem item, bool isRecent)
    {
        bool isLight = ActualTheme == ElementTheme.Light;
        ServerBookmark bookmark = item.Bookmark;
        string title = !string.IsNullOrWhiteSpace(bookmark.Name) ? bookmark.Name : "Unknown Server";

        var row = new Grid { ColumnSpacing = isRecent ? 12 : 14 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var statusDot = new Ellipse { Width = 10, Height = 10 };
        FrameworkElement leading = isRecent
            ? new FontIcon
            {
                Glyph = "\uE81C",
                FontSize = 16,
                Width = 24,
                Foreground = isLight ? BlueLight : BlueDark,
            }
            : statusDot;
        leading.VerticalAlignment = VerticalAlignment.Center;
        row.Children.Add(leading);

        var info = new StackPanel { Spacing = isRecent ? 2 : 3, VerticalAlignment = VerticalAlignment.Center };
        info.Children.Add(new TextBlock
        {
            Text = title,
            FontSize = isRecent ? 13 : 14,
            FontWeight = FontWeights.SemiBold,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        ResolvedIdentitySummary? savedIdentity = ServerUrlNormalizer.TryCredentialScopeKey(bookmark.BaseUrl, out string canonicalUrl)
            ? _savedIdentitiesByUrl.GetValueOrDefault(canonicalUrl)
            : null;
        string metaLine = DirectMessageDisplayHelper.FormatWelcomeServerMeta(bookmark, savedIdentity);
        if (bookmark.IsAccountMode)
        {
            bool passwordSaved = bookmark.RememberPassword
                && !string.IsNullOrEmpty(canonicalUrl)
                && _rememberedPasswordUrls.Contains(canonicalUrl);
            metaLine += passwordSaved
                ? $" · {AccountAuthLocalization.Get("AuthModeAccount")} · {AccountAuthLocalization.Get("AuthSavedInVault")}"
                : $" · {AccountAuthLocalization.Get("AuthModeAccount")}";
        }

        info.Children.Add(new TextBlock
        {
            Text = metaLine,
            FontSize = 12,
            Opacity = 0.72,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        Grid.SetColumn(info, 1);
        row.Children.Add(info);

        var statusCluster = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = isRecent ? 6 : 8,
            VerticalAlignment = VerticalAlignment.Center,
        };
        (Border userPill, FontIcon userIcon, TextBlock userText) = CreateUserCountPill(
            iconSize: isRecent ? 9.0 : 9.5,
            textSize: 11.0);
        var latency = new TextBlock
        {
            FontSize = isRecent ? 11 : 12,
            FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Typography.SetNumeralAlignment(latency, FontNumeralAlignment.Tabular);
        statusCluster.Children.Add(userPill);
        statusCluster.Children.Add(latency);
        Grid.SetColumn(statusCluster, 2);
        row.Children.Add(statusCluster);

        var probing = new ProgressRing { Width = 16, Height = 16, MinWidth = 16, MinHeight = 16 };
        Grid.SetColumn(probing, 2);
        row.Children.Add(probing);

        BindPing(
            item,
            isRecent ? null : statusDot,
            latency,
            probing,
            userPill,
            userIcon,
            userText,
            metaRow: null,
            tintLatencyLabel: true,
            visualRegistry: isRecent ? _recentPingVisuals : _favouritePingVisuals,
            visualKey: isRecent ? BuildRecentVisualKey(bookmark) : bookmark.Id);

        var chevron = new FontIcon
        {
            Glyph = "\uE76C",
            FontSize = 10,
            Opacity = 0.45,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(chevron, 3);
        row.Children.Add(chevron);

        var card = new Button
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            CornerRadius = new CornerRadius(isRecent ? 12 : 15),
            Padding = isRecent ? new Thickness(12, 8, 12, 8) : new Thickness(16, 12, 16, 12),
            Background = isRecent
                ? (isLight ? LightRowBg : DarkSubtleBg)
                : TransparentBrush,
            BorderThickness = new Thickness(0),
            ContextFlyout = BuildCardContextFlyout(bookmark, isRecent),
            IsEnabled = !_isBusy,
            Content = row,
        };
        AutomationProperties.SetName(card, $"Connect to {title}");
        card.Click += (_, _) => ConnectServerRequested?.Invoke(this, bookmark);
        if (isRecent)
        {
            return card;
        }

        // The rounded border carries the surface, specular top rim, and Light-only shadow; the button inside keeps hover states.
        var surface = new Border
        {
            CornerRadius = new CornerRadius(16),
            Background = isLight ? LightCardBg : DarkCardBg,
            BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
                LiquidGlassSurfaceRole.StaticChrome,
                ActualTheme,
                LiquidGlassMaterialTier.SolidTranslucent,
                _isWindowActive),
            BorderThickness = new Thickness(1),
            Child = card,
        };
        if (isLight && _isWindowActive)
        {
            surface.Shadow = new ThemeShadow();
            surface.Translation = new System.Numerics.Vector3(0, 0, 12);
        }

        return surface;
    }

    private Grid BuildSavedServerRow(WelcomeServerItem item)
    {
        var row = new Grid { ColumnSpacing = 8 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var statusDot = new Ellipse { Width = 8, Height = 8, VerticalAlignment = VerticalAlignment.Center };
        row.Children.Add(statusDot);
        var name = new TextBlock
        {
            Text = item.Bookmark.Name,
            FontSize = 13,
            FontWeight = FontWeights.Medium,
            TextTrimming = TextTrimming.CharacterEllipsis,
        };
        var latency = new TextBlock
        {
            FontSize = 11,
            Opacity = 0.65,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Typography.SetNumeralAlignment(latency, FontNumeralAlignment.Tabular);
        (Border userPill, FontIcon userIcon, TextBlock userText) = CreateUserCountPill(iconSize: 8.5, textSize: 10.0);
        var metaRow = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            VerticalAlignment = VerticalAlignment.Center,
        };
        metaRow.Children.Add(latency);
        metaRow.Children.Add(userPill);
        var text = new StackPanel { Spacing = 1, VerticalAlignment = VerticalAlignment.Center };
        text.Children.Add(name);
        text.Children.Add(metaRow);
        Grid.SetColumn(text, 1);
        row.Children.Add(text);
        BindPing(
            item,
            statusDot,
            latency,
            probing: null,
            userPill,
            userIcon,
            userText,
            metaRow,
            tintLatencyLabel: false,
            visualRegistry: _favouritePingVisuals,
            visualKey: item.Bookmark.Id);
        return row;
    }

    private static (Border Pill, FontIcon Icon, TextBlock Text) CreateUserCountPill(double iconSize, double textSize)
    {
        var icon = new FontIcon
        {
            Glyph = "\uE716",
            FontSize = iconSize,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var text = new TextBlock
        {
            FontSize = textSize,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Typography.SetNumeralAlignment(text, FontNumeralAlignment.Tabular);
        var content = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 3,
            VerticalAlignment = VerticalAlignment.Center,
        };
        content.Children.Add(icon);
        content.Children.Add(text);
        var pill = new Border
        {
            CornerRadius = new CornerRadius(999),
            Padding = new Thickness(6, 2, 6, 2),
            VerticalAlignment = VerticalAlignment.Center,
            Visibility = Visibility.Collapsed,
            Child = content,
        };
        return (pill, icon, text);
    }

    private static void ApplyUserCountPill(
        Border pill,
        FontIcon icon,
        TextBlock text,
        int? activeUsers,
        int? maxUsers,
        bool isLight)
    {
        string? label = WorkspaceFormatting.FormatServerUserCountLabel(activeUsers, maxUsers);
        if (label is null)
        {
            pill.Visibility = Visibility.Collapsed;
            return;
        }

        bool isFull = WorkspaceFormatting.IsServerFull(activeUsers, maxUsers);
        SolidColorBrush bg = isFull
            ? (isLight ? LightUserPillFullBg : DarkUserPillFullBg)
            : (isLight ? LightUserPillBg : DarkUserPillBg);
        SolidColorBrush fg = isFull
            ? (isLight ? RedLight : RedDark)
            : (isLight ? LightUserPillFg : DarkUserPillFg);

        pill.Background = bg;
        icon.Foreground = fg;
        text.Foreground = fg;
        text.FontWeight = isFull ? FontWeights.SemiBold : FontWeights.Normal;
        text.Text = label;
        pill.Visibility = Visibility.Visible;

        string accessibleLabel = WorkspaceFormatting.FormatServerUserCountAccessibilityLabel(activeUsers, maxUsers) ?? label;
        AutomationProperties.SetName(pill, accessibleLabel);
        ToolTipService.SetToolTip(pill, accessibleLabel);
    }

    private void ApplyQuickConnectStatusVisuals()
    {
        bool isLight = ActualTheme == ElementTheme.Light;
        if (string.IsNullOrWhiteSpace(_quickProbeUrl))
        {
            QuickConnectProbeRing.IsActive = false;
            QuickConnectProbeRing.Visibility = Visibility.Collapsed;
            QuickConnectLatencyText.Visibility = Visibility.Collapsed;
            QuickConnectUserCountPill.Visibility = Visibility.Collapsed;
            return;
        }

        if (_quickIsProbing && _quickLatencyMs is null && !_quickPingFailed)
        {
            QuickConnectProbeRing.IsActive = true;
            QuickConnectProbeRing.Visibility = Visibility.Visible;
            QuickConnectLatencyText.Visibility = Visibility.Collapsed;
            QuickConnectUserCountPill.Visibility = Visibility.Collapsed;
            return;
        }

        QuickConnectProbeRing.IsActive = false;
        QuickConnectProbeRing.Visibility = Visibility.Collapsed;

        if (_quickPingFailed)
        {
            QuickConnectLatencyText.Text = "Unreachable";
            QuickConnectLatencyText.Foreground = isLight ? RedLight : RedDark;
            QuickConnectLatencyText.Visibility = Visibility.Visible;
            QuickConnectUserCountPill.Visibility = Visibility.Collapsed;
            return;
        }

        if (_quickLatencyMs is not null)
        {
            QuickConnectLatencyText.Text = WorkspaceFormatting.FormatLatencyLabel(_quickLatencyMs);
            QuickConnectLatencyText.Foreground = GetLatencyBrush(_quickLatencyMs, pingFailed: false, isLight);
            QuickConnectLatencyText.Visibility = Visibility.Visible;
            ApplyUserCountPill(
                QuickConnectUserCountPill,
                QuickConnectUserCountIcon,
                QuickConnectUserCountText,
                _quickActiveUsers,
                _quickMaxUsers,
                isLight);
            return;
        }

        QuickConnectLatencyText.Visibility = Visibility.Collapsed;
        QuickConnectUserCountPill.Visibility = Visibility.Collapsed;
    }

    private static string BuildRecentVisualKey(ServerBookmark bookmark)
    {
        string normalized = ServerLatencyBoard.TryNormalizeProbeBaseUrl(bookmark.BaseUrl, out string? canonicalUrl)
            ? canonicalUrl
            : bookmark.BaseUrl.Trim().ToLowerInvariant();
        return $"{normalized}\0{bookmark.Identity.Trim()}";
    }

    /// <summary>Shows the item's ping and user count now and registers visuals for in-place updates.</summary>
    private void BindPing(
        WelcomeServerItem item,
        Ellipse? dot,
        TextBlock label,
        ProgressRing? probing,
        Border userPill,
        FontIcon userIcon,
        TextBlock userText,
        StackPanel? metaRow,
        bool tintLatencyLabel,
        Dictionary<string, List<Action<WelcomeServerItem>>> visualRegistry,
        string visualKey)
    {
        void Apply(WelcomeServerItem current)
        {
            bool isLight = ActualTheme == ElementTheme.Light;
            SolidColorBrush brush = GetPingBrush(current, isLight);
            bool pending = current.LatencyMs is null && !current.PingFailed;
            if (dot is not null)
            {
                dot.Fill = brush;
                dot.Opacity = pending ? 0.45 : 1.0;
            }

            label.Text = WorkspaceFormatting.FormatPingLabel(current.LatencyMs, current.PingFailed);
            label.Visibility = pending ? Visibility.Collapsed : Visibility.Visible;
            if (tintLatencyLabel)
            {
                label.Foreground = brush;
            }

            int? pillActiveUsers = pending || current.PingFailed ? null : current.UserCount;
            int? pillMaxUsers = pending || current.PingFailed ? null : current.MaxUsers;
            ApplyUserCountPill(userPill, userIcon, userText, pillActiveUsers, pillMaxUsers, isLight);

            if (metaRow is not null)
            {
                bool anyVisible = label.Visibility == Visibility.Visible || userPill.Visibility == Visibility.Visible;
                metaRow.Visibility = anyVisible ? Visibility.Visible : Visibility.Collapsed;
            }

            if (probing is not null)
            {
                probing.IsActive = pending;
                probing.Visibility = pending ? Visibility.Visible : Visibility.Collapsed;
            }
        }

        Apply(item);
        if (!visualRegistry.TryGetValue(visualKey, out List<Action<WelcomeServerItem>>? visuals))
        {
            visualRegistry[visualKey] = visuals = [];
        }

        visuals.Add(Apply);
    }

    private static SolidColorBrush GetPingBrush(WelcomeServerItem item, bool isLight) =>
        GetLatencyBrush(item.LatencyMs, item.PingFailed, isLight);

    private static SolidColorBrush GetLatencyBrush(long? latencyMs, bool pingFailed, bool isLight) =>
        WorkspaceFormatting.GetLatencyTier(latencyMs) switch
        {
            _ when pingFailed => isLight ? RedLight : RedDark,
            LatencyTier.Good => isLight ? GreenLight : GreenDark,
            LatencyTier.Fair => isLight ? YellowLight : YellowDark,
            LatencyTier.Poor => isLight ? RedLight : RedDark,
            _ => SystemGray,
        };

    private MenuFlyout BuildCardContextFlyout(ServerBookmark bookmark, bool isRecent)
    {
        var flyout = new MenuFlyout();

        var connectItem = new MenuFlyoutItem
        {
            Text = "Connect",
            Icon = new FontIcon { Glyph = "\uE768" },
        };
        connectItem.Click += (_, _) => ConnectServerRequested?.Invoke(this, bookmark);
        flyout.Items.Add(connectItem);

        if (!isRecent)
        {
            var editItem = new MenuFlyoutItem
            {
                Text = "Edit…",
                Icon = new FontIcon { Glyph = "\uE70F" },
            };
            editItem.Click += (_, _) => EditFavouriteRequested?.Invoke(this, bookmark);
            flyout.Items.Add(editItem);
        }

        flyout.Items.Add(new MenuFlyoutSeparator());

        var deleteItem = new MenuFlyoutItem
        {
            Text = "Delete",
            Icon = new FontIcon { Glyph = "\uE74D" },
        };
        deleteItem.Click += (_, _) =>
        {
            if (isRecent)
            {
                DeleteRecentRequested?.Invoke(this, bookmark);
            }
            else
            {
                DeleteFavouriteRequested?.Invoke(this, bookmark);
            }
        };
        flyout.Items.Add(deleteItem);

        return flyout;
    }

    private void OnAddFavouriteClicked(object sender, RoutedEventArgs e)
    {
        AddFavouriteRequested?.Invoke(this, EventArgs.Empty);
    }

    private void OnRefreshPingClicked(object sender, RoutedEventArgs e)
    {
        RefreshPingRequested?.Invoke(this, EventArgs.Empty);
    }

    private void OnQuickConnectClicked(object sender, RoutedEventArgs e)
    {
        SubmitQuickConnect();
    }

    private void OnQuickConnectKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter)
        {
            e.Handled = true;
            SubmitQuickConnect();
        }
    }

    private void OnQuickConnectInputChanged(object sender, TextChangedEventArgs e)
    {
        if (ErrorBanner.Visibility == Visibility.Visible)
        {
            ClearError();
        }

        if (ReferenceEquals(sender, QuickConnectUrlBox))
        {
            string? canonicalUrl = GetValidatedQuickConnectUrl();
            UpdateRefreshButtonsEnabled();
            bool sameAsCurrentProbe = canonicalUrl is not null
                && string.Equals(canonicalUrl, _quickProbeUrl, StringComparison.Ordinal);
            if (!sameAsCurrentProbe)
            {
                ClearQuickConnectStatus();
                QuickConnectUrlChanged?.Invoke(this, QuickConnectUrlBox.Text);
            }
        }
    }

    private void OnDismissErrorClicked(object sender, RoutedEventArgs e)
    {
        ClearError();
    }

    private void OnVadOnboardingClicked(object sender, RoutedEventArgs e)
    {
        LaunchVadOnboardingRequested?.Invoke(this, EventArgs.Empty);
    }

    private void OnPreferencesClicked(object sender, RoutedEventArgs e)
    {
        OpenPreferencesRequested?.Invoke(this, EventArgs.Empty);
    }

    private void OnQuickModeGuestClicked(object sender, RoutedEventArgs e)
    {
        if (!_quickIsAccountMode)
        {
            return;
        }

        _quickIsAccountMode = false;
        QuickConnectPasswordBox.Password = string.Empty;
        ClearError();
        ApplyQuickConnectModeUi();
    }

    private void OnQuickModeAccountClicked(object sender, RoutedEventArgs e)
    {
        if (_quickIsAccountMode)
        {
            return;
        }

        _quickIsAccountMode = true;
        QuickConnectPasswordBox.Password = string.Empty;
        ClearError();
        ApplyQuickConnectModeUi();
    }

    private void ApplyQuickConnectModeUi()
    {
        bool isLight = ActualTheme == ElementTheme.Light;
        SolidColorBrush selectedBg = isLight ? BlueLight : BlueDark;
        SolidColorBrush unselectedFg = new(Color.FromArgb(0xCC, 0x8E, 0x8E, 0x93));
        SolidColorBrush selectedFg = new(Color.FromArgb(0xFF, 0xFF, 0xFF, 0xFF));

        QuickConnectGuestFieldsPanel.Visibility = _quickIsAccountMode ? Visibility.Collapsed : Visibility.Visible;
        QuickConnectAccountFieldsPanel.Visibility = _quickIsAccountMode ? Visibility.Visible : Visibility.Collapsed;

        QuickModeGuestButton.Background = _quickIsAccountMode ? TransparentBrush : selectedBg;
        QuickModeGuestButton.Foreground = _quickIsAccountMode ? unselectedFg : selectedFg;
        QuickModeAccountButton.Background = _quickIsAccountMode ? selectedBg : TransparentBrush;
        QuickModeAccountButton.Foreground = _quickIsAccountMode ? selectedFg : unselectedFg;
    }

    private void OnQuickConnectPasswordChanged(object sender, RoutedEventArgs e)
    {
        if (ErrorBanner.Visibility == Visibility.Visible)
        {
            ClearError();
        }
    }

    private void OnFooterSignOutClicked(object sender, RoutedEventArgs e)
    {
        if (_primarySavedIdentity is { } summary)
        {
            SignOutRequested?.Invoke(this, summary);
        }
    }

    private void SubmitQuickConnect()
    {
        if (_isBusy)
        {
            return;
        }

        if (!FavouriteServerDialog.TryValidateServerUrl(QuickConnectUrlBox.Text, out string normalizedUrl, out string? error))
        {
            ShowError(error ?? "Please enter a valid http:// or https:// server URL.");
            return;
        }

        if (_quickIsAccountMode)
        {
            string normalizedUser = AccountAuthValidation.NormalizeUsername(QuickConnectAccountUsernameBox.Text);
            if (normalizedUser.Length == 0)
            {
                ShowError("Please enter your account username.");
                return;
            }

            string password = QuickConnectPasswordBox.Password;
            if (string.IsNullOrEmpty(password))
            {
                ShowError(AccountAuthLocalization.Get("AuthPasswordRequired"));
                return;
            }

            string optionalDisplay = QuickConnectAccountDisplayNameBox.Text.Trim();
            string effectiveDisplay = optionalDisplay.Length > 0 ? optionalDisplay : normalizedUser;
            bool remember = QuickConnectRememberPasswordCheckBox.IsChecked == true;

            // Clear password field immediately before raising connect event.
            QuickConnectPasswordBox.Password = string.Empty;
            ClearError();
            QuickConnectRequested?.Invoke(
                this,
                new QuickConnectRequest(
                    BaseUrl: normalizedUrl,
                    DisplayName: effectiveDisplay,
                    Identity: normalizedUser,
                    AuthMode: BookmarkAuthModes.Account,
                    Username: normalizedUser,
                    Password: password,
                    RememberPassword: remember));
            return;
        }

        string displayName = QuickConnectUsernameBox.Text.Trim();
        if (string.IsNullOrWhiteSpace(displayName))
        {
            ShowError("Please enter a username or display name.");
            return;
        }

        // Guest Quick Connect passes null (never false) so existing remembered passwords are preserved.
        QuickConnectPasswordBox.Password = string.Empty;
        ClearError();
        QuickConnectRequested?.Invoke(
            this,
            new QuickConnectRequest(
                BaseUrl: normalizedUrl,
                DisplayName: displayName,
                Identity: displayName,
                AuthMode: BookmarkAuthModes.Guest,
                Username: null,
                Password: null,
                RememberPassword: null));
    }
}
