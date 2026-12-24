using System.ComponentModel;
using System.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Windows.Services;
using Windows.UI;
using WinRT.Interop;

namespace Mumbo.Windows;

/// <summary>
/// Primary WinUI 3 window hosting the hierarchical channel tree, server connection
/// panel, participant list, and bottom audio control bar.
/// </summary>
public sealed partial class MainWindow : Window
{
    private readonly MumboSessionStore _session;
    private readonly Win32HotKeyService _hotKeyService = new();
    private readonly Dictionary<string, ParticipantIndicatorVisual> _treeParticipantVisuals =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, ParticipantIndicatorVisual> _listParticipantVisuals =
        new(StringComparer.Ordinal);
    private readonly SolidColorBrush _speakingBrush;
    private readonly SolidColorBrush _speakingHaloBrush;
    private readonly SolidColorBrush _idleDotBrush;
    private readonly SolidColorBrush _mutedDotBrush;
    private readonly SolidColorBrush _transparentBrush;
    private string _lastTreeSignature = string.Empty;
    private string _lastParticipantsSignature = string.Empty;
    private double _lastLocalVadPercent = -1;
    private bool? _lastLocalSpeaking;
    private bool? _lastLocalMuted;
    private int _uiUpdatePending;
    private bool _isPttButtonPressed;
    private bool _isHotKeyPttActive;
    private bool _isUpdatingAudioDevicePickers;
    private bool _isClosed;

    public MainWindow(MumboSessionStore session)
    {
        _session = session ?? throw new ArgumentNullException(nameof(session));
        InitializeComponent();

        _speakingBrush = new SolidColorBrush(Color.FromArgb(255, 34, 197, 94));
        _speakingHaloBrush = new SolidColorBrush(Color.FromArgb(72, 34, 197, 94));
        _idleDotBrush = new SolidColorBrush(Color.FromArgb(180, 128, 128, 128));
        _mutedDotBrush = new SolidColorBrush(Color.FromArgb(220, 239, 68, 68));
        _transparentBrush = new SolidColorBrush(Color.FromArgb(0, 0, 0, 0));

        SystemBackdrop = new MicaBackdrop();
        LoadCoreVersionBadge();
        SeedBookmarkInputs();

        _hotKeyService.HotKeyPressed += OnHotKeyPressed;
        _hotKeyService.HotKeyReleased += OnHotKeyReleased;
        RegisterDefaultPttHotKey();

        PttButton.PointerCaptureLost += PttButton_PointerEnded;
        PttButton.PointerCanceled += PttButton_PointerEnded;
        Activated += MainWindow_Activated;
        _session.PropertyChanged += OnSessionPropertyChanged;
        Closed += MainWindow_Closed;
        UpdateUi();
        _ = RestoreAudioDevicePreferencesSafeAsync();
    }

    private async Task RestoreAudioDevicePreferencesSafeAsync()
    {
        try
        {
            await _session.RestoreAudioDevicePreferencesAsync();
        }
        catch
        {
            // Non-fatal fallback toast is surfaced by MumboSessionStore.
        }
    }

    private void LoadCoreVersionBadge()
    {
        try
        {
            string version = MumboCoreNative.GetVersion();
            CoreVersionText.Text = $"core v{version}";
        }
        catch (DllNotFoundException)
        {
            CoreVersionText.Text = "core DLL not found";
        }
    }

    private void SeedBookmarkInputs()
    {
        ServerBookmark bookmark = _session.Bookmarks.FirstOrDefault() ?? ServerBookmark.CreateDefault();
        ServerUrlBox.Text = bookmark.BaseUrl;
        IdentityBox.Text = bookmark.Identity;
        DisplayNameBox.Text = bookmark.DisplayName;
    }

    private void RegisterDefaultPttHotKey()
    {
        nint hwnd = WindowNative.GetWindowHandle(this);
        _hotKeyService.Register(hwnd, GlobalHotkeyConfig.DefaultPtt());
    }

    private void MainWindow_Closed(object sender, WindowEventArgs args)
    {
        _isClosed = true;
        _session.PropertyChanged -= OnSessionPropertyChanged;
        Activated -= MainWindow_Activated;
        PttButton.PointerCaptureLost -= PttButton_PointerEnded;
        PttButton.PointerCanceled -= PttButton_PointerEnded;
        _hotKeyService.HotKeyPressed -= OnHotKeyPressed;
        _hotKeyService.HotKeyReleased -= OnHotKeyReleased;
        _treeParticipantVisuals.Clear();
        _listParticipantVisuals.Clear();

        bool hadActivePtt = _isPttButtonPressed || _isHotKeyPttActive;
        _isPttButtonPressed = false;
        _isHotKeyPttActive = false;
        if (hadActivePtt)
        {
            _ = _session.SetPushToTalkActiveAsync(false);
        }

        _hotKeyService.Dispose();
    }

    private void MainWindow_Activated(object sender, WindowActivatedEventArgs args)
    {
        if (!_isClosed && args.WindowActivationState == WindowActivationState.Deactivated)
        {
            _ = ReleasePttButtonAsync();
        }
    }

    private void OnHotKeyPressed(object? sender, EventArgs e)
    {
        DispatcherQueue?.TryEnqueue(async () =>
        {
            if (_isClosed || _session.TransmitMode != TransmitMode.PushToTalk)
            {
                return;
            }

            _isHotKeyPttActive = true;
            await _session.SetPushToTalkActiveAsync(true);
        });
    }

    private void OnHotKeyReleased(object? sender, EventArgs e)
    {
        DispatcherQueue?.TryEnqueue(async () =>
        {
            if (_isClosed || !_isHotKeyPttActive)
            {
                return;
            }

            _isHotKeyPttActive = false;
            if (_session.TransmitMode == TransmitMode.PushToTalk)
            {
                await _session.SetPushToTalkActiveAsync(false);
            }
        });
    }

    private void OnSessionPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (_isClosed || Interlocked.Exchange(ref _uiUpdatePending, 1) != 0)
        {
            return;
        }

        if (DispatcherQueue is null || !DispatcherQueue.TryEnqueue(() =>
            {
                Interlocked.Exchange(ref _uiUpdatePending, 0);
                if (!_isClosed)
                {
                    UpdateUi();
                }
            }))
        {
            Interlocked.Exchange(ref _uiUpdatePending, 0);
        }
    }

    private void UpdateUi()
    {
        bool connected = _session.IsConnected;
        WelcomePanel.Visibility = connected ? Visibility.Collapsed : Visibility.Visible;
        DetailsPanel.Visibility = connected ? Visibility.Visible : Visibility.Collapsed;
        DisconnectButton.Visibility = connected ? Visibility.Visible : Visibility.Collapsed;
        RefreshButton.IsEnabled = connected && !_session.IsBusy;
        NewChannelButton.IsEnabled = connected && !_session.IsBusy;
        LeaveChannelButton.IsEnabled = _session.VoiceState != VoiceConnectionState.Disconnected;

        ConnectionStatusText.Text = connected && _session.ServerInfo is not null
            ? $"{_session.ServerInfo.Name} ({_session.LatencyMs ?? 0} ms)"
            : "Disconnected";

        VoiceStateText.Text = _session.ActiveChannelId is not null
            ? $"Voice: {_session.VoiceState} ({_session.ActiveChannelId})"
            : $"Voice: {_session.VoiceState}";

        MuteButton.IsChecked = _session.IsMuted;
        DeafenButton.IsChecked = _session.IsDeafened;

        UpdateLocalVadMeter();
        RebuildChannelTreeView();
        UpdateSelectedChannelDetails();
        UpdateParticipantsList();
        UpdateAudioDevicePickers();
        UpdateToastBar();
    }

    private void UpdateLocalVadMeter()
    {
        bool connected = _session.VoiceState == VoiceConnectionState.Connected;
        bool mutedOrDeafened = _session.IsMuted || _session.IsDeafened;
        double levelPercent = !connected || mutedOrDeafened || !_session.IsTransmitting
            ? 0d
            : Math.Clamp(_session.LocalAudioLevel * 100d, 0d, 100d);
        bool localParticipantSpeaking = _session.Participants.Any(p => p.IsLocal && p.IsSpeaking);
        bool isSpeaking = connected && !mutedOrDeafened && _session.IsTransmitting
            && (levelPercent >= 4.5d || localParticipantSpeaking);

        if (Math.Abs(levelPercent - _lastLocalVadPercent) >= 0.5d
            || (levelPercent == 0d && _lastLocalVadPercent != 0d))
        {
            LocalVadLevelBar.Value = levelPercent;
            _lastLocalVadPercent = levelPercent;
        }

        if (_lastLocalSpeaking != isSpeaking || _lastLocalMuted != mutedOrDeafened)
        {
            LocalSpeakingDot.Fill = isSpeaking
                ? _speakingBrush
                : mutedOrDeafened
                    ? _mutedDotBrush
                    : _idleDotBrush;
            _lastLocalSpeaking = isSpeaking;
            _lastLocalMuted = mutedOrDeafened;
        }
    }

    private void UpdateAudioDevicePickers()
    {
        _isUpdatingAudioDevicePickers = true;
        try
        {
            PopulateDeviceComboBox(InputDeviceComboBox, _session.InputDevices, _session.SelectedInputDeviceId);
            PopulateDeviceComboBox(OutputDeviceComboBox, _session.OutputDevices, _session.SelectedOutputDeviceId);
        }
        finally
        {
            _isUpdatingAudioDevicePickers = false;
        }
    }

    private static void PopulateDeviceComboBox(
        ComboBox comboBox,
        IReadOnlyList<AudioDeviceInfo> devices,
        string? selectedDeviceId)
    {
        var desired = new List<AudioDeviceComboItem>(devices.Count + 1)
        {
            new(null, "System Default"),
        };
        AudioDeviceComboItem selectedItem = desired[0];
        foreach (AudioDeviceInfo device in devices)
        {
            string label = string.IsNullOrWhiteSpace(device.Name) ? device.Id : device.Name;
            var item = new AudioDeviceComboItem(device.Id, label);
            desired.Add(item);
            if (selectedDeviceId is not null
                && string.Equals(device.Id, selectedDeviceId, StringComparison.Ordinal))
            {
                selectedItem = item;
            }
        }

        bool itemsChanged = comboBox.Items.Count != desired.Count;
        if (!itemsChanged)
        {
            for (int i = 0; i < desired.Count; i++)
            {
                if (comboBox.Items[i] is not AudioDeviceComboItem existing || existing != desired[i])
                {
                    itemsChanged = true;
                    break;
                }
            }
        }

        if (itemsChanged)
        {
            comboBox.Items.Clear();
            foreach (AudioDeviceComboItem item in desired)
            {
                comboBox.Items.Add(item);
            }
        }

        comboBox.SelectedItem = selectedItem;
    }

    private void RebuildChannelTreeView()
    {
        string signature = BuildChannelTreeSignature(_session.ChannelTree);
        if (!string.Equals(signature, _lastTreeSignature, StringComparison.Ordinal))
        {
            _lastTreeSignature = signature;
            _treeParticipantVisuals.Clear();
            ChannelTreeView.RootNodes.Clear();
            foreach (ChannelNode node in _session.ChannelTree)
            {
                ChannelTreeView.RootNodes.Add(BuildTreeNode(node));
            }

            return;
        }

        UpdateTreeParticipantVisuals(_session.ChannelTree);
    }

    private string BuildChannelTreeSignature(IReadOnlyList<ChannelNode> nodes)
    {
        var sb = new StringBuilder();
        AppendTreeSignature(sb, nodes);
        return sb.ToString();
    }

    private void AppendTreeSignature(StringBuilder sb, IReadOnlyList<ChannelNode> nodes)
    {
        foreach (ChannelNode node in nodes)
        {
            sb.Append("C:").Append(node.Channel.Id).Append('=').Append(node.Channel.Name).Append('[');
            foreach (ParticipantState participant in _session.GetParticipantsForChannel(node.Channel.Id))
            {
                sb.Append("P:").Append(participant.Identity).Append('=').Append(participant.DisplayName).Append(';');
            }

            AppendTreeSignature(sb, node.Children);
            sb.Append(']');
        }
    }

    private void UpdateTreeParticipantVisuals(IReadOnlyList<ChannelNode> nodes)
    {
        foreach (ChannelNode node in nodes)
        {
            foreach (ParticipantState participant in _session.GetParticipantsForChannel(node.Channel.Id))
            {
                string key = $"{node.Channel.Id}\u001F{participant.Identity}";
                if (_treeParticipantVisuals.TryGetValue(key, out ParticipantIndicatorVisual? visual))
                {
                    ApplyParticipantVisual(visual, participant);
                }
            }

            UpdateTreeParticipantVisuals(node.Children);
        }
    }

    private TreeViewNode BuildTreeNode(ChannelNode model)
    {
        var treeNode = new TreeViewNode
        {
            Content = new ChannelTreeItem(model.Channel),
            IsExpanded = true,
        };
        foreach (ParticipantState participant in _session.GetParticipantsForChannel(model.Channel.Id))
        {
            ParticipantIndicatorVisual visual = CreateParticipantVisual(levelBarWidth: 48d);
            ApplyParticipantVisual(visual, participant);
            _treeParticipantVisuals[$"{model.Channel.Id}\u001F{participant.Identity}"] = visual;
            treeNode.Children.Add(new TreeViewNode
            {
                Content = visual.Root,
            });
        }

        foreach (ChannelNode child in model.Children)
        {
            treeNode.Children.Add(BuildTreeNode(child));
        }

        return treeNode;
    }

    private void UpdateSelectedChannelDetails()
    {
        Channel? selected = _session.Channels.FirstOrDefault(c => c.Id == _session.SelectedChannelId);
        if (selected is null)
        {
            SelectedChannelNameText.Text = "Select a channel";
            SelectedChannelMetaText.Text = string.Empty;
            ChannelPolicyBadgesPanel.Visibility = Visibility.Collapsed;
            SelectedChannelDescText.Text = string.Empty;
            JoinChannelButton.IsEnabled = false;
            DeleteChannelButton.IsEnabled = false;
            return;
        }

        SelectedChannelNameText.Text = selected.Name;
        SelectedChannelMetaText.Text = $"ID: {selected.Id}  |  Room: {selected.RoomName}";
        E2eeBadgeText.Text = selected.E2eeEnabled
            ? $"E2EE: {selected.E2eeMode}"
            : "E2EE: Off";
        ScreenShareBadgeText.Text = selected.AllowScreenShare
            ? "Screen Share: Allowed"
            : "Screen Share: Off";
        VideoBadgeText.Text = selected.AllowVideo
            ? "Video: Allowed"
            : "Video: Off";
        ChannelPolicyBadgesPanel.Visibility = Visibility.Visible;
        SelectedChannelDescText.Text = selected.Description;
        JoinChannelButton.IsEnabled = !_session.IsBusy;
        DeleteChannelButton.IsEnabled = !_session.IsBusy && selected.ParentId is not null;
    }

    private void UpdateParticipantsList()
    {
        IReadOnlyList<ParticipantState> participants = _session.SelectedChannelId is string selectedId
            ? _session.GetParticipantsForChannel(selectedId)
            : _session.Participants;
        if (participants.Count == 0 && _session.SelectedChannelId == _session.ActiveChannelId)
        {
            participants = _session.Participants;
        }

        string signature = BuildParticipantsListSignature(participants);
        if (!string.Equals(signature, _lastParticipantsSignature, StringComparison.Ordinal))
        {
            _lastParticipantsSignature = signature;
            _listParticipantVisuals.Clear();
            ParticipantsListView.Items.Clear();
            foreach (ParticipantState p in participants)
            {
                ParticipantIndicatorVisual visual = CreateParticipantVisual(levelBarWidth: 88d);
                ApplyParticipantVisual(visual, p);
                _listParticipantVisuals[p.Identity] = visual;
                ParticipantsListView.Items.Add(visual.Root);
            }

            return;
        }

        foreach (ParticipantState p in participants)
        {
            if (_listParticipantVisuals.TryGetValue(p.Identity, out ParticipantIndicatorVisual? visual))
            {
                ApplyParticipantVisual(visual, p);
            }
        }
    }

    private static string BuildParticipantsListSignature(IReadOnlyList<ParticipantState> participants)
    {
        var sb = new StringBuilder();
        foreach (ParticipantState p in participants)
        {
            sb.Append(p.Identity).Append('=').Append(p.DisplayName).Append(';');
        }

        return sb.ToString();
    }

    private ParticipantIndicatorVisual CreateParticipantVisual(double levelBarWidth)
    {
        var dot = new Ellipse
        {
            Width = 10,
            Height = 10,
            Fill = _idleDotBrush,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var haloRing = new Border
        {
            Width = 18,
            Height = 18,
            CornerRadius = new CornerRadius(9),
            BorderThickness = new Thickness(2),
            BorderBrush = _transparentBrush,
            Background = _transparentBrush,
            Child = dot,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var label = new TextBlock
        {
            VerticalAlignment = VerticalAlignment.Center,
        };
        var levelBar = new ProgressBar
        {
            Width = levelBarWidth,
            Height = 4,
            Minimum = 0,
            Maximum = 100,
            Value = 0,
            Foreground = _speakingBrush,
            Visibility = Visibility.Collapsed,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var root = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 8,
            VerticalAlignment = VerticalAlignment.Center,
        };
        root.Children.Add(haloRing);
        root.Children.Add(label);
        root.Children.Add(levelBar);
        return new ParticipantIndicatorVisual(root, haloRing, dot, label, levelBar);
    }

    private void ApplyParticipantVisual(ParticipantIndicatorVisual visual, ParticipantState participant)
    {
        bool mutedOrDeafened = participant.IsMuted || participant.IsDeafened;
        bool isSpeaking = participant.IsSpeaking && !mutedOrDeafened;
        double levelPercent = mutedOrDeafened
            ? 0d
            : Math.Clamp(participant.AudioLevel * 100d, 0d, 100d);

        if (visual.LastIsSpeaking != isSpeaking || visual.LastIsMuted != mutedOrDeafened)
        {
            visual.HaloRing.BorderBrush = isSpeaking ? _speakingBrush : _transparentBrush;
            visual.HaloRing.Background = isSpeaking ? _speakingHaloBrush : _transparentBrush;
            visual.Dot.Fill = isSpeaking
                ? _speakingBrush
                : mutedOrDeafened
                    ? _mutedDotBrush
                    : _idleDotBrush;
            visual.LastIsSpeaking = isSpeaking;
            visual.LastIsMuted = mutedOrDeafened;
        }

        string labelText = FormatParticipantLabel(participant);
        if (!string.Equals(labelText, visual.LastLabelText, StringComparison.Ordinal))
        {
            visual.Label.Text = labelText;
            visual.LastLabelText = labelText;
        }

        if (Math.Abs(levelPercent - visual.LastLevelPercent) >= 0.5d
            || (levelPercent == 0d && visual.LastLevelPercent != 0d))
        {
            visual.LevelBar.Value = levelPercent;
            visual.LastLevelPercent = levelPercent;
        }

        Visibility targetVisibility = isSpeaking || levelPercent > 0.5d
            ? Visibility.Visible
            : Visibility.Collapsed;
        if (visual.LevelBar.Visibility != targetVisibility)
        {
            visual.LevelBar.Visibility = targetVisibility;
        }
    }

    private static string FormatParticipantLabel(ParticipantState participant)
    {
        string flags = string.Join(", ", new[]
        {
            participant.IsLocal ? "you" : null,
            participant.IsSpeaking ? "speaking" : null,
            participant.IsMuted ? "muted" : null,
            participant.IsDeafened ? "deafened" : null,
        }.Where(f => f is not null));

        return string.IsNullOrEmpty(flags)
            ? participant.DisplayName
            : $"{participant.DisplayName} ({flags})";
    }

    private void UpdateToastBar()
    {
        ToastMessage? toast = _session.LatestToast;
        if (toast is null)
        {
            StatusInfoBar.IsOpen = false;
            return;
        }

        StatusInfoBar.Title = toast.Title;
        StatusInfoBar.Message = toast.Message;
        StatusInfoBar.Severity = toast.Severity switch
        {
            ToastSeverity.Success => InfoBarSeverity.Success,
            ToastSeverity.Warning => InfoBarSeverity.Warning,
            ToastSeverity.Error => InfoBarSeverity.Error,
            _ => InfoBarSeverity.Informational,
        };
        StatusInfoBar.IsOpen = true;
    }

    private async void ConnectButton_Click(object sender, RoutedEventArgs e)
    {
        string baseUrl = ServerUrlBox.Text.Trim();
        string identity = string.IsNullOrWhiteSpace(IdentityBox.Text) ? Environment.UserName : IdentityBox.Text.Trim();
        string displayName = string.IsNullOrWhiteSpace(DisplayNameBox.Text) ? identity : DisplayNameBox.Text.Trim();

        var bookmark = new ServerBookmark(
            Id: "active",
            Name: baseUrl,
            BaseUrl: baseUrl,
            Identity: identity,
            DisplayName: displayName);
        _session.AddOrUpdateBookmark(bookmark);

        try
        {
            await _session.ConnectAsync(bookmark);
        }
        catch
        {
            // Error toast is already surfaced by MumboSessionStore.
        }
    }

    private async void DisconnectButton_Click(object sender, RoutedEventArgs e)
    {
        await _session.DisconnectAsync();
    }

    private async void RefreshButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            await _session.RefreshChannelsAsync();
        }
        catch
        {
            // Error toast is already surfaced by MumboSessionStore.
        }
    }

    private async void NewChannelButton_Click(object sender, RoutedEventArgs e)
    {
        var nameBox = new TextBox { Header = "Channel name", PlaceholderText = "General" };
        var descBox = new TextBox { Header = "Description", PlaceholderText = "Optional description" };
        var panel = new StackPanel { Spacing = 8 };
        panel.Children.Add(nameBox);
        panel.Children.Add(descBox);

        var dialog = new ContentDialog
        {
            Title = "Create Channel",
            PrimaryButtonText = "Create",
            CloseButtonText = "Cancel",
            Content = panel,
            XamlRoot = RootGrid.XamlRoot,
        };

        if (await dialog.ShowAsync() != ContentDialogResult.Primary || string.IsNullOrWhiteSpace(nameBox.Text))
        {
            return;
        }

        string parentId = _session.SelectedChannelId
            ?? _session.ServerInfo?.RootChannelId
            ?? "root";
        try
        {
            await _session.CreateChannelAsync(new CreateChannelRequest(
                ParentId: parentId,
                Name: nameBox.Text.Trim(),
                Description: descBox.Text.Trim()));
        }
        catch
        {
            // Error toast is already surfaced by MumboSessionStore.
        }
    }

    private async void JoinChannelButton_Click(object sender, RoutedEventArgs e)
    {
        if (_session.SelectedChannelId is not string channelId)
        {
            return;
        }

        try
        {
            await _session.JoinChannelAsync(channelId);
        }
        catch
        {
            // Error toast is already surfaced by MumboSessionStore.
        }
    }

    private async void DeleteChannelButton_Click(object sender, RoutedEventArgs e)
    {
        if (_session.SelectedChannelId is not string channelId)
        {
            return;
        }

        try
        {
            await _session.DeleteChannelAsync(channelId);
        }
        catch
        {
            // Error toast is already surfaced by MumboSessionStore.
        }
    }

    private async void LeaveChannelButton_Click(object sender, RoutedEventArgs e)
    {
        await _session.LeaveChannelAsync();
    }

    private async void MuteButton_Click(object sender, RoutedEventArgs e)
    {
        await _session.ToggleMuteAsync();
    }

    private async void DeafenButton_Click(object sender, RoutedEventArgs e)
    {
        await _session.ToggleDeafenAsync();
    }

    private async void PttButton_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (_isClosed || _session.TransmitMode != TransmitMode.PushToTalk)
        {
            return;
        }

        _isPttButtonPressed = true;
        await _session.SetPushToTalkActiveAsync(true);
    }

    private async void PttButton_PointerReleased(object sender, PointerRoutedEventArgs e)
    {
        await ReleasePttButtonAsync();
    }

    private async void PttButton_PointerEnded(object sender, PointerRoutedEventArgs e)
    {
        await ReleasePttButtonAsync();
    }

    private async Task ReleasePttButtonAsync()
    {
        if (!_isPttButtonPressed)
        {
            return;
        }

        _isPttButtonPressed = false;
        if (_session.TransmitMode == TransmitMode.PushToTalk)
        {
            await _session.SetPushToTalkActiveAsync(false);
        }
    }

    private void SearchBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        _session.SearchQuery = SearchBox.Text;
    }

    private void ChannelTreeView_ItemInvoked(TreeView sender, TreeViewItemInvokedEventArgs args)
    {
        if (args.InvokedItem is TreeViewNode { Content: ChannelTreeItem item })
        {
            _session.SelectedChannelId = item.Channel.Id;
        }
    }

    private void AudioSettingsFlyout_Opening(object? sender, object e)
    {
        if (_isClosed)
        {
            return;
        }

        _session.RefreshAudioDevices();
        UpdateAudioDevicePickers();
    }

    private void RefreshAudioDevicesButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        _session.RefreshAudioDevices();
        UpdateAudioDevicePickers();
    }

    private async void InputDeviceComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isClosed || _isUpdatingAudioDevicePickers)
        {
            return;
        }

        if (InputDeviceComboBox.SelectedItem is AudioDeviceComboItem item)
        {
            try
            {
                await _session.SetInputDeviceAsync(item.DeviceId);
            }
            catch
            {
                // Fallback warning toast is surfaced by MumboSessionStore.
            }
        }
    }

    private async void OutputDeviceComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isClosed || _isUpdatingAudioDevicePickers)
        {
            return;
        }

        if (OutputDeviceComboBox.SelectedItem is AudioDeviceComboItem item)
        {
            try
            {
                await _session.SetOutputDeviceAsync(item.DeviceId);
            }
            catch
            {
                // Fallback warning toast is surfaced by MumboSessionStore.
            }
        }
    }

    private void StatusInfoBar_Closed(InfoBar sender, InfoBarClosedEventArgs args)
    {
        _session.DismissToast();
    }

    private sealed record AudioDeviceComboItem(string? DeviceId, string Label)
    {
        public override string ToString() => Label;
    }

    private sealed record ChannelTreeItem(Channel Channel)
    {
        public override string ToString() => Channel.Name;
    }

    private sealed class ParticipantIndicatorVisual(
        StackPanel root,
        Border haloRing,
        Ellipse dot,
        TextBlock label,
        ProgressBar levelBar)
    {
        public StackPanel Root { get; } = root;

        public Border HaloRing { get; } = haloRing;

        public Ellipse Dot { get; } = dot;

        public TextBlock Label { get; } = label;

        public ProgressBar LevelBar { get; } = levelBar;

        public string LastLabelText { get; set; } = string.Empty;

        public bool? LastIsSpeaking { get; set; }

        public bool? LastIsMuted { get; set; }

        public double LastLevelPercent { get; set; } = -1;
    }
}
