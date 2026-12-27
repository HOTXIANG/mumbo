using System.Globalization;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Mumbo.Core.Models;
using Color = global::Windows.UI.Color;
using VirtualKey = global::Windows.System.VirtualKey;

namespace Mumbo.Windows.Views;

/// <summary>
/// Payload raised when the user submits the Quick-Connect card in <see cref="WelcomeView"/>.
/// </summary>
public sealed record QuickConnectRequest(
    string BaseUrl,
    string DisplayName,
    string Identity);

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

    // Glass surface tokens (Dark / Light)
    private static readonly SolidColorBrush DarkGlassBg = new(Color.FromArgb(0xB3, 0x1E, 0x1E, 0x22));
    private static readonly SolidColorBrush DarkCardBg = new(Color.FromArgb(0xFF, 0x3A, 0x3A, 0x3A));
    private static readonly SolidColorBrush DarkSubtleBg = new(Color.FromArgb(0x14, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush DarkGlassBorder = new(Color.FromArgb(0x1F, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush LightGlassBg = new(Color.FromArgb(0xCC, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush LightSubtleBg = new(Color.FromArgb(0xB8, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush LightRowBg = new(Color.FromArgb(0xFF, 0xE5, 0xE5, 0xEA));
    private static readonly SolidColorBrush LightGlassBorder = new(Color.FromArgb(0x1A, 0x00, 0x00, 0x00));

    // Sidebar, detail and card surfaces of the macOS welcome window.
    private static readonly SolidColorBrush LightSidebarBg = new(Color.FromArgb(0xFF, 0xEC, 0xEC, 0xEC));
    private static readonly SolidColorBrush DarkSidebarBg = new(Color.FromArgb(0xFF, 0x26, 0x26, 0x28));
    private static readonly SolidColorBrush LightDetailBg = new(Color.FromArgb(0xFF, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush DarkDetailBg = new(Color.FromArgb(0xFF, 0x1E, 0x1E, 0x1E));
    private static readonly SolidColorBrush LightCardBg = new(Color.FromArgb(0xFF, 0xFD, 0xFD, 0xFD));
    private static readonly SolidColorBrush LightSelectedNavBg = new(Color.FromArgb(0x1A, 0x00, 0x00, 0x00));
    private static readonly SolidColorBrush DarkSelectedNavBg = new(Color.FromArgb(0x24, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush TransparentBrush = new(Microsoft.UI.Colors.Transparent);

    private readonly List<WelcomeServerItem> _favourites = [];
    private readonly List<WelcomeServerItem> _recents = [];
    private readonly Dictionary<string, List<Action<WelcomeServerItem>>> _pingVisuals = new(StringComparer.Ordinal);
    private bool _sectionSeeded;
    private bool _isBusy;
    private bool _sidebarHidden;

    public WelcomeView()
    {
        InitializeComponent();

        QuickConnectUsernameBox.Text = Environment.UserName;
        SizeChanged += OnWelcomeViewSizeChanged;
        ActualThemeChanged += OnActualThemeChanged;

        ApplyThemeBrushes();
        ApplyResponsiveLayout(ActualWidth);
        SelectSection(1);
        RebuildFavouriteCards();
        RebuildRecentCards();
    }

    /// <summary>Raised when the user clicks Connect on a saved or recent server card.</summary>
    public event EventHandler<ServerBookmark>? ConnectServerRequested;

    /// <summary>Raised when the user submits the Quick-Connect form with a valid URL.</summary>
    public event EventHandler<QuickConnectRequest>? QuickConnectRequested;

    /// <summary>Raised when the user requests to add a new favourite server.</summary>
    public event EventHandler? AddFavouriteRequested;

    /// <summary>Raised when the user asks to measure the saved servers again.</summary>
    public event EventHandler? RefreshPingRequested;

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

    /// <summary>Updates the ping of one saved server in place, keeping focus and open menus.</summary>
    public void UpdateServerPing(string bookmarkId, long? latencyMs, bool pingFailed)
    {
        int index = _favourites.FindIndex(i => string.Equals(i.Bookmark.Id, bookmarkId, StringComparison.Ordinal));
        if (index < 0)
        {
            return;
        }

        WelcomeServerItem item = _favourites[index] with { LatencyMs = latencyMs, PingFailed = pingFailed };
        _favourites[index] = item;
        if (_pingVisuals.TryGetValue(bookmarkId, out List<Action<WelcomeServerItem>>? visuals))
        {
            visuals.ForEach(apply => apply(item));
        }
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

        FavouriteActions.Visibility = FavouritesPanel.Visibility = index == 0 ? Visibility.Visible : Visibility.Collapsed;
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
        bool isLight = ActualTheme == ElementTheme.Light;

        NavigationPane.Background = isLight ? LightSidebarBg : DarkSidebarBg;
        DetailArea.Background = isLight ? LightDetailBg : DarkDetailBg;
        ApplyNavigationSelection();

        QuickConnectCard.Background = isLight ? LightGlassBg : DarkGlassBg;
        QuickConnectCard.BorderBrush = isLight ? LightGlassBorder : DarkGlassBorder;
        QuickConnectButton.Background = isLight ? BlueLight : BlueDark;

        VadOnboardingButton.Background = isLight ? LightSubtleBg : DarkSubtleBg;
        VadOnboardingButton.BorderBrush = isLight ? LightGlassBorder : DarkGlassBorder;
        PreferencesButton.Background = isLight ? LightSubtleBg : DarkSubtleBg;
        PreferencesButton.BorderBrush = isLight ? LightGlassBorder : DarkGlassBorder;

        RecentPanel.Background = isLight ? LightGlassBg : DarkGlassBg;
        RecentPanel.BorderBrush = isLight ? LightGlassBorder : DarkGlassBorder;
        FavouriteActions.Background = isLight ? LightCardBg : DarkSubtleBg;
        FavouriteActions.BorderBrush = isLight ? LightGlassBorder : DarkGlassBorder;
        foreach (Button toggle in new[] { HideSidebarButton, ShowSidebarButton })
        {
            toggle.Background = isLight ? LightSubtleBg : DarkSubtleBg;
            toggle.BorderBrush = isLight ? LightGlassBorder : DarkGlassBorder;
        }

        VadRecommendedText.Foreground = new SolidColorBrush(isLight
            ? Color.FromArgb(0xFF, 0x4B, 0x49, 0xC8)
            : Color.FromArgb(0xFF, 0xA5, 0xA4, 0xFF));
        FavouritesEmptyCard.Background = isLight ? LightSubtleBg : DarkSubtleBg;
        FavouritesEmptyCard.BorderBrush = isLight ? LightGlassBorder : DarkGlassBorder;
    }

    private void RebuildFavouriteCards()
    {
        FavouritesListPanel.Children.Clear();
        _pingVisuals.Clear();
        RefreshPingButton.IsEnabled = _favourites.Count > 0;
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
        info.Children.Add(new TextBlock
        {
            Text = $"{bookmark.DisplayName} (@{bookmark.Identity}) · {bookmark.BaseUrl}",
            FontSize = 12,
            Opacity = 0.72,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        Grid.SetColumn(info, 1);
        row.Children.Add(info);

        if (!isRecent)
        {
            var latency = new TextBlock
            {
                FontSize = 12,
                FontWeight = FontWeights.Medium,
                VerticalAlignment = VerticalAlignment.Center,
            };
            Grid.SetColumn(latency, 2);
            row.Children.Add(latency);
            var probing = new ProgressRing { Width = 16, Height = 16, MinWidth = 16, MinHeight = 16 };
            Grid.SetColumn(probing, 2);
            row.Children.Add(probing);
            BindPing(item, statusDot, latency, probing);
        }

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

        // The rounded border carries the surface and shadow; the button inside keeps its hover states.
        var surface = new Border
        {
            CornerRadius = new CornerRadius(16),
            Background = isLight ? LightCardBg : DarkCardBg,
            BorderBrush = isLight ? LightGlassBorder : DarkGlassBorder,
            BorderThickness = new Thickness(1),
            Child = card,
        };
        if (isLight)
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
        };
        var text = new StackPanel { Spacing = 1, VerticalAlignment = VerticalAlignment.Center };
        text.Children.Add(name);
        text.Children.Add(latency);
        Grid.SetColumn(text, 1);
        row.Children.Add(text);
        BindPing(item, statusDot, latency, probing: null);
        return row;
    }

    /// <summary>Shows the item's ping now and registers the visuals for <see cref="UpdateServerPing"/>.</summary>
    private void BindPing(WelcomeServerItem item, Ellipse dot, TextBlock label, ProgressRing? probing)
    {
        void Apply(WelcomeServerItem current)
        {
            SolidColorBrush brush = GetPingBrush(current, ActualTheme == ElementTheme.Light);
            dot.Fill = brush;
            bool pending = current.LatencyMs is null && !current.PingFailed;
            dot.Opacity = pending ? 0.45 : 1.0;
            label.Text = WorkspaceFormatting.FormatPingLabel(current.LatencyMs, current.PingFailed);
            label.Visibility = pending ? Visibility.Collapsed : Visibility.Visible;
            if (probing is not null)
            {
                // Only the detail card tints its label and shows the spinner, as on macOS.
                label.Foreground = brush;
                probing.IsActive = pending;
                probing.Visibility = pending ? Visibility.Visible : Visibility.Collapsed;
            }
        }

        Apply(item);
        if (!_pingVisuals.TryGetValue(item.Bookmark.Id, out List<Action<WelcomeServerItem>>? visuals))
        {
            _pingVisuals[item.Bookmark.Id] = visuals = [];
        }

        visuals.Add(Apply);
    }

    private static SolidColorBrush GetPingBrush(WelcomeServerItem item, bool isLight) =>
        WorkspaceFormatting.GetLatencyTier(item.LatencyMs) switch
        {
            _ when item.PingFailed => isLight ? RedLight : RedDark,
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

        string displayName = QuickConnectUsernameBox.Text.Trim();
        if (string.IsNullOrWhiteSpace(displayName))
        {
            ShowError("Please enter a username or display name.");
            return;
        }

        ClearError();
        QuickConnectRequested?.Invoke(
            this,
            new QuickConnectRequest(
                BaseUrl: normalizedUrl,
                DisplayName: displayName,
                Identity: displayName));
    }
}
