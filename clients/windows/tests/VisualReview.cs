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

            LeaveVoiceButton.Visibility = Visibility.Visible;
            LeaveVoiceButton.IsEnabled = true;
            BottomChannelNameText.Text = "#Voice Test";
            BottomVoiceDot.Fill = new SolidColorBrush(Microsoft.UI.Colors.MediumSeaGreen);
            MessagesPane.SetHeader(voice);
            MessagesPane.SetConnected(true);

            var now = new DateTimeOffset(DateTime.Today.AddHours(7).AddMinutes(46));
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
