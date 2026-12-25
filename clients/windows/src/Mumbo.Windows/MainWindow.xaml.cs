using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Windows.Controls;
using Mumbo.Windows.Services;
using Mumbo.Windows.Theme;
using Mumbo.Windows.Views;
using WinRT.Interop;

namespace Mumbo.Windows;

/// <summary>
/// Primary WinUI 3 shell integrating the NeoMumble modular views and Apple-style toolbar:
/// WelcomeView (disconnected), responsive split ChannelTreePane + MessagesPane (connected),
/// AudioBarControl driven by AudioMeterModel, FloatingPttControl, GlassToastBanner,
/// PreferencesWindow, AudioMixerView, VadOnboardingDialog, ConnectionStatsDialog,
/// ChannelEditDialog, and UserAudioSettingsFlyout.
/// </summary>
public sealed partial class MainWindow : Window
{
    private const int DefaultWindowWidth = 1100;
    private const int DefaultWindowHeight = 820;
    private const int MinWindowWidth = 480;
    private const int MinWindowHeight = 400;
    private const double CompactEnterWidth = 602.0;
    private const double CompactExitWidth = 626.0;
    private const string DefaultPttHotkeyDisplay = "Ctrl + Shift + Space";

    private readonly MumboSessionStore _session;
    private readonly WindowsAudioDeviceService? _audioDeviceService;
    private readonly WindowsMicLevelMonitor _micLevelMonitor = new();
    private readonly Win32HotKeyService _hotKeyService = new();
    private readonly AudioMeterModel _audioMeterModel = new();
    private readonly Stopwatch _meterClock = Stopwatch.StartNew();

    private PreferencesWindow? _preferencesWindow;
    private Window? _mixerWindow;
    private AudioMixerView? _mixerView;
    private VadOnboardingDialog? _activeVadDialog;
    private DispatcherQueueTimer? _audioMeterTimer;

    private int _uiUpdatePending;
    private int _needsFullUiUpdate;
    private int _needsChatUpdate;
    private int _needsAudioDeviceSync;

    private bool _isCompactLayout;
    private bool _compactShowingMessages;
    private bool _isDialogOpen;
    private bool _isHotKeyPttActive;
    private bool _isEnforcingMinSize;
    private bool _isClosed;
    private bool _syncingLoopbackGain;
    private bool _micMonitorHeldForCall;
    private long _lastMeterTickMs;
    private string? _lastMessagesChannelId;
    private int _lastMessagesCount = -1;
    private string? _lastMessageId;
    private ToastMessage? _lastShownToast;
    private string _coreVersionDisplay = "0.1.0";

    public MainWindow(MumboSessionStore session)
        : this(session, audioDeviceService: null)
    {
    }

    public MainWindow(MumboSessionStore session, WindowsAudioDeviceService? audioDeviceService)
    {
        _session = session ?? throw new ArgumentNullException(nameof(session));
        _audioDeviceService = audioDeviceService;

        InitializeComponent();

        SystemBackdrop = new MicaBackdrop();
        ConfigureWindowBounds();
        LoadCoreVersionBadge();
        ApplyBrandLogos();
        SeedWelcomeDefaults();
        WireChildViewEvents();

        _hotKeyService.HotKeyPressed += OnHotKeyPressed;
        _hotKeyService.HotKeyReleased += OnHotKeyReleased;
        RegisterDefaultPttHotKey();

        Activated += MainWindow_Activated;
        SizeChanged += MainWindow_SizeChanged;
        RootGrid.ActualThemeChanged += RootGrid_ActualThemeChanged;
        _session.PropertyChanged += OnSessionPropertyChanged;
        Closed += MainWindow_Closed;

        if (DispatcherQueue is { } queue)
        {
            _audioMeterTimer = queue.CreateTimer();
            _audioMeterTimer.Interval = TimeSpan.FromMilliseconds(AudioMeterModel.RefreshIntervalMs);
            _audioMeterTimer.IsRepeating = true;
            _audioMeterTimer.Tick += AudioMeterTimer_Tick;
        }

        UpdateCompactLayoutState(DefaultWindowWidth);
        UpdateUi();
        _ = RestoreAudioDevicePreferencesSafeAsync();
    }

    private void ConfigureWindowBounds()
    {
        try
        {
            AppWindow.Resize(new global::Windows.Graphics.SizeInt32(DefaultWindowWidth, DefaultWindowHeight));
            AppWindow.Changed += MainAppWindow_Changed;
        }
        catch
        {
            // Ignore resize/presenter errors on constrained or headless hosts.
        }
    }

    private void MainAppWindow_Changed(AppWindow sender, AppWindowChangedEventArgs args)
    {
        if (_isClosed || _isEnforcingMinSize || !args.DidSizeChange)
        {
            return;
        }

        global::Windows.Graphics.SizeInt32 size = sender.Size;
        if (size.Width >= MinWindowWidth && size.Height >= MinWindowHeight)
        {
            return;
        }

        _isEnforcingMinSize = true;
        try
        {
            sender.Resize(new global::Windows.Graphics.SizeInt32(
                Math.Max(size.Width, MinWindowWidth),
                Math.Max(size.Height, MinWindowHeight)));
        }
        catch
        {
            // Ignore resize errors on constrained hosts.
        }
        finally
        {
            _isEnforcingMinSize = false;
        }
    }

    private void LoadCoreVersionBadge()
    {
        try
        {
            string version = MumboCoreNative.GetVersion();
            _coreVersionDisplay = string.IsNullOrWhiteSpace(version) ? "0.1.0" : version;
            CoreVersionText.Text = $"v{_coreVersionDisplay}";
        }
        catch (DllNotFoundException)
        {
            _coreVersionDisplay = "native missing";
            CoreVersionText.Text = "core DLL missing";
        }
    }

    private void ApplyBrandLogos()
    {
        ElementTheme theme = RootGrid.ActualTheme;
        string headerLogoUri = NeoMumbleThemeHelper.GetHeaderLogoUri(theme);
        if (Uri.TryCreate(headerLogoUri, UriKind.Absolute, out Uri? uri))
        {
            HeaderLogoImage.Source = new BitmapImage(uri);
        }

        WelcomeView.TrySetLogoUri(NeoMumbleThemeHelper.GetWelcomeLogoUri(theme));
    }

    private void SeedWelcomeDefaults()
    {
        ServerBookmark bookmark = _session.Bookmarks.FirstOrDefault() ?? ServerBookmark.CreateDefault();
        WelcomeView.SetQuickConnectDefaults(bookmark.BaseUrl, bookmark.DisplayName);
        SyncWelcomeServers();
    }

    private void WireChildViewEvents()
    {
        WelcomeView.ConnectServerRequested += WelcomeView_ConnectServerRequested;
        WelcomeView.QuickConnectRequested += WelcomeView_QuickConnectRequested;
        WelcomeView.AddFavouriteRequested += WelcomeView_AddFavouriteRequested;
        WelcomeView.EditFavouriteRequested += WelcomeView_EditFavouriteRequested;
        WelcomeView.DeleteFavouriteRequested += WelcomeView_DeleteFavouriteRequested;
        WelcomeView.DeleteRecentRequested += WelcomeView_DeleteRecentRequested;
        WelcomeView.LaunchVadOnboardingRequested += WelcomeView_LaunchVadOnboardingRequested;
        WelcomeView.OpenPreferencesRequested += WelcomeView_OpenPreferencesRequested;

        ChannelTreePane.ChannelSelected += ChannelTreePane_ChannelSelected;
        ChannelTreePane.ChannelJoinRequested += ChannelTreePane_ChannelJoinRequested;
        ChannelTreePane.ChannelEditRequested += ChannelTreePane_ChannelEditRequested;
        ChannelTreePane.ChannelCreateRequested += ChannelTreePane_ChannelCreateRequested;
        ChannelTreePane.ParticipantAudioSettingsRequested += ChannelTreePane_ParticipantAudioSettingsRequested;
        ChannelTreePane.ParticipantMuteToggleRequested += ChannelTreePane_ParticipantMuteToggleRequested;

        MessagesPane.MessageSubmitted += MessagesPane_MessageSubmitted;

        ToastBanner.Dismissed += ToastBanner_Dismissed;
        FloatingPtt.PttPressed += FloatingPtt_PttPressed;
        FloatingPtt.PttReleased += FloatingPtt_PttReleased;
    }

    private void UnwireChildViewEvents()
    {
        WelcomeView.ConnectServerRequested -= WelcomeView_ConnectServerRequested;
        WelcomeView.QuickConnectRequested -= WelcomeView_QuickConnectRequested;
        WelcomeView.AddFavouriteRequested -= WelcomeView_AddFavouriteRequested;
        WelcomeView.EditFavouriteRequested -= WelcomeView_EditFavouriteRequested;
        WelcomeView.DeleteFavouriteRequested -= WelcomeView_DeleteFavouriteRequested;
        WelcomeView.DeleteRecentRequested -= WelcomeView_DeleteRecentRequested;
        WelcomeView.LaunchVadOnboardingRequested -= WelcomeView_LaunchVadOnboardingRequested;
        WelcomeView.OpenPreferencesRequested -= WelcomeView_OpenPreferencesRequested;

        ChannelTreePane.ChannelSelected -= ChannelTreePane_ChannelSelected;
        ChannelTreePane.ChannelJoinRequested -= ChannelTreePane_ChannelJoinRequested;
        ChannelTreePane.ChannelEditRequested -= ChannelTreePane_ChannelEditRequested;
        ChannelTreePane.ChannelCreateRequested -= ChannelTreePane_ChannelCreateRequested;
        ChannelTreePane.ParticipantAudioSettingsRequested -= ChannelTreePane_ParticipantAudioSettingsRequested;
        ChannelTreePane.ParticipantMuteToggleRequested -= ChannelTreePane_ParticipantMuteToggleRequested;

        MessagesPane.MessageSubmitted -= MessagesPane_MessageSubmitted;

        ToastBanner.Dismissed -= ToastBanner_Dismissed;
        FloatingPtt.PttPressed -= FloatingPtt_PttPressed;
        FloatingPtt.PttReleased -= FloatingPtt_PttReleased;
    }

    private void RegisterDefaultPttHotKey()
    {
        nint hwnd = WindowNative.GetWindowHandle(this);
        _hotKeyService.Register(hwnd, GlobalHotkeyConfig.DefaultPtt());
    }

    private async Task RestoreAudioDevicePreferencesSafeAsync()
    {
        try
        {
            await _session.RestoreAudioDevicePreferencesAsync();
            DispatcherQueue?.TryEnqueue(SyncPreferencesAudioDevices);
        }
        catch (Exception ex)
        {
            DispatcherQueue?.TryEnqueue(() =>
                ToastBanner.Show(ToastKind.Error, "Audio device restore failed", ex.Message));
        }
    }

    private void MainWindow_Closed(object sender, WindowEventArgs args)
    {
        _isClosed = true;

        _session.PropertyChanged -= OnSessionPropertyChanged;
        Activated -= MainWindow_Activated;
        SizeChanged -= MainWindow_SizeChanged;
        RootGrid.ActualThemeChanged -= RootGrid_ActualThemeChanged;
        try
        {
            AppWindow.Changed -= MainAppWindow_Changed;
        }
        catch
        {
            // Ignore AppWindow teardown errors during close.
        }
        _hotKeyService.HotKeyPressed -= OnHotKeyPressed;
        _hotKeyService.HotKeyReleased -= OnHotKeyReleased;
        UnwireChildViewEvents();

        bool hadActivePtt = _isHotKeyPttActive || FloatingPtt.IsTransmitting;
        _isHotKeyPttActive = false;
        FloatingPtt.ForceRelease();
        if (hadActivePtt)
        {
            _hotKeyService.ForceRelease(PttReleaseReason.Teardown);
            _ = _session.SetPushToTalkActiveAsync(false);
        }

        if (_session.LoopbackMode != LoopbackMode.Off)
        {
            _ = _session.StopLoopbackAsync();
        }

        if (_preferencesWindow is not null)
        {
            PreferencesWindow prefWin = _preferencesWindow;
            _preferencesWindow = null;
            try
            {
                prefWin.Close();
            }
            catch
            {
                // Ignore close errors during shutdown.
            }
        }

        if (_mixerWindow is not null)
        {
            Window mixWin = _mixerWindow;
            _mixerWindow = null;
            _mixerView = null;
            try
            {
                mixWin.Close();
            }
            catch
            {
                // Ignore close errors during shutdown.
            }
        }

        if (_audioMeterTimer is not null)
        {
            _audioMeterTimer.Stop();
            _audioMeterTimer.Tick -= AudioMeterTimer_Tick;
            _audioMeterTimer = null;
        }

        _micMonitorHeldForCall = false;
        _micLevelMonitor.Dispose();
        _hotKeyService.Dispose();
        _audioDeviceService?.Dispose();
        _session.Dispose();
    }

    private void MainWindow_Activated(object sender, WindowActivatedEventArgs args)
    {
        if (!_isClosed && args.WindowActivationState == WindowActivationState.Deactivated)
        {
            FloatingPtt.ForceRelease();
        }
    }

    private void MainWindow_SizeChanged(object sender, WindowSizeChangedEventArgs args)
    {
        if (_isClosed)
        {
            return;
        }

        if (UpdateCompactLayoutState(args.Size.Width))
        {
            ApplyWorkspaceSplitLayout();
        }
    }

    private void RootGrid_ActualThemeChanged(FrameworkElement sender, object args)
    {
        if (_isClosed)
        {
            return;
        }

        ApplyBrandLogos();
        UpdateToolbarState(_session.IsConnected);
    }

    private bool UpdateCompactLayoutState(double width)
    {
        bool nextCompact = _isCompactLayout
            ? width <= CompactExitWidth
            : width < CompactEnterWidth;

        if (nextCompact == _isCompactLayout)
        {
            return false;
        }

        _isCompactLayout = nextCompact;
        if (!_isCompactLayout)
        {
            _compactShowingMessages = false;
        }

        return true;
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
                ToastBanner.Show(ToastKind.Error, "PTT failed", ex.Message);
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
                ToastBanner.Show(ToastKind.Error, "PTT release failed", ex.Message);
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
        else if (e.PropertyName is nameof(MumboSessionStore.InputDevices)
            or nameof(MumboSessionStore.OutputDevices)
            or nameof(MumboSessionStore.SelectedInputDeviceId)
            or nameof(MumboSessionStore.SelectedOutputDeviceId)
            or nameof(MumboSessionStore.AudioDeviceStatusMessage)
            or nameof(MumboSessionStore.LastAudioDeviceError)
            or nameof(MumboSessionStore.IsRefreshingAudioDevices))
        {
            Interlocked.Exchange(ref _needsAudioDeviceSync, 1);
        }
        else
        {
            Interlocked.Exchange(ref _needsFullUiUpdate, 1);
        }

        if (Interlocked.Exchange(ref _uiUpdatePending, 1) != 0)
        {
            return;
        }

        DispatcherQueue? queue = DispatcherQueue;
        if (queue is null || !queue.TryEnqueue(() =>
        {
            Interlocked.Exchange(ref _uiUpdatePending, 0);
            if (_isClosed)
            {
                return;
            }

            bool fullUpdate = Interlocked.Exchange(ref _needsFullUiUpdate, 0) != 0;
            bool chatUpdate = Interlocked.Exchange(ref _needsChatUpdate, 0) != 0;
            bool deviceSync = Interlocked.Exchange(ref _needsAudioDeviceSync, 0) != 0;

            if (fullUpdate)
            {
                UpdateUi();
            }
            else
            {
                UpdateAudioMeter();
                if (chatUpdate)
                {
                    UpdateMessagesPane();
                }

                if (deviceSync)
                {
                    SyncPreferencesAudioDevices();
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

        WelcomeView.Visibility = connected ? Visibility.Collapsed : Visibility.Visible;
        WelcomeView.SetBusy(_session.IsBusy);
        ConnectedWorkspaceGrid.Visibility = connected ? Visibility.Visible : Visibility.Collapsed;
        BottomVoiceStrip.Visibility = connected ? Visibility.Visible : Visibility.Collapsed;
        SidebarToggleButton.Visibility = connected ? Visibility.Visible : Visibility.Collapsed;
        DisconnectButton.Visibility = connected ? Visibility.Visible : Visibility.Collapsed;
        RefreshButton.IsEnabled = connected && !_session.IsBusy;
        NewChannelButton.IsEnabled = connected && !_session.IsBusy;

        UpdateToolbarState(connected);
        UpdateLoopbackUi();
        ApplyWorkspaceSplitLayout();

        if (!connected)
        {
            SyncWelcomeServers();
            FloatingPtt.ForceRelease();
            FloatingPtt.Visibility = Visibility.Collapsed;
        }
        else
        {
            ChannelTreePane.UpdateTree(
                _session.ChannelTree,
                _session.ParticipantsByChannel,
                _session.ActiveChannelId,
                _session.SelectedChannelId);

            UpdateMessagesPane();
            UpdateBottomVoiceStrip();
            UpdateFloatingPttState();
        }

        UpdateAudioMeter();
        UpdateAudioMeterTimerState();
        SyncToastBanner();
        SyncMixerParticipants();
    }

    private void ApplyWorkspaceSplitLayout()
    {
        if (!_session.IsConnected)
        {
            return;
        }

        if (_isCompactLayout)
        {
            SplitDivider.Visibility = Visibility.Collapsed;
            DividerColumn.Width = new GridLength(0, GridUnitType.Pixel);

            if (_compactShowingMessages)
            {
                ChannelTreePane.Visibility = Visibility.Collapsed;
                MessagesPane.Visibility = Visibility.Visible;
                SidebarColumn.Width = new GridLength(0, GridUnitType.Pixel);
                MessagesColumn.Width = new GridLength(1, GridUnitType.Star);
                SidebarToggleIcon.Glyph = "\uE72B"; // Back to channels
                ToolTipService.SetToolTip(SidebarToggleButton, "Show channel list");
            }
            else
            {
                ChannelTreePane.Visibility = Visibility.Visible;
                MessagesPane.Visibility = Visibility.Collapsed;
                SidebarColumn.Width = new GridLength(1, GridUnitType.Star);
                MessagesColumn.Width = new GridLength(0, GridUnitType.Pixel);
                SidebarToggleIcon.Glyph = "\uE8BD"; // Switch to chat
                ToolTipService.SetToolTip(SidebarToggleButton, "Show messages");
            }

            return;
        }

        bool collapsed = _session.IsSidebarCollapsed;
        ChannelTreePane.Visibility = collapsed ? Visibility.Collapsed : Visibility.Visible;
        SplitDivider.Visibility = collapsed ? Visibility.Collapsed : Visibility.Visible;
        MessagesPane.Visibility = Visibility.Visible;
        SidebarColumn.Width = new GridLength(collapsed ? 0 : 300, GridUnitType.Pixel);
        DividerColumn.Width = new GridLength(collapsed ? 0 : 1, GridUnitType.Pixel);
        MessagesColumn.Width = new GridLength(1, GridUnitType.Star);
        SidebarToggleIcon.Glyph = "\uE700";
        ToolTipService.SetToolTip(SidebarToggleButton, collapsed ? "Show channel sidebar" : "Hide channel sidebar");
    }

    private void UpdateToolbarState(bool connected)
    {
        ElementTheme theme = RootGrid.ActualTheme;
        bool serverMuted = _session.IsLocalServerMuted;
        bool serverDeafened = _session.IsLocalServerDeafened;
        bool muted = _session.IsMuted || serverMuted || serverDeafened;
        bool deafened = _session.IsDeafened || serverDeafened;

        HeaderLatencyDot.Fill = connected
            ? NeoMumbleThemeHelper.CreateLatencyBrush(_session.ActiveLatencyTier, theme)
            : NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetNeutralGray(1));
        ConnectionStatusText.Text = connected && _session.ServerInfo is not null
            ? _session.ServerInfo.Name
            : "Disconnected";
        HeaderLatencyText.Text = connected
            ? WorkspaceFormatting.FormatLatencyLabel(_session.LatencyMs)
            : string.Empty;

        DeafenButton.IsChecked = deafened;
        DeafenButton.IsEnabled = !serverDeafened;
        DeafenIcon.Glyph = deafened ? "\uE74F" : "\uE767";
        DeafenIcon.Foreground = serverDeafened
            ? NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetSemanticBlue(theme))
            : (deafened
                ? NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetSemanticRed(theme))
                : NeoMumbleThemeHelper.CreateVoiceStatusBrush(VoiceStatusVisualState.Idle, theme));
        ToolTipService.SetToolTip(
            DeafenButton,
            serverDeafened ? "Server Deafened" : (deafened ? "Undeafen" : "Deafen"));

        MuteButton.IsChecked = muted;
        MuteButton.IsEnabled = !serverMuted && !serverDeafened && !_session.IsDeafened;
        MuteIcon.Glyph = muted ? "\uEC54" : "\uE720";
        MuteIcon.Foreground = (serverMuted || serverDeafened)
            ? NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetSemanticBlue(theme))
            : NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetMuteIconColor(deafened, muted, theme));
        ToolTipService.SetToolTip(
            MuteButton,
            (serverMuted || serverDeafened) ? "Server Muted" : (muted ? "Unmute microphone" : "Mute microphone"));

        bool isPtt = _session.TransmitMode == TransmitMode.PushToTalk;
        VadModeButton.IsChecked = !isPtt;
        PttModeButton.IsChecked = isPtt;
        ForceReleaseHotKeyPttIfNeeded(connected, muted);

        if (_preferencesWindow is not null)
        {
            _preferencesWindow.View.SetTransmitMode(_session.TransmitMode);
            _preferencesWindow.View.SetDeafened(deafened);
        }
    }

    private void UpdateFloatingPttState()
    {
        bool showPtt = _session.IsConnected
            && _session.TransmitMode == TransmitMode.PushToTalk
            && _session.VoiceState == VoiceConnectionState.Connected;
        bool hardMuted = _session.IsMuted
            || _session.IsDeafened
            || _session.IsLocalServerMuted
            || _session.IsLocalServerDeafened;

        if (!showPtt || hardMuted)
        {
            FloatingPtt.ForceRelease();
        }

        FloatingPtt.Visibility = showPtt ? Visibility.Visible : Visibility.Collapsed;
        FloatingPtt.IsEnabled = showPtt && !hardMuted;
    }

    private void UpdateMessagesPane()
    {
        Channel? selected = _session.SelectedChannel;
        if (selected is null)
        {
            MessagesPane.SetHeader(string.Empty, null);
            MessagesPane.SetConnected(false, "Select a channel to chat...");
            if (_lastMessagesChannelId is not null || _lastMessagesCount != 0)
            {
                _lastMessagesChannelId = null;
                _lastMessagesCount = 0;
                _lastMessageId = null;
                MessagesPane.SetMessages(Array.Empty<ChatMessage>(), _session.ActiveBookmark?.Identity);
            }

            return;
        }

        bool isJoined = _session.VoiceState == VoiceConnectionState.Connected
            && string.Equals(_session.ActiveChannelId, selected.Id, StringComparison.Ordinal);

        MessagesPane.LocalIdentity = _session.ActiveBookmark?.Identity;
        MessagesPane.SetHeader(selected.Name, selected.Description);
        MessagesPane.SetConnected(
            isJoined,
            isJoined
                ? $"Message #{selected.Name}..."
                : $"Join #{selected.Name} to send messages...");

        IReadOnlyList<ChatMessage> messages = _session.GetChatMessages(selected.Id);
        string? latestId = messages.Count > 0 ? messages[^1].Id : null;
        if (!string.Equals(_lastMessagesChannelId, selected.Id, StringComparison.Ordinal)
            || _lastMessagesCount != messages.Count
            || !string.Equals(_lastMessageId, latestId, StringComparison.Ordinal))
        {
            _lastMessagesChannelId = selected.Id;
            _lastMessagesCount = messages.Count;
            _lastMessageId = latestId;
            MessagesPane.SetMessages(messages, _session.ActiveBookmark?.Identity);
        }
    }

    private void UpdateBottomVoiceStrip()
    {
        ElementTheme theme = RootGrid.ActualTheme;
        bool inVoice = _session.VoiceState != VoiceConnectionState.Disconnected;
        Channel? activeChannel = _session.ActiveChannel;
        Channel? selectedChannel = _session.SelectedChannel;

        BottomVoiceDot.Fill = _session.VoiceState switch
        {
            VoiceConnectionState.Connected => NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetSemanticGreen(theme)),
            VoiceConnectionState.Connecting or VoiceConnectionState.Reconnecting =>
                NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetSemanticYellow(theme)),
            _ => NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetNeutralGray(1)),
        };

        BottomChannelNameText.Text = WorkspaceFormatting.GetChannelJoinStateLabel(
            _session.VoiceState,
            activeChannel?.Name ?? _session.ActiveChannelId);
        VoiceStateText.Text = inVoice ? _session.VoiceState.ToString() : string.Empty;

        bool canJoinSelected = selectedChannel is not null;
        if (inVoice)
        {
            JoinLeaveVoiceButton.IsEnabled = !_session.IsBusy;
            JoinLeaveVoiceButton.Background = NeoMumbleThemeHelper.CreateBrushWithOpacity(
                NeoMumbleThemeHelper.GetSemanticRed(theme), 0.85);
            JoinLeaveVoiceIcon.Glyph = "\uE778";
            JoinLeaveVoiceText.Text = "Leave";
            ToolTipService.SetToolTip(JoinLeaveVoiceButton, "Leave active voice channel");
        }
        else
        {
            JoinLeaveVoiceButton.IsEnabled = canJoinSelected && !_session.IsBusy;
            JoinLeaveVoiceButton.Background = NeoMumbleThemeHelper.CreateBrush(
                NeoMumbleThemeHelper.GetSemanticBlue(theme));
            JoinLeaveVoiceIcon.Glyph = "\uE717";
            JoinLeaveVoiceText.Text = "Join Voice";
            ToolTipService.SetToolTip(JoinLeaveVoiceButton, "Join selected voice channel");
        }
    }

    private void AudioMeterTimer_Tick(DispatcherQueueTimer sender, object args)
    {
        if (_isClosed)
        {
            sender.Stop();
            return;
        }

        UpdateAudioMeter();
    }

    private void UpdateAudioMeterTimerState()
    {
        if (_isClosed)
        {
            return;
        }

        bool inCall = _session.VoiceState == VoiceConnectionState.Connected;
        bool hardMuted = _session.IsMuted
            || _session.IsDeafened
            || _session.IsLocalServerMuted
            || _session.IsLocalServerDeafened;
        bool wantsCallMonitor = inCall && !hardMuted && _session.IsTransmitting;
        if (wantsCallMonitor && !_micMonitorHeldForCall)
        {
            _micMonitorHeldForCall = true;
            _micLevelMonitor.Acquire();
        }
        else if (!wantsCallMonitor && _micMonitorHeldForCall)
        {
            _micMonitorHeldForCall = false;
            _micLevelMonitor.Release();
        }

        if (_audioMeterTimer is null)
        {
            return;
        }

        bool needsMeter = _session.IsConnected || _preferencesWindow is not null || _activeVadDialog is not null;
        if (needsMeter)
        {
            if (!_audioMeterTimer.IsRunning)
            {
                _lastMeterTickMs = _meterClock.ElapsedMilliseconds;
                _audioMeterTimer.Start();
            }
        }
        else if (_audioMeterTimer.IsRunning)
        {
            _audioMeterTimer.Stop();
        }
    }

    private void UpdateAudioMeter()
    {
        long nowMs = _meterClock.ElapsedMilliseconds;
        double deltaMs = Math.Clamp(nowMs - _lastMeterTickMs, 0.0, 250.0);
        _lastMeterTickMs = nowMs;

        bool inCallActive = _session.VoiceState == VoiceConnectionState.Connected;
        bool isPreviewOpen = _preferencesWindow is not null || _activeVadDialog is not null;
        bool hardMuted = _session.IsMuted
            || _session.IsDeafened
            || _session.IsLocalServerMuted
            || _session.IsLocalServerDeafened;

        float transportLevel = (!inCallActive || hardMuted || !_session.IsTransmitting)
            ? 0f
            : _session.LocalAudioLevel;
        float monitorLevel = _micLevelMonitor.CurrentLevel;

        bool previewSuppressed = inCallActive ? hardMuted : !isPreviewOpen;
        float rawLevel = Math.Max(transportLevel, monitorLevel);
        bool modelSuppressed = isPreviewOpen
            ? previewSuppressed
            : (!inCallActive || hardMuted || !_session.IsTransmitting);

        AudioMeterSnapshot snapshot = _audioMeterModel.Update(
            rawLevel,
            deltaMs,
            _session.VadLowerThreshold,
            _session.VadUpperThreshold,
            modelSuppressed);

        AudioMeterSnapshot statusSnapshot = (!inCallActive || hardMuted || !_session.IsTransmitting)
            ? new AudioMeterSnapshot(
                Level: 0f,
                PeakLevel: 0f,
                LowerThreshold: _session.VadLowerThreshold,
                UpperThreshold: _session.VadUpperThreshold,
                ActiveZone: AudioMeterZone.Muted,
                IsSuppressed: true,
                IsAboveOpenThreshold: false,
                IsAboveCloseThreshold: false,
                Percentage: 0)
            : snapshot;

        StatusAudioBar.ApplySnapshot(statusSnapshot);
        StatusLevelPercentText.Text = string.Create(CultureInfo.InvariantCulture, $"{statusSnapshot.Percentage}%");

        if (_preferencesWindow is not null)
        {
            _preferencesWindow.View.SetInputLevel(snapshot.Level);
        }

        if (_activeVadDialog is not null)
        {
            _activeVadDialog.ApplyMeterSnapshot(snapshot);
        }

        if (_mixerView is not null)
        {
            _mixerView.UpdateTrackLevel(AudioMixerView.InputTrackKey, statusSnapshot.Level);
            foreach (ParticipantState p in _session.Participants)
            {
                if (!p.IsLocal)
                {
                    _mixerView.UpdateTrackLevel(p.Identity, p.AudioLevel);
                }
            }
        }
    }

    private void SyncWelcomeServers()
    {
        var items = _session.Bookmarks
            .Select(b => new WelcomeServerItem(
                Bookmark: b,
                LatencyMs: _session.ActiveBookmark is not null
                    && string.Equals(_session.ActiveBookmark.Id, b.Id, StringComparison.Ordinal)
                    ? _session.LatencyMs
                    : null))
            .ToList();

        WelcomeView.SetFavouriteServers(items);

        if (_session.ActiveBookmark is ServerBookmark active)
        {
            WelcomeView.SetRecentServers([new WelcomeServerItem(active, _session.LatencyMs)]);
        }
        else
        {
            WelcomeView.SetRecentServers(Array.Empty<WelcomeServerItem>());
        }
    }

    private void SyncToastBanner()
    {
        ToastMessage? toast = _session.LatestToast;
        if (toast is null)
        {
            _lastShownToast = null;
            if (ToastBanner.IsShowing)
            {
                ToastBanner.Hide();
            }

            return;
        }

        if (ReferenceEquals(toast, _lastShownToast))
        {
            return;
        }

        _lastShownToast = toast;
        ToastBanner.Show(toast);
    }

    private void SyncPreferencesAudioDevices()
    {
        if (_preferencesWindow is null || _isClosed)
        {
            return;
        }

        PreferencesView view = _preferencesWindow.View;
        view.UpdateInputDevices(_session.InputDevices, _session.SelectedInputDeviceId);
        view.UpdateOutputDevices(_session.OutputDevices, _session.SelectedOutputDeviceId);
        view.SetDevicesLoading(_session.IsRefreshingAudioDevices);

        if (!string.IsNullOrWhiteSpace(_session.LastAudioDeviceError))
        {
            view.SetDeviceStatus(_session.LastAudioDeviceError, isError: true);
        }
        else if (!string.IsNullOrWhiteSpace(_session.AudioDeviceStatusMessage))
        {
            view.SetDeviceStatus(_session.AudioDeviceStatusMessage, isError: false, isSuccess: true);
        }
    }

    private void SyncMixerParticipants()
    {
        if (_mixerView is null || _isClosed)
        {
            return;
        }

        _mixerView.SetRemoteUsers(_session.Participants);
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
            ToastBanner.Show(ToastKind.Error, "Dialog error", ex.Message);
            return null;
        }
        finally
        {
            _isDialogOpen = false;
        }
    }

    // -------------------------------------------------------------------------
    // Toolbar & Bottom Strip Handlers
    // -------------------------------------------------------------------------

    private void SidebarToggleButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isCompactLayout)
        {
            _compactShowingMessages = !_compactShowingMessages;
            ApplyWorkspaceSplitLayout();
            return;
        }

        _session.IsSidebarCollapsed = !_session.IsSidebarCollapsed;
    }

    private async void DeafenButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            await _session.ToggleDeafenAsync();
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Deafen failed", ex.Message);
            }
        }
        finally
        {
            if (!_isClosed)
            {
                UpdateToolbarState(_session.IsConnected);
                UpdateFloatingPttState();
            }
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
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Mute failed", ex.Message);
            }
        }
        finally
        {
            if (!_isClosed)
            {
                UpdateToolbarState(_session.IsConnected);
                UpdateFloatingPttState();
            }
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
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Mode switch failed", ex.Message);
            }
        }
        finally
        {
            if (!_isClosed)
            {
                UpdateToolbarState(_session.IsConnected);
                UpdateFloatingPttState();
            }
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
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Mode switch failed", ex.Message);
            }
        }
        finally
        {
            if (!_isClosed)
            {
                UpdateToolbarState(_session.IsConnected);
                UpdateFloatingPttState();
            }
        }
    }

    private void MixerButton_Click(object sender, RoutedEventArgs e) => OpenMixerWindow();

    private async void StatsButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isClosed || _isDialogOpen || RootGrid.XamlRoot is null)
        {
            return;
        }

        ConnectionStatsDialog? dialog = null;
        try
        {
            dialog = new ConnectionStatsDialog(_session);
            await ShowDialogSafeAsync(dialog);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Stats dialog error", ex.Message);
            }
        }
        finally
        {
            dialog?.UnbindStore();
        }
    }

    private void PreferencesButton_Click(object sender, RoutedEventArgs e) =>
        OpenPreferencesWindow(PreferencesTab.Input);

    private void LoopbackToggleButton_Click(object sender, RoutedEventArgs e)
    {
        bool show = LoopbackToggleButton.IsChecked == true;
        LoopbackTestCard.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
        if (show)
        {
            UpdateLoopbackUi();
        }
    }

    private void LoopbackCloseButton_Click(object sender, RoutedEventArgs e)
    {
        LoopbackToggleButton.IsChecked = false;
        LoopbackTestCard.Visibility = Visibility.Collapsed;
    }

    private async void LoopbackOffButton_Click(object sender, RoutedEventArgs e)
    {
        if (_session is null || _isClosed) return;
        try
        {
            await _session.SetLoopbackModeAsync(LoopbackMode.Off);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Loopback failed", ex.Message);
            }
        }
    }

    private async void LoopbackLocalButton_Click(object sender, RoutedEventArgs e)
    {
        if (_session is null || _isClosed) return;
        try
        {
            await _session.SetLoopbackModeAsync(LoopbackMode.Local);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Loopback failed", ex.Message);
            }
        }
    }

    private async void LoopbackServerButton_Click(object sender, RoutedEventArgs e)
    {
        if (_session is null || _isClosed) return;
        try
        {
            await _session.SetLoopbackModeAsync(LoopbackMode.Server);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Loopback failed", ex.Message);
            }
        }
    }

    private async void LoopbackStopButton_Click(object sender, RoutedEventArgs e)
    {
        if (_session is null || _isClosed) return;
        try
        {
            await _session.StopLoopbackAsync();
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Loopback stop failed", ex.Message);
            }
        }
    }

    private async void LoopbackGainSlider_ValueChanged(
        object sender,
        Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    {
        if (_session is null || _syncingLoopbackGain || _isClosed)
        {
            return;
        }

        try
        {
            await _session.SetLoopbackGainAsync(e.NewValue);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Loopback gain failed", ex.Message);
            }
        }
    }

    private Brush ResolveThemeBrush(string key, global::Windows.UI.Color fallback)
    {
        if (RootGrid?.Resources.TryGetValue(key, out object? localObj) == true && localObj is Brush localBrush)
        {
            return localBrush;
        }

        if (Application.Current?.Resources.TryGetValue(key, out object? appObj) == true && appObj is Brush appBrush)
        {
            return appBrush;
        }

        return new SolidColorBrush(fallback);
    }

    private void UpdateLoopbackUi()
    {
        LoopbackMode mode = _session.LoopbackMode;
        bool isActive = mode != LoopbackMode.Off;
        bool isServer = mode == LoopbackMode.Server;
        bool isDeafened = _session.IsDeafened;
        string? disabledReason = _session.LoopbackServerDisabledReason;

        LoopbackActiveBanner.Visibility = isActive ? Visibility.Visible : Visibility.Collapsed;
        LoopbackPausedRow.Visibility = isActive ? Visibility.Visible : Visibility.Collapsed;
        LoopbackTelemetryCard.Visibility = isServer ? Visibility.Visible : Visibility.Collapsed;
        LoopbackDeafenWarningText.Visibility = isDeafened ? Visibility.Visible : Visibility.Collapsed;

        if (isActive)
        {
            var tealStart = global::Windows.UI.Color.FromArgb(0xF2, 0x00, 0x89, 0x7B);
            var tealEnd = global::Windows.UI.Color.FromArgb(0xDB, 0x00, 0x7A, 0xFF);
            var indigoStart = global::Windows.UI.Color.FromArgb(0xF2, 0x58, 0x56, 0xD6);
            var indigoEnd = global::Windows.UI.Color.FromArgb(0xE0, 0xAF, 0x52, 0xDE);
            LoopbackBannerGradStart.Color = isServer ? indigoStart : tealStart;
            LoopbackBannerGradEnd.Color = isServer ? indigoEnd : tealEnd;
            LoopbackBannerTitle.Text = isServer ? "Server Audio Loopback Active" : "Local Audio Loopback Active";
            LoopbackBannerSubtitle.Text = isServer
                ? "Not transmitting to channel · Private SFU round-trip"
                : "Not transmitting to channel · Local device monitor";
            LoopbackBannerStopButton.Foreground = new SolidColorBrush(isServer ? indigoStart : tealStart);
            LoopbackBannerRttPill.Visibility = isServer ? Visibility.Visible : Visibility.Collapsed;
            LoopbackBannerRttText.Text = _session.LoopbackTelemetry?.RttMs is uint rtt ? $"{rtt} ms RTT" : "— ms RTT";
        }

        LoopbackServerButton.IsEnabled = disabledReason is null;
        LoopbackDisabledReasonText.Visibility = disabledReason is null ? Visibility.Collapsed : Visibility.Visible;
        LoopbackDisabledReasonText.Text = disabledReason ?? string.Empty;

        var white = new SolidColorBrush(Microsoft.UI.Colors.White);
        var clear = new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        LoopbackOffButton.Background = mode == LoopbackMode.Off
            ? new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x33, 0xFF, 0xFF, 0xFF))
            : clear;
        LoopbackLocalButton.Background = mode == LoopbackMode.Local
            ? new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0x00, 0x89, 0x7B))
            : clear;
        Brush primaryBrush = ResolveThemeBrush(
            "NeoPrimaryTextBrush",
            global::Windows.UI.Color.FromArgb(0xFF, 0xF5, 0xF5, 0xF7));
        Brush secondaryBrush = ResolveThemeBrush(
            "NeoSecondaryTextBrush",
            global::Windows.UI.Color.FromArgb(0xA6, 0x8E, 0x8E, 0x93));
        LoopbackLocalButton.Foreground = mode == LoopbackMode.Local ? white : primaryBrush;
        LoopbackServerButton.Background = isServer
            ? new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0x58, 0x56, 0xD6))
            : clear;
        LoopbackServerButton.Foreground = isServer ? white : primaryBrush;

        _syncingLoopbackGain = true;
        try
        {
            double gain = LoopbackDefaults.ClampGain(_session.LoopbackGain);
            LoopbackGainSlider.Value = gain;
            LoopbackGainValueText.Text = $"{(int)Math.Round(gain * 100)}%";
        }
        finally
        {
            _syncingLoopbackGain = false;
        }

        LoopbackVolumeIcon.Glyph = isDeafened ? "\uE74F" : "\uE767";
        LoopbackVolumeIcon.Foreground = isDeafened
            ? new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x45, 0x3A))
            : secondaryBrush;

        float level = isDeafened || !isActive ? 0f : _session.LoopbackAudioLevel;
        float lower = _session.VadLowerThreshold;
        float upper = _session.VadUpperThreshold;
        AudioMeterZone zone = isDeafened || !isActive
            ? AudioMeterZone.Muted
            : level >= upper
                ? AudioMeterZone.Speaking
                : level >= lower
                    ? AudioMeterZone.Hold
                    : AudioMeterZone.BelowLower;
        int pct = (int)Math.Round(Math.Clamp(level, 0f, 1f) * 100);
        LoopbackAudioBar.ApplySnapshot(new AudioMeterSnapshot(
            Level: level,
            PeakLevel: level,
            LowerThreshold: lower,
            UpperThreshold: upper,
            ActiveZone: zone,
            IsSuppressed: isDeafened || !isActive,
            IsAboveOpenThreshold: level >= upper,
            IsAboveCloseThreshold: level >= lower,
            Percentage: pct));
        LoopbackLevelPercentText.Text = $"{pct}%";

        if (isServer && _session.LoopbackTelemetry is LoopbackTelemetry tel)
        {
            LoopbackRttText.Text = tel.RttMs is uint rttMs ? $"{rttMs} ms" : "—";
            LoopbackJitterText.Text = tel.JitterMs is float jit ? $"{jit:F1} ms" : "—";
            LoopbackLossText.Text = tel.PacketLossPct is float loss ? $"{loss:F1}%" : "—";
            LoopbackCodecText.Text = string.IsNullOrWhiteSpace(tel.AudioCodec) ? "opus" : tel.AudioCodec;
        }
    }

    private async void DisconnectButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            await _session.DisconnectAsync();
        }
        catch (Exception ex)
        {
            ToastBanner.Show(ToastKind.Error, "Disconnect failed", ex.Message);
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

    private async void NewChannelButton_Click(object sender, RoutedEventArgs e)
    {
        string parentId = _session.SelectedChannelId
            ?? _session.ServerInfo?.RootChannelId
            ?? "root";
        await ShowCreateChannelDialogAsync(parentId);
    }

    private async void VadSetupButton_Click(object sender, RoutedEventArgs e) =>
        await ShowVadOnboardingDialogAsync();

    private async void JoinLeaveVoiceButton_Click(object sender, RoutedEventArgs e)
    {
        if (_session.VoiceState != VoiceConnectionState.Disconnected)
        {
            try
            {
                await _session.LeaveChannelAsync();
            }
            catch (Exception ex)
            {
                ToastBanner.Show(ToastKind.Error, "Leave failed", ex.Message);
            }

            return;
        }

        if (_session.SelectedChannelId is string channelId)
        {
            await JoinChannelSafeAsync(channelId);
        }
    }

    // -------------------------------------------------------------------------
    // WelcomeView Handlers
    // -------------------------------------------------------------------------

    private async void WelcomeView_ConnectServerRequested(object? sender, ServerBookmark bookmark)
    {
        WelcomeView.ClearError();
        WelcomeView.SetBusy(true);
        try
        {
            await _session.ConnectAsync(bookmark);
        }
        catch (Exception ex)
        {
            WelcomeView.ShowError(ex.Message);
        }
        finally
        {
            if (!_isClosed)
            {
                WelcomeView.SetBusy(_session.IsBusy);
            }
        }
    }

    private async void WelcomeView_QuickConnectRequested(object? sender, QuickConnectRequest request)
    {
        WelcomeView.ClearError();
        WelcomeView.SetBusy(true);

        var bookmark = new ServerBookmark(
            Id: "active",
            Name: request.BaseUrl,
            BaseUrl: request.BaseUrl,
            Identity: request.Identity,
            DisplayName: request.DisplayName);
        _session.AddOrUpdateBookmark(bookmark);

        try
        {
            await _session.ConnectAsync(bookmark);
        }
        catch (Exception ex)
        {
            WelcomeView.ShowError(ex.Message);
        }
        finally
        {
            if (!_isClosed)
            {
                WelcomeView.SetBusy(_session.IsBusy);
            }
        }
    }

    private async void WelcomeView_AddFavouriteRequested(object? sender, EventArgs e)
    {
        var dialog = new FavouriteServerDialog();
        if (await ShowDialogSafeAsync(dialog) == ContentDialogResult.Primary && dialog.ResultBookmark is not null)
        {
            _session.AddOrUpdateBookmark(dialog.ResultBookmark);
            SyncWelcomeServers();
        }
    }

    private async void WelcomeView_EditFavouriteRequested(object? sender, ServerBookmark bookmark)
    {
        var dialog = new FavouriteServerDialog(bookmark);
        if (await ShowDialogSafeAsync(dialog) == ContentDialogResult.Primary && dialog.ResultBookmark is not null)
        {
            _session.AddOrUpdateBookmark(dialog.ResultBookmark);
            SyncWelcomeServers();
        }
    }

    private void WelcomeView_DeleteFavouriteRequested(object? sender, ServerBookmark bookmark)
    {
        _session.RemoveBookmark(bookmark.Id);
        SyncWelcomeServers();
    }

    private void WelcomeView_DeleteRecentRequested(object? sender, ServerBookmark bookmark)
    {
        _session.RemoveBookmark(bookmark.Id);
        SyncWelcomeServers();
    }

    private async void WelcomeView_LaunchVadOnboardingRequested(object? sender, EventArgs e) =>
        await ShowVadOnboardingDialogAsync();

    private void WelcomeView_OpenPreferencesRequested(object? sender, EventArgs e) =>
        OpenPreferencesWindow(PreferencesTab.Input);

    // -------------------------------------------------------------------------
    // ChannelTreePane & MessagesPane Handlers
    // -------------------------------------------------------------------------

    private void ChannelTreePane_ChannelSelected(object? sender, Channel channel)
    {
        _session.SelectedChannelId = channel.Id;
    }

    private async void ChannelTreePane_ChannelJoinRequested(object? sender, Channel channel)
    {
        _session.SelectedChannelId = channel.Id;
        await JoinChannelSafeAsync(channel.Id);
    }

    private async void ChannelTreePane_ChannelEditRequested(object? sender, Channel channel)
    {
        var dialog = new ChannelEditDialog(
            channel,
            aclEntries: null,
            canDelete: _session.CanDeleteChannel(channel.Id));

        ContentDialogResult? result = await ShowDialogSafeAsync(dialog);
        if (dialog.IsDeleteRequested)
        {
            await DeleteChannelSafeAsync(channel.Id);
            return;
        }

        if (result == ContentDialogResult.Primary && dialog.Result is ChannelEditDraft draft)
        {
            ToastBanner.Show(
                ToastKind.Info,
                $"Channel draft saved — #{draft.Name}",
                "Channel property and ACL updates are staged locally (server update endpoint pending).");
        }
    }

    private async void ChannelTreePane_ChannelCreateRequested(object? sender, Channel parentChannel) =>
        await ShowCreateChannelDialogAsync(parentChannel.Id);

    private void ChannelTreePane_ParticipantAudioSettingsRequested(object? sender, ParticipantState participant)
    {
        if (_isClosed || participant.IsLocal)
        {
            return;
        }

        ParticipantAudioPreference pref = _session.GetParticipantAudioPreference(participant.Identity);
        var flyoutContent = new UserAudioSettingsFlyout();
        flyoutContent.Configure(participant.Identity, participant.DisplayName, pref.Volume, pref.IsLocalMuted);

        var flyout = new Flyout { Content = flyoutContent };

        flyoutContent.VolumeChanged += (_, args) =>
            _session.SetParticipantVolume(args.ParticipantIdentity, args.VolumeLinear);
        flyoutContent.LocalMuteChanged += (_, args) =>
            _session.SetParticipantLocalMuted(args.ParticipantIdentity, args.IsLocalMuted);
        flyoutContent.ResetRequested += (_, args) =>
            _session.ResetParticipantAudio(args.ParticipantIdentity);
        flyoutContent.OpenInMixerRequested += (_, args) =>
        {
            flyout.Hide();
            OpenMixerWindow(args.ParticipantIdentity);
        };

        flyout.ShowAt(ChannelTreePane);
    }

    private void ChannelTreePane_ParticipantMuteToggleRequested(object? sender, ParticipantState participant)
    {
        if (participant.IsLocal)
        {
            return;
        }

        _session.SetParticipantLocalMuted(participant.Identity, !participant.IsLocalMuted);
    }

    private void MessagesPane_MessageSubmitted(object? sender, string messageText)
    {
        string? channelId = _session.SelectedChannelId;
        if (string.IsNullOrWhiteSpace(channelId))
        {
            return;
        }

        if (_session.SendChatMessage(channelId, messageText))
        {
            MessagesPane.ClearComposer();
        }
    }

    // -------------------------------------------------------------------------
    // Overlays (ToastBanner & FloatingPtt)
    // -------------------------------------------------------------------------

    private void ToastBanner_Dismissed(object? sender, EventArgs e)
    {
        _lastShownToast = null;
        _session.DismissToast();
    }

    private async void FloatingPtt_PttPressed(object? sender, EventArgs e)
    {
        if (_isClosed || _session.TransmitMode != TransmitMode.PushToTalk)
        {
            return;
        }

        try
        {
            await _session.SetPushToTalkActiveAsync(true);
        }
        catch (Exception ex)
        {
            ToastBanner.Show(ToastKind.Error, "PTT failed", ex.Message);
        }
    }

    private async void FloatingPtt_PttReleased(object? sender, EventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        if (_session.TransmitMode == TransmitMode.PushToTalk)
        {
            try
            {
                await _session.SetPushToTalkActiveAsync(false);
            }
            catch (Exception ex)
            {
                ToastBanner.Show(ToastKind.Error, "PTT release failed", ex.Message);
            }
        }
    }

    // -------------------------------------------------------------------------
    // Secondary Windows & Dialogs (Preferences, Mixer, VAD Onboarding, Create Channel)
    // -------------------------------------------------------------------------

    private void OpenPreferencesWindow(PreferencesTab initialTab)
    {
        if (_isClosed)
        {
            return;
        }

        if (_preferencesWindow is not null)
        {
            _preferencesWindow.View.SelectTab(initialTab);
            _preferencesWindow.Activate();
            return;
        }

        var window = new PreferencesWindow(initialTab);
        PreferencesView view = window.View;

        view.SetVersionInfo(_coreVersionDisplay);
        view.SetPttHotkeyDisplay(DefaultPttHotkeyDisplay);
        view.SetTransmitMode(_session.TransmitMode);
        view.SetVadThresholds(_session.VadLowerThreshold, _session.VadUpperThreshold);
        view.SetDeafened(_session.IsDeafened || _session.IsLocalServerDeafened);
        view.UpdateInputDevices(_session.InputDevices, _session.SelectedInputDeviceId);
        view.UpdateOutputDevices(_session.OutputDevices, _session.SelectedOutputDeviceId);

        view.RefreshDevicesAsync = async ct =>
        {
            await _session.RefreshAudioDevicesAsync(ct);
            return new AudioDeviceList(
                Inputs: _session.InputDevices,
                Outputs: _session.OutputDevices,
                SelectedInputId: _session.SelectedInputDeviceId,
                SelectedOutputId: _session.SelectedOutputDeviceId);
        };

        view.InputDeviceSelected += PreferencesView_InputDeviceSelected;
        view.OutputDeviceSelected += PreferencesView_OutputDeviceSelected;
        view.TransmitModeChanged += PreferencesView_TransmitModeChanged;
        view.VadThresholdsChanged += PreferencesView_VadThresholdsChanged;
        view.VadTutorialRequested += PreferencesView_VadTutorialRequested;

        bool acquiredMonitor = false;
        window.Closed += (_, _) =>
        {
            view.RefreshDevicesAsync = null;
            view.InputDeviceSelected -= PreferencesView_InputDeviceSelected;
            view.OutputDeviceSelected -= PreferencesView_OutputDeviceSelected;
            view.TransmitModeChanged -= PreferencesView_TransmitModeChanged;
            view.VadThresholdsChanged -= PreferencesView_VadThresholdsChanged;
            view.VadTutorialRequested -= PreferencesView_VadTutorialRequested;

            if (ReferenceEquals(_preferencesWindow, window))
            {
                _preferencesWindow = null;
            }

            if (acquiredMonitor)
            {
                acquiredMonitor = false;
                _micLevelMonitor.Release();
            }

            UpdateAudioMeterTimerState();
        };

        try
        {
            _micLevelMonitor.Acquire();
            acquiredMonitor = true;
            _preferencesWindow = window;
            UpdateAudioMeterTimerState();
            window.Activate();
            _ = view.TriggerRefreshDevicesAsync();
        }
        catch (Exception ex)
        {
            if (ReferenceEquals(_preferencesWindow, window))
            {
                _preferencesWindow = null;
            }

            if (acquiredMonitor)
            {
                acquiredMonitor = false;
                _micLevelMonitor.Release();
            }

            UpdateAudioMeterTimerState();
            ToastBanner.Show(ToastKind.Error, "Preferences error", ex.Message);
        }
    }

    private async void PreferencesView_InputDeviceSelected(object? sender, string? deviceId)
    {
        if (_isClosed)
        {
            return;
        }

        try
        {
            await _session.SetInputDeviceAsync(deviceId);
        }
        catch (Exception ex)
        {
            DispatcherQueue?.TryEnqueue(() =>
                _preferencesWindow?.View.SetDeviceStatus($"Input switch failed: {ex.Message}", isError: true));
        }
    }

    private async void PreferencesView_OutputDeviceSelected(object? sender, string? deviceId)
    {
        if (_isClosed)
        {
            return;
        }

        try
        {
            await _session.SetOutputDeviceAsync(deviceId);
        }
        catch (Exception ex)
        {
            DispatcherQueue?.TryEnqueue(() =>
                _preferencesWindow?.View.SetDeviceStatus($"Output switch failed: {ex.Message}", isError: true));
        }
    }

    private async void PreferencesView_TransmitModeChanged(object? sender, PreferencesTransmitMode mode)
    {
        if (_isClosed)
        {
            return;
        }

        TransmitMode previous = _session.TransmitMode;
        TransmitMode mapped = mode == PreferencesTransmitMode.PushToTalk
            ? TransmitMode.PushToTalk
            : TransmitMode.VoiceActivity;

        try
        {
            await _session.SetTransmitModeAsync(mapped);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                _preferencesWindow?.View.SetTransmitMode(previous);
                ToastBanner.Show(ToastKind.Error, "Transmit mode failed", ex.Message);
            }
        }
        finally
        {
            if (!_isClosed)
            {
                UpdateToolbarState(_session.IsConnected);
                UpdateFloatingPttState();
            }
        }
    }

    private void PreferencesView_VadThresholdsChanged(object? sender, VadThresholdsChangedEventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        _session.SetVadThresholds(e.LowerThreshold, e.UpperThreshold);
    }

    private async void PreferencesView_VadTutorialRequested(object? sender, EventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        try
        {
            Activate();
            await ShowVadOnboardingDialogAsync();
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "VAD dialog error", ex.Message);
            }
        }
    }

    private void OpenMixerWindow(string? focusParticipantIdentity = null)
    {
        if (_isClosed)
        {
            return;
        }

        AudioMixerView? createdView = null;
        Window? createdWindow = null;
        Action? detachAppWindowChanged = null;
        try
        {
            if (_mixerWindow is not null && _mixerView is not null)
            {
                _mixerView.SetRemoteUsers(_session.Participants);
                if (!string.IsNullOrWhiteSpace(focusParticipantIdentity))
                {
                    _mixerView.SelectTrack(focusParticipantIdentity);
                }

                _mixerWindow.Activate();
                return;
            }

            var mixerView = new AudioMixerView();
            createdView = mixerView;
            mixerView.SetRemoteUsers(_session.Participants);
            if (!string.IsNullOrWhiteSpace(focusParticipantIdentity))
            {
                mixerView.SelectTrack(focusParticipantIdentity);
            }

            mixerView.TrackChanged += MixerView_TrackChanged;
            mixerView.ResetRequested += MixerView_ResetRequested;

            var mixerWindow = new Window
            {
                Title = "Mumbo — Audio Mixer",
                Content = mixerView,
            };
            createdWindow = mixerWindow;

            try
            {
                mixerWindow.SystemBackdrop = new MicaBackdrop();
            }
            catch
            {
                // MicaBackdrop can fail on secondary WinUI 3 windows on some Windows 10/11 hosts.
            }

            bool isEnforcingMixerMinSize = false;
            void OnMixerAppWindowChanged(AppWindow sender, AppWindowChangedEventArgs args)
            {
                if (isEnforcingMixerMinSize || !args.DidSizeChange)
                {
                    return;
                }

                global::Windows.Graphics.SizeInt32 size = sender.Size;
                if (size.Width >= 780 && size.Height >= 520)
                {
                    return;
                }

                isEnforcingMixerMinSize = true;
                try
                {
                    sender.Resize(new global::Windows.Graphics.SizeInt32(
                        Math.Max(size.Width, 780),
                        Math.Max(size.Height, 520)));
                }
                catch
                {
                    // Ignore resize errors on constrained hosts.
                }
                finally
                {
                    isEnforcingMixerMinSize = false;
                }
            }

            try
            {
                mixerWindow.AppWindow.Resize(new global::Windows.Graphics.SizeInt32(960, 640));
                mixerWindow.AppWindow.Changed += OnMixerAppWindowChanged;
                detachAppWindowChanged = () =>
                {
                    try
                    {
                        mixerWindow.AppWindow.Changed -= OnMixerAppWindowChanged;
                    }
                    catch
                    {
                        // Ignore AppWindow teardown errors.
                    }
                };
            }
            catch
            {
                // Ignore resize errors on constrained hosts.
            }

            mixerWindow.Closed += (_, _) =>
            {
                detachAppWindowChanged?.Invoke();
                detachAppWindowChanged = null;

                mixerView.TrackChanged -= MixerView_TrackChanged;
                mixerView.ResetRequested -= MixerView_ResetRequested;
                if (ReferenceEquals(_mixerWindow, mixerWindow))
                {
                    _mixerWindow = null;
                    _mixerView = null;
                }
            };

            _mixerView = mixerView;
            _mixerWindow = mixerWindow;
            mixerWindow.Activate();
        }
        catch (Exception ex)
        {
            detachAppWindowChanged?.Invoke();
            detachAppWindowChanged = null;

            if (createdView is not null)
            {
                createdView.TrackChanged -= MixerView_TrackChanged;
                createdView.ResetRequested -= MixerView_ResetRequested;
            }

            if (ReferenceEquals(_mixerWindow, createdWindow))
            {
                _mixerWindow = null;
                _mixerView = null;
            }

            if (createdWindow is not null)
            {
                try
                {
                    createdWindow.Close();
                }
                catch
                {
                    // Ignore close errors on a partially initialized window.
                }
            }

            LogCrash("OpenMixerWindow", ex);
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Audio Mixer error", ex.Message);
            }
        }
    }

    private static void LogCrash(string context, Exception ex)
    {
        try
        {
            string logDir = System.IO.Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Mumbo",
                "logs");
            System.IO.Directory.CreateDirectory(logDir);
            string logPath = System.IO.Path.Combine(logDir, "crash.log");
            string entry = string.Create(
                CultureInfo.InvariantCulture,
                $"[{DateTimeOffset.UtcNow:O}] {context}: {ex.GetType().FullName} (0x{ex.HResult:X8}): {ex.Message}{Environment.NewLine}{ex}{Environment.NewLine}{Environment.NewLine}");
            System.IO.File.AppendAllText(logPath, entry);
        }
        catch
        {
            // Never throw while logging a crash.
        }
    }

    private void MixerView_TrackChanged(object? sender, AudioMixerTrackChangedEventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        const string remotePrefix = "remoteUser:";
        if (e.TrackKey.StartsWith(remotePrefix, StringComparison.Ordinal))
        {
            string identity = e.TrackKey[remotePrefix.Length..];
            if (!string.IsNullOrWhiteSpace(identity))
            {
                _session.SetParticipantVolume(identity, e.GainLinear);
                _session.SetParticipantLocalMuted(identity, e.IsMutedOrBypassed);
            }
        }
    }

    private void MixerView_ResetRequested(object? sender, EventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        foreach (ParticipantState participant in _session.Participants)
        {
            if (!participant.IsLocal)
            {
                _session.ResetParticipantAudio(participant.Identity);
            }
        }
    }

    private async Task ShowVadOnboardingDialogAsync()
    {
        if (_isClosed || _isDialogOpen || RootGrid.XamlRoot is null)
        {
            return;
        }

        VadOnboardingDialog? dialog = null;
        bool acquiredMonitor = false;
        try
        {
            dialog = new VadOnboardingDialog(_session.VadLowerThreshold, _session.VadUpperThreshold);
            dialog.BindToStore(_session);
            _activeVadDialog = dialog;

            try
            {
                _micLevelMonitor.Acquire();
                acquiredMonitor = true;
            }
            catch (Exception monitorEx)
            {
                LogDiagnosticException("ShowVadOnboardingDialogAsync.MicLevelMonitor.Acquire", monitorEx);
            }

            UpdateAudioMeterTimerState();

            ContentDialogResult? result = await ShowDialogSafeAsync(dialog);
            if (!_isClosed && result == ContentDialogResult.Primary && dialog.WasSaved)
            {
                _session.SetVadThresholds(dialog.LowerThreshold, dialog.UpperThreshold);
                _preferencesWindow?.View.SetVadThresholds(dialog.LowerThreshold, dialog.UpperThreshold, dialog.SilenceHoldMs);
                ToastBanner.Show(ToastKind.Success, "Microphone calibrated", "Updated VAD thresholds.");
            }
        }
        catch (Exception ex)
        {
            LogDiagnosticException("ShowVadOnboardingDialogAsync", ex);
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "VAD dialog error", FormatExceptionToastMessage(ex));
            }
        }
        finally
        {
            if (ReferenceEquals(_activeVadDialog, dialog))
            {
                _activeVadDialog = null;
            }

            dialog?.UnbindStore();
            if (acquiredMonitor)
            {
                _micLevelMonitor.Release();
            }

            UpdateAudioMeterTimerState();
        }
    }

    private static void LogDiagnosticException(string context, Exception ex)
    {
        try
        {
            string logDir = System.IO.Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Mumbo",
                "logs");
            System.IO.Directory.CreateDirectory(logDir);
            string logPath = System.IO.Path.Combine(logDir, "crash.log");
            string entry = string.Create(
                CultureInfo.InvariantCulture,
                $"[{DateTimeOffset.UtcNow:O}] {context}: {ex.GetType().FullName} (0x{ex.HResult:X8}): {ex.Message}{Environment.NewLine}{ex.StackTrace}{Environment.NewLine}{Environment.NewLine}");
            System.IO.File.AppendAllText(logPath, entry);
        }
        catch
        {
            // Never throw while logging a diagnostic exception.
        }
    }

    private static string FormatExceptionToastMessage(Exception ex)
    {
        string tag = string.Create(CultureInfo.InvariantCulture, $"[{ex.GetType().Name} 0x{ex.HResult:X8}]");
        string message = ex.Message?.Trim() ?? string.Empty;
        return string.IsNullOrEmpty(message) ? tag : $"{tag} {message}";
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
}
