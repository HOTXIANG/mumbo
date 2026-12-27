using System.Globalization;
using System.Runtime.InteropServices;
using Microsoft.UI;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Color = global::Windows.UI.Color;
using Rect = global::Windows.Foundation.Rect;
using RectInt32 = global::Windows.Graphics.RectInt32;

namespace Mumbo.Windows.MacControls.Gallery;

/// <summary>
/// Sample page for the macOS-style controls. Same size and sample channel as the macOS reference capture
/// (docs/ui-reference/apple-native-parity/screenshots/macos-612-chat-*.png). Synthetic data only.
/// </summary>
/// <remarks>
/// Environment variables used by CI: MUMBO_GALLERY_THEME (light or dark), MUMBO_GALLERY_SCALE (for example 2)
/// and MUMBO_GALLERY_DRAFT (text already typed into the composer).
/// </remarks>
public sealed partial class MacGalleryWindow : Window
{
    private const double SceneWidth = 920;
    private const double SceneHeight = 680;

    private readonly double _scale;
    private MacMessageBubble? _lastSent;
    private RectInt32[] _clickableAreas = [];

    public MacGalleryWindow()
    {
        Application.Current.Resources.MergedDictionaries.Add(
            new ResourceDictionary { Source = new Uri("ms-appx:///MacControls/MacTheme.xaml") });
        InitializeComponent();

        ExtendsContentIntoTitleBar = true;
        SetTitleBar(DragStrip);
        AppWindow.TitleBar.PreferredHeightOption = Microsoft.UI.Windowing.TitleBarHeightOption.Tall;

        _scale = double.TryParse(Environment.GetEnvironmentVariable("MUMBO_GALLERY_SCALE"), NumberStyles.Float, CultureInfo.InvariantCulture, out double scale)
            ? Math.Clamp(scale, 0.5, 4)
            : 1;
        if (_scale != 1)
        {
            Host.Children.Clear();
            Scene.Width = SceneWidth;
            Scene.Height = SceneHeight;
            Host.Children.Add(new Viewbox { Child = Scene });
        }

        double pixels = GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this)) / 96.0 * _scale;
        AppWindow.ResizeClient(new global::Windows.Graphics.SizeInt32((int)(SceneWidth * pixels), (int)(SceneHeight * pixels)));

        FillSidebar();
        FillTimeline();
        ServersPage.ServerOpened += (_, _) => ShowPage(chat: true);
        ShowPage(string.Equals(Environment.GetEnvironmentVariable("MUMBO_GALLERY_PAGE"), "chat", StringComparison.OrdinalIgnoreCase));
        Scene.LayoutUpdated += (_, _) => KeepToolsClickable();

        Composer.PlusMenu = CreatePlusMenu();
        Composer.Submitted += (_, text) => Send(text);
        Host.ActualThemeChanged += (_, _) => UpdateCaptionButtons();
        Host.Loaded += (_, _) =>
        {
            UpdateCaptionButtons();

            // ResizeClient still adds a title bar that this window draws itself, so take the extra height back.
            int extra = (int)Math.Round((Host.ActualHeight * Host.XamlRoot.RasterizationScale) - (SceneHeight * pixels));
            AppWindow.Resize(new global::Windows.Graphics.SizeInt32(AppWindow.Size.Width, AppWindow.Size.Height - extra));

            if (Environment.GetEnvironmentVariable("MUMBO_GALLERY_DRAFT") is { Length: > 0 } draft)
            {
                Composer.Text = draft;
                Composer.FocusInput();
            }
        };

        Host.RequestedTheme = Environment.GetEnvironmentVariable("MUMBO_GALLERY_THEME")?.ToLowerInvariant() switch
        {
            "light" => ElementTheme.Light,
            "dark" => ElementTheme.Dark,
            _ => ElementTheme.Default,
        };
    }

    private void ThemeButton_Click(object sender, RoutedEventArgs e) =>
        Host.RequestedTheme = Host.ActualTheme == ElementTheme.Dark ? ElementTheme.Light : ElementTheme.Dark;

    private void PageButton_Click(object sender, RoutedEventArgs e) => ShowPage(chat: ChatPage.Visibility == Visibility.Collapsed);

    private void SidebarButton_Click(object sender, RoutedEventArgs e)
    {
        bool open = ChatSidebar.Visibility == Visibility.Collapsed;
        ChatSidebar.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        ServersPage.IsSidebarOpen = open;
        SidebarTool.Margin = new Thickness(open ? 216 : 8, 6, 0, 0);
        ChatHeader.Margin = new Thickness(open ? 7 : 52, 0, 0, 0);
    }

    private void ShowPage(bool chat)
    {
        ChatPage.Visibility = chat ? Visibility.Visible : Visibility.Collapsed;
        ServersPage.Visibility = chat ? Visibility.Collapsed : Visibility.Visible;
        ServerTools.Visibility = ServersPage.Visibility;
    }

    /// <summary>The title strip drags the window, so the buttons drawn over it must be cut out of the drag area.</summary>
    private void KeepToolsClickable()
    {
        if (Scene.XamlRoot is not { } root)
        {
            return;
        }

        RectInt32[] areas = [.. new FrameworkElement[] { SidebarTool, Tools }.Select(element =>
        {
            Rect bounds = element.TransformToVisual(null).TransformBounds(new Rect(0, 0, element.ActualWidth, element.ActualHeight));
            double scale = root.RasterizationScale;
            return new RectInt32((int)(bounds.X * scale), (int)(bounds.Y * scale), (int)(bounds.Width * scale), (int)(bounds.Height * scale));
        })];
        if (!areas.SequenceEqual(_clickableAreas))
        {
            _clickableAreas = areas;
            InputNonClientPointerSource.GetForWindowId(AppWindow.Id).SetRegionRects(NonClientRegionKind.Passthrough, areas);
        }
    }

    private void FillSidebar()
    {
        var lobby = new MacSidebarItem { Title = "Studio-Lobby", IsActive = true, UnreadCount = 3 };
        Sidebar.Items =
        [
            new MacSidebarItem
            {
                Title = "Mumbo Demo",
                Children =
                [
                    lobby,
                    new MacSidebarItem { Title = "Design-Sync", UnreadCount = 12 },
                    new MacSidebarItem
                    {
                        Title = "Music-Lounge",
                        Occupancy = "2/8",
                        Children =
                        [
                            new MacSidebarItem { Title = "Lin", IsPerson = true },
                            new MacSidebarItem { Title = "Pat", IsPerson = true, IsTalking = true },
                        ],
                    },
                    new MacSidebarItem { Title = "AFK" },
                    new MacSidebarItem { Title = "游戏开黑", UnreadCount = 128 },
                ],
            },
        ];
        Sidebar.SelectionChanged += (_, item) =>
        {
            if (!item.IsPerson)
            {
                item.UnreadCount = 0;
                ShowChannel(item.Title);
            }
        };
        ShowChannel(lobby.Title);
    }

    private void ShowChannel(string title)
    {
        ChannelTitle.Text = title;
        Composer.Placeholder = $"Message #{title}";
    }

    private void FillTimeline()
    {
        Add(new MacMessageBubble { Sender = "Sam", Time = "13:24", Text = "Embedded send button sits at exact 4pt concentric inset.", ShowsTail = true });
        Add(new MacMessageBubble { IsOutgoing = true, Text = "Image heights stay locked when scrolling upward too." }, newGroup: true);
        _lastSent = new MacMessageBubble { IsOutgoing = true, Text = "Mixed the studio acoustics curve for today's session.", ShowsTail = true, Status = "Delivered" };
        Add(_lastSent);
        Add(new MacMessageBubble { Sender = "Maya", Time = "13:24", Text = "今晚八点一起开黑吗？我把麦克风降噪也调好了。" }, newGroup: true);
        Add(new MacMessageBubble { Text = "长消息会自动换行：这一条同时包含中文、English words 和数字 1234567890，用来检查中英文混排时的行高、标点和气泡宽度是否和 macOS 版一致。", ShowsTail = true });
        Add(new MacMessageBubble { IsOutgoing = true, Text = "好的，八点见！", ShowsTail = true }, newGroup: true);
    }

    private void Add(MacMessageBubble bubble, bool newGroup = false)
    {
        // Groups are 12 apart, messages inside a group 4; the opposite side keeps at least 48 free.
        bubble.Margin = new Thickness(bubble.IsOutgoing ? 48 : 0, Timeline.Children.Count == 0 ? 0 : newGroup ? 14 : 4, bubble.IsOutgoing ? 0 : 48, 0);
        Timeline.Children.Add(bubble);
    }

    private async void Send(string text)
    {
        if (_lastSent is not null)
        {
            _lastSent.Status = null;
        }

        bool continuesGroup = Timeline.Children[^1] is MacMessageBubble { IsOutgoing: true };
        if (continuesGroup)
        {
            ((MacMessageBubble)Timeline.Children[^1]).ShowsTail = false;
        }

        _lastSent = new MacMessageBubble { IsOutgoing = true, Text = text, ShowsTail = true, Status = "Delivered" };
        AddAnimated(_lastSent, !continuesGroup);

        await Task.Delay(900);
        AddAnimated(new MacMessageBubble { Sender = "Maya", Time = DateTime.Now.ToString("HH:mm", CultureInfo.InvariantCulture), Text = "收到：" + text, ShowsTail = true }, newGroup: true);
    }

    private void AddAnimated(MacMessageBubble bubble, bool newGroup)
    {
        bubble.PlayEntrance();
        Add(bubble, newGroup);
        Timeline.UpdateLayout();
        Scroller.ChangeView(null, Scroller.ScrollableHeight, null);
    }

    private static MenuFlyout CreatePlusMenu()
    {
        var menu = new MenuFlyout();
        foreach ((string text, string icon) in new[] { ("Send Image", "MacIconImage"), ("Send File", "MacIconFile"), ("Share Screen", "MacIconScreen") })
        {
            menu.Items.Add(new MenuFlyoutItem
            {
                Text = text,
                Icon = new PathIcon { Data = (Geometry)Microsoft.UI.Xaml.Markup.XamlBindingHelper.ConvertValue(typeof(Geometry), Application.Current.Resources[icon]) },
            });
        }

        return menu;
    }

    private void UpdateCaptionButtons()
    {
        bool dark = Host.ActualTheme == ElementTheme.Dark;
        Color text = dark ? Colors.White : Colors.Black;
        AppWindow.TitleBar.ButtonForegroundColor = text;
        AppWindow.TitleBar.ButtonHoverForegroundColor = text;
        AppWindow.TitleBar.ButtonHoverBackgroundColor = Color.FromArgb(0x1A, text.R, text.G, text.B);
        AppWindow.TitleBar.ButtonBackgroundColor = Colors.Transparent;
        AppWindow.TitleBar.ButtonInactiveBackgroundColor = Colors.Transparent;
    }

    [LibraryImport("user32.dll")]
    private static partial uint GetDpiForWindow(nint window);
}
