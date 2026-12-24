using System.ComponentModel;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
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
/// Primary WinUI 3 window implementing the NeoMumble dark workspace layout:
/// top quick audio toolbar, styled channel cards with indented participant rows,
/// channel header with E2EE/Share/Camera/Streams/Audio/Leave actions,
/// 3-zone VAD level meter bars, channel text chat feed + composer,
/// and bottom active-voice status strip with live RTT.
/// </summary>
public sealed partial class MainWindow : Window
{
    private static readonly SolidColorBrush BrushGreen = BrushFromArgb(0xFF, 0x22, 0xC5, 0x5E);
    private static readonly SolidColorBrush BrushYellow = BrushFromArgb(0xFF, 0xF5, 0x9E, 0x0B);
    private static readonly SolidColorBrush BrushOrange = BrushFromArgb(0xFF, 0xF9, 0x73, 0x16);
    private static readonly SolidColorBrush BrushRed = BrushFromArgb(0xFF, 0xEF, 0x44, 0x44);
    private static readonly SolidColorBrush BrushBlue = BrushFromArgb(0xFF, 0x60, 0xA5, 0xFA);
    private static readonly SolidColorBrush BrushCyan = BrushFromArgb(0xFF, 0x22, 0xD3, 0xEE);
    private static readonly SolidColorBrush BrushWhite = new(Colors.White);
    private static readonly SolidColorBrush BrushMuted = BrushFromArgb(0xFF, 0xA1, 0xA1, 0xAA);
    private static readonly SolidColorBrush BrushCard = BrushFromArgb(0xFF, 0x2B, 0x2D, 0x31);
    private static readonly SolidColorBrush BrushActiveCard = BrushFromArgb(0x38, 0x22, 0xC5, 0x5E);
    private static readonly SolidColorBrush BrushActiveBorder = BrushFromArgb(0x99, 0x22, 0xC5, 0x5E);
    private static readonly SolidColorBrush BrushSelectedCard = BrushFromArgb(0x33, 0x3B, 0x82, 0xF6);
    private static readonly SolidColorBrush BrushSelectedBorder = BrushFromArgb(0x88, 0x3B, 0x82, 0xF6);
    private static readonly SolidColorBrush BrushSubtleBorder = BrushFromArgb(0x26, 0xFF, 0xFF, 0xFF);
    private static readonly SolidColorBrush BrushPillBg = BrushFromArgb(0x24, 0xFF, 0xFF, 0xFF);
    private static readonly SolidColorBrush BrushAvatarBg = BrushFromArgb(0xFF, 0x38, 0x3A, 0x40);
    private static readonly SolidColorBrush BrushSelfChatBg = BrushFromArgb(0x38, 0x3B, 0x82, 0xF6);
    private static readonly SolidColorBrush BrushOtherChatBg = BrushFromArgb(0xFF, 0x2F, 0x31, 0x36);
    private static readonly SolidColorBrush BrushSystemChatBg = BrushFromArgb(0x22, 0xFF, 0xFF, 0xFF);
    private static readonly SolidColorBrush BrushTransparent = new(Colors.Transparent);
    private static readonly SolidColorBrush BrushDangerBg = BrushFromArgb(0xCC, 0xDC, 0x26, 0x26);
    private static readonly SolidColorBrush BrushAccentBg = BrushFromArgb(0xFF, 0x3B, 0x82, 0xF6);

    private readonly MumboSessionStore _session;
    private readonly Win32HotKeyService _hotKeyService = new();
    private readonly HashSet<string> _collapsedChannelIds = new(StringComparer.Ordinal);
    private readonly Dictionary<(string ChannelId, string Identity), ParticipantRowVisual> _participantVisuals = new();
    private string _lastChannelListSignature = string.Empty;
    private float _lastMainMeterLevel = -1f;
    private float _lastMainMeterLower = -1f;
    private float _lastMainMeterUpper = -1f;
    private double _lastMainMeterWidth = -1d;
    private bool? _lastVadMicHardMuted;
    private bool? _lastVadMicTransmitting;
    private float _lastCompactMeterLevel = -1f;
    private float _lastCompactMeterLower = -1f;
    private float _lastCompactMeterUpper = -1f;
    private double _lastCompactMeterWidth = -1d;
    private int _uiUpdatePending;
    private int _needsFullUiUpdate;
    private int _needsChatUpdate;
    private bool _isUpdatingAudioDevicePickers;
    private int _openParticipantFlyoutCount;
    private bool _pendingChannelListRebuild;
    private bool _isDialogOpen;
    private bool _isPttButtonPressed;
    private bool _isHotKeyPttActive;
    private bool _isClosed;

    public MainWindow(MumboSessionStore session)
    {
        _session = session ?? throw new ArgumentNullException(nameof(session));
        InitializeComponent();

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
        catch (Exception ex)
        {
            DispatcherQueue?.TryEnqueue(() => ShowErrorBar("Audio device restore failed", ex.Message));
        }
    }

    private static SolidColorBrush BrushFromArgb(byte a, byte r, byte g, byte b) =>
        new(Color.FromArgb(a, r, g, b));

    private void LoadCoreVersionBadge()
    {
        try
        {
            string version = MumboCoreNative.GetVersion();
            CoreVersionText.Text = $"core v{version}";
        }
        catch (DllNotFoundException)
        {
            CoreVersionText.Text = "core DLL missing";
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
        _openParticipantFlyoutCount = 0;
        _pendingChannelListRebuild = false;
        _participantVisuals.Clear();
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
            _hotKeyService.ForceRelease(PttReleaseReason.Teardown);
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
            if (_isClosed
                || _session.TransmitMode != TransmitMode.PushToTalk
                || _session.VoiceState != VoiceConnectionState.Connected
                || _session.IsMuted
                || _session.IsDeafened
                || _session.IsLocalServerMuted
                || _session.IsLocalServerDeafened)
            {
                _hotKeyService.ForceRelease(PttReleaseReason.Disconnected);
                return;
            }

            _isHotKeyPttActive = true;
            try
            {
                await _session.SetPushToTalkActiveAsync(true);
            }
            catch (Exception ex)
            {
                _isHotKeyPttActive = false;
                _hotKeyService.ForceRelease(PttReleaseReason.Disconnected);
                ShowErrorBar("PTT failed", ex.Message);
            }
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
            try
            {
                await _session.SetPushToTalkActiveAsync(false);
            }
            catch (Exception ex)
            {
                ShowErrorBar("PTT release failed", ex.Message);
            }
        });
    }

    private void ForceReleaseHotKeyPttIfNeeded(bool connected, bool muted)
    {
        if (!_isHotKeyPttActive && !_hotKeyService.IsHotKeyDown)
        {
            return;
        }

        bool canTransmit = connected
            && _session.VoiceState == VoiceConnectionState.Connected
            && _session.TransmitMode == TransmitMode.PushToTalk
            && !muted;
        if (!canTransmit)
        {
            PttReleaseReason reason = _session.TransmitMode != TransmitMode.PushToTalk
                ? PttReleaseReason.ModeChanged
                : PttReleaseReason.Disconnected;
            _isHotKeyPttActive = false;
            _hotKeyService.ForceRelease(reason);
            _ = _session.SetPushToTalkActiveAsync(false);
        }
    }

    private void OnSessionPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        if (e.PropertyName is nameof(MumboSessionStore.LocalAudioLevel)
            or nameof(MumboSessionStore.VadLowerThreshold)
            or nameof(MumboSessionStore.VadUpperThreshold))
        {
            // Fast-path meter update only; coalesced below.
        }
        else if (e.PropertyName == "ChatMessages")
        {
            Interlocked.Exchange(ref _needsChatUpdate, 1);
        }
        else
        {
            Interlocked.Exchange(ref _needsFullUiUpdate, 1);
        }

        if (Interlocked.Exchange(ref _uiUpdatePending, 1) != 0)
        {
            return;
        }

        Microsoft.UI.Dispatching.DispatcherQueue? queue = DispatcherQueue;
        if (queue is null || !queue.TryEnqueue(() =>
        {
            Interlocked.Exchange(ref _uiUpdatePending, 0);
            if (_isClosed)
            {
                return;
            }

            bool fullUpdate = Interlocked.Exchange(ref _needsFullUiUpdate, 0) != 0;
            bool chatUpdate = Interlocked.Exchange(ref _needsChatUpdate, 0) != 0;
            if (fullUpdate)
            {
                UpdateUi();
            }
            else
            {
                UpdateVadMeters();
                if (chatUpdate)
                {
                    UpdateChatFeed();
                }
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

        ApplySidebarVisibility();
        UpdateToolbarState(connected);
        UpdateBookmarksList();
        if (_openParticipantFlyoutCount > 0)
        {
            _pendingChannelListRebuild = true;
            UpdateParticipantSpeakingVisualsInPlace();
        }
        else
        {
            UpdateChannelCardsOrSpeakingInPlace();
        }

        UpdateSelectedChannelHeader();
        UpdateVadMeters();
        UpdateChatFeed();
        UpdateBottomStatusStrip();
        UpdateToastBar();
    }

    private void ApplySidebarVisibility()
    {
        bool collapsed = _session.IsSidebarCollapsed;
        SidebarBorder.Visibility = collapsed ? Visibility.Collapsed : Visibility.Visible;
        SidebarColumn.Width = new GridLength(collapsed ? 0 : 300, GridUnitType.Pixel);
        WorkspaceGrid.ColumnSpacing = collapsed ? 0 : 12;
    }

    private void UpdateToolbarState(bool connected)
    {
        bool serverMuted = _session.IsLocalServerMuted;
        bool serverDeafened = _session.IsLocalServerDeafened;
        bool muted = _session.IsMuted || serverMuted || serverDeafened;
        bool deafened = _session.IsDeafened || serverDeafened;

        LatencyTier tier = _session.ActiveLatencyTier;
        SolidColorBrush tierBrush = connected ? GetLatencyBrush(tier) : BrushMuted;
        HeaderLatencyDot.Fill = tierBrush;
        ConnectionStatusText.Text = connected && _session.ServerInfo is not null
            ? _session.ServerInfo.Name
            : "Disconnected";
        HeaderLatencyText.Text = connected ? WorkspaceFormatting.FormatLatencyLabel(_session.LatencyMs) : string.Empty;

        DeafenButton.IsChecked = deafened;
        DeafenButton.IsEnabled = !serverDeafened;
        DeafenIcon.Glyph = deafened ? "\uE74F" : "\uE767";
        DeafenIcon.Foreground = serverDeafened ? BrushBlue : (deafened ? BrushRed : BrushWhite);
        DeafenLabelText.Text = serverDeafened ? "Server Deaf" : (deafened ? "Undeafen" : "Deafen");

        MuteButton.IsChecked = muted;
        MuteButton.IsEnabled = !serverMuted && !serverDeafened && !_session.IsDeafened;
        MuteIcon.Glyph = muted ? "\uEC54" : "\uE720";
        MuteIcon.Foreground = (serverMuted || serverDeafened)
            ? BrushBlue
            : (deafened ? BrushRed : (muted ? BrushOrange : BrushWhite));
        MuteLabelText.Text = (serverMuted || serverDeafened) ? "Server Mute" : (muted ? "Unmute" : "Mute");

        bool isPtt = _session.TransmitMode == TransmitMode.PushToTalk;
        VadModeButton.IsChecked = !isPtt;
        PttModeButton.IsChecked = isPtt;
        PttButton.Visibility = isPtt ? Visibility.Visible : Visibility.Collapsed;
        PttButton.IsEnabled = isPtt && _session.VoiceState == VoiceConnectionState.Connected && !muted;
        VadModeHintText.Text = isPtt ? "PTT" : "VAD";
        ForceReleaseHotKeyPttIfNeeded(connected, muted);
    }

    private void UpdateBookmarksList()
    {
        BookmarksListPanel.Children.Clear();
        foreach (ServerBookmark bookmark in _session.Bookmarks)
        {
            var card = new Border
            {
                CornerRadius = new CornerRadius(8),
                Padding = new Thickness(12, 8, 12, 8),
                Background = BrushCard,
                BorderBrush = BrushSubtleBorder,
                BorderThickness = new Thickness(1),
            };

            var row = new Grid { ColumnSpacing = 10 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var textStack = new StackPanel { Spacing = 2 };
            textStack.Children.Add(new TextBlock
            {
                Text = string.IsNullOrWhiteSpace(bookmark.Name) ? bookmark.BaseUrl : bookmark.Name,
                FontSize = 13,
                FontWeight = FontWeights.SemiBold,
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
            textStack.Children.Add(new TextBlock
            {
                Text = $"{bookmark.BaseUrl}  ·  {bookmark.Identity}",
                FontSize = 11,
                Foreground = BrushMuted,
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
            Grid.SetColumn(textStack, 0);
            row.Children.Add(textStack);

            var useBtn = new Button
            {
                Content = "Load",
                FontSize = 11,
                Padding = new Thickness(10, 4, 10, 4),
                CornerRadius = new CornerRadius(6),
            };
            ServerBookmark captured = bookmark;
            useBtn.Click += (_, _) =>
            {
                ServerUrlBox.Text = captured.BaseUrl;
                IdentityBox.Text = captured.Identity;
                DisplayNameBox.Text = captured.DisplayName;
            };
            Grid.SetColumn(useBtn, 1);
            row.Children.Add(useBtn);

            card.Child = row;
            BookmarksListPanel.Children.Add(card);
        }
    }

    private void UpdateChannelCardsOrSpeakingInPlace()
    {
        string signature = BuildChannelListSignature();
        if (string.Equals(signature, _lastChannelListSignature, StringComparison.Ordinal))
        {
            UpdateParticipantSpeakingVisualsInPlace();
            return;
        }

        _lastChannelListSignature = signature;
        RebuildChannelCards();
    }

    private string BuildChannelListSignature()
    {
        var sb = new System.Text.StringBuilder(256);
        sb.Append(_session.ActiveChannelId ?? string.Empty).Append('|')
            .Append(_session.SelectedChannelId ?? string.Empty).Append('|');
        foreach (ChannelNode root in _session.ChannelTree)
        {
            AppendNodeSignature(root, depth: 0, sb);
        }

        return sb.ToString();
    }

    private void AppendNodeSignature(ChannelNode node, int depth, System.Text.StringBuilder sb)
    {
        Channel ch = node.Channel;
        bool collapsed = _collapsedChannelIds.Contains(ch.Id);
        sb.Append("C:").Append(depth).Append(':').Append(ch.Id).Append(':')
            .Append(ch.Name).Append(':').Append(ch.MaxUsers).Append(':')
            .Append(ch.E2eeEnabled ? '1' : '0').Append(ch.AllowScreenShare ? '1' : '0')
            .Append(ch.AllowVideo ? '1' : '0').Append(collapsed ? '1' : '0').Append(';');

        IReadOnlyList<ParticipantState> participants = _session.GetParticipantsForChannel(ch.Id);
        foreach (ParticipantState p in participants)
        {
            sb.Append("P:").Append(p.Identity).Append(':').Append(p.DisplayName).Append(':')
                .Append(p.IsLocal ? '1' : '0')
                .Append(p.IsMuted ? '1' : '0')
                .Append(p.IsDeafened ? '1' : '0')
                .Append(p.IsServerMuted ? '1' : '0')
                .Append(p.IsServerDeafened ? '1' : '0')
                .Append(p.IsLocalMuted ? '1' : '0')
                .Append(':').Append((int)Math.Round(p.LocalVolume * 100.0)).Append(';');
        }

        if (!collapsed)
        {
            foreach (ChannelNode child in node.Children)
            {
                AppendNodeSignature(child, depth + 1, sb);
            }
        }
    }

    private void UpdateParticipantSpeakingVisualsInPlace()
    {
        foreach (((string channelId, string identity), ParticipantRowVisual visual) in _participantVisuals)
        {
            ParticipantState? participant = _session.GetParticipantsForChannel(channelId)
                .FirstOrDefault(p => string.Equals(p.Identity, identity, StringComparison.Ordinal));
            if (participant is null)
            {
                continue;
            }

            bool speaking = IsEffectivelySpeaking(participant);
            if (visual.LastSpeaking == speaking)
            {
                continue;
            }

            visual.LastSpeaking = speaking;
            ApplyParticipantSpeakingStyle(visual, participant, speaking);
        }
    }

    private static bool IsEffectivelySpeaking(ParticipantState participant) =>
        participant.IsSpeaking
        && !participant.IsMuted
        && !participant.IsServerMuted
        && !participant.IsServerDeafened;

    private static void ApplyParticipantSpeakingStyle(
        ParticipantRowVisual visual,
        ParticipantState participant,
        bool speaking)
    {
        visual.RowBorder.Background = speaking ? BrushFromArgb(0x20, 0x22, 0xC5, 0x5E) : BrushTransparent;
        visual.RowBorder.BorderBrush = speaking ? BrushFromArgb(0x66, 0x22, 0xC5, 0x5E) : BrushTransparent;
        visual.Avatar.BorderBrush = speaking ? BrushGreen : BrushSubtleBorder;
        visual.Avatar.BorderThickness = new Thickness(speaking ? 2 : 1);
        visual.InitialText.Foreground = speaking ? BrushGreen : (participant.IsLocal ? BrushCyan : BrushWhite);
        visual.NameText.FontWeight = participant.IsLocal || speaking ? FontWeights.SemiBold : FontWeights.Normal;
        visual.NameText.Foreground = participant.IsLocal ? BrushCyan : (speaking ? BrushGreen : BrushWhite);
        visual.SpeakingDot.Visibility = speaking ? Visibility.Visible : Visibility.Collapsed;
    }

    private void RebuildChannelCards()
    {
        _lastChannelListSignature = BuildChannelListSignature();
        _participantVisuals.Clear();
        ChannelListPanel.Children.Clear();
        SidebarChannelCountText.Text = _session.FlatChannels.Count.ToString();

        foreach (ChannelNode root in _session.ChannelTree)
        {
            AppendChannelNodeCards(root, depth: 0);
        }
    }

    private void AppendChannelNodeCards(ChannelNode node, int depth)
    {
        Channel channel = node.Channel;
        bool isActive = string.Equals(channel.Id, _session.ActiveChannelId, StringComparison.Ordinal);
        bool isSelected = string.Equals(channel.Id, _session.SelectedChannelId, StringComparison.Ordinal);
        bool isCollapsed = _collapsedChannelIds.Contains(channel.Id);
        IReadOnlyList<ParticipantState> participants = _session.GetParticipantsForChannel(channel.Id);

        var card = new Border
        {
            Margin = new Thickness(Math.Min(depth, 5) * 12, 0, 0, 0),
            Padding = new Thickness(8, 6, 8, 6),
            CornerRadius = new CornerRadius(8),
            Background = isActive ? BrushActiveCard : (isSelected ? BrushSelectedCard : BrushCard),
            BorderBrush = isActive ? BrushActiveBorder : (isSelected ? BrushSelectedBorder : BrushSubtleBorder),
            BorderThickness = new Thickness(1),
        };

        var row = new Grid { ColumnSpacing = 5 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        if (node.Children.Count > 0)
        {
            var chevronBtn = new Button
            {
                Padding = new Thickness(2),
                MinWidth = 18,
                Height = 20,
                Background = BrushTransparent,
                BorderThickness = new Thickness(0),
                Content = new FontIcon
                {
                    Glyph = isCollapsed ? "\uE76C" : "\uE70D",
                    FontSize = 9,
                    Foreground = BrushMuted,
                },
            };
            string channelId = channel.Id;
            chevronBtn.Click += (_, e) =>
            {
                if (!_collapsedChannelIds.Remove(channelId))
                {
                    _collapsedChannelIds.Add(channelId);
                }

                RebuildChannelCards();
            };
            Grid.SetColumn(chevronBtn, 0);
            row.Children.Add(chevronBtn);
        }
        else
        {
            var spacer = new Border { Width = 14 };
            Grid.SetColumn(spacer, 0);
            row.Children.Add(spacer);
        }

        var hashText = new TextBlock
        {
            Text = "#",
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            Foreground = isActive ? BrushGreen : BrushMuted,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(hashText, 1);
        row.Children.Add(hashText);

        var nameText = new TextBlock
        {
            Text = channel.Name,
            FontSize = 13,
            FontWeight = isActive ? FontWeights.SemiBold : FontWeights.Medium,
            Foreground = isActive ? BrushGreen : BrushWhite,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(nameText, 2);
        row.Children.Add(nameText);

        var badges = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 4,
            VerticalAlignment = VerticalAlignment.Center,
        };

        if (channel.E2eeEnabled)
        {
            badges.Children.Add(new FontIcon
            {
                Glyph = "\uE72E",
                FontSize = 10,
                Foreground = BrushGreen,
            });
        }

        if (channel.AllowScreenShare)
        {
            badges.Children.Add(new FontIcon
            {
                Glyph = "\uE7F4",
                FontSize = 10,
                Foreground = BrushMuted,
            });
        }

        if (channel.AllowVideo)
        {
            badges.Children.Add(new FontIcon
            {
                Glyph = "\uE714",
                FontSize = 10,
                Foreground = BrushMuted,
            });
        }

        string pillLabel = WorkspaceFormatting.FormatUserCountPill(participants.Count, channel.MaxUsers);
        if (!string.IsNullOrEmpty(pillLabel))
        {
            bool isFull = WorkspaceFormatting.IsChannelFull(participants.Count, channel.MaxUsers);
            badges.Children.Add(new Border
            {
                Padding = new Thickness(6, 1, 6, 1),
                CornerRadius = new CornerRadius(10),
                Background = BrushPillBg,
                Child = new TextBlock
                {
                    Text = pillLabel,
                    FontSize = 10,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = isFull ? BrushRed : BrushMuted,
                },
            });
        }

        Grid.SetColumn(badges, 3);
        row.Children.Add(badges);

        card.Child = row;
        card.ContextFlyout = BuildChannelContextFlyout(channel, isActive);
        card.Tapped += (_, _) => _session.SelectedChannelId = channel.Id;
        card.DoubleTapped += async (_, _) => await JoinChannelSafeAsync(channel.Id);
        ToolTipService.SetToolTip(card, string.IsNullOrWhiteSpace(channel.Description) ? channel.Name : channel.Description);
        ChannelListPanel.Children.Add(card);

        foreach (ParticipantState participant in participants)
        {
            ChannelListPanel.Children.Add(BuildParticipantRow(channel.Id, participant, depth));
        }

        if (!isCollapsed)
        {
            foreach (ChannelNode child in node.Children)
            {
                AppendChannelNodeCards(child, depth + 1);
            }
        }
    }

    private MenuFlyout BuildChannelContextFlyout(Channel channel, bool isActive)
    {
        var flyout = new MenuFlyout();

        var joinItem = new MenuFlyoutItem
        {
            Text = isActive ? "Rejoin Channel" : "Join Channel",
            Icon = new FontIcon { Glyph = "\uE717" },
        };
        joinItem.Click += async (_, _) => await JoinChannelSafeAsync(channel.Id);
        flyout.Items.Add(joinItem);

        var createSubItem = new MenuFlyoutItem
        {
            Text = "Create Sub-channel",
            Icon = new FontIcon { Glyph = "\uE710" },
        };
        createSubItem.Click += async (_, _) => await ShowCreateChannelDialogAsync(channel.Id);
        flyout.Items.Add(createSubItem);

        flyout.Items.Add(new MenuFlyoutSeparator());

        var deleteItem = new MenuFlyoutItem
        {
            Text = "Delete Channel",
            Icon = new FontIcon { Glyph = "\uE74D" },
            IsEnabled = _session.CanDeleteChannel(channel.Id) && !_session.IsBusy,
        };
        deleteItem.Click += async (_, _) => await DeleteChannelSafeAsync(channel.Id);
        flyout.Items.Add(deleteItem);

        return flyout;
    }

    private Border BuildParticipantRow(string channelId, ParticipantState participant, int channelDepth)
    {
        bool speaking = IsEffectivelySpeaking(participant);

        var rowBorder = new Border
        {
            Margin = new Thickness(Math.Min(channelDepth, 5) * 12 + 22, 0, 2, 0),
            Padding = new Thickness(8, 4, 8, 4),
            CornerRadius = new CornerRadius(7),
            BorderThickness = new Thickness(1),
        };

        var grid = new Grid { ColumnSpacing = 7 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var initialText = new TextBlock
        {
            Text = WorkspaceFormatting.GetAvatarInitial(participant.DisplayName, participant.Identity),
            FontSize = 10,
            FontWeight = FontWeights.Bold,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var avatar = new Border
        {
            Width = 22,
            Height = 22,
            CornerRadius = new CornerRadius(11),
            Background = BrushAvatarBg,
            Child = initialText,
        };
        Grid.SetColumn(avatar, 0);
        grid.Children.Add(avatar);

        var namePanel = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 5,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var nameText = new TextBlock
        {
            Text = participant.DisplayName,
            FontSize = 12,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        };
        namePanel.Children.Add(nameText);

        if (!participant.IsLocal && Math.Abs(participant.LocalVolume - ParticipantAudioPreference.DefaultVolume) > 0.01)
        {
            namePanel.Children.Add(new Border
            {
                Padding = new Thickness(4, 0, 4, 0),
                CornerRadius = new CornerRadius(4),
                Background = BrushPillBg,
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = WorkspaceFormatting.FormatVolumePercent(participant.LocalVolume),
                    FontSize = 9,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = participant.LocalVolume > 1.0 ? BrushOrange : BrushMuted,
                },
            });
        }

        Grid.SetColumn(namePanel, 1);
        grid.Children.Add(namePanel);

        var statusIcons = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 4,
            VerticalAlignment = VerticalAlignment.Center,
        };

        var speakingDot = new Ellipse
        {
            Width = 6,
            Height = 6,
            Fill = BrushGreen,
            VerticalAlignment = VerticalAlignment.Center,
            Visibility = speaking ? Visibility.Visible : Visibility.Collapsed,
        };
        statusIcons.Children.Add(speakingDot);

        var visual = new ParticipantRowVisual(rowBorder, avatar, initialText, nameText, speakingDot)
        {
            LastSpeaking = speaking,
        };
        ApplyParticipantSpeakingStyle(visual, participant, speaking);
        _participantVisuals[(channelId, participant.Identity)] = visual;

        if (participant.IsLocalMuted)
        {
            statusIcons.Children.Add(new FontIcon { Glyph = "\uE74F", FontSize = 11, Foreground = BrushYellow });
        }

        if (participant.IsServerDeafened)
        {
            statusIcons.Children.Add(new FontIcon { Glyph = "\uE74F", FontSize = 11, Foreground = BrushBlue });
            statusIcons.Children.Add(new FontIcon { Glyph = "\uEC54", FontSize = 11, Foreground = BrushBlue });
        }
        else if (participant.IsServerMuted)
        {
            if (participant.IsDeafened)
            {
                statusIcons.Children.Add(new FontIcon { Glyph = "\uE74F", FontSize = 11, Foreground = BrushRed });
            }

            statusIcons.Children.Add(new FontIcon { Glyph = "\uEC54", FontSize = 11, Foreground = BrushBlue });
        }
        else if (participant.IsDeafened)
        {
            statusIcons.Children.Add(new FontIcon { Glyph = "\uE74F", FontSize = 11, Foreground = BrushRed });
        }
        else if (participant.IsMuted)
        {
            statusIcons.Children.Add(new FontIcon { Glyph = "\uEC54", FontSize = 11, Foreground = BrushOrange });
        }

        Grid.SetColumn(statusIcons, 2);
        grid.Children.Add(statusIcons);

        rowBorder.Child = grid;
        ToolTipService.SetToolTip(rowBorder, WorkspaceFormatting.FormatParticipantStatusLabel(participant));

        if (!participant.IsLocal)
        {
            Flyout audioFlyout = BuildParticipantAudioFlyout(participant);
            rowBorder.ContextFlyout = audioFlyout;
            rowBorder.Tapped += (_, _) => audioFlyout.ShowAt(rowBorder);
        }

        return rowBorder;
    }

    private Flyout BuildParticipantAudioFlyout(ParticipantState participant)
    {
        ParticipantAudioPreference pref = _session.GetParticipantAudioPreference(participant.Identity);
        string identity = participant.Identity;
        bool isUpdatingFlyout = false;

        var panel = new StackPanel
        {
            Width = 220,
            Spacing = 10,
        };

        panel.Children.Add(new TextBlock
        {
            Text = participant.DisplayName,
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
        });

        var volumeHeader = new Grid();
        volumeHeader.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        volumeHeader.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        volumeHeader.Children.Add(new TextBlock { Text = "Local Volume", FontSize = 11, Foreground = BrushMuted });
        var volumeValueText = new TextBlock
        {
            Text = WorkspaceFormatting.FormatVolumePercent(pref.Volume),
            FontSize = 11,
            FontWeight = FontWeights.SemiBold,
        };
        Grid.SetColumn(volumeValueText, 1);
        volumeHeader.Children.Add(volumeValueText);
        panel.Children.Add(volumeHeader);

        var slider = new Slider
        {
            Minimum = ParticipantAudioPreference.MinVolume * 100.0,
            Maximum = ParticipantAudioPreference.MaxVolume * 100.0,
            StepFrequency = 5,
            Value = pref.Volume * 100.0,
        };
        slider.ValueChanged += (_, e) =>
        {
            if (isUpdatingFlyout)
            {
                return;
            }

            double normalized = ParticipantAudioPreference.NormalizeVolume(e.NewValue / 100.0);
            volumeValueText.Text = WorkspaceFormatting.FormatVolumePercent(normalized);
            _session.SetParticipantVolume(identity, normalized);
        };
        panel.Children.Add(slider);

        var actionsRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var localMuteToggle = new ToggleButton
        {
            Content = pref.IsLocalMuted ? "Locally Muted" : "Local Mute",
            IsChecked = pref.IsLocalMuted,
            FontSize = 11,
        };
        localMuteToggle.Click += (_, _) =>
        {
            if (isUpdatingFlyout)
            {
                return;
            }

            bool nextMuted = localMuteToggle.IsChecked == true;
            localMuteToggle.Content = nextMuted ? "Locally Muted" : "Local Mute";
            _session.SetParticipantLocalMuted(identity, nextMuted);
        };
        actionsRow.Children.Add(localMuteToggle);

        var resetButton = new Button
        {
            Content = "Reset",
            FontSize = 11,
        };
        resetButton.Click += (_, _) =>
        {
            isUpdatingFlyout = true;
            try
            {
                _session.ResetParticipantAudio(identity);
                slider.Value = ParticipantAudioPreference.DefaultVolume * 100.0;
                localMuteToggle.IsChecked = false;
                localMuteToggle.Content = "Local Mute";
                volumeValueText.Text = WorkspaceFormatting.FormatVolumePercent(ParticipantAudioPreference.DefaultVolume);
            }
            finally
            {
                isUpdatingFlyout = false;
            }
        };
        actionsRow.Children.Add(resetButton);
        panel.Children.Add(actionsRow);

        var flyout = new Flyout { Content = panel };
        flyout.Opened += (_, _) => _openParticipantFlyoutCount++;
        flyout.Closed += (_, _) =>
        {
            _openParticipantFlyoutCount = Math.Max(0, _openParticipantFlyoutCount - 1);
            if (_openParticipantFlyoutCount == 0 && _pendingChannelListRebuild && !_isClosed)
            {
                _pendingChannelListRebuild = false;
                RebuildChannelCards();
            }
        };
        return flyout;
    }

    private void UpdateSelectedChannelHeader()
    {
        Channel? selected = _session.SelectedChannel;
        if (selected is null)
        {
            SelectedChannelHashText.Foreground = BrushMuted;
            SelectedChannelNameText.Text = "Select a channel";
            SelectedChannelStateDot.Fill = BrushMuted;
            SelectedChannelStatusText.Text = "Not in voice";
            SelectedChannelMetaText.Text = string.Empty;
            SelectedChannelDescText.Visibility = Visibility.Collapsed;
            E2eeActionButton.IsEnabled = false;
            ShareActionButton.IsEnabled = false;
            CameraActionButton.IsEnabled = false;
            StreamsActionButton.IsEnabled = false;
            JoinChannelButton.IsEnabled = false;
            DeleteChannelButton.IsEnabled = false;
            ChatInputBox.IsEnabled = false;
            ChatSendButton.IsEnabled = false;
            ChatInputBox.PlaceholderText = "Select a channel to chat...";
            return;
        }

        bool isJoined = _session.VoiceState == VoiceConnectionState.Connected
            && string.Equals(_session.ActiveChannelId, selected.Id, StringComparison.Ordinal);

        SelectedChannelHashText.Foreground = isJoined ? BrushGreen : BrushMuted;
        SelectedChannelNameText.Text = selected.Name;
        SelectedChannelStateDot.Fill = isJoined ? BrushGreen : BrushMuted;
        SelectedChannelStatusText.Text = isJoined ? $"Connected · {selected.RoomName}" : "Not in voice";
        SelectedChannelMetaText.Text = $"· ID: {selected.Id}";
        SelectedChannelDescText.Text = selected.Description;
        SelectedChannelDescText.Visibility = string.IsNullOrWhiteSpace(selected.Description)
            ? Visibility.Collapsed
            : Visibility.Visible;

        E2eeActionButton.IsEnabled = true;
        E2eeActionIcon.Glyph = selected.E2eeEnabled ? "\uE72E" : "\uE785";
        E2eeActionIcon.Foreground = selected.E2eeEnabled ? BrushGreen : BrushMuted;
        E2eeActionText.Text = WorkspaceFormatting.GetE2eeStatusLabel(selected);

        ShareActionButton.IsEnabled = isJoined && (selected.AllowScreenShare || _session.IsScreenShareEnabled);
        ShareActionText.Text = _session.IsScreenShareEnabled ? "Stop Share" : "Share";
        ToolTipService.SetToolTip(
            ShareActionButton,
            !isJoined
                ? "Join channel to share screen"
                : (selected.AllowScreenShare ? "Toggle screen sharing" : "Screen sharing disabled by channel ACL"));

        CameraActionButton.IsEnabled = isJoined && (selected.AllowVideo || _session.IsCameraEnabled);
        CameraActionText.Text = _session.IsCameraEnabled ? "Cam Off" : "Camera";
        ToolTipService.SetToolTip(
            CameraActionButton,
            !isJoined
                ? "Join channel to enable camera"
                : (selected.AllowVideo ? "Toggle camera video" : "Camera video disabled by channel ACL"));

        StreamsActionButton.IsEnabled = true;

        JoinChannelButton.IsEnabled = !_session.IsBusy;
        JoinChannelButton.Background = isJoined ? BrushDangerBg : BrushAccentBg;
        JoinChannelIcon.Glyph = isJoined ? "\uE778" : "\uE717";
        JoinChannelText.Text = isJoined ? "Leave" : "Join Voice";

        DeleteChannelButton.IsEnabled = !_session.IsBusy && _session.CanDeleteChannel(selected.Id);

        ChatInputBox.IsEnabled = isJoined;
        ChatSendButton.IsEnabled = isJoined;
        ChatInputBox.PlaceholderText = isJoined
            ? $"Message #{selected.Name}..."
            : $"Join #{selected.Name} to send messages...";
    }

    private void UpdateVadMeters()
    {
        float level = _session.LocalAudioLevel;
        float lower = _session.VadLowerThreshold;
        float upper = _session.VadUpperThreshold;

        bool hardMuted = _session.IsMuted || _session.IsDeafened || _session.IsLocalServerMuted || _session.IsLocalServerDeafened;
        bool transmitting = _session.IsTransmitting;
        if (_lastVadMicHardMuted != hardMuted || _lastVadMicTransmitting != transmitting)
        {
            _lastVadMicHardMuted = hardMuted;
            _lastVadMicTransmitting = transmitting;
            VadMicIcon.Glyph = hardMuted ? "\uEC54" : "\uE720";
            VadMicIcon.Foreground = (_session.IsLocalServerMuted || _session.IsLocalServerDeafened)
                ? BrushBlue
                : (_session.IsDeafened
                    ? BrushRed
                    : (_session.IsMuted
                        ? BrushOrange
                        : (transmitting ? BrushGreen : BrushMuted)));
        }

        double mainWidth = VadMeterHost.ActualWidth;
        if (Math.Abs(level - _lastMainMeterLevel) >= 0.005f
            || (level == 0f && _lastMainMeterLevel != 0f)
            || Math.Abs(lower - _lastMainMeterLower) >= 0.001f
            || Math.Abs(upper - _lastMainMeterUpper) >= 0.001f
            || Math.Abs(mainWidth - _lastMainMeterWidth) >= 0.5d)
        {
            _lastMainMeterLevel = level;
            _lastMainMeterLower = lower;
            _lastMainMeterUpper = upper;
            _lastMainMeterWidth = mainWidth;
            ApplyVadMeterGeometry(
                level,
                lower,
                upper,
                mainWidth,
                VadBgRedCol,
                VadBgYellowCol,
                VadBgGreenCol,
                VadRedFill,
                VadYellowFill,
                VadGreenFill,
                VadLowerMarker,
                VadUpperMarker,
                out VadMeterZones mainZones);
            VadLevelPercentText.Text = $"{mainZones.Percentage}%";
        }

        double compactWidth = CompactMeterHost.ActualWidth;
        if (Math.Abs(level - _lastCompactMeterLevel) >= 0.005f
            || (level == 0f && _lastCompactMeterLevel != 0f)
            || Math.Abs(lower - _lastCompactMeterLower) >= 0.001f
            || Math.Abs(upper - _lastCompactMeterUpper) >= 0.001f
            || Math.Abs(compactWidth - _lastCompactMeterWidth) >= 0.5d)
        {
            _lastCompactMeterLevel = level;
            _lastCompactMeterLower = lower;
            _lastCompactMeterUpper = upper;
            _lastCompactMeterWidth = compactWidth;
            ApplyVadMeterGeometry(
                level,
                lower,
                upper,
                compactWidth,
                CompactBgRedCol,
                CompactBgYellowCol,
                CompactBgGreenCol,
                CompactRedFill,
                CompactYellowFill,
                CompactGreenFill,
                CompactLowerMarker,
                CompactUpperMarker,
                out _);
        }
    }

    private static void ApplyVadMeterGeometry(
        float level,
        float lower,
        float upper,
        double width,
        ColumnDefinition redCol,
        ColumnDefinition yellowCol,
        ColumnDefinition greenCol,
        Rectangle redFill,
        Rectangle yellowFill,
        Rectangle greenFill,
        Rectangle lowerMarker,
        Rectangle upperMarker,
        out VadMeterZones zones)
    {
        zones = VadMeterZones.Compute(level, lower, upper, width);
        double redStar = Math.Max(zones.ClampedLower, 0.001);
        double yellowStar = Math.Max(zones.ClampedUpper - zones.ClampedLower, 0.001);
        double greenStar = Math.Max(1.0 - zones.ClampedUpper, 0.001);
        redCol.Width = new GridLength(redStar, GridUnitType.Star);
        yellowCol.Width = new GridLength(yellowStar, GridUnitType.Star);
        greenCol.Width = new GridLength(greenStar, GridUnitType.Star);

        Canvas.SetLeft(redFill, 0);
        redFill.Width = zones.RedFillWidth;

        Canvas.SetLeft(yellowFill, zones.LowerX);
        yellowFill.Width = zones.YellowFillWidth;

        Canvas.SetLeft(greenFill, zones.UpperX);
        greenFill.Width = zones.GreenFillWidth;

        Canvas.SetLeft(lowerMarker, zones.LowerX);
        Canvas.SetLeft(upperMarker, Math.Max(0, zones.UpperX - 2));
    }

    private void UpdateChatFeed()
    {
        ChatMessagesPanel.Children.Clear();
        Channel? selected = _session.SelectedChannel;
        if (selected is null)
        {
            ChatEmptyStateText.Text = "Select a channel from the sidebar to view its workspace.";
            ChatEmptyStateText.Visibility = Visibility.Visible;
            return;
        }

        IReadOnlyList<ChatMessage> messages = _session.GetChatMessages(selected.Id);
        bool isJoined = _session.VoiceState == VoiceConnectionState.Connected
            && string.Equals(_session.ActiveChannelId, selected.Id, StringComparison.Ordinal);

        if (messages.Count == 0)
        {
            ChatEmptyStateText.Text = isJoined
                ? $"No messages in #{selected.Name} yet. Start a conversation below."
                : $"Join #{selected.Name} to chat with participants in this room.";
            ChatEmptyStateText.Visibility = Visibility.Visible;
            return;
        }

        ChatEmptyStateText.Visibility = Visibility.Collapsed;
        string? localIdentity = _session.ActiveBookmark?.Identity;

        foreach (ChatMessage message in messages)
        {
            ChatMessagesPanel.Children.Add(BuildChatBubble(message, localIdentity));
        }

        ChatScrollViewer.ChangeView(null, ChatScrollViewer.ScrollableHeight, null, true);
    }

    private static FrameworkElement BuildChatBubble(ChatMessage message, string? localIdentity)
    {
        if (message.IsSystem)
        {
            return new Border
            {
                HorizontalAlignment = HorizontalAlignment.Center,
                Padding = new Thickness(12, 4, 12, 4),
                CornerRadius = new CornerRadius(12),
                Background = BrushSystemChatBg,
                Child = new TextBlock
                {
                    Text = $"{message.Body}  ·  {WorkspaceFormatting.FormatChatTimestamp(message.SentAt)}",
                    FontSize = 11,
                    Foreground = BrushMuted,
                    TextWrapping = TextWrapping.Wrap,
                },
            };
        }

        bool isMine = !string.IsNullOrWhiteSpace(localIdentity)
            && string.Equals(message.SenderIdentity, localIdentity, StringComparison.Ordinal);

        var container = new StackPanel
        {
            HorizontalAlignment = isMine ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            Spacing = 3,
            MaxWidth = 560,
        };

        var meta = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            HorizontalAlignment = isMine ? HorizontalAlignment.Right : HorizontalAlignment.Left,
        };
        meta.Children.Add(new TextBlock
        {
            Text = message.SenderDisplayName,
            FontSize = 11,
            FontWeight = FontWeights.SemiBold,
            Foreground = isMine ? BrushCyan : BrushMuted,
        });
        meta.Children.Add(new TextBlock
        {
            Text = WorkspaceFormatting.FormatChatTimestamp(message.SentAt),
            FontSize = 10,
            Foreground = BrushMuted,
        });
        container.Children.Add(meta);

        container.Children.Add(new Border
        {
            Padding = new Thickness(12, 8, 12, 8),
            CornerRadius = new CornerRadius(12),
            Background = isMine ? BrushSelfChatBg : BrushOtherChatBg,
            BorderBrush = BrushSubtleBorder,
            BorderThickness = new Thickness(1),
            Child = new TextBlock
            {
                Text = message.Body,
                FontSize = 13,
                TextWrapping = TextWrapping.Wrap,
            },
        });

        return container;
    }

    private void UpdateBottomStatusStrip()
    {
        bool inVoice = _session.VoiceState != VoiceConnectionState.Disconnected;
        Channel? activeChannel = _session.ActiveChannel;

        BottomVoiceDot.Fill = _session.VoiceState switch
        {
            VoiceConnectionState.Connected => BrushGreen,
            VoiceConnectionState.Connecting or VoiceConnectionState.Reconnecting => BrushYellow,
            _ => BrushMuted,
        };

        BottomChannelNameText.Text = WorkspaceFormatting.GetChannelJoinStateLabel(
            _session.VoiceState,
            activeChannel?.Name ?? _session.ActiveChannelId);
        VoiceStateText.Text = inVoice ? _session.VoiceState.ToString() : string.Empty;

        SolidColorBrush latencyBrush = _session.IsConnected
            ? GetLatencyBrush(_session.ActiveLatencyTier)
            : BrushMuted;
        BottomLatencyDot.Fill = latencyBrush;
        BottomLatencyText.Text = _session.IsConnected
            ? WorkspaceFormatting.FormatLatencyLabel(_session.LatencyMs)
            : "—";

        LeaveChannelButton.IsEnabled = inVoice;
    }

    private static SolidColorBrush GetLatencyBrush(LatencyTier tier) => tier switch
    {
        LatencyTier.Good => BrushGreen,
        LatencyTier.Fair => BrushYellow,
        LatencyTier.Poor => BrushOrange,
        _ => BrushRed,
    };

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

    private async Task<ContentDialogResult?> ShowDialogSafeAsync(ContentDialog dialog)
    {
        if (_isClosed || _isDialogOpen || RootGrid.XamlRoot is null)
        {
            return null;
        }

        _isDialogOpen = true;
        dialog.XamlRoot = RootGrid.XamlRoot;
        try
        {
            return await dialog.ShowAsync();
        }
        catch (Exception ex)
        {
            ShowErrorBar("Dialog error", ex.Message);
            return null;
        }
        finally
        {
            _isDialogOpen = false;
        }
    }

    private void ShowErrorBar(string title, string message)
    {
        if (_isClosed)
        {
            return;
        }

        StatusInfoBar.Title = title;
        StatusInfoBar.Message = message;
        StatusInfoBar.Severity = InfoBarSeverity.Error;
        StatusInfoBar.IsOpen = true;
    }

    private async void DisconnectButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            await _session.DisconnectAsync();
        }
        catch (Exception ex)
        {
            ShowErrorBar("Disconnect failed", ex.Message);
        }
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

    private void SidebarToggleButton_Click(object sender, RoutedEventArgs e) =>
        _session.IsSidebarCollapsed = !_session.IsSidebarCollapsed;

    private async void NewChannelButton_Click(object sender, RoutedEventArgs e)
    {
        string parentId = _session.SelectedChannelId
            ?? _session.ServerInfo?.RootChannelId
            ?? "root";
        await ShowCreateChannelDialogAsync(parentId);
    }

    private async Task ShowCreateChannelDialogAsync(string parentId)
    {
        var nameBox = new TextBox { Header = "Channel name", PlaceholderText = "General" };
        var descBox = new TextBox { Header = "Description", PlaceholderText = "Optional description" };
        var maxUsersBox = new TextBox { Header = "Max users (0 = unlimited)", PlaceholderText = "0" };
        var panel = new StackPanel { Spacing = 8 };
        panel.Children.Add(nameBox);
        panel.Children.Add(descBox);
        panel.Children.Add(maxUsersBox);

        var dialog = new ContentDialog
        {
            Title = "Create Channel",
            PrimaryButtonText = "Create",
            CloseButtonText = "Cancel",
            Content = panel,
        };

        if (await ShowDialogSafeAsync(dialog) != ContentDialogResult.Primary || string.IsNullOrWhiteSpace(nameBox.Text))
        {
            return;
        }

        int maxUsers = int.TryParse(maxUsersBox.Text.Trim(), out int parsedMax) && parsedMax > 0 ? parsedMax : 0;
        try
        {
            await _session.CreateChannelAsync(new CreateChannelRequest(
                ParentId: parentId,
                Name: nameBox.Text.Trim(),
                Description: descBox.Text.Trim(),
                MaxUsers: maxUsers));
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

        bool isJoined = _session.VoiceState == VoiceConnectionState.Connected
            && string.Equals(_session.ActiveChannelId, channelId, StringComparison.Ordinal);
        if (isJoined)
        {
            try
            {
                await _session.LeaveChannelAsync();
            }
            catch (Exception ex)
            {
                ShowErrorBar("Leave failed", ex.Message);
            }

            return;
        }

        await JoinChannelSafeAsync(channelId);
    }

    private async Task JoinChannelSafeAsync(string channelId)
    {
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

        await DeleteChannelSafeAsync(channelId);
    }

    private async Task DeleteChannelSafeAsync(string channelId)
    {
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
        try
        {
            await _session.LeaveChannelAsync();
        }
        catch (Exception ex)
        {
            ShowErrorBar("Leave failed", ex.Message);
        }
    }

    private async void MuteButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            await _session.ToggleMuteAsync();
        }
        catch (Exception ex)
        {
            ShowErrorBar("Mute failed", ex.Message);
        }
        finally
        {
            UpdateToolbarState(_session.IsConnected);
        }
    }

    private async void DeafenButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            await _session.ToggleDeafenAsync();
        }
        catch (Exception ex)
        {
            ShowErrorBar("Deafen failed", ex.Message);
        }
        finally
        {
            UpdateToolbarState(_session.IsConnected);
        }
    }

    private async void VadModeButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            await _session.SetTransmitModeAsync(TransmitMode.VoiceActivity);
        }
        catch (Exception ex)
        {
            ShowErrorBar("Mode switch failed", ex.Message);
        }
        finally
        {
            UpdateToolbarState(_session.IsConnected);
        }
    }

    private async void PttModeButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            await _session.SetTransmitModeAsync(TransmitMode.PushToTalk);
        }
        catch (Exception ex)
        {
            ShowErrorBar("Mode switch failed", ex.Message);
        }
        finally
        {
            UpdateToolbarState(_session.IsConnected);
        }
    }

    private async void PttButton_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (_isClosed || _session.TransmitMode != TransmitMode.PushToTalk)
        {
            return;
        }

        _isPttButtonPressed = true;
        try
        {
            await _session.SetPushToTalkActiveAsync(true);
        }
        catch (Exception ex)
        {
            ShowErrorBar("PTT failed", ex.Message);
        }
    }

    private async void PttButton_PointerReleased(object sender, PointerRoutedEventArgs e) =>
        await ReleasePttButtonAsync();

    private async void PttButton_PointerEnded(object sender, PointerRoutedEventArgs e) =>
        await ReleasePttButtonAsync();

    private async Task ReleasePttButtonAsync()
    {
        if (!_isPttButtonPressed)
        {
            return;
        }

        _isPttButtonPressed = false;
        if (_session.TransmitMode == TransmitMode.PushToTalk)
        {
            try
            {
                await _session.SetPushToTalkActiveAsync(false);
            }
            catch (Exception ex)
            {
                ShowErrorBar("PTT release failed", ex.Message);
            }
        }
    }

    private async void E2eeActionButton_Click(object sender, RoutedEventArgs e)
    {
        Channel? channel = _session.SelectedChannel;
        if (channel is null)
        {
            return;
        }

        var dialog = new ContentDialog
        {
            Title = $"E2EE — #{channel.Name}",
            CloseButtonText = "Close",
            Content = new TextBlock
            {
                Text = channel.E2eeEnabled
                    ? $"End-to-end encryption is enabled for this channel (mode: {channel.E2eeMode})."
                    : "End-to-end encryption is disabled for this channel.",
                TextWrapping = TextWrapping.Wrap,
            },
        };
        await ShowDialogSafeAsync(dialog);
    }

    private void ShareActionButton_Click(object sender, RoutedEventArgs e) =>
        _session.ToggleScreenShare();

    private void CameraActionButton_Click(object sender, RoutedEventArgs e) =>
        _session.ToggleCamera();

    private async void StreamsActionButton_Click(object sender, RoutedEventArgs e)
    {
        Channel? channel = _session.SelectedChannel;
        if (channel is null)
        {
            return;
        }

        var panel = new StackPanel { Spacing = 6 };
        panel.Children.Add(new TextBlock { Text = $"Room: {channel.RoomName}", FontSize = 12 });
        panel.Children.Add(new TextBlock
        {
            Text = $"Screen Share ACL: {(channel.AllowScreenShare ? "Allowed" : "Disabled")}",
            FontSize = 12,
        });
        panel.Children.Add(new TextBlock
        {
            Text = $"Video Camera ACL: {(channel.AllowVideo ? "Allowed" : "Disabled")}",
            FontSize = 12,
        });
        panel.Children.Add(new TextBlock
        {
            Text = "No active remote byte or media streams reported.",
            FontSize = 11,
            Foreground = BrushMuted,
        });

        var dialog = new ContentDialog
        {
            Title = $"Streams — #{channel.Name}",
            CloseButtonText = "Close",
            Content = panel,
        };
        await ShowDialogSafeAsync(dialog);
    }

    private async void AudioSettingsButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            _session.RefreshAudioDevices();
        }
        catch (Exception ex)
        {
            ShowErrorBar("Audio device enumeration failed", ex.Message);
        }

        var panel = new StackPanel { Spacing = 10, Width = 320 };
        panel.Children.Add(new TextBlock
        {
            Text = $"Transmit mode: {(_session.TransmitMode == TransmitMode.PushToTalk ? "Push-to-Talk (Ctrl+Shift+Space)" : "Voice Activity Detection")}",
            FontSize = 12,
            TextWrapping = TextWrapping.Wrap,
        });

        var inputComboBox = new ComboBox
        {
            Header = "Input Device",
            HorizontalAlignment = HorizontalAlignment.Stretch,
        };
        var outputComboBox = new ComboBox
        {
            Header = "Output Device",
            HorizontalAlignment = HorizontalAlignment.Stretch,
        };

        void SyncDevicePickers()
        {
            _isUpdatingAudioDevicePickers = true;
            try
            {
                PopulateDeviceComboBox(inputComboBox, _session.InputDevices, _session.SelectedInputDeviceId);
                PopulateDeviceComboBox(outputComboBox, _session.OutputDevices, _session.SelectedOutputDeviceId);
            }
            finally
            {
                _isUpdatingAudioDevicePickers = false;
            }
        }

        SyncDevicePickers();

        inputComboBox.SelectionChanged += async (_, _) =>
        {
            if (_isClosed || _isUpdatingAudioDevicePickers)
            {
                return;
            }

            if (inputComboBox.SelectedItem is AudioDeviceComboItem item)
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
        };

        outputComboBox.SelectionChanged += async (_, _) =>
        {
            if (_isClosed || _isUpdatingAudioDevicePickers)
            {
                return;
            }

            if (outputComboBox.SelectedItem is AudioDeviceComboItem item)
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
        };

        var refreshDevicesButton = new Button
        {
            Content = "Refresh Devices",
            FontSize = 11,
            HorizontalAlignment = HorizontalAlignment.Right,
        };
        refreshDevicesButton.Click += (_, _) =>
        {
            if (_isClosed)
            {
                return;
            }

            try
            {
                _session.RefreshAudioDevices();
                SyncDevicePickers();
            }
            catch (Exception ex)
            {
                ShowErrorBar("Refresh devices failed", ex.Message);
            }
        };

        panel.Children.Add(inputComboBox);
        panel.Children.Add(outputComboBox);
        panel.Children.Add(refreshDevicesButton);

        var lowerSlider = new Slider
        {
            Header = "VAD Mute Zone Upper Limit (%)",
            Minimum = 0,
            Maximum = 80,
            StepFrequency = 1,
            Value = Math.Round(_session.VadLowerThreshold * 100.0),
        };
        var upperSlider = new Slider
        {
            Header = "VAD Speaking Threshold (%)",
            Minimum = 5,
            Maximum = 100,
            StepFrequency = 1,
            Value = Math.Round(_session.VadUpperThreshold * 100.0),
        };
        panel.Children.Add(lowerSlider);
        panel.Children.Add(upperSlider);

        var dialog = new ContentDialog
        {
            Title = "Audio & VAD Settings",
            PrimaryButtonText = "Apply Thresholds",
            CloseButtonText = "Close",
            Content = panel,
        };

        if (await ShowDialogSafeAsync(dialog) == ContentDialogResult.Primary)
        {
            _session.SetVadThresholds(
                (float)(lowerSlider.Value / 100.0),
                (float)(upperSlider.Value / 100.0));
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

    private void VadMeterHost_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateVadMeters();

    private void CompactMeterHost_SizeChanged(object sender, SizeChangedEventArgs e) => UpdateVadMeters();

    private void ChatInputBox_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == global::Windows.System.VirtualKey.Enter)
        {
            SubmitChatMessage();
            e.Handled = true;
        }
    }

    private void ChatSendButton_Click(object sender, RoutedEventArgs e) => SubmitChatMessage();

    private void SubmitChatMessage()
    {
        string? channelId = _session.SelectedChannelId;
        if (string.IsNullOrWhiteSpace(channelId))
        {
            return;
        }

        if (_session.SendChatMessage(channelId, ChatInputBox.Text))
        {
            ChatInputBox.Text = string.Empty;
        }
    }

    private void SearchBox_TextChanged(object sender, TextChangedEventArgs e) =>
        _session.SearchQuery = SearchBox.Text;

    private void StatusInfoBar_Closed(InfoBar sender, InfoBarClosedEventArgs args) =>
        _session.DismissToast();

    private sealed record AudioDeviceComboItem(string? DeviceId, string Label)
    {
        public override string ToString() => Label;
    }

    private sealed class ParticipantRowVisual(
        Border rowBorder,
        Border avatar,
        TextBlock initialText,
        TextBlock nameText,
        Ellipse speakingDot)
    {
        public Border RowBorder { get; } = rowBorder;

        public Border Avatar { get; } = avatar;

        public TextBlock InitialText { get; } = initialText;

        public TextBlock NameText { get; } = nameText;

        public Ellipse SpeakingDot { get; } = speakingDot;

        public bool LastSpeaking { get; set; }
    }
}
