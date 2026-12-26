using System.Globalization;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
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
    string? DefaultChannel = null);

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
    private static readonly SolidColorBrush GreenLight = new(Color.FromArgb(0xFF, 0x34, 0xC7, 0x59));
    private static readonly SolidColorBrush YellowDark = new(Color.FromArgb(0xFF, 0xFF, 0xD6, 0x0A));
    private static readonly SolidColorBrush YellowLight = new(Color.FromArgb(0xFF, 0xFF, 0xCC, 0x00));
    private static readonly SolidColorBrush RedDark = new(Color.FromArgb(0xFF, 0xFF, 0x45, 0x3A));
    private static readonly SolidColorBrush RedLight = new(Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30));
    private static readonly SolidColorBrush BlueDark = new(Color.FromArgb(0xFF, 0x0A, 0x84, 0xFF));
    private static readonly SolidColorBrush BlueLight = new(Color.FromArgb(0xFF, 0x00, 0x7A, 0xFF));
    private static readonly SolidColorBrush IndigoDark = new(Color.FromArgb(0xFF, 0x5E, 0x5C, 0xE6));
    private static readonly SolidColorBrush IndigoLight = new(Color.FromArgb(0xFF, 0x58, 0x56, 0xD6));
    private static readonly SolidColorBrush SystemGray = new(Color.FromArgb(0xFF, 0x8E, 0x8E, 0x93));

    // Glass surface tokens (Dark / Light)
    private static readonly SolidColorBrush DarkGlassBg = new(Color.FromArgb(0xB3, 0x1E, 0x1E, 0x22));
    private static readonly SolidColorBrush DarkClearGlassBg = new(Color.FromArgb(0x99, 0x1E, 0x1E, 0x22));
    private static readonly SolidColorBrush DarkSubtleBg = new(Color.FromArgb(0x14, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush DarkGlassBorder = new(Color.FromArgb(0x1F, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush LightGlassBg = new(Color.FromArgb(0xCC, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush LightSubtleBg = new(Color.FromArgb(0xB8, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush LightGlassBorder = new(Color.FromArgb(0x1A, 0x00, 0x00, 0x00));

    // Pill backgrounds
    private static readonly SolidColorBrush GreenPillBg = new(Color.FromArgb(0x24, 0x30, 0xD1, 0x58));
    private static readonly SolidColorBrush YellowPillBg = new(Color.FromArgb(0x24, 0xFF, 0xD6, 0x0A));
    private static readonly SolidColorBrush RedPillBg = new(Color.FromArgb(0x24, 0xFF, 0x45, 0x3A));
    private static readonly SolidColorBrush GrayPillBg = new(Color.FromArgb(0x24, 0x8E, 0x8E, 0x93));
    private static readonly SolidColorBrush TransparentBrush = new(Microsoft.UI.Colors.Transparent);

    private static readonly FontFamily MonoFontFamily = new("Cascadia Mono, Consolas, Courier New");

    private readonly List<WelcomeServerItem> _favourites = [];
    private readonly List<WelcomeServerItem> _recents = [];
    private bool _sectionSeeded;
    private bool _isBusy;
    private ImageSource? _logoSource;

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

    /// <summary>
    /// Optional brand logo image source. When null or if image loading fails,
    /// <see cref="WelcomeView"/> safely renders the glass fallback emblem.
    /// </summary>
    public ImageSource? LogoSource
    {
        get => _logoSource;
        set
        {
            _logoSource = value;
            LogoImage.Source = value;
            if (value is null)
            {
                LogoImage.Visibility = Visibility.Collapsed;
                LogoFallbackBadge.Visibility = Visibility.Visible;
            }
            else
            {
                LogoImage.Visibility = Visibility.Visible;
            }
        }
    }

    /// <summary>
    /// Attempts to load a brand logo from a URI string (e.g. <c>ms-appx:///Assets/logo-dark-glass.png</c>).
    /// Falls back cleanly to the vector glyph if the URI is invalid or the asset is not packaged.
    /// </summary>
    public void TrySetLogoUri(string? uriString)
    {
        if (string.IsNullOrWhiteSpace(uriString) || !Uri.TryCreate(uriString, UriKind.Absolute, out Uri? uri))
        {
            LogoSource = null;
            return;
        }

        LogoSource = new BitmapImage(uri);
    }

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
        _isBusy = isBusy;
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
        bool wide = availableWidth >= 660;
        NavigationColumn.Width = new GridLength(wide ? Math.Clamp(availableWidth * 0.23, 210, 240) : 0);
        NavigationPane.Visibility = wide ? Visibility.Visible : Visibility.Collapsed;
        CompactNavigation.Visibility = wide ? Visibility.Collapsed : Visibility.Visible;
        DetailPanel.Padding = wide ? new Thickness(28, 24, 28, 24) : new Thickness(12);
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
            buttons[i].Background = i == index ? new SolidColorBrush(Color.FromArgb(52, 10, 132, 255)) : TransparentBrush;
            buttons[i].FontWeight = i == index ? FontWeights.SemiBold : FontWeights.Normal;
        }

        AddFavouriteButton.Visibility = FavouritesPanel.Visibility = index == 0 ? Visibility.Visible : Visibility.Collapsed;
        QuickConnectCard.Visibility = index == 1 ? Visibility.Visible : Visibility.Collapsed;
        AudioPanel.Visibility = index == 3 ? Visibility.Visible : Visibility.Collapsed;
        RecentHeading.Visibility = index == 1 ? Visibility.Visible : Visibility.Collapsed;
        RebuildRecentCards();
        DetailScroll.ChangeView(null, 0, null, true);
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

        QuickConnectCard.Background = isLight ? LightGlassBg : DarkGlassBg;
        QuickConnectCard.BorderBrush = isLight ? LightGlassBorder : DarkGlassBorder;
        QuickConnectButton.Background = isLight ? BlueLight : BlueDark;

        VadOnboardingButton.Background = isLight ? LightSubtleBg : DarkSubtleBg;
        VadOnboardingButton.BorderBrush = isLight ? LightGlassBorder : DarkGlassBorder;
        PreferencesButton.Background = isLight ? LightSubtleBg : DarkSubtleBg;
        PreferencesButton.BorderBrush = isLight ? LightGlassBorder : DarkGlassBorder;

        AddFavouriteButton.Background = isLight ? LightSubtleBg : DarkSubtleBg;
        AddFavouriteButton.BorderBrush = isLight ? LightGlassBorder : DarkGlassBorder;
        FavouritesEmptyCard.Background = isLight ? LightSubtleBg : DarkSubtleBg;
        FavouritesEmptyCard.BorderBrush = isLight ? LightGlassBorder : DarkGlassBorder;
    }

    private void RebuildFavouriteCards()
    {
        FavouritesListPanel.Children.Clear();
        bool hasItems = _favourites.Count > 0;
        FavouritesEmptyCard.Visibility = hasItems ? Visibility.Collapsed : Visibility.Visible;
        FavouritesCount.Text = _favourites.Count.ToString(CultureInfo.InvariantCulture);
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
                Content = new TextBlock { Text = bookmark.Name, FontSize = 13, TextTrimming = TextTrimming.CharacterEllipsis },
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
        bool quick = CompactNavigation.SelectedIndex == 1;
        RecentPanel.Visibility = CompactNavigation.SelectedIndex == 2 || (quick && hasItems)
            ? Visibility.Visible : Visibility.Collapsed;
        foreach (WelcomeServerItem item in _recents.Take(quick ? 3 : _recents.Count))
        {
            RecentsListPanel.Children.Add(BuildServerCard(item, isRecent: true));
        }
    }

    private Border BuildServerCard(WelcomeServerItem item, bool isRecent)
    {
        bool isLight = ActualTheme == ElementTheme.Light;
        ServerBookmark bookmark = item.Bookmark;

        var card = new Border
        {
            CornerRadius = new CornerRadius(18),
            Padding = new Thickness(16, 10, 14, 10),
            Background = isLight ? LightGlassBg : DarkClearGlassBg,
            BorderBrush = isLight ? LightGlassBorder : DarkGlassBorder,
            BorderThickness = new Thickness(1),
        };

        var rootGrid = new Grid { ColumnSpacing = 10 };
        rootGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        rootGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        rootGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        // Left: Server name, URL, username
        var infoStack = new StackPanel
        {
            Spacing = 3,
            VerticalAlignment = VerticalAlignment.Center,
        };

        string titleText = !string.IsNullOrWhiteSpace(bookmark.Name)
            ? bookmark.Name
            : "Unknown Server";

        infoStack.Children.Add(new TextBlock
        {
            Text = titleText,
            FontSize = 14,
            FontWeight = FontWeights.SemiBold,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });

        infoStack.Children.Add(new TextBlock
        {
            Text = bookmark.BaseUrl,
            FontSize = 12,
            Opacity = 0.72,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });

        string displayUser = !string.IsNullOrWhiteSpace(bookmark.DisplayName)
            ? bookmark.DisplayName
            : bookmark.Identity;

        if (!string.IsNullOrWhiteSpace(displayUser))
        {
            var userRow = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 4,
            };
            userRow.Children.Add(new FontIcon
            {
                Glyph = "\uE77B",
                FontSize = 11,
                Opacity = 0.65,
                VerticalAlignment = VerticalAlignment.Center,
            });
            userRow.Children.Add(new TextBlock
            {
                Text = displayUser,
                FontSize = 11,
                Opacity = 0.65,
                TextTrimming = TextTrimming.CharacterEllipsis,
                VerticalAlignment = VerticalAlignment.Center,
            });
            infoStack.Children.Add(userRow);
        }

        Grid.SetColumn(infoStack, 0);
        rootGrid.Children.Add(infoStack);

        // Middle: Latency pill badge + optional user count
        var metricsStack = new StackPanel
        {
            Spacing = 4,
            HorizontalAlignment = HorizontalAlignment.Right,
            VerticalAlignment = VerticalAlignment.Center,
        };

        metricsStack.Children.Add(BuildLatencyPill(item.LatencyMs, isLight));

        if (item.UserCount is int userCount)
        {
            int maxUsers = item.MaxUsers ?? 0;
            string userText = WorkspaceFormatting.FormatUserCountPill(userCount, maxUsers);
            if (!string.IsNullOrEmpty(userText))
            {
                bool isFull = WorkspaceFormatting.IsChannelFull(userCount, maxUsers);
                var usersRow = new StackPanel
                {
                    Orientation = Orientation.Horizontal,
                    Spacing = 4,
                    HorizontalAlignment = HorizontalAlignment.Right,
                };
                usersRow.Children.Add(new TextBlock
                {
                    Text = userText,
                    FontSize = 11,
                    FontFamily = MonoFontFamily,
                    Foreground = isFull ? (isLight ? RedLight : RedDark) : SystemGray,
                    VerticalAlignment = VerticalAlignment.Center,
                });
                usersRow.Children.Add(new FontIcon
                {
                    Glyph = "\uE716",
                    FontSize = 10,
                    Foreground = SystemGray,
                    VerticalAlignment = VerticalAlignment.Center,
                });
                metricsStack.Children.Add(usersRow);
            }
        }

        Grid.SetColumn(metricsStack, 1);
        rootGrid.Children.Add(metricsStack);

        // Right: Connect / Edit / Delete action buttons
        var actionsRow = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 4,
            VerticalAlignment = VerticalAlignment.Center,
        };

        var connectBtn = CreateCardIconButton(
            glyph: "\uE768",
            tooltip: "Connect",
            foreground: isLight ? IndigoLight : IndigoDark);
        connectBtn.Click += (_, _) => ConnectServerRequested?.Invoke(this, bookmark);
        actionsRow.Children.Add(connectBtn);

        if (!isRecent)
        {
            var editBtn = CreateCardIconButton(
                glyph: "\uE70F",
                tooltip: "Edit",
                foreground: SystemGray);
            editBtn.Click += (_, _) => EditFavouriteRequested?.Invoke(this, bookmark);
            actionsRow.Children.Add(editBtn);
        }

        var deleteBtn = CreateCardIconButton(
            glyph: "\uE74D",
            tooltip: isRecent ? "Remove" : "Delete",
            foreground: isLight ? RedLight : RedDark);
        deleteBtn.Click += (_, _) =>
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
        actionsRow.Children.Add(deleteBtn);

        Grid.SetColumn(actionsRow, 2);
        rootGrid.Children.Add(actionsRow);

        card.Child = rootGrid;
        card.ContextFlyout = BuildCardContextFlyout(bookmark, isRecent);
        card.DoubleTapped += (_, _) => ConnectServerRequested?.Invoke(this, bookmark);

        return card;
    }

    private static Border BuildLatencyPill(long? latencyMs, bool isLight)
    {
        LatencyTier tier = WorkspaceFormatting.GetLatencyTier(latencyMs);
        string label = WorkspaceFormatting.FormatLatencyLabel(latencyMs);

        (SolidColorBrush fg, SolidColorBrush bg) = tier switch
        {
            LatencyTier.Good => (isLight ? GreenLight : GreenDark, GreenPillBg),
            LatencyTier.Fair => (isLight ? YellowLight : YellowDark, YellowPillBg),
            LatencyTier.Poor => (isLight ? RedLight : RedDark, RedPillBg),
            _ => (SystemGray, GrayPillBg),
        };

        var pill = new Border
        {
            CornerRadius = new CornerRadius(999),
            Padding = new Thickness(8, 3, 8, 3),
            Background = bg,
            HorizontalAlignment = HorizontalAlignment.Right,
        };

        var row = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 4,
            VerticalAlignment = VerticalAlignment.Center,
        };
        row.Children.Add(new TextBlock
        {
            Text = label,
            FontSize = 11,
            FontWeight = FontWeights.Bold,
            FontFamily = MonoFontFamily,
            Foreground = fg,
            VerticalAlignment = VerticalAlignment.Center,
        });
        row.Children.Add(new FontIcon
        {
            Glyph = "\uE968",
            FontSize = 10,
            Foreground = fg,
            VerticalAlignment = VerticalAlignment.Center,
        });

        pill.Child = row;
        return pill;
    }

    private static Button CreateCardIconButton(string glyph, string tooltip, Brush foreground)
    {
        var button = new Button
        {
            Width = 30,
            Height = 30,
            Padding = new Thickness(0),
            CornerRadius = new CornerRadius(10),
            Background = TransparentBrush,
            BorderThickness = new Thickness(0),
            Content = new FontIcon
            {
                Glyph = glyph,
                FontSize = 13,
                Foreground = foreground,
            },
        };
        ToolTipService.SetToolTip(button, tooltip);
        return button;
    }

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
                Text = "Edit",
                Icon = new FontIcon { Glyph = "\uE70F" },
            };
            editItem.Click += (_, _) => EditFavouriteRequested?.Invoke(this, bookmark);
            flyout.Items.Add(editItem);
        }

        flyout.Items.Add(new MenuFlyoutSeparator());

        var deleteItem = new MenuFlyoutItem
        {
            Text = isRecent ? "Remove from Recents" : "Delete",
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

    private void OnLogoImageOpened(object sender, RoutedEventArgs e)
    {
        LogoImage.Visibility = Visibility.Visible;
        LogoFallbackBadge.Visibility = Visibility.Collapsed;
    }

    private void OnLogoImageFailed(object sender, ExceptionRoutedEventArgs e)
    {
        LogoImage.Visibility = Visibility.Collapsed;
        LogoFallbackBadge.Visibility = Visibility.Visible;
    }

    private void OnAddFavouriteClicked(object sender, RoutedEventArgs e)
    {
        AddFavouriteRequested?.Invoke(this, EventArgs.Empty);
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
