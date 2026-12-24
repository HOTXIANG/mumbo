using System.ComponentModel;
using System.Text;
using Microsoft.UI.Text;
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
    private const double VadMeterMaxWidth = 120.0;
    private const double ParticipantMeterMaxWidth = 64.0;

    private readonly MumboSessionStore _session;
    private readonly Win32HotKeyService _hotKeyService = new();
    private readonly SpeakingBrushPalette _brushes;
    private readonly Dictionary<(string ChannelId, string Identity), TreeParticipantVisual> _treeParticipantVisuals = new();
    private readonly Dictionary<string, ParticipantRowVisual> _participantRowVisuals = new(StringComparer.Ordinal);
    private readonly List<string> _participantRowIdentities = [];
    private string _lastTreeStructureSignature = string.Empty;
    private int _uiUpdatePending;
    private bool _isPttButtonPressed;
    private bool _isHotKeyPttActive;
    private bool _isClosed;

    public MainWindow(MumboSessionStore session)
    {
        _session = session ?? throw new ArgumentNullException(nameof(session));
        InitializeComponent();
        _brushes = new SpeakingBrushPalette();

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
        if (Interlocked.Exchange(ref _uiUpdatePending, 1) != 0)
        {
            return;
        }

        bool enqueued = DispatcherQueue?.TryEnqueue(() =>
        {
            Interlocked.Exchange(ref _uiUpdatePending, 0);
            if (!_isClosed)
            {
                UpdateUi();
            }
        }) ?? false;

        if (!enqueued)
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

        UpdateVadMeter();
        SyncChannelTreeView();
        UpdateSelectedChannelDetails();
        UpdateParticipantsList();
        UpdateToastBar();
    }

    private void UpdateVadMeter()
    {
        bool isVoiceConnected = _session.VoiceState == VoiceConnectionState.Connected;
        bool isMutedOrDeafened = _session.IsMuted || _session.IsDeafened;
        bool isLocalSpeaking = isVoiceConnected
            && !isMutedOrDeafened
            && _session.Participants.Any(p => p.IsLocal && p.IsSpeaking);
        float level = isVoiceConnected && !isMutedOrDeafened
            ? Math.Clamp(_session.LocalAudioLevel, 0f, 1f)
            : 0f;

        VadLevelFill.Width = Math.Round(level * VadMeterMaxWidth, 1);
        VadLevelFill.Background = isLocalSpeaking ? _brushes.SpeakingGreen : _brushes.VadActiveBar;
        LocalSpeakingHalo.Opacity = isLocalSpeaking ? 1.0 : 0.0;
        LocalSpeakingDot.Fill = !isVoiceConnected
            ? _brushes.IdleDot
            : isMutedOrDeafened
                ? _brushes.MutedRed
                : isLocalSpeaking
                    ? _brushes.SpeakingGreen
                    : _brushes.IdleDot;

        VadLevelText.Text = !isVoiceConnected
            ? "Off"
            : _session.IsDeafened
                ? "Deafened"
                : _session.IsMuted
                    ? "Muted"
                    : isLocalSpeaking
                        ? "Speaking"
                        : "Idle";
    }

    private void SyncChannelTreeView()
    {
        string signature = BuildTreeStructureSignature();
        if (!string.Equals(signature, _lastTreeStructureSignature, StringComparison.Ordinal))
        {
            _lastTreeStructureSignature = signature;
            _treeParticipantVisuals.Clear();
            ChannelTreeView.RootNodes.Clear();
            foreach (ChannelNode node in _session.ChannelTree)
            {
                ChannelTreeView.RootNodes.Add(BuildTreeNode(node));
            }

            return;
        }

        // Fast in-place speaking/level refresh without rebuilding TreeView nodes.
        foreach (ChannelNode node in _session.ChannelTree)
        {
            RefreshTreeParticipantVisuals(node);
        }
    }

    private string BuildTreeStructureSignature()
    {
        var sb = new StringBuilder();
        AppendTreeSignature(_session.ChannelTree, sb);
        return sb.ToString();
    }

    private void AppendTreeSignature(IReadOnlyList<ChannelNode> nodes, StringBuilder sb)
    {
        foreach (ChannelNode node in nodes)
        {
            sb.Append('C').Append(':').Append(node.Channel.Id).Append(':').Append(node.Channel.Name).Append('|');
            foreach (ParticipantState participant in _session.GetParticipantsForChannel(node.Channel.Id))
            {
                sb.Append('P').Append(':').Append(participant.Identity).Append('|');
            }

            AppendTreeSignature(node.Children, sb);
        }
    }

    private void RefreshTreeParticipantVisuals(ChannelNode node)
    {
        foreach (ParticipantState participant in _session.GetParticipantsForChannel(node.Channel.Id))
        {
            if (_treeParticipantVisuals.TryGetValue((node.Channel.Id, participant.Identity), out TreeParticipantVisual? visual))
            {
                visual.Update(participant);
            }
        }

        foreach (ChannelNode child in node.Children)
        {
            RefreshTreeParticipantVisuals(child);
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
            var visual = new TreeParticipantVisual(participant, _brushes);
            _treeParticipantVisuals[(model.Channel.Id, participant.Identity)] = visual;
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

        bool rosterMatches = participants.Count == _participantRowIdentities.Count;
        if (rosterMatches)
        {
            for (int i = 0; i < participants.Count; i++)
            {
                if (!string.Equals(participants[i].Identity, _participantRowIdentities[i], StringComparison.Ordinal))
                {
                    rosterMatches = false;
                    break;
                }
            }
        }

        if (!rosterMatches)
        {
            _participantRowIdentities.Clear();
            _participantRowVisuals.Clear();
            ParticipantsListView.Items.Clear();
            foreach (ParticipantState p in participants)
            {
                var visual = new ParticipantRowVisual(p, _brushes);
                _participantRowIdentities.Add(p.Identity);
                _participantRowVisuals[p.Identity] = visual;
                ParticipantsListView.Items.Add(visual.Root);
            }

            return;
        }

        foreach (ParticipantState p in participants)
        {
            if (_participantRowVisuals.TryGetValue(p.Identity, out ParticipantRowVisual? visual))
            {
                visual.Update(p);
            }
        }
    }

    private static string FormatParticipantFlags(ParticipantState participant) =>
        string.Join(", ", new[]
        {
            participant.IsLocal ? "you" : null,
            participant.IsSpeaking ? "speaking" : null,
            participant.IsMuted ? "muted" : null,
            participant.IsDeafened ? "deafened" : null,
        }.Where(f => f is not null));

    private static string FormatParticipantLabel(ParticipantState participant)
    {
        string flags = FormatParticipantFlags(participant);
        return string.IsNullOrEmpty(flags)
            ? participant.DisplayName
            : $"{participant.DisplayName} ({flags})";
    }

    private static string ParticipantInitial(ParticipantState participant)
    {
        string source = string.IsNullOrWhiteSpace(participant.DisplayName)
            ? participant.Identity
            : participant.DisplayName.Trim();
        return string.IsNullOrEmpty(source) ? "?" : source[..1].ToUpperInvariant();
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

    private void StatusInfoBar_Closed(InfoBar sender, InfoBarClosedEventArgs args)
    {
        _session.DismissToast();
    }

    private sealed record ChannelTreeItem(Channel Channel)
    {
        public override string ToString() => Channel.Name;
    }

    private sealed class SpeakingBrushPalette
    {
        public SolidColorBrush SpeakingGreen { get; } = new(Color.FromArgb(0xFF, 0x22, 0xC5, 0x5E));
        public SolidColorBrush SpeakingHalo { get; } = new(Color.FromArgb(0x55, 0x22, 0xC5, 0x5E));
        public SolidColorBrush SpeakingAvatarBg { get; } = new(Color.FromArgb(0x33, 0x22, 0xC5, 0x5E));
        public SolidColorBrush VadActiveBar { get; } = new(Color.FromArgb(0xFF, 0x4A, 0xDE, 0x80));
        public SolidColorBrush IdleDot { get; } = new(Color.FromArgb(0xFF, 0x6B, 0x72, 0x80));
        public SolidColorBrush MutedRed { get; } = new(Color.FromArgb(0xFF, 0xEF, 0x44, 0x44));
        public SolidColorBrush IdleAvatarBg { get; } = new(Color.FromArgb(0x22, 0x80, 0x80, 0x80));
        public SolidColorBrush IdleAvatarBorder { get; } = new(Color.FromArgb(0x55, 0x80, 0x80, 0x80));
        public SolidColorBrush MeterTrack { get; } = new(Color.FromArgb(0x33, 0x80, 0x80, 0x80));
    }

    private sealed class TreeParticipantVisual
    {
        private readonly SpeakingBrushPalette _brushes;
        private readonly Ellipse _glowHalo;
        private readonly Ellipse _statusDot;
        private readonly TextBlock _label;

        public StackPanel Root { get; }

        public TreeParticipantVisual(ParticipantState initial, SpeakingBrushPalette brushes)
        {
            _brushes = brushes;
            _glowHalo = new Ellipse
            {
                Width = 16,
                Height = 16,
                Fill = _brushes.SpeakingHalo,
                Opacity = 0.0,
            };
            _statusDot = new Ellipse
            {
                Width = 8,
                Height = 8,
                Fill = _brushes.IdleDot,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            };
            var indicatorGrid = new Grid
            {
                Width = 16,
                Height = 16,
                VerticalAlignment = VerticalAlignment.Center,
            };
            indicatorGrid.Children.Add(_glowHalo);
            indicatorGrid.Children.Add(_statusDot);

            _label = new TextBlock
            {
                VerticalAlignment = VerticalAlignment.Center,
            };

            Root = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 8,
                VerticalAlignment = VerticalAlignment.Center,
            };
            Root.Children.Add(indicatorGrid);
            Root.Children.Add(_label);

            Update(initial);
        }

        public void Update(ParticipantState participant)
        {
            bool speaking = participant.IsSpeaking && !participant.IsMuted && !participant.IsDeafened;
            _glowHalo.Opacity = speaking ? 1.0 : 0.0;
            _statusDot.Fill = speaking
                ? _brushes.SpeakingGreen
                : (participant.IsMuted || participant.IsDeafened)
                    ? _brushes.MutedRed
                    : _brushes.IdleDot;
            _label.Text = FormatParticipantLabel(participant);
            _label.FontWeight = speaking ? FontWeights.SemiBold : FontWeights.Normal;
        }
    }

    private sealed class ParticipantRowVisual
    {
        private readonly SpeakingBrushPalette _brushes;
        private readonly Ellipse _glowRing;
        private readonly Border _avatarCircle;
        private readonly TextBlock _initialText;
        private readonly Ellipse _statusDot;
        private readonly TextBlock _nameText;
        private readonly TextBlock _flagsText;
        private readonly Border _levelFill;

        public Grid Root { get; }

        public ParticipantRowVisual(ParticipantState initial, SpeakingBrushPalette brushes)
        {
            _brushes = brushes;
            _glowRing = new Ellipse
            {
                Width = 30,
                Height = 30,
                Fill = _brushes.SpeakingHalo,
                Stroke = _brushes.SpeakingGreen,
                StrokeThickness = 2.0,
                Opacity = 0.0,
            };

            _initialText = new TextBlock
            {
                FontSize = 11,
                FontWeight = FontWeights.SemiBold,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            };

            _avatarCircle = new Border
            {
                Width = 24,
                Height = 24,
                CornerRadius = new CornerRadius(12),
                BorderThickness = new Thickness(1.5),
                Background = _brushes.IdleAvatarBg,
                BorderBrush = _brushes.IdleAvatarBorder,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Child = _initialText,
            };

            _statusDot = new Ellipse
            {
                Width = 9,
                Height = 9,
                Fill = _brushes.IdleDot,
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Bottom,
            };

            var avatarGrid = new Grid
            {
                Width = 30,
                Height = 30,
                VerticalAlignment = VerticalAlignment.Center,
            };
            avatarGrid.Children.Add(_glowRing);
            avatarGrid.Children.Add(_avatarCircle);
            avatarGrid.Children.Add(_statusDot);

            _nameText = new TextBlock
            {
                VerticalAlignment = VerticalAlignment.Center,
            };
            _flagsText = new TextBlock
            {
                FontSize = 11,
                Opacity = 0.72,
                VerticalAlignment = VerticalAlignment.Center,
            };

            var textStack = new StackPanel
            {
                Spacing = 1,
                VerticalAlignment = VerticalAlignment.Center,
            };
            textStack.Children.Add(_nameText);
            textStack.Children.Add(_flagsText);

            _levelFill = new Border
            {
                Width = 0,
                Height = 5,
                CornerRadius = new CornerRadius(2.5),
                HorizontalAlignment = HorizontalAlignment.Left,
                Background = _brushes.SpeakingGreen,
            };
            var levelTrack = new Border
            {
                Width = ParticipantMeterMaxWidth,
                Height = 5,
                CornerRadius = new CornerRadius(2.5),
                VerticalAlignment = VerticalAlignment.Center,
                Background = _brushes.MeterTrack,
                Child = _levelFill,
            };

            Root = new Grid
            {
                ColumnSpacing = 10,
                Padding = new Thickness(4, 4, 4, 4),
            };
            Root.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            Root.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            Root.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            Grid.SetColumn(avatarGrid, 0);
            Grid.SetColumn(textStack, 1);
            Grid.SetColumn(levelTrack, 2);
            Root.Children.Add(avatarGrid);
            Root.Children.Add(textStack);
            Root.Children.Add(levelTrack);

            Update(initial);
        }

        public void Update(ParticipantState participant)
        {
            bool speaking = participant.IsSpeaking && !participant.IsMuted && !participant.IsDeafened;
            float level = speaking || participant.AudioLevel > 0f
                ? Math.Clamp(participant.AudioLevel, 0f, 1f)
                : 0f;

            _glowRing.Opacity = speaking ? 1.0 : 0.0;
            _avatarCircle.Background = speaking ? _brushes.SpeakingAvatarBg : _brushes.IdleAvatarBg;
            _avatarCircle.BorderBrush = speaking ? _brushes.SpeakingGreen : _brushes.IdleAvatarBorder;
            _initialText.Text = ParticipantInitial(participant);
            _statusDot.Fill = speaking
                ? _brushes.SpeakingGreen
                : (participant.IsMuted || participant.IsDeafened)
                    ? _brushes.MutedRed
                    : _brushes.IdleDot;

            _nameText.Text = participant.DisplayName;
            _nameText.FontWeight = speaking ? FontWeights.SemiBold : FontWeights.Normal;
            string flags = FormatParticipantFlags(participant);
            _flagsText.Text = flags;
            _flagsText.Visibility = string.IsNullOrEmpty(flags) ? Visibility.Collapsed : Visibility.Visible;

            _levelFill.Width = Math.Round(level * ParticipantMeterMaxWidth, 1);
            _levelFill.Background = speaking ? _brushes.SpeakingGreen : _brushes.VadActiveBar;
        }
    }
}
