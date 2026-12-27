// Linked only by the Windows visual review job. No server, live account or microphone required.
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Mumbo.Core.Models;
using Mumbo.Windows.Controls;
using Mumbo.Windows.Views;
using global::Windows.Graphics.Imaging;
using global::Windows.Storage.Streams;

namespace Mumbo.Windows;

public sealed partial class MainWindow
{
    private static readonly string ReviewDir = Path.Combine(AppContext.BaseDirectory, "frames");

    internal async void RunVisualReview()
    {
        Directory.CreateDirectory(ReviewDir);
        try
        {
            await Task.Delay(700);
            _session.PropertyChanged -= OnSessionPropertyChanged;

            RootGrid.RequestedTheme = ElementTheme.Dark;
            AppWindow.ResizeClient(new global::Windows.Graphics.SizeInt32(1084, 781));
            WelcomeView.SetQuickConnectDefaults("https://example.test", "Guest");
            WelcomeView.SetFavouriteServers(new ServerBookmark[]
            {
                new("a", "Studio", "https://studio.example.test", "guest", "Guest"),
                new("b", "Community", "https://community.example.test", "guest", "Guest"),
            });
            await Frame("welcome-probing");
            WelcomeView.UpdateServerPing("a", 28, false);
            WelcomeView.UpdateServerPing("b", null, true);
            await Frame("welcome");
            var add = (Button)WelcomeView.FindName("AddFavouriteButton");
            if (add.TransformToVisual(RootGrid).TransformPoint(default).X + add.ActualWidth > RootGrid.ActualWidth)
                throw new InvalidOperationException("Favourite actions clipped");
            var nav = (ComboBox)WelcomeView.FindName("CompactNavigation");
            nav.SelectedIndex = 1;
            await Frame("quick");
            AppWindow.Resize(new global::Windows.Graphics.SizeInt32(500, 660));
            nav.SelectedIndex = 0;
            await Frame("compact");
            AppWindow.Resize(new global::Windows.Graphics.SizeInt32(1100, 820));
            await Task.Delay(400);
            RootGrid.RequestedTheme = ElementTheme.Light;
            await Frame("welcome-light");
            foreach (string toggle in new[] { "HideSidebarButton", "ShowSidebarButton" })
            {
                new Microsoft.UI.Xaml.Automation.Peers.ButtonAutomationPeer((Button)WelcomeView.FindName(toggle)).Invoke();
                await Frame(toggle == "HideSidebarButton" ? "welcome-sidebar-hidden" : "welcome-sidebar-restored");
            }

            WelcomeView.Visibility = Visibility.Collapsed;
            ConnectedWorkspaceGrid.Visibility = WorkspaceToolbar.Visibility = SidebarToggleButton.Visibility = Visibility.Visible;
            LayoutConnectedPanes();
            ConnectionStatusText.Text = "Guest · Studio";
            HeaderLatencyText.Text = "28 ms";

            static Channel ChannelFor(string name, string? parent, int limit = 0) =>
                new(name, parent, name, "", 0, limit, name, "");
            ChannelNode[] tree = [new(ChannelFor("Root", null), [
                new(ChannelFor("General", "Root", 20), [new(ChannelFor("test1", "General"), [])]),
                new(ChannelFor("Voice Test", "Root", 10), [])])];
            const string voice = "Voice Test";
            var people = new Dictionary<string, IReadOnlyList<ParticipantState>>
            {
                [voice] = [new("guest", "Guest", false, false, false, true)]
            };
            RootGrid.RequestedTheme = ElementTheme.Dark;
            await Task.Delay(250);
            ChannelTreePane.UpdateTree(tree, selectedChannelId: "Root");
            ConnectionStatusText.Text = "Guest · Studio";
            HeaderLatencyText.Text = "28 ms";
            BottomChannelNameText.Text = "Not in a voice channel";
            MessagesPane.SetHeader("Root");
            MessagesPane.SetConnected(false);
            HeaderLatencyDot.Fill = new SolidColorBrush(Microsoft.UI.Colors.MediumSeaGreen);
            await Frame("unjoined");
            await CheckChannelClicks("Voice Test", "test1");
            ChannelTreePane.UpdateTree(tree, selectedChannelId: "Root");

            LeaveVoiceButton.Visibility = Visibility.Visible;
            LeaveVoiceButton.IsEnabled = true;
            BottomChannelNameText.Text = "#Voice Test";
            BottomVoiceDot.Fill = new SolidColorBrush(Microsoft.UI.Colors.MediumSeaGreen);
            MessagesPane.SetHeader(voice);
            MessagesPane.SetConnected(true);

            var now = new DateTimeOffset(DateTime.Today.AddHours(7).AddMinutes(46));

            // Same content as the macOS chat captures (macos-612-chat-*.png), for side-by-side review.
            const string lobby = "Studio-Lobby";
            ChannelNode[] demoTree = [new(ChannelFor("Mumbo Demo", null), [
                new(ChannelFor(lobby, "Mumbo Demo"), []),
                new(ChannelFor("Design-Sync", "Mumbo Demo"), []),
                new(ChannelFor("Music-Lounge", "Mumbo Demo", 8), []),
                new(ChannelFor("AFK", "Mumbo Demo"), [])])];
            var demoPeople = new Dictionary<string, IReadOnlyList<ParticipantState>>
            {
                ["Music-Lounge"] = [new("lin", "Lin", false, false, false, false), new("pat", "Pat", true, false, false, false)]
            };
            ChatMessage[] demoMessages = [
                new("d1", lobby, "sam", "Sam", "Embedded send button sits at exact 4pt concentric inset.", now),
                new("d2", lobby, "alex", "Alex", "Image heights stay locked when scrolling upward too.", now.AddSeconds(5)),
                new("d3", lobby, "alex", "Alex", "Mixed the studio acoustics curve for today's session.", now.AddSeconds(10)),
                new("d4", lobby, "maya", "Maya", "@Alex 新的圆角很好看 https://example.test/mix", now.AddSeconds(15), MentionIdentities: ["alex"])];
            MessagesPane.LocalIdentity = "alex";
            MessagesPane.SetHeader(lobby);
            BottomChannelNameText.Text = "#" + lobby;
            foreach (var theme in new[] { ElementTheme.Light, ElementTheme.Dark })
            {
                RootGrid.RequestedTheme = theme;
                await Task.Delay(250);
                ChannelTreePane.UpdateTree(demoTree, demoPeople, lobby, lobby, unreadCountsByChannel: new Dictionary<string, int> { [lobby] = 3, ["Design-Sync"] = 12 });
                ChannelTreePane.UpdateDirectMessages(
                    [new("maya", "m1", 1, "Love the new corner radius.", "maya", DateTimeOffset.UtcNow.ToString("O"), 2, "Maya"),
                     new("lin", "m2", 2, "See you in the lounge.", "lin", DateTimeOffset.UtcNow.AddMinutes(-5).ToString("O"), 0, "Lin")],
                    "lin", "alex", onlineIdentities: new HashSet<string> { "maya" });
                MessagesPane.SetMessages(demoMessages, "alex");
                await Frame($"demo-{theme}");
            }

            ChannelTreePane.UpdateDirectMessages([], null, "guest");
            MessagesPane.LocalIdentity = "guest";
            MessagesPane.SetHeader(voice);
            BottomChannelNameText.Text = "#Voice Test";

            ChatMessage[] messages = [
                new("1", voice, "guest", "Guest", "12" + new string('3', 146), now.AddMinutes(-7)),
                new("2", voice, "guest", "Guest", "111111111", now.AddSeconds(-5)),
                new("3", voice, "guest", "Guest", "11111", now)];
            foreach (var theme in new[] { ElementTheme.Light, ElementTheme.Dark })
            {
                RootGrid.RequestedTheme = theme;
                await Task.Delay(250);
                LeaveVoiceButton.Visibility = Visibility.Visible;
                LeaveVoiceButton.IsEnabled = true;
                ConnectionStatusText.Text = "Guest · Studio";
                HeaderLatencyText.Text = "28 ms";
                HeaderLatencyDot.Fill = BottomVoiceDot.Fill;
                ChannelTreePane.UpdateTree(tree, people, voice, voice, unreadCountsByChannel: new Dictionary<string, int> { [voice] = 1 });
                MessagesPane.SetMessages(messages, "guest");
                await Frame($"chat-{theme}");
            }

            var timeline = (StackPanel)MessagesPane.FindName("MessagesListPanel");
            var row = timeline.Children.OfType<Grid>().First();
            var bubble = row.Children.OfType<StackPanel>().SingleOrDefault()
                ?? row.Children.OfType<Border>().Select(b => b.Child).OfType<StackPanel>().Single();
            var timestamp = row.Children.OfType<TextBlock>().Single();
            MessagesPane.UpdateTimestampHover(bubble, timestamp, row.ActualWidth, true);
            await Frame("hover");
            if (timestamp.Opacity < 0.9) throw new InvalidOperationException("Hover timestamp missing");
            MessagesPane.UpdateTimestampHover(bubble, timestamp, row.ActualWidth, false);

            // Long history: folded header, then the jump button once scrolled up.
            MessagesPane.SetMessages(
                Enumerable.Range(0, 80).Select(i => new ChatMessage(
                    $"h{i}", voice, i % 3 == 0 ? "ana" : "guest", i % 3 == 0 ? "Ana" : "Guest", $"Message {i}", now.AddMinutes(i - 80))),
                "guest");
            await Task.Delay(500);
            var timelineScroll = (ScrollViewer)MessagesPane.FindName("MessagesScrollViewer");
            var jump = (FrameworkElement)MessagesPane.FindName("JumpToLatestHost");
            if (jump.Visibility == Visibility.Visible) throw new InvalidOperationException("Jump button shown at bottom");
            timelineScroll.ChangeView(null, 0, null, true);
            await Frame("history-top");
            if (jump.Visibility != Visibility.Visible) throw new InvalidOperationException("Jump button missing");
            var earlier = (Button)MessagesPane.FindName("ShowEarlierButton");
            if (earlier.Visibility != Visibility.Visible) throw new InvalidOperationException("Folded history header missing");
            Invoke(earlier);
            await Task.Delay(300);
            if (earlier.Visibility == Visibility.Visible) throw new InvalidOperationException("Older history not revealed");
            if (timelineScroll.VerticalOffset < 100) throw new InvalidOperationException("Revealing history lost the reading position");

            // Composer capsule with a pending attachment and a send button.
            var strip = (StackPanel)MessagesPane.FindName("PendingAttachmentsPanel");
            strip.Children.Add(new Border { Width = 84, Height = 58, CornerRadius = new CornerRadius(12), Background = new SolidColorBrush(Microsoft.UI.Colors.SteelBlue) });
            ((FrameworkElement)MessagesPane.FindName("PendingAttachmentsStrip")).Visibility = Visibility.Visible;
            ((FrameworkElement)MessagesPane.FindName("PendingAttachmentsDivider")).Visibility = Visibility.Visible;
            var input = (TextBox)MessagesPane.FindName("ComposerTextBox");
            input.Text = "Hello";
            await Frame("composer");
            input.Text = string.Empty;
            strip.Children.Clear();
            ((FrameworkElement)MessagesPane.FindName("PendingAttachmentsStrip")).Visibility = Visibility.Collapsed;
            ((FrameworkElement)MessagesPane.FindName("PendingAttachmentsDivider")).Visibility = Visibility.Collapsed;
            MessagesPane.SetMessages(messages, "guest");
            await Task.Delay(300);

            const string light = "att_00000000000000000000000000000001";
            const string dark = "att_00000000000000000000000000000002";
            MessagesPane.SetAnimationsEnabled(true);
            MessagesPane.LoadAttachmentBytesAsync = (id, _, ct) =>
                File.ReadAllBytesAsync(Path.Combine(ReviewDir, id == light ? "chat-Light.png" : "chat-Dark.png"), ct);
            MessagesPane.AppendMessage(new ChatMessage("4", voice, "guest", "Guest", "", now, AttachmentIds: [light, dark]), "guest");
            await Task.Delay(700);
            var stack = Descendant<PhotoStackControl>(MessagesPane) ?? throw new InvalidOperationException("Missing photo stack");
            stack.Focus(FocusState.Programmatic);
            var deck = (Grid)stack.FindName("StackDeckCanvas");
            var cards = deck.Children.OfType<Border>().Where(b => b.Child is Grid).ToArray();
            if (cards.Length != 2 || cards.Any(b => Descendant<Image>(b)?.Source is not BitmapImage))
                throw new InvalidOperationException("Missing decoded photo");
            stack.ApplyTopCardDrag(120);
            await Frame("photos");
            stack.ApplyTopCardDrag(0);
            Invoke((Button)stack.FindName("StackNextButton"));
            await Frame("next");
            if (!((TextBlock)stack.FindName("StackCounterText")).Text.StartsWith("2", StringComparison.Ordinal))
                throw new InvalidOperationException("Photo did not advance");
            Invoke((Button)stack.FindName("SwitchToGridButton"));
            await Frame("grid");
            if (((Grid)stack.FindName("StackModeRoot")).Visibility == Visibility.Visible)
                throw new InvalidOperationException("Stack did not switch to grid");

            MessagesPane.AppendMessage(new ChatMessage("5", voice, "guest", "Guest", "Image above text", now, AttachmentIds: [light]), "guest");
            await Task.Delay(700);
            await Frame("image-text");

            await CheckFirstChannelEntry(light, dark);

            var prefs = new PreferencesView { RequestedTheme = ElementTheme.Dark };
            Content = prefs;
            AppWindow.Resize(new global::Windows.Graphics.SizeInt32(916, 680));
            prefs.SelectTab(PreferencesTab.Audio);
            await Task.Delay(700);
            var card = (VoiceEnhancementSettingsCard)prefs.FindName("VoiceEnhancementCard");
            var scroll = (ScrollViewer)prefs.FindName("PreferenceScroll");
            var heading = (TextBlock)prefs.FindName("VoiceHeading");
            scroll.ChangeView(null, scroll.VerticalOffset + heading.TransformToVisual(scroll).TransformPoint(default).Y - 4, null, true);
            await Frame("audio");
            var picker = (ComboBox)card.FindName("TierPicker");
            picker.SelectedIndex = 0;
            Invoke((Button)card.FindName("TierStandardButton"));
            await Task.Delay(300);
            if (picker.SelectedIndex != 1) throw new InvalidOperationException("Tier controls diverged");
            prefs.RequestedTheme = ElementTheme.Light;
            await Frame("audio-light");
            Environment.Exit(0);
        }
        catch (Exception ex)
        {
            File.WriteAllText(Path.Combine(ReviewDir, "error.txt"), ex.ToString());
            Environment.Exit(1);
        }
    }

    // Real mouse input, because only the system decides which clicks become Tapped or DoubleTapped.
    private async Task CheckChannelClicks(string target, string other)
    {
        ChannelTreePane.ChannelSelected -= ChannelTreePane_ChannelSelected;
        ChannelTreePane.ChannelJoinRequested -= ChannelTreePane_ChannelJoinRequested;
        var selected = new List<string>();
        var joined = new List<string>();
        void OnSelected(object? sender, Channel channel) => selected.Add(channel.Id);
        void OnJoin(object? sender, Channel channel) => joined.Add(channel.Id);
        ChannelTreePane.ChannelSelected += OnSelected;
        ChannelTreePane.ChannelJoinRequested += OnJoin;
        nint hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
        SetForegroundWindow(hwnd);

        async Task Click(string channel, int count, string[] expectedJoins, string what)
        {
            await Task.Delay(900); // Longer than any double-click interval, so checks stay independent.
            selected.Clear();
            joined.Clear();
            for (int i = 0; i < count; i++)
            {
                FrameworkElement row = ByName(ChannelTreePane, $"Channel {channel}")
                    ?? throw new InvalidOperationException($"No row for {channel}");
                var point = row.TransformToVisual(null).TransformPoint(new(row.ActualWidth / 2, row.ActualHeight / 2));
                var screen = new ScreenPoint
                {
                    X = (int)(point.X * Content.XamlRoot.RasterizationScale),
                    Y = (int)(point.Y * Content.XamlRoot.RasterizationScale),
                };
                ClientToScreen(hwnd, ref screen);
                SetCursorPos(screen.X, screen.Y);
                await Task.Delay(40);
                mouse_event(0x0002, 0, 0, 0, 0);
                await Task.Delay(30);
                mouse_event(0x0004, 0, 0, 0, 0);
                await Task.Delay(60);
            }

            await Task.Delay(400);
            if (!joined.SequenceEqual(expectedJoins) || !selected.Contains(channel))
                throw new InvalidOperationException(
                    $"{what}: joined [{string.Join(", ", joined)}], selected [{string.Join(", ", selected)}]");
        }

        await Click(other, 1, [], "Single click");
        await Click(target, 2, [target], "Double-click on an unselected channel");
        await Click(target, 2, [target], "Double-click on the selected channel");
        await Click(target, 1, [], "Single click on the selected channel");

        ChannelTreePane.ChannelSelected -= OnSelected;
        ChannelTreePane.ChannelJoinRequested -= OnJoin;
    }

    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
    private struct ScreenPoint
    {
        public int X;
        public int Y;
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(nint hwnd);

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern bool ClientToScreen(nint hwnd, ref ScreenPoint point);

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern bool SetCursorPos(int x, int y);

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern void mouse_event(uint flags, uint dx, uint dy, uint data, nuint extraInfo);

    private static FrameworkElement? ByName(DependencyObject root, string name)
    {
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); ++i)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is FrameworkElement element && Microsoft.UI.Xaml.Automation.AutomationProperties.GetName(element) == name) return element;
            if (ByName(child, name) is { } found) return found;
        }
        return null;
    }

    // First entry into a channel with history: preview, join, then history plus the join notice, at the
    // display scales that Windows offers. The report survives a crash or a hang of the UI thread.
    private async Task CheckFirstChannelEntry(string photo, string otherPhoto)
    {
        string report = Path.Combine(ReviewDir, "first-entry.txt");
        const string channel = "history";
        DateTimeOffset start = DateTimeOffset.Now.AddHours(-3);
        ChatMessage[] history = [.. Enumerable.Range(0, 100).Select(i => new ChatMessage(
            $"p{i}", channel, $"person{i % 4}", $"Person {i % 4}", i % 7 == 0 ? "" : $"Message {i} " + new string('x', i % 50), start.AddMinutes(i),
            AttachmentIds: i % 14 == 0 ? [photo, otherPhoto] : i % 7 == 0 ? [photo] : null))];
        ChatMessage[] joined = [.. history, new ChatMessage("join", channel, "system", "System", "Joined #history.", DateTimeOffset.Now, IsSystem: true)];

        string step = "start";
        long worst = 0;
        using var stop = new CancellationTokenSource();
        var watchdog = new Thread(() =>
        {
            while (!stop.IsCancellationRequested)
            {
                using var beat = new ManualResetEventSlim();
                long sent = Environment.TickCount64;
                DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.High, beat.Set);
                if (!beat.Wait(15000))
                {
                    File.AppendAllText(report, $"{step}: UI thread stuck for 15 s\n");
                    Environment.Exit(3);
                }

                worst = Math.Max(worst, Environment.TickCount64 - sent);
                Thread.Sleep(5);
            }
        }) { IsBackground = true };
        watchdog.Start();

        foreach (float scale in new[] { 1f, 1.25f, 1.5f, 1.75f, 2f })
        {
            using var island = new Microsoft.UI.Xaml.Hosting.DesktopWindowXamlSource();
            island.Initialize(AppWindow.Id);
            island.SiteBridge.OverrideScale = scale;
            island.SiteBridge.MoveAndResize(new global::Windows.Graphics.RectInt32(0, 0, (int)(700 * scale), (int)(600 * scale)));
            island.SiteBridge.Show();
            var pane = new MessagesPane { LocalIdentity = "guest", RequestedTheme = ElementTheme.Dark };
            pane.LoadAttachmentBytesAsync = MessagesPane.LoadAttachmentBytesAsync;
            island.Content = pane;
            await Task.Delay(400);

            async Task Step(string name, Action action)
            {
                step = $"scale {scale} (actual {pane.XamlRoot.RasterizationScale}), {name}";
                File.AppendAllText(report, step + " ...\n");
                worst = 0;
                action();
                await Task.Delay(1200);
                var avatars = new List<double>();
                CollectAvatarSizes((DependencyObject)pane.FindName("MessagesListPanel"), avatars);
                File.AppendAllText(report, $"  longest UI pause {worst} ms, avatar size {(avatars.Count == 0 ? 0 : avatars.Min()):0.##}-{(avatars.Count == 0 ? 0 : avatars.Max()):0.##}\n");
                if (avatars.Count == 0 || avatars.Max() > 24.5 || worst > 3000)
                    throw new InvalidOperationException($"First channel entry: {step}: pause {worst} ms, {avatars.Count} avatars");
            }

            await Step("preview", () => { pane.SetConnected(false); pane.SetMessages(history, "guest"); });
            await Step("join", () => { pane.SetConnected(true); pane.SetMessages(joined, "guest"); });
            pane.CancelPendingLoads();
            island.Content = null;
        }

        stop.Cancel();
    }

    private static void CollectAvatarSizes(DependencyObject root, List<double> sizes)
    {
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); ++i)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is Border { Child: TextBlock { Text: "P" } } avatar) sizes.Add(avatar.ActualHeight);
            CollectAvatarSizes(child, sizes);
        }
    }

    private static void Invoke(Button button) =>
        ((IInvokeProvider)new ButtonAutomationPeer(button).GetPattern(PatternInterface.Invoke)).Invoke();

    private static T? Descendant<T>(DependencyObject root) where T : DependencyObject
    {
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); ++i)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is T match) return match;
            if (Descendant<T>(child) is T found) return found;
        }
        return null;
    }

    private async Task Frame(string name)
    {
        await Task.Delay(550);
        var bitmap = new RenderTargetBitmap();
        await bitmap.RenderAsync(Content);
        var pixels = await bitmap.GetPixelsAsync();
        using var reader = DataReader.FromBuffer(pixels);
        byte[] data = new byte[pixels.Length];
        reader.ReadBytes(data);
        using var stream = new InMemoryRandomAccessStream();
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream);
        encoder.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied,
            (uint)bitmap.PixelWidth, (uint)bitmap.PixelHeight, 96, 96, data);
        await encoder.FlushAsync();
        stream.Seek(0);
        using var png = new DataReader(stream);
        await png.LoadAsync((uint)stream.Size);
        byte[] bytes = new byte[stream.Size];
        png.ReadBytes(bytes);
        File.WriteAllBytes(Path.Combine(ReviewDir, name + ".png"), bytes);
    }
}
