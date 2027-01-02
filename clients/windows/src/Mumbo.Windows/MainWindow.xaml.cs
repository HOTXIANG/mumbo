using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Reflection;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Input;
using Microsoft.UI.Text;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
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
/// Primary WinUI 3 shell integrating the NeoMumble modular views and Apple-style titlebar:
/// WelcomeView (disconnected), responsive split ChannelTreePane + MessagesPane (connected),
/// standalone AudioMixerWindow, FloatingPttControl, GlassToastBanner,
/// PreferencesWindow (unified audio/bitrate/Hi-Res/AGC/VAD/loopback settings), VadOnboardingDialog,
/// ConnectionStatsDialog, ChannelEditDialog, and UserAudioSettingsFlyout.
/// </summary>
public sealed partial class MainWindow : Window
{
    private const int DefaultWindowWidth = 1100;
    private const int DefaultWindowHeight = 820;
    private const int MinWindowWidth = 480;
    private const int MinWindowHeight = 400;
    private const double CompactEnterWidth = 602.0;
    private const double CompactExitWidth = 626.0;
    private const double MinSidebarWidth = 240.0;
    private const string DefaultPttHotkeyDisplay = "Ctrl + Shift + Space";

    private readonly MumboSessionStore _session;
    private readonly WindowsAudioDeviceService? _audioDeviceService;
    private readonly IAudioPluginRackStore _audioRackStore;
    private readonly WindowsMicLevelMonitor _micLevelMonitor = new();
    private readonly Win32HotKeyService _hotKeyService = new();
    private readonly Win32TrayIconService _trayIconService = new();
    private readonly AudioMeterModel _audioMeterModel = new();
    private readonly Stopwatch _meterClock = Stopwatch.StartNew();

    private AudioPluginRackState _audioRackState;
    private AudioAppearancePreferences _appearancePrefs;
    private static readonly TimeSpan WelcomeRefreshInterval = TimeSpan.FromSeconds(30);
    private static readonly TimeSpan WelcomeHealthPollInterval = TimeSpan.FromSeconds(1);
    private static readonly TimeSpan QuickConnectProbeDebounce = TimeSpan.FromMilliseconds(350);
    private const string QuickConnectProbeId = "quick-connect";

    private readonly ServerLatencyBoard _serverLatency = new();
    private IReadOnlyList<ServerBookmark> _cachedRecentBookmarks = [];
    private bool _welcomePingsFresh;
    private bool _lastWelcomeConnectionState;
    private int _hydratingWelcomeIdentitiesThreadId;
    private bool _hasWelcomeServerSnapshot;
    private List<WelcomeServerItem> _lastWelcomeSavedItems = [];
    private List<WelcomeServerItem> _lastWelcomeRecentItems = [];
    private List<ResolvedIdentitySummary> _lastWelcomeIdentitySummaries = [];
    private HashSet<string> _lastWelcomeRememberedUrls = new(StringComparer.Ordinal);
    private bool _isWindowActive = true;
    private DispatcherQueueTimer? _welcomeRefreshTimer;
    private CancellationTokenSource? _welcomeHealthLoopCts;
    private DispatcherQueueTimer? _quickConnectProbeTimer;
    private CancellationTokenSource? _quickConnectProbeCts;
    private ulong _quickConnectProbeGeneration;

    private PreferencesWindow? _preferencesWindow;
    private AudioMixerWindow? _audioMixerWindow;
    private VadOnboardingDialog? _activeVadDialog;
    private DispatcherQueueTimer? _audioMeterTimer;

    private int _uiUpdatePending;
    private int _needsFullUiUpdate;
    private int _needsMeterLeafUpdate;
    private int _needsSpeakingLeafUpdate;
    private int _needsTraySync;
    private int _needsLatencyLeafUpdate;
    private int _needsChannelSwitchUpdate;
    private int _needsChatUpdate;
    private int _needsReadReceiptUpdate;
    private int _needsTypingUpdate;
    private int _needsAudioDeviceSync;
    private int _isUpdatingAudioMeter;
    private int _lastParticipantsStructuralRevision = -1;
    private int _lastParticipantsByChannelStructuralRevision = -1;

    private bool _isCompactLayout;
    private bool _compactShowingMessages;
    private bool _isLiveStageFullscreen;
    private bool _isDialogOpen;
    private bool _isGalleryOpen;
    private bool _isHotKeyPttActive;
    private bool _isEnforcingMinSize;
    private bool _isClosed;
    private bool _isQuitting;
    private bool _micMonitorHeldForCall;
    private bool _preferencesHoldsMicPreview;
    private bool _mixerHoldsMicPreview;
    private int _localMicPreviewLeaseCount;
    private long _lastMeterTickMs;
    private string? _lastMessagesChannelId;
    private int _lastMessagesCount = -1;
    private string? _lastMessageId;
    private long _lastMessagesRevision = -1;
    private bool _wasMessagesJoined;
    private string? _lastDirectPeerId;
    private string? _hydratedDirectInboxScopeKey;
    private string? _inFlightDirectInboxScopeKey;
    private long _directInboxHydrationGeneration;
    private readonly record struct SwitchThemeBrushes(
        SolidColorBrush TrackBrush,
        SolidColorBrush AccentBrush,
        SolidColorBrush OrangeBrush,
        SolidColorBrush FailedTextBrush,
        SolidColorBrush PhaseTextBrush);
    private ElementTheme _cachedSwitchBrushTheme = ElementTheme.Default;
    private SwitchThemeBrushes? _cachedSwitchBrushes;
    private bool _switchChromeVisible;
    private bool _lastSwitchIsFailed;
    private ChannelSwitchPhase _lastSwitchUiPhase = ChannelSwitchPhase.Idle;
    private string? _lastSwitchUiChannelId;
    private string? _lastSwitchUiChannelName;
    private string? _lastSwitchUiPhaseText;
    private int _lastSwitchUiPercent = -1;
    private string? _lastSwitchUiError;
    private bool _lastSwitchUiRetryVisible;
    private bool _lastSwitchUiAnimationsEnabled = true;
    private bool _lastLeaveVoiceVisible;
    private ElementTheme _lastSwitchUiTheme = ElementTheme.Default;
    private string? _lastSwitchCapsuleA11yName;
    private string? _lastSwitchBarItemStatus;
    private double _lastAppliedSwitchScaleX;
    private Microsoft.UI.Xaml.Media.Animation.Storyboard? _switchProgressStoryboard;
    private LiquidGlassBrush? _toolbarGlassBrush;
    private LiquidGlassBrush? _switchCapsuleGlassBrush;
    private NotificationPreferencesSnapshot _notificationPreferences = new(
        UserJoined: true,
        UserLeft: true,
        ChatMention: true,
        MutedAlert: true,
        ConnectionLost: true,
        PushToTalkSoundCue: false);
    private ToastMessage? _lastShownToast;
    private string _appVersionDisplay = "0.1.0";
    private string _coreVersionDisplay = "0.1.0";
    private readonly AppUpdateService _updateService;
    private readonly HttpAppUpdateTransport _updateTransport;
    private readonly StartupCrashGuard _crashGuard;
    private readonly StartupCrashGuardSnapshot _initialCrashGuardSnapshot;
    private readonly Win32PowerResumeService _powerResumeService = new();
    private DispatcherQueueTimer? _initialUpdateDelayTimer;
    private DispatcherQueueTimer? _periodicUpdateTimer;
    private DispatcherQueueTimer? _stabilityTimer;
    private string? _lastPromptedMandatoryVersion;
    private bool _startupRecoveryHandled;

    public MainWindow(MumboSessionStore session)
        : this(session, audioDeviceService: null)
    {
    }

    public MainWindow(MumboSessionStore session, WindowsAudioDeviceService? audioDeviceService)
        : this(session, audioDeviceService, audioRackStore: null)
    {
    }

    public MainWindow(
        MumboSessionStore session,
        WindowsAudioDeviceService? audioDeviceService,
        IAudioPluginRackStore? audioRackStore)
        : this(session, audioDeviceService, audioRackStore, crashGuard: null, initialCrashGuardSnapshot: null)
    {
    }

    public MainWindow(
        MumboSessionStore session,
        WindowsAudioDeviceService? audioDeviceService,
        IAudioPluginRackStore? audioRackStore,
        StartupCrashGuard? crashGuard,
        StartupCrashGuardSnapshot? initialCrashGuardSnapshot)
    {
        _session = session ?? throw new ArgumentNullException(nameof(session));
        _audioDeviceService = audioDeviceService;
        _audioRackStore = audioRackStore ?? new JsonAudioPluginRackStore();
        _audioRackState = _audioRackStore.LoadRack();
        _ = _session.SyncAudioPluginRackStateAsync(_audioRackState);
        _appearancePrefs = _audioRackStore.LoadAppearance();
        _crashGuard = crashGuard ?? new StartupCrashGuard();
        _initialCrashGuardSnapshot = initialCrashGuardSnapshot ?? _crashGuard.CurrentSnapshot;

        InitializeComponent();

        ApplyThemeMode(_appearancePrefs.ThemeMode);
        SystemBackdrop = new MicaBackdrop();
        ConfigureLiquidGlassChrome();
        UiMotionHelper.AttachPressFeedback(DeafenButton, GetAnimationsEnabled);
        UiMotionHelper.AttachPressFeedback(MuteButton, GetAnimationsEnabled);
        UiMotionHelper.AttachPressFeedback(LeaveVoiceButton, GetAnimationsEnabled);
        ConfigureWindowBounds();
        LoadCoreVersionBadge();
        _updateTransport = new HttpAppUpdateTransport();
        _updateService = new AppUpdateService(
            new JsonAppUpdatePreferenceStore(),
            _updateTransport,
            new WindowsUpdateInstaller(),
            _appVersionDisplay);
        _updateService.StateChanged += UpdateService_StateChanged;
        LoadNotificationPreferences();
        SeedWelcomeDefaults();
        WireChildViewEvents();

        _hotKeyService.HotKeyPressed += OnHotKeyPressed;
        _hotKeyService.HotKeyReleased += OnHotKeyReleased;
        RegisterDefaultPttHotKey();

        _trayIconService.RestoreRequested += TrayIconService_RestoreRequested;
        _trayIconService.ActionInvoked += TrayIconService_ActionInvoked;
        RegisterTrayIcon();

        Activated += MainWindow_Activated;
        RootGrid.Loaded += RootGrid_Loaded;
        RootGrid.SizeChanged += RootGrid_SizeChanged;
        RootGrid.ActualThemeChanged += RootGrid_ActualThemeChanged;
        _session.PropertyChanged += OnSessionPropertyChanged;
        Closed += MainWindow_Closed;

        _powerResumeService.Resumed += PowerResumeService_Resumed;
        _powerResumeService.Register(WindowNative.GetWindowHandle(this));

        if (DispatcherQueue is { } queue)
        {
            _audioMeterTimer = queue.CreateTimer();
            _audioMeterTimer.Interval = TimeSpan.FromMilliseconds(AudioMeterModel.RefreshIntervalMs);
            _audioMeterTimer.IsRepeating = true;
            _audioMeterTimer.Tick += AudioMeterTimer_Tick;

            _welcomeRefreshTimer = queue.CreateTimer();
            _welcomeRefreshTimer.Interval = WelcomeRefreshInterval;
            _welcomeRefreshTimer.IsRepeating = true;
            _welcomeRefreshTimer.Tick += WelcomeRefreshTimer_Tick;

            _quickConnectProbeTimer = queue.CreateTimer();
            _quickConnectProbeTimer.Interval = QuickConnectProbeDebounce;
            _quickConnectProbeTimer.IsRepeating = false;
            _quickConnectProbeTimer.Tick += QuickConnectProbeTimer_Tick;

            _initialUpdateDelayTimer = queue.CreateTimer();
            _initialUpdateDelayTimer.Interval = TimeSpan.FromSeconds(3);
            _initialUpdateDelayTimer.IsRepeating = false;
            _initialUpdateDelayTimer.Tick += InitialUpdateDelayTimer_Tick;

            _periodicUpdateTimer = queue.CreateTimer();
            _periodicUpdateTimer.Interval = AppUpdateService.DefaultAutoCheckInterval;
            _periodicUpdateTimer.IsRepeating = true;
            _periodicUpdateTimer.Tick += PeriodicUpdateTimer_Tick;
            _periodicUpdateTimer.Start();

            _stabilityTimer = queue.CreateTimer();
            _stabilityTimer.Interval = _crashGuard.StabilityWindow;
            _stabilityTimer.IsRepeating = false;
            _stabilityTimer.Tick += StabilityTimer_Tick;
        }

        MandatoryBannerViewUpdateButton.Content = AppUpdateLocalization.Get("UpdateViewUpdateButton");
        UpdateCompactLayoutState(DefaultWindowWidth);
        UpdateUi();
        _ = RestoreAudioDevicePreferencesSafeAsync();
        if (_updateService.ShouldRunAutomaticCheck())
        {
            _initialUpdateDelayTimer?.Start();
        }
    }

    private void ConfigureWindowBounds()
    {
        try
        {
            AppWindow.Resize(new global::Windows.Graphics.SizeInt32(DefaultWindowWidth, DefaultWindowHeight));
            AppWindow.Changed += MainAppWindow_Changed;
            AppWindow.Closing += MainAppWindow_Closing;
        }
        catch
        {
            // Ignore resize/presenter errors on constrained or headless hosts.
        }
    }

    private void MainAppWindow_Closing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (!_isClosed
            && !_isQuitting
            && _appearancePrefs.MinimizeToTray
            && _trayIconService.IsRegistered)
        {
            args.Cancel = true;
            FloatingPtt.ForceRelease();
            try
            {
                sender.Hide();
            }
            catch
            {
                // Fall back to closing normally if hiding fails so the app is never stranded.
                args.Cancel = false;
            }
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
        Assembly executingAssembly = Assembly.GetExecutingAssembly();
        string? informationalVersion = executingAssembly
            .GetCustomAttribute<AssemblyInformationalVersionAttribute>()
            ?.InformationalVersion;
        _appVersionDisplay = AppUpdateService.ResolveAppVersion(
            informationalVersion,
            executingAssembly.GetName().Version);

        try
        {
            string version = MumboCoreNative.GetVersion();
            _coreVersionDisplay = string.IsNullOrWhiteSpace(version) ? "0.1.0" : version;
        }
        catch (DllNotFoundException)
        {
            _coreVersionDisplay = "native missing";
        }
    }

    private void SeedWelcomeDefaults()
    {
        ServerBookmark bookmark = _session.Bookmarks.FirstOrDefault() ?? ServerBookmark.CreateDefault();
        WelcomeView.SetQuickConnectDefaults(bookmark.BaseUrl, bookmark.DisplayName);
        WelcomeView.SetMicrophoneCalibrated(_appearancePrefs.VadOnboardingCompleted);
        _lastWelcomeConnectionState = _session.IsConnected;
        SyncWelcomeServers(hydrateIdentities: true);
    }

    private void WireChildViewEvents()
    {
        WelcomeView.ConnectServerRequested += WelcomeView_ConnectServerRequested;
        WelcomeView.QuickConnectRequested += WelcomeView_QuickConnectRequested;
        WelcomeView.AddFavouriteRequested += WelcomeView_AddFavouriteRequested;
        WelcomeView.RefreshPingRequested += WelcomeView_RefreshPingRequested;
        WelcomeView.QuickConnectUrlChanged += WelcomeView_QuickConnectUrlChanged;
        WelcomeView.EditFavouriteRequested += WelcomeView_EditFavouriteRequested;
        WelcomeView.DeleteFavouriteRequested += WelcomeView_DeleteFavouriteRequested;
        WelcomeView.DeleteRecentRequested += WelcomeView_DeleteRecentRequested;
        WelcomeView.LaunchVadOnboardingRequested += WelcomeView_LaunchVadOnboardingRequested;
        WelcomeView.OpenPreferencesRequested += WelcomeView_OpenPreferencesRequested;
        WelcomeView.SignOutRequested += WelcomeView_SignOutRequested;

        ChannelTreePane.ChannelSelected += ChannelTreePane_ChannelSelected;
        ChannelTreePane.ChannelJoinRequested += ChannelTreePane_ChannelJoinRequested;
        ChannelTreePane.ChannelInfoRequested += ChannelTreePane_ChannelInfoRequested;
        ChannelTreePane.ChannelEditRequested += ChannelTreePane_ChannelEditRequested;
        ChannelTreePane.ChannelCreateRequested += ChannelTreePane_ChannelCreateRequested;
        ChannelTreePane.ChannelDeleteRequested += ChannelTreePane_ChannelDeleteRequested;
        ChannelTreePane.ParticipantAudioSettingsRequested += ChannelTreePane_ParticipantAudioSettingsRequested;
        ChannelTreePane.ParticipantMuteToggleRequested += ChannelTreePane_ParticipantMuteToggleRequested;
        ChannelTreePane.ParticipantProfileRequested += ChannelTreePane_ParticipantProfileRequested;
        ChannelTreePane.ParticipantFriendToggleRequested += ChannelTreePane_ParticipantFriendToggleRequested;
        ChannelTreePane.ParticipantIgnoreToggleRequested += ChannelTreePane_ParticipantIgnoreToggleRequested;
        ChannelTreePane.ParticipantEditAliasNoteRequested += ChannelTreePane_ParticipantEditAliasNoteRequested;
        ChannelTreePane.ParticipantMoveRequested += ChannelTreePane_ParticipantMoveRequested;
        ChannelTreePane.ParticipantMovePickerRequested += ChannelTreePane_ParticipantMovePickerRequested;
        ChannelTreePane.DirectConversationSelected += ChannelTreePane_DirectConversationSelected;
        ChannelTreePane.DirectMessageRequested += ChannelTreePane_DirectMessageRequested;
        ChannelTreePane.GoLiveRequested += ChannelTreePane_GoLiveRequested;
        ChannelTreePane.WatchLiveRequested += ChannelTreePane_WatchLiveRequested;

        LiveStageView.BindSession(_session);
        LiveStageView.FullscreenToggleRequested += LiveStageView_FullscreenToggleRequested;

        MessagesPane.WindowHandleProvider = () => WindowNative.GetWindowHandle(this);
        MessagesPane.UploadAttachmentAsync = (bytes, mime, fileName, target, ct) =>
        {
            if (!target.IsValid)
            {
                throw new ArgumentException("Attachment upload target must specify either a channel or a direct-message recipient.", nameof(target));
            }

            return target.IsDirect
                ? _session.UploadPendingAttachmentAsync(
                    bytes,
                    mime,
                    fileName,
                    channelId: null,
                    recipientIdentity: target.RecipientIdentity,
                    cancellationToken: ct)
                : _session.UploadPendingAttachmentAsync(
                    bytes,
                    mime,
                    fileName,
                    channelId: target.ChannelId,
                    recipientIdentity: null,
                    cancellationToken: ct);
        };
        MessagesPane.LoadAttachmentBytesAsync = (id, variant, ct) =>
            _session.LoadAttachmentBytesAsync(id, variant, ct);
        MessagesPane.AttachmentMetadataProvider = _session.GetAttachmentMetadata;
        MessagesPane.OriginalDownloadStateProvider = _session.GetOriginalDownloadState;
        MessagesPane.OriginalAttachmentBytesProvider = id =>
            _session.TryGetCachedAttachmentOriginal(id, out byte[]? data) ? data : null;
        MessagesPane.LoadLiveVideoFileAsync = (id, ct) =>
            _session.LoadLiveVideoFileAsync(id, ct);
        MessagesPane.ShouldMuteLivePhotoByDefault = isHover =>
            _session.ShouldMuteLivePhotoByDefault(isHover);
        MessagesPane.RetentionPolicyProvider = () => _session.ServerInfo?.RetentionPolicy;
        MessagesPane.ReadReceiptCaptionProvider = msg =>
        {
            int readers = _session.GetChannelReadReceiptCount(msg.ChannelId, msg.Id, msg.Seq);
            return ReadReceiptCaptionFormatter.FormatChannelCaption(readers);
        };
        MessagesPane.WatermarkReadersMapProvider = msgs =>
        {
            string? channelId = _session.SelectedChannel?.Id;
            return string.IsNullOrWhiteSpace(channelId)
                ? new Dictionary<string, IReadOnlyList<MessageReader>>(StringComparer.Ordinal)
                : _session.GetWatermarkReadersByMessage(channelId, msgs);
        };
        MessagesPane.MessageReadersProvider = msg =>
            _session.GetChannelReadersForMessage(msg.ChannelId, msg.Id, msg.Seq, msg.SenderIdentity);
        MessagesPane.ReaderInspectorModelProvider = msg =>
            _session.BuildReaderInspectorModel(
                msg,
                isDirectMessage: !string.IsNullOrEmpty(_session.FocusedDirectPeerIdentity),
                directPeerIdentity: _session.FocusedDirectPeerIdentity,
                directPeerDisplayName: ResolveDisplayNameForIdentity(_session.FocusedDirectPeerIdentity));
        MessagesPane.DirectPeerReceiptProvider = msg =>
            string.IsNullOrEmpty(_session.FocusedDirectPeerIdentity)
                ? null
                : _session.GetDirectPeerReceipt(_session.FocusedDirectPeerIdentity);
        MessagesPane.DirectPeerDisplayNameProvider = ResolveDisplayNameForIdentity;
        MessagesPane.MentionCandidatesProvider = BuildMentionCandidates;
        MessagesPane.LoadUserAvatarBytesAsync = (userId, knownETag, ct) =>
            _session.LoadUserAvatarBytesAsync(userId, knownETag, ct);
        MessagesPane.SendTypingAsync = (isTyping, channelId, peerIdentity, ct) =>
            _session.SendTypingAsync(isTyping, channelId, peerIdentity, ct);
        MessagesPane.CanManageMessagesProvider = () =>
            string.IsNullOrEmpty(_session.FocusedDirectPeerIdentity)
            && _session.Channels.Any(c =>
                string.Equals(c.Id, _session.SelectedChannelId, StringComparison.Ordinal)
                && c.MyPermissions?.ManageMessages == true);
        MessagesPane.MessageWithAttachmentsSubmitted += MessagesPane_MessageWithAttachmentsSubmitted;
        MessagesPane.MessageEditSubmitted += MessagesPane_MessageEditSubmitted;
        MessagesPane.MessageReactionToggleRequested += MessagesPane_MessageReactionToggleRequested;
        MessagesPane.MessageDeleteRequested += MessagesPane_MessageDeleteRequested;
        MessagesPane.DirectMessageRequested += MessagesPane_DirectMessageRequested;
        MessagesPane.BackToChannelRequested += MessagesPane_BackToChannelRequested;
        MessagesPane.AccountSignInRequested += AccountSignInRequested_Handler;
        MessagesPane.AttachmentGalleryRequested += MessagesPane_AttachmentGalleryRequested;
        MessagesPane.FeedbackRequested += MessagesPane_FeedbackRequested;
        MessagesPane.GoLiveRequested += MessagesPane_GoLiveRequested;
        MessagesPane.WatchLiveRequested += MessagesPane_WatchLiveRequested;
        MessagesPane.PrefetchAttachmentOriginalRequested += MessagesPane_PrefetchAttachmentOriginalRequested;
        MessagesPane.EagerOriginalDownloadRequested += MessagesPane_EagerOriginalDownloadRequested;
        MessagesPane.RetryAttachmentOriginalRequested += MessagesPane_RetryAttachmentOriginalRequested;
        MessagesPane.EnqueueAttachmentOriginalRequested += MessagesPane_EnqueueAttachmentOriginalRequested;
        MessagesPane.SenderProfileRequested += MessagesPane_SenderProfileRequested;
        _session.AttachmentCache.OriginalDownloadStateChanged += AttachmentCache_OriginalDownloadStateChanged;

        ToastBanner.Dismissed += ToastBanner_Dismissed;
        ToastBanner.ActionInvoked += ToastBanner_ActionInvoked;
        FloatingPtt.PttPressed += FloatingPtt_PttPressed;
        FloatingPtt.PttReleased += FloatingPtt_PttReleased;
    }

    private void UnwireChildViewEvents()
    {
        WelcomeView.ConnectServerRequested -= WelcomeView_ConnectServerRequested;
        WelcomeView.QuickConnectRequested -= WelcomeView_QuickConnectRequested;
        WelcomeView.AddFavouriteRequested -= WelcomeView_AddFavouriteRequested;
        WelcomeView.RefreshPingRequested -= WelcomeView_RefreshPingRequested;
        WelcomeView.QuickConnectUrlChanged -= WelcomeView_QuickConnectUrlChanged;
        WelcomeView.EditFavouriteRequested -= WelcomeView_EditFavouriteRequested;
        WelcomeView.DeleteFavouriteRequested -= WelcomeView_DeleteFavouriteRequested;
        WelcomeView.DeleteRecentRequested -= WelcomeView_DeleteRecentRequested;
        WelcomeView.LaunchVadOnboardingRequested -= WelcomeView_LaunchVadOnboardingRequested;
        WelcomeView.OpenPreferencesRequested -= WelcomeView_OpenPreferencesRequested;
        WelcomeView.SignOutRequested -= WelcomeView_SignOutRequested;

        ChannelTreePane.ChannelSelected -= ChannelTreePane_ChannelSelected;
        ChannelTreePane.ChannelJoinRequested -= ChannelTreePane_ChannelJoinRequested;
        ChannelTreePane.ChannelInfoRequested -= ChannelTreePane_ChannelInfoRequested;
        ChannelTreePane.ChannelEditRequested -= ChannelTreePane_ChannelEditRequested;
        ChannelTreePane.ChannelCreateRequested -= ChannelTreePane_ChannelCreateRequested;
        ChannelTreePane.ChannelDeleteRequested -= ChannelTreePane_ChannelDeleteRequested;
        ChannelTreePane.ParticipantAudioSettingsRequested -= ChannelTreePane_ParticipantAudioSettingsRequested;
        ChannelTreePane.ParticipantMuteToggleRequested -= ChannelTreePane_ParticipantMuteToggleRequested;
        ChannelTreePane.ParticipantProfileRequested -= ChannelTreePane_ParticipantProfileRequested;
        ChannelTreePane.ParticipantFriendToggleRequested -= ChannelTreePane_ParticipantFriendToggleRequested;
        ChannelTreePane.ParticipantIgnoreToggleRequested -= ChannelTreePane_ParticipantIgnoreToggleRequested;
        ChannelTreePane.ParticipantEditAliasNoteRequested -= ChannelTreePane_ParticipantEditAliasNoteRequested;
        ChannelTreePane.ParticipantMoveRequested -= ChannelTreePane_ParticipantMoveRequested;
        ChannelTreePane.ParticipantMovePickerRequested -= ChannelTreePane_ParticipantMovePickerRequested;
        ChannelTreePane.DirectConversationSelected -= ChannelTreePane_DirectConversationSelected;
        ChannelTreePane.DirectMessageRequested -= ChannelTreePane_DirectMessageRequested;
        ChannelTreePane.GoLiveRequested -= ChannelTreePane_GoLiveRequested;
        ChannelTreePane.WatchLiveRequested -= ChannelTreePane_WatchLiveRequested;

        LiveStageView.FullscreenToggleRequested -= LiveStageView_FullscreenToggleRequested;
        LiveStageView.Shutdown();

        _session.AttachmentCache.OriginalDownloadStateChanged -= AttachmentCache_OriginalDownloadStateChanged;
        MessagesPane.MessageWithAttachmentsSubmitted -= MessagesPane_MessageWithAttachmentsSubmitted;
        MessagesPane.MessageEditSubmitted -= MessagesPane_MessageEditSubmitted;
        MessagesPane.MessageReactionToggleRequested -= MessagesPane_MessageReactionToggleRequested;
        MessagesPane.MessageDeleteRequested -= MessagesPane_MessageDeleteRequested;
        MessagesPane.CanManageMessagesProvider = null;
        MessagesPane.DirectMessageRequested -= MessagesPane_DirectMessageRequested;
        MessagesPane.BackToChannelRequested -= MessagesPane_BackToChannelRequested;
        MessagesPane.AccountSignInRequested -= AccountSignInRequested_Handler;
        MessagesPane.MentionCandidatesProvider = null;
        MessagesPane.AttachmentGalleryRequested -= MessagesPane_AttachmentGalleryRequested;
        MessagesPane.FeedbackRequested -= MessagesPane_FeedbackRequested;
        MessagesPane.GoLiveRequested -= MessagesPane_GoLiveRequested;
        MessagesPane.WatchLiveRequested -= MessagesPane_WatchLiveRequested;
        MessagesPane.PrefetchAttachmentOriginalRequested -= MessagesPane_PrefetchAttachmentOriginalRequested;
        MessagesPane.EagerOriginalDownloadRequested -= MessagesPane_EagerOriginalDownloadRequested;
        MessagesPane.RetryAttachmentOriginalRequested -= MessagesPane_RetryAttachmentOriginalRequested;
        MessagesPane.EnqueueAttachmentOriginalRequested -= MessagesPane_EnqueueAttachmentOriginalRequested;
        MessagesPane.SenderProfileRequested -= MessagesPane_SenderProfileRequested;
        MessagesPane.OriginalAttachmentBytesProvider = null;
        MessagesPane.LoadLiveVideoFileAsync = null;
        MessagesPane.ShouldMuteLivePhotoByDefault = null;
        MessagesPane.RetentionPolicyProvider = null;
        MessagesPane.WindowHandleProvider = null;
        MessagesPane.UploadAttachmentAsync = null;
        MessagesPane.LoadAttachmentBytesAsync = null;
        MessagesPane.AttachmentMetadataProvider = null;
        MessagesPane.OriginalDownloadStateProvider = null;
        MessagesPane.ReadReceiptCaptionProvider = null;
        MessagesPane.WatermarkReadersMapProvider = null;
        MessagesPane.MessageReadersProvider = null;
        MessagesPane.ReaderInspectorModelProvider = null;
        MessagesPane.DirectPeerReceiptProvider = null;
        MessagesPane.DirectPeerDisplayNameProvider = null;
        MessagesPane.LoadUserAvatarBytesAsync = null;
        MessagesPane.SendTypingAsync = null;
        MessagesPane.CancelPendingLoads();
        MessagesPane.DisposeTypingEmitter();

        ToastBanner.Dismissed -= ToastBanner_Dismissed;
        ToastBanner.ActionInvoked -= ToastBanner_ActionInvoked;
        FloatingPtt.PttPressed -= FloatingPtt_PttPressed;
        FloatingPtt.PttReleased -= FloatingPtt_PttReleased;
    }

    private void RegisterDefaultPttHotKey()
    {
        nint hwnd = WindowNative.GetWindowHandle(this);
        _hotKeyService.Register(hwnd, GlobalHotkeyConfig.DefaultPtt());
    }

    private void RegisterTrayIcon()
    {
        nint hwnd = WindowNative.GetWindowHandle(this);
        _trayIconService.Register(hwnd, BuildTrayMenuSnapshot());
    }

    private TrayMenuSnapshot BuildTrayMenuSnapshot()
    {
        bool connected = _session.IsConnected;
        bool inVoice = _session.VoiceState == VoiceConnectionState.Connected;
        bool isMuted = _session.IsMuted;
        bool isServerMuted = _session.IsLocalServerMuted;
        bool isDeafened = _session.IsDeafened;
        bool isServerDeafened = _session.IsLocalServerDeafened;
        bool canSpeak = inVoice && !isMuted && !isServerMuted && !isDeafened && !isServerDeafened;
        var input = new TrayStatusInput(
            IsConnected: connected,
            IsVoiceConnected: inVoice,
            IsMuted: isMuted,
            IsServerMuted: isServerMuted,
            IsDeafened: isDeafened,
            IsServerDeafened: isServerDeafened,
            IsLocalSpeaking: canSpeak && _session.IsLocalSpeaking,
            ServerName: _session.ServerInfo?.Name,
            ActiveChannelName: _session.ActiveChannel?.Name);
        return TrayStatusReducer.BuildSnapshot(in input);
    }

    private void SyncTrayStatus()
    {
        if (_isClosed)
        {
            return;
        }

        _trayIconService.UpdateStatus(BuildTrayMenuSnapshot());
    }

    private void RestoreFromTray()
    {
        if (_isClosed)
        {
            return;
        }

        if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized } presenter)
        {
            presenter.Restore();
        }

        AppWindow.Show();
        Activate();
    }

    private void TrayIconService_RestoreRequested(object? sender, EventArgs e)
    {
        DispatcherQueue?.TryEnqueue(RestoreFromTray);
    }

    private void TrayIconService_ActionInvoked(object? sender, TrayMenuAction action)
    {
        DispatcherQueue?.TryEnqueue(() =>
        {
            if (!_isClosed)
            {
                _ = HandleTrayActionAsync(action);
            }
        });
    }

    private async Task HandleTrayActionAsync(TrayMenuAction action)
    {
        if (_isClosed)
        {
            return;
        }

        switch (action)
        {
            case TrayMenuAction.ShowMumbo:
                RestoreFromTray();
                break;

            case TrayMenuAction.ToggleMute:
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
                break;

            case TrayMenuAction.ToggleDeafen:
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
                break;

            case TrayMenuAction.LeaveChannel:
                if (_session.VoiceState == VoiceConnectionState.Disconnected)
                {
                    return;
                }

                try
                {
                    await _session.LeaveChannelAsync();
                }
                catch (Exception ex)
                {
                    if (!_isClosed)
                    {
                        ToastBanner.Show(ToastKind.Error, "Leave failed", ex.Message);
                    }
                }
                break;

            case TrayMenuAction.Disconnect:
                try
                {
                    await _session.DisconnectAsync();
                }
                catch (Exception ex)
                {
                    if (!_isClosed)
                    {
                        ToastBanner.Show(ToastKind.Error, "Disconnect failed", ex.Message);
                    }
                }
                break;

            case TrayMenuAction.Settings:
                RestoreFromTray();
                OpenPreferencesWindow(PreferencesTab.Audio);
                break;

            case TrayMenuAction.Quit:
                _isQuitting = true;
                Close();
                break;
        }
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
        _updateService.StateChanged -= UpdateService_StateChanged;
        _updateService.CancelActiveOperation();
        _updateTransport.Dispose();
        _powerResumeService.Resumed -= PowerResumeService_Resumed;
        _powerResumeService.Dispose();
        Activated -= MainWindow_Activated;
        RootGrid.Loaded -= RootGrid_Loaded;
        RootGrid.SizeChanged -= RootGrid_SizeChanged;
        RootGrid.ActualThemeChanged -= RootGrid_ActualThemeChanged;
        _switchProgressStoryboard?.Stop();
        _switchProgressStoryboard = null;
        G2CornerClipHelper.DetachContinuousCornerClip(ToolbarControlPill);
        G2CornerClipHelper.DetachContinuousCornerClip(SwitchStatusCapsule);
        _toolbarGlassBrush = null;
        _switchCapsuleGlassBrush = null;
        _cachedSwitchBrushes = null;
        try
        {
            AppWindow.Changed -= MainAppWindow_Changed;
            AppWindow.Closing -= MainAppWindow_Closing;
        }
        catch
        {
            // Ignore AppWindow teardown errors during close.
        }
        _trayIconService.RestoreRequested -= TrayIconService_RestoreRequested;
        _trayIconService.ActionInvoked -= TrayIconService_ActionInvoked;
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

        if (_audioMixerWindow is not null)
        {
            AudioMixerWindow mixerWin = _audioMixerWindow;
            _audioMixerWindow = null;
            try
            {
                mixerWin.Close();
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

        if (_welcomeRefreshTimer is not null)
        {
            _welcomeRefreshTimer.Stop();
            _welcomeRefreshTimer.Tick -= WelcomeRefreshTimer_Tick;
            _welcomeRefreshTimer = null;
        }

        if (_quickConnectProbeTimer is not null)
        {
            _quickConnectProbeTimer.Stop();
            _quickConnectProbeTimer.Tick -= QuickConnectProbeTimer_Tick;
            _quickConnectProbeTimer = null;
        }

        if (_initialUpdateDelayTimer is not null)
        {
            _initialUpdateDelayTimer.Stop();
            _initialUpdateDelayTimer.Tick -= InitialUpdateDelayTimer_Tick;
            _initialUpdateDelayTimer = null;
        }

        if (_periodicUpdateTimer is not null)
        {
            _periodicUpdateTimer.Stop();
            _periodicUpdateTimer.Tick -= PeriodicUpdateTimer_Tick;
            _periodicUpdateTimer = null;
        }

        if (_stabilityTimer is not null)
        {
            _stabilityTimer.Stop();
            _stabilityTimer.Tick -= StabilityTimer_Tick;
            _stabilityTimer = null;
        }

        StopWelcomeHealthLoop();
        CancelQuickConnectProbe();
        _session.SetForegroundActive(false);

        _preferencesHoldsMicPreview = false;
        _mixerHoldsMicPreview = false;
        _localMicPreviewLeaseCount = 0;
        _micMonitorHeldForCall = false;
        if (_session.IsLocalMicPreviewActive)
        {
            _ = _session.StopLocalMicPreviewAsync();
        }

        _micLevelMonitor.Dispose();
        _hotKeyService.Dispose();
        _trayIconService.Dispose();
        _audioDeviceService?.Dispose();
        _session.Dispose();
    }

    private void MainWindow_Activated(object sender, WindowActivatedEventArgs args)
    {
        if (_isClosed)
        {
            return;
        }

        bool isActive = args.WindowActivationState is WindowActivationState.CodeActivated
            or WindowActivationState.PointerActivated;
        bool wasActive = _isWindowActive;
        _isWindowActive = isActive;
        _session.SetForegroundActive(isActive);
        _session.IsMainWindowActive = isActive;

        if (wasActive != isActive)
        {
            ApplyLiquidGlassChromeState(isActive);
        }

        if (!isActive)
        {
            FloatingPtt.ForceRelease();
            UpdateWelcomeRefreshTimerState();
            return;
        }

        UpdateWelcomeRefreshTimerState();
        if (!wasActive && CanAutoRefreshWelcome)
        {
            ProbeWelcomeServers(refresh: true);
        }

        if (!wasActive)
        {
            _ = CheckForUpdatesIfStaleSafeAsync();
        }
    }

    private void RootGrid_Loaded(object sender, RoutedEventArgs e)
    {
        RootGrid.Loaded -= RootGrid_Loaded;
        if (_isClosed || _startupRecoveryHandled)
        {
            return;
        }

        _startupRecoveryHandled = true;
        if (_initialCrashGuardSnapshot.ShouldEnterSafeMode)
        {
            _ = ShowSafeModeRecoveryDialogAsync();
        }
        else
        {
            _stabilityTimer?.Start();
        }
    }

    private void StabilityTimer_Tick(DispatcherQueueTimer sender, object args)
    {
        sender.Stop();
        if (!_isClosed && !App.HadFatalUnhandledException)
        {
            _crashGuard.MarkLaunchStabilized();
        }
    }

    private void PowerResumeService_Resumed(object? sender, EventArgs e)
    {
        DispatcherQueue?.TryEnqueue(() =>
        {
            if (!_isClosed)
            {
                _ = CheckForUpdatesIfStaleSafeAsync();
            }
        });
    }

    private void InitialUpdateDelayTimer_Tick(DispatcherQueueTimer sender, object args)
    {
        sender.Stop();
        if (!_isClosed)
        {
            _ = CheckForUpdatesIfStaleSafeAsync();
        }
    }

    private void PeriodicUpdateTimer_Tick(DispatcherQueueTimer sender, object args)
    {
        if (!_isClosed)
        {
            _ = CheckForUpdatesIfStaleSafeAsync();
        }
    }

    /// <summary>Brings the window back and opens the conversation of a clicked notification.</summary>
    public void OpenMessageAlert(MessageAlertTarget target)
    {
        ArgumentNullException.ThrowIfNull(target);
        if (_isClosed)
        {
            return;
        }

        if (AppWindow.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized } presenter)
        {
            presenter.Restore();
        }

        AppWindow.Show();
        Activate();

        // The user may have changed servers since the notification appeared.
        if (!_session.CanOpenAlertTarget(target))
        {
            return;
        }

        if (target.IsDirectMessage)
        {
            OpenDirectConversationAndHydrate(target.ConversationId);
        }
        else
        {
            _session.CloseDirectConversation();
            _session.SelectedChannelId = target.ConversationId;
            if (!_session.HasLoadedChatHistory(target.ConversationId)
                && !_session.IsLoadingChatHistory(target.ConversationId))
            {
                _ = _session.LoadChannelHistoryAsync(target.ConversationId);
            }

            UpdateUi();
        }

        if (_isCompactLayout)
        {
            _compactShowingMessages = true;
            ApplyWorkspaceSplitLayout();
        }
    }

    private void RootGrid_SizeChanged(object sender, SizeChangedEventArgs args)
    {
        if (_isClosed)
        {
            return;
        }

        UpdateCompactLayoutState(args.NewSize.Width);
        ApplyWorkspaceSplitLayout();
    }

    private void RootGrid_ActualThemeChanged(FrameworkElement sender, object args)
    {
        if (_isClosed)
        {
            return;
        }

        ApplyLiquidGlassChromeTheme();
        UpdateToolbarState(_session.IsConnected);
        UpdateChannelSwitchUi(_session.IsConnected);
    }

    private void ConfigureLiquidGlassChrome()
    {
        ElementTheme theme = RootGrid.ActualTheme;
        bool animationsEnabled = GetAnimationsEnabled();

        _toolbarGlassBrush = LiquidGlassBrush.CreateForChrome(
            LiquidGlassSurfaceRole.StaticChrome,
            theme,
            animationsEnabled,
            _isWindowActive);
        ToolbarControlPill.Background = _toolbarGlassBrush;
        G2CornerClipHelper.ApplyContinuousCornerClip(ToolbarControlPill, 18.0);

        _switchCapsuleGlassBrush = LiquidGlassBrush.CreateForChrome(
            LiquidGlassSurfaceRole.OnDemandOverlay,
            theme,
            animationsEnabled,
            _isWindowActive);
        SwitchStatusCapsule.Background = _switchCapsuleGlassBrush;
        G2CornerClipHelper.ApplyContinuousCornerClip(SwitchStatusCapsule, 12.0);

        ApplyLiquidGlassChromeState(_isWindowActive);
    }

    private void ApplyLiquidGlassChromeTheme()
    {
        ApplyLiquidGlassChromeState(_isWindowActive);
    }

    private void ApplyLiquidGlassChromeState(bool isWindowActive)
    {
        ElementTheme theme = RootGrid.ActualTheme;
        bool isLight = theme == ElementTheme.Light;
        bool animationsEnabled = GetAnimationsEnabled();
        double chromeOpacity = isWindowActive ? 1.0 : LiquidGlassMaterialPolicy.InactiveChromeOpacity;

        if (_toolbarGlassBrush is not null)
        {
            _toolbarGlassBrush.SetTheme(theme);
            _toolbarGlassBrush.SetAnimationsEnabled(animationsEnabled);
            _toolbarGlassBrush.SetWindowActive(isWindowActive);
            ToolbarControlPill.BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
                LiquidGlassSurfaceRole.StaticChrome,
                theme,
                _toolbarGlassBrush.ActiveTier,
                isWindowActive);
            ToolbarControlPill.Opacity = chromeOpacity;
            ApplyChromeAmbientShadow(ToolbarControlPill, isLight && isWindowActive, elevationZ: 8.0f);
        }

        if (_switchCapsuleGlassBrush is not null)
        {
            _switchCapsuleGlassBrush.SetTheme(theme);
            _switchCapsuleGlassBrush.SetAnimationsEnabled(animationsEnabled);
            _switchCapsuleGlassBrush.SetWindowActive(isWindowActive);
            SwitchStatusCapsule.BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
                LiquidGlassSurfaceRole.OnDemandOverlay,
                theme,
                _switchCapsuleGlassBrush.ActiveTier,
                isWindowActive);
            SwitchStatusCapsule.Opacity = chromeOpacity;
            ApplyChromeAmbientShadow(SwitchStatusCapsule, isLight && isWindowActive, elevationZ: 10.0f);
        }

        WelcomeView.SetWindowActive(isWindowActive);
        ToastBanner.SetAnimationsEnabled(animationsEnabled);
        ToastBanner.SetWindowActive(isWindowActive);
        LiveStageView.SetAnimationsEnabled(animationsEnabled);
        MessagesPane.SetAnimationsEnabled(animationsEnabled);
        MessagesPane.SetWindowActive(isWindowActive);
        ChannelTreePane.SetAnimationsEnabled(animationsEnabled);
        ChannelTreePane.SetWindowActive(isWindowActive);
    }

    private static void ApplyChromeAmbientShadow(Border chrome, bool enabled, float elevationZ)
    {
        if (enabled)
        {
            chrome.Shadow ??= new ThemeShadow();
            chrome.Translation = new System.Numerics.Vector3(0.0f, 0.0f, elevationZ);
        }
        else
        {
            chrome.Shadow = null;
            chrome.Translation = System.Numerics.Vector3.Zero;
        }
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
                || QuickLookKeyboardGuard.ShouldSuppressGlobalPttForQuickLook(_isGalleryOpen, MessagesPane.IsMediaFocused)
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

        if (Volatile.Read(ref _hydratingWelcomeIdentitiesThreadId) == Environment.CurrentManagedThreadId
            && !_session.IsConnected
            && IsAuthIdentityHydrationProperty(e.PropertyName))
        {
            // SyncWelcomeServers consumes the hydration result immediately after HydrateSavedIdentities returns.
            return;
        }

        SessionPropertyRoute route = SessionPropertyRouter.Classify(e.PropertyName);
        switch (route)
        {
            case SessionPropertyRoute.MeterLeafOnly:
                // Fast-path leaf meter update only; never triggers UpdateUi() or UpdateMessagesPane().
                Interlocked.Exchange(ref _needsMeterLeafUpdate, 1);
                break;

            case SessionPropertyRoute.SpeakingLeafOnly:
                // Speaking-only transitions update leaf speaking rings and local tray state only.
                Interlocked.Exchange(ref _needsSpeakingLeafUpdate, 1);
                Interlocked.Exchange(ref _needsTraySync, 1);
                break;

            case SessionPropertyRoute.ParticipantsDelta:
            {
                int currentRev = _session.ParticipantsStructuralRevision;
                int prevRev = Interlocked.Exchange(ref _lastParticipantsStructuralRevision, currentRev);
                if (prevRev == currentRev)
                {
                    Interlocked.Exchange(ref _needsSpeakingLeafUpdate, 1);
                }
                else
                {
                    Interlocked.Exchange(ref _needsFullUiUpdate, 1);
                }

                break;
            }

            case SessionPropertyRoute.ParticipantsByChannelDelta:
            {
                int currentRev = _session.ParticipantsByChannelStructuralRevision;
                int prevRev = Interlocked.Exchange(ref _lastParticipantsByChannelStructuralRevision, currentRev);
                if (prevRev == currentRev)
                {
                    Interlocked.Exchange(ref _needsSpeakingLeafUpdate, 1);
                }
                else
                {
                    Interlocked.Exchange(ref _needsFullUiUpdate, 1);
                }

                break;
            }

            case SessionPropertyRoute.ChatMessages:
                Interlocked.Exchange(ref _needsChatUpdate, 1);
                break;

            case SessionPropertyRoute.ReadReceipts:
                Interlocked.Exchange(ref _needsReadReceiptUpdate, 1);
                break;

            case SessionPropertyRoute.TypingIndicators:
                Interlocked.Exchange(ref _needsTypingUpdate, 1);
                break;

            case SessionPropertyRoute.AudioDeviceSync:
                Interlocked.Exchange(ref _needsAudioDeviceSync, 1);
                break;

            case SessionPropertyRoute.SwitchTransitionLeafOnly:
                // Progress-only ticks update the hairline GPU scale transform and percent text only.
                Interlocked.Exchange(ref _needsChannelSwitchUpdate, 1);
                break;

            case SessionPropertyRoute.LatencyLeafOnly:
                // 1 Hz server RTT ticks update only header latency dot/text without rebuilding trees or chat.
                Interlocked.Exchange(ref _needsLatencyLeafUpdate, 1);
                break;

            case SessionPropertyRoute.FullUi:
            default:
                Interlocked.Exchange(ref _needsFullUiUpdate, 1);
                break;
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
            bool meterUpdate = Interlocked.Exchange(ref _needsMeterLeafUpdate, 0) != 0;
            bool speakingUpdate = Interlocked.Exchange(ref _needsSpeakingLeafUpdate, 0) != 0;
            bool traySync = Interlocked.Exchange(ref _needsTraySync, 0) != 0;
            bool chatUpdate = Interlocked.Exchange(ref _needsChatUpdate, 0) != 0;
            bool readReceiptUpdate = Interlocked.Exchange(ref _needsReadReceiptUpdate, 0) != 0;
            bool typingUpdate = Interlocked.Exchange(ref _needsTypingUpdate, 0) != 0;
            bool deviceSync = Interlocked.Exchange(ref _needsAudioDeviceSync, 0) != 0;
            bool channelSwitchUpdate = Interlocked.Exchange(ref _needsChannelSwitchUpdate, 0) != 0;
            bool latencyUpdate = Interlocked.Exchange(ref _needsLatencyLeafUpdate, 0) != 0;

            if (fullUpdate)
            {
                UpdateUi();
            }
            else
            {
                if (meterUpdate)
                {
                    UpdateAudioMeter();
                }

                if (speakingUpdate)
                {
                    ChannelTreePane.UpdateSpeakingVisualsInPlace(_session.ParticipantsByChannel);
                }

                if (traySync)
                {
                    SyncTrayStatus();
                }

                if (latencyUpdate)
                {
                    UpdateLatencyLeaf(_session.IsConnected);
                }

                if (chatUpdate)
                {
                    UpdateMessagesPane();
                }
                else if (readReceiptUpdate)
                {
                    MessagesPane.RefreshReadReceiptCaption();
                }

                if (typingUpdate)
                {
                    UpdateTypingIndicators();
                }

                if (deviceSync)
                {
                    SyncPreferencesAudioDevices();
                }

                if (channelSwitchUpdate)
                {
                    UpdateChannelSwitchProgressLeaf(_session.IsConnected);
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
        Interlocked.Exchange(ref _lastParticipantsStructuralRevision, _session.ParticipantsStructuralRevision);
        Interlocked.Exchange(ref _lastParticipantsByChannelStructuralRevision, _session.ParticipantsByChannelStructuralRevision);

        WorkspaceToolbar.Visibility = connected ? Visibility.Visible : Visibility.Collapsed;
        WelcomeView.Visibility = !connected ? Visibility.Visible : Visibility.Collapsed;
        WelcomeView.SetBusy(_session.IsBusy);
        ConnectedWorkspaceGrid.Visibility = connected ? Visibility.Visible : Visibility.Collapsed;

        if (!connected)
        {
            SidebarHeader.Width = double.NaN;
            JoinVoiceButton.Visibility = Visibility.Collapsed;
        }
        SidebarToggleButton.Visibility = connected ? Visibility.Visible : Visibility.Collapsed;
        MoreGoLiveMenuItem.IsEnabled = connected && _session.VoiceState == VoiceConnectionState.Connected;
        MoreAudioMixerMenuItem.IsEnabled = true;
        MorePreferencesMenuItem.IsEnabled = true;
        MoreStatsMenuItem.IsEnabled = connected;
        MoreModerationConsoleMenuItem.IsEnabled = connected;
        MoreModerationConsoleMenuItem.Text = AccountAuthLocalization.TranslateStaticMessage(
            OperatorAuthPolicy.MenuLabel(_session.ServerInfo));
        MoreRefreshMenuItem.IsEnabled = connected && !_session.IsBusy;
        MoreNewChannelMenuItem.IsEnabled = connected && !_session.IsBusy;
        MoreDisconnectMenuItem.IsEnabled = connected;

        UpdateToolbarState(connected);
        UpdateChannelSwitchUi(connected);
        UpdateLoopbackUi();
        ApplyWorkspaceSplitLayout();

        if (!connected)
        {
            bool transitionedFromConnected = _lastWelcomeConnectionState;
            _lastWelcomeConnectionState = false;
            _hydratedDirectInboxScopeKey = null;
            _inFlightDirectInboxScopeKey = null;
            Interlocked.Increment(ref _directInboxHydrationGeneration);
            _lastDirectPeerId = null;
            ChannelTreePane.ClearAvatarLoads();
            DecodedImageCache.ClearAll();
            MessagesPane.ClearAttachmentDimensionCache();
            SyncWelcomeServers(hydrateIdentities: transitionedFromConnected);
            FloatingPtt.ForceRelease();
            FloatingPtt.Visibility = Visibility.Collapsed;
        }
        else
        {
            _lastWelcomeConnectionState = true;
            _welcomePingsFresh = false;
            UpdateWelcomeRefreshTimerState();
            string? inboxScopeKey = _session.GetDirectInboxScopeKey();
            if (!string.IsNullOrEmpty(inboxScopeKey))
            {
                if (!string.Equals(_hydratedDirectInboxScopeKey, inboxScopeKey, StringComparison.Ordinal)
                    && !string.Equals(_inFlightDirectInboxScopeKey, inboxScopeKey, StringComparison.Ordinal))
                {
                    _inFlightDirectInboxScopeKey = inboxScopeKey;
                    long hydrationGen = Interlocked.Increment(ref _directInboxHydrationGeneration);
                    _ = HydrateDirectInboxPostJoinAsync(inboxScopeKey, hydrationGen);
                }
            }
            else
            {
                _hydratedDirectInboxScopeKey = null;
                _inFlightDirectInboxScopeKey = null;
                Interlocked.Increment(ref _directInboxHydrationGeneration);
            }

            HashSet<string> onlineIds = new(StringComparer.Ordinal);
            foreach (PresenceParticipant p in _session.ServerParticipants)
            {
                if (!string.IsNullOrWhiteSpace(p.Identity))
                {
                    onlineIds.Add(p.Identity.Trim());
                }
            }

            IReadOnlyDictionary<string, int> mentionCounts = _session.GetChannelMentionUnreadCountsSnapshot();
            IReadOnlySet<string> ignoredIds = _session.GetIgnoredIdentitiesSnapshot();
            ChannelTreePane.UpdateTree(
                _session.ChannelTree,
                _session.ParticipantsByChannel,
                _session.ActiveChannelId,
                _session.SelectedChannelId,
                _session.SwitchingChannelId,
                _session.SwitchPhase,
                GetAnimationsEnabled(),
                BuildLiveStreamCountsMap(),
                _session.GetChannelUnreadCountsSnapshot(),
                _session.CanDeleteChannel,
                _session.HasActiveJoinToken,
                _session.CanModerateParticipants,
                _session.SocialLists,
                mentionCounts);
            ChannelTreePane.UpdateDirectMessages(
                _session.GetDirectConversationsSnapshot(),
                _session.FocusedDirectPeerIdentity,
                _session.EffectiveLocalIdentity,
                BuildMentionCandidates(),
                onlineIds,
                ignoredIds,
                mentionCounts);

            LiveStageView.RefreshFromSession(_session.ActiveChannelId ?? _session.SelectedChannelId);
            UpdateMessagesPane();
            UpdateBottomVoiceStrip();
            UpdateFloatingPttState();
        }

        UpdateAudioMeter();
        UpdateAudioMeterTimerState();
        SyncToastBanner();
        SyncMixerParticipants();
        SyncPreferencesSocialLists();
        SyncPreferencesAccountContext();
        SyncTrayStatus();
    }

    private void ApplyWorkspaceSplitLayout()
    {
        if (!_session.IsConnected)
        {
            return;
        }

        LayoutConnectedPanes();
    }

    private void LayoutConnectedPanes()
    {
        bool split = !_isCompactLayout && !_session.IsSidebarCollapsed && !_isLiveStageFullscreen;
        double sidebarWidth = Math.Clamp(RootGrid.ActualWidth * 0.25, MinSidebarWidth, 340);
        SidebarHeader.Width = split ? sidebarWidth : double.NaN;

        if (_isLiveStageFullscreen)
        {
            SidebarPane.Visibility = Visibility.Collapsed;
            SplitDivider.Visibility = Visibility.Collapsed;
            DetailPaneGrid.Visibility = Visibility.Visible;
            MessagesPane.Visibility = Visibility.Collapsed;
            SidebarColumn.MinWidth = 0;
            SidebarColumn.Width = new GridLength(0, GridUnitType.Pixel);
            DividerColumn.Width = new GridLength(0, GridUnitType.Pixel);
            MessagesColumn.Width = new GridLength(1, GridUnitType.Star);
            return;
        }

        if (_isCompactLayout)
        {
            SplitDivider.Visibility = Visibility.Collapsed;
            DividerColumn.Width = new GridLength(0, GridUnitType.Pixel);

            if (_compactShowingMessages)
            {
                SidebarPane.Visibility = Visibility.Collapsed;
                DetailPaneGrid.Visibility = Visibility.Visible;
                MessagesPane.Visibility = Visibility.Visible;
                SidebarColumn.MinWidth = 0;
                SidebarColumn.Width = new GridLength(0, GridUnitType.Pixel);
                MessagesColumn.Width = new GridLength(1, GridUnitType.Star);
                SidebarToggleIcon.Glyph = "\uE72B"; // Back to channels
                ToolTipService.SetToolTip(SidebarToggleButton, "Show channel list");
            }
            else
            {
                SidebarPane.Visibility = Visibility.Visible;
                DetailPaneGrid.Visibility = Visibility.Collapsed;
                MessagesPane.Visibility = Visibility.Collapsed;
                SidebarColumn.MinWidth = MinSidebarWidth;
                SidebarColumn.Width = new GridLength(1, GridUnitType.Star);
                MessagesColumn.Width = new GridLength(0, GridUnitType.Pixel);
                SidebarToggleIcon.Glyph = "\uE8BD"; // Switch to chat
                ToolTipService.SetToolTip(SidebarToggleButton, "Show messages");
            }

            return;
        }

        bool collapsed = _session.IsSidebarCollapsed;
        SidebarPane.Visibility = collapsed ? Visibility.Collapsed : Visibility.Visible;
        SplitDivider.Visibility = collapsed ? Visibility.Collapsed : Visibility.Visible;
        DetailPaneGrid.Visibility = Visibility.Visible;
        MessagesPane.Visibility = Visibility.Visible;
        SidebarColumn.MinWidth = collapsed ? 0 : MinSidebarWidth;
        SidebarColumn.Width = new GridLength(collapsed ? 0 : sidebarWidth, GridUnitType.Pixel);
        DividerColumn.Width = new GridLength(collapsed ? 0 : 1, GridUnitType.Pixel);
        MessagesColumn.Width = new GridLength(1, GridUnitType.Star);
        SidebarToggleIcon.Glyph = "\uE8A0";
        ToolTipService.SetToolTip(SidebarToggleButton, collapsed ? "Show channel sidebar" : "Hide channel sidebar");
    }

    private void UpdateLatencyLeaf(bool connected)
    {
        ElementTheme theme = RootGrid.ActualTheme;
        HeaderLatencyDot.Fill = connected
            ? NeoMumbleThemeHelper.CreateLatencyBrush(_session.ActiveLatencyTier, theme)
            : NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetNeutralGray(1));
        HeaderLatencyText.Text = connected
            ? WorkspaceFormatting.FormatLatencyLabel(_session.LatencyMs)
            : string.Empty;
    }

    private void UpdateToolbarState(bool connected)
    {
        ElementTheme theme = RootGrid.ActualTheme;
        bool serverMuted = _session.IsLocalServerMuted;
        bool serverDeafened = _session.IsLocalServerDeafened;
        bool muted = _session.IsMuted || serverMuted || serverDeafened;
        bool deafened = _session.IsDeafened || serverDeafened;

        UpdateLatencyLeaf(connected);
        bool signedIn = _session.IsSignedInToServerAccount;
        bool vaultLocked = _session.IsCredentialStoreLocked;
        SidebarFooterActionState footerState = SidebarFooterPolicy.Resolve(
            isConnected: connected,
            isSignedInAccount: signedIn,
            isCredentialStoreLocked: vaultLocked,
            displayName: _session.EffectiveLocalDisplayName,
            username: _session.ResolvedIdentity?.Username,
            userId: _session.EffectiveLocalIdentity,
            serverName: _session.ServerInfo?.Name);
        SidebarAuthStatusIcon.Glyph = vaultLocked
            ? "\uE72E"
            : (signedIn ? "\uEA18" : "\uE77B");
        SidebarAuthStatusIcon.Foreground = vaultLocked
            ? NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetSemanticOrange(theme))
            : (signedIn
                ? NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetSemanticBlue(theme))
                : NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetNeutralGray(1)));
        SidebarSignInButton.Content = AccountAuthLocalization.Get("AuthSignIn");
        AutomationProperties.SetName(SidebarSignInButton, AccountAuthLocalization.Get("AuthSignIn"));
        SidebarSignInButton.Visibility = footerState.ShowSignInButton ? Visibility.Visible : Visibility.Collapsed;
        SidebarDisconnectButton.Visibility = footerState.ShowLeaveServerButton ? Visibility.Visible : Visibility.Collapsed;
        SidebarDisconnectButtonText.Text = AccountAuthLocalization.Get("AuthLeaveShort");
        AutomationProperties.SetName(SidebarDisconnectButton, AccountAuthLocalization.Get("AuthLeaveServer"));
        ToolTipService.SetToolTip(SidebarDisconnectButton, AccountAuthLocalization.Get("AuthDisconnectFromServer"));
        ConnectionStatusText.Text = footerState.StatusDisplayLabel;

        var controlInk = NeoMumbleThemeHelper.CreateBrush(theme == ElementTheme.Light
            ? Microsoft.UI.Colors.Black : Microsoft.UI.Colors.White);
        DeafenButton.IsChecked = deafened;
        DeafenButton.IsEnabled = !serverDeafened;
        DeafenIcon.Glyph = deafened ? "\uE74F" : "\uE767";
        DeafenIcon.Foreground = serverDeafened
            ? NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetSemanticBlue(theme))
            : (deafened
                ? NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetSemanticRed(theme))
                : controlInk);
        ToolTipService.SetToolTip(
            DeafenButton,
            serverDeafened ? "Server Deafened" : (deafened ? "Undeafen" : "Deafen"));

        MuteButton.IsChecked = muted;
        MuteButton.IsEnabled = !serverMuted && !serverDeafened && !_session.IsDeafened;
        MuteIcon.Glyph = muted ? "\uEC54" : "\uE720";
        MuteIcon.Foreground = (serverMuted || serverDeafened)
            ? NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetSemanticBlue(theme))
            : muted || deafened
                ? NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetMuteIconColor(deafened, muted, theme))
                : controlInk;
        ToolTipService.SetToolTip(
            MuteButton,
            (serverMuted || serverDeafened) ? "Server Muted" : (muted ? "Unmute microphone" : "Mute microphone"));

        bool inVoice = _session.VoiceState != VoiceConnectionState.Disconnected;
        _updateService.UpdateActiveCallState(AppUpdateService.IsVoiceCallActive(_session.VoiceState));
        if (inVoice != _lastLeaveVoiceVisible)
        {
            _lastLeaveVoiceVisible = inVoice;
            UiMotionHelper.AnimateVisibility(
                LeaveVoiceButton,
                visible: inVoice,
                UiMotionTokenKind.FloatingControlAppear,
                GetAnimationsEnabled(),
                initialScale: UiMotionTokens.ToolbarControlScale,
                renderTransformOrigin: new global::Windows.Foundation.Point(0.5, 0.5));
        }

        LeaveVoiceButton.IsEnabled = inVoice && !_session.IsBusy;

        bool showingMixer = _audioMixerWindow is not null;
        MoreAudioMixerMenuItem.Text = showingMixer ? "Focus Audio Mixer" : "Audio Mixer";

        ForceReleaseHotKeyPttIfNeeded(connected, muted);

        if (_preferencesWindow is not null)
        {
            _preferencesWindow.View.SetTransmitMode(_session.TransmitMode);
            _preferencesWindow.View.SetDeafened(deafened);
            _preferencesWindow.View.SetAudioQuality(
                _session.AudioBitrateBps,
                _session.HiResAudioEnabled,
                _session.AutoGainControlEnabled,
                _session.AudioQualityProfile);
            _preferencesWindow.View.SetAudioRoleState(
                _session.AudioRole,
                _session.AudioRoleStatus,
                connected);
            _preferencesWindow.View.SetDownlinkAudioState(
                _session.PreferredDownlinkAudioMode,
                _session.DownlinkAudioStatus,
                _session.IsConnected,
                inVoice,
                _session.ServerSupportsAudioMix,
                _session.ActiveChannel?.E2eeEnabled == true || _session.E2eeStatus.Enabled);
        }

        SyncMixerDownlinkAudioContext();
    }

    private async Task HydrateDirectInboxPostJoinAsync(string inboxScopeKey, long hydrationGen)
    {
        bool completed = await _session.SchedulePostJoinDirectConversationsRefreshAsync();
        DispatcherQueue?.TryEnqueue(() =>
        {
            if (_isClosed || Interlocked.Read(ref _directInboxHydrationGeneration) != hydrationGen)
            {
                return;
            }

            if (string.Equals(_inFlightDirectInboxScopeKey, inboxScopeKey, StringComparison.Ordinal))
            {
                _inFlightDirectInboxScopeKey = null;
            }

            if (completed && string.Equals(_session.GetDirectInboxScopeKey(), inboxScopeKey, StringComparison.Ordinal))
            {
                _hydratedDirectInboxScopeKey = inboxScopeKey;
            }
        });
    }

    private SwitchThemeBrushes GetSwitchThemeBrushes(ElementTheme theme)
    {
        if (_cachedSwitchBrushes is { } cached && _cachedSwitchBrushTheme == theme)
        {
            return cached;
        }

        var created = new SwitchThemeBrushes(
            TrackBrush: NeoMumbleThemeHelper.CreateBrush(
                theme == ElementTheme.Light
                    ? global::Windows.UI.Color.FromArgb(0x1A, 0x00, 0x00, 0x00)
                    : global::Windows.UI.Color.FromArgb(0x29, 0xFF, 0xFF, 0xFF)),
            AccentBrush: NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetSemanticBlue(theme)),
            OrangeBrush: NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetSemanticOrange(theme)),
            FailedTextBrush: NeoMumbleThemeHelper.CreateBrush(
                theme == ElementTheme.Light
                    ? global::Windows.UI.Color.FromArgb(0xFF, 0x1C, 0x1C, 0x1E)
                    : global::Windows.UI.Color.FromArgb(0xFF, 0xF5, 0xF5, 0xF7)),
            PhaseTextBrush: NeoMumbleThemeHelper.CreateBrush(
                theme == ElementTheme.Light
                    ? global::Windows.UI.Color.FromArgb(0x99, 0x3C, 0x3C, 0x43)
                    : global::Windows.UI.Color.FromArgb(0x99, 0xEB, 0xEB, 0xF5)));

        _cachedSwitchBrushTheme = theme;
        _cachedSwitchBrushes = created;
        return created;
    }

    private void HideChannelSwitchUi()
    {
        if (!_switchChromeVisible)
        {
            return;
        }

        _switchProgressStoryboard?.Stop();
        _switchProgressStoryboard = null;
        SwitchProgressScaleTransform.ScaleX = 0.0;
        _lastAppliedSwitchScaleX = 0.0;

        SwitchProgressBar.Visibility = Visibility.Collapsed;
        SwitchCapsuleRing.IsActive = false;
        SwitchCapsuleRing.Visibility = Visibility.Collapsed;
        SwitchCapsuleStaticRing.Visibility = Visibility.Collapsed;
        SwitchCapsuleErrorIcon.Visibility = Visibility.Collapsed;
        SwitchRetryButton.Visibility = Visibility.Collapsed;
        SwitchDismissButton.Visibility = Visibility.Collapsed;
        SwitchStatusCapsuleHost.Visibility = Visibility.Collapsed;

        _switchChromeVisible = false;
        _lastSwitchIsFailed = false;
        _lastSwitchUiPhase = ChannelSwitchPhase.Idle;
        _lastSwitchUiChannelId = null;
        _lastSwitchUiChannelName = null;
        _lastSwitchUiPhaseText = null;
        _lastSwitchUiPercent = -1;
        _lastSwitchUiError = null;
        _lastSwitchUiRetryVisible = false;
        _lastSwitchCapsuleA11yName = null;
        _lastSwitchBarItemStatus = null;
    }

    private void ApplySwitchProgressScale(double targetScale, bool animationsEnabled, bool isFailed)
    {
        double clamped = Math.Clamp(targetScale, 0.0, 1.0);
        if (Math.Abs(clamped - _lastAppliedSwitchScaleX) < 0.0001)
        {
            return;
        }

        double previousScale = _lastAppliedSwitchScaleX;
        _switchProgressStoryboard?.Stop();
        _switchProgressStoryboard = null;
        SwitchProgressScaleTransform.ScaleX = clamped;
        _lastAppliedSwitchScaleX = clamped;

        if (animationsEnabled && !isFailed && clamped > previousScale)
        {
            var anim = new Microsoft.UI.Xaml.Media.Animation.DoubleAnimation
            {
                From = previousScale,
                To = clamped,
                Duration = new Duration(TimeSpan.FromMilliseconds(260)),
                EasingFunction = new Microsoft.UI.Xaml.Media.Animation.CubicEase
                {
                    EasingMode = Microsoft.UI.Xaml.Media.Animation.EasingMode.EaseOut,
                },
            };
            Microsoft.UI.Xaml.Media.Animation.Storyboard.SetTarget(anim, SwitchProgressScaleTransform);
            Microsoft.UI.Xaml.Media.Animation.Storyboard.SetTargetProperty(anim, "ScaleX");

            var sb = new Microsoft.UI.Xaml.Media.Animation.Storyboard();
            sb.Children.Add(anim);
            _switchProgressStoryboard = sb;
            sb.Begin();
        }
    }

    private void UpdateChannelSwitchProgressLeaf(bool connected)
    {
        ChannelSwitchStatus status = _session.ChannelSwitchStatus;
        if (!connected || status.IsIdle || status.IsReady)
        {
            HideChannelSwitchUi();
            return;
        }

        ElementTheme theme = RootGrid.ActualTheme;
        bool animationsEnabled = GetAnimationsEnabled();
        if (!_switchChromeVisible
            || status.Phase != _lastSwitchUiPhase
            || status.IsFailed != _lastSwitchIsFailed
            || !string.Equals(status.TargetChannelId, _lastSwitchUiChannelId, StringComparison.Ordinal)
            || !string.Equals(status.Error, _lastSwitchUiError, StringComparison.Ordinal)
            || theme != _lastSwitchUiTheme
            || animationsEnabled != _lastSwitchUiAnimationsEnabled)
        {
            UpdateChannelSwitchUi(connected);
            return;
        }

        double clampedProgress = ChannelSwitchStatus.ClampProgress(status.Progress);
        int progressPercent = (int)Math.Round(clampedProgress * 100.0);
        ApplySwitchProgressScale(clampedProgress, animationsEnabled, status.IsFailed);

        if (!status.IsFailed && progressPercent != _lastSwitchUiPercent)
        {
            SwitchCapsulePercentText.Text = $"{progressPercent}%";
            _lastSwitchUiPercent = progressPercent;
        }

        string itemStatus = $"{progressPercent} percent";
        if (!string.Equals(itemStatus, _lastSwitchBarItemStatus, StringComparison.Ordinal))
        {
            AutomationProperties.SetItemStatus(SwitchProgressBar, itemStatus);
            _lastSwitchBarItemStatus = itemStatus;
        }

        string phaseLabel = status.IsFailed
            ? ChannelSwitchStatus.SanitizeError(status.Error)
            : status.Phase.GetStatusLabel();
        if (!string.Equals(phaseLabel, _lastSwitchUiPhaseText, StringComparison.Ordinal))
        {
            SwitchCapsulePhaseText.Text = phaseLabel;
            _lastSwitchUiPhaseText = phaseLabel;
        }
    }

    private void UpdateChannelSwitchUi(bool connected)
    {
        ChannelSwitchStatus status = _session.ChannelSwitchStatus;
        if (!connected || status.IsIdle || status.IsReady)
        {
            HideChannelSwitchUi();
            return;
        }

        ElementTheme theme = RootGrid.ActualTheme;
        bool animationsEnabled = GetAnimationsEnabled();
        double clampedProgress = ChannelSwitchStatus.ClampProgress(status.Progress);
        int progressPercent = (int)Math.Round(clampedProgress * 100.0);
        SwitchThemeBrushes brushes = GetSwitchThemeBrushes(theme);

        bool wasVisible = _switchChromeVisible;
        bool themeChanged = !wasVisible || theme != _lastSwitchUiTheme;
        bool stateChanged = !wasVisible || status.IsFailed != _lastSwitchIsFailed || themeChanged;
        bool motionChanged = !wasVisible || animationsEnabled != _lastSwitchUiAnimationsEnabled;

        if (themeChanged)
        {
            SwitchProgressBar.Background = brushes.TrackBrush;
        }

        if (!wasVisible)
        {
            SwitchProgressBar.Visibility = Visibility.Visible;
            SwitchStatusCapsuleHost.Visibility = Visibility.Visible;
        }

        string itemStatus = $"{progressPercent} percent";
        if (!string.Equals(itemStatus, _lastSwitchBarItemStatus, StringComparison.Ordinal))
        {
            AutomationProperties.SetItemStatus(SwitchProgressBar, itemStatus);
            _lastSwitchBarItemStatus = itemStatus;
        }

        string channelDisplayName = ResolveSwitchDisplayName(status);
        bool retryVisible = status.IsFailed && !string.IsNullOrWhiteSpace(status.TargetChannelId);

        if (status.IsFailed)
        {
            if (stateChanged)
            {
                SwitchProgressFill.Background = brushes.OrangeBrush;
                SwitchCapsuleRing.IsActive = false;
                SwitchCapsuleRing.Visibility = Visibility.Collapsed;
                SwitchCapsuleStaticRing.Visibility = Visibility.Collapsed;
                SwitchCapsuleErrorIcon.Foreground = brushes.OrangeBrush;
                SwitchCapsuleErrorIcon.Visibility = Visibility.Visible;
                SwitchCapsuleChannelText.Text = string.Empty;
                SwitchCapsuleChannelText.Visibility = Visibility.Collapsed;
                SwitchCapsulePhaseText.Foreground = brushes.FailedTextBrush;
                SwitchCapsulePercentText.Text = string.Empty;
                SwitchCapsulePercentText.Visibility = Visibility.Collapsed;
                SwitchDismissButton.Visibility = Visibility.Visible;
                _lastSwitchUiChannelName = string.Empty;
                _lastSwitchUiPercent = -1;
            }

            if (!wasVisible || retryVisible != _lastSwitchUiRetryVisible || status.IsFailed != _lastSwitchIsFailed)
            {
                SwitchRetryButton.Visibility = retryVisible ? Visibility.Visible : Visibility.Collapsed;
            }

            string safeError = ChannelSwitchStatus.SanitizeError(status.Error);
            if (!string.Equals(safeError, _lastSwitchUiPhaseText, StringComparison.Ordinal))
            {
                SwitchCapsulePhaseText.Text = safeError;
                _lastSwitchUiPhaseText = safeError;
            }

            string a11yFailed = string.IsNullOrWhiteSpace(channelDisplayName)
                ? $"Channel switch failed: {safeError}"
                : $"Channel switch to {channelDisplayName} failed: {safeError}";
            if (!string.Equals(a11yFailed, _lastSwitchCapsuleA11yName, StringComparison.Ordinal))
            {
                AutomationProperties.SetName(SwitchStatusCapsule, a11yFailed);
                _lastSwitchCapsuleA11yName = a11yFailed;
            }
        }
        else
        {
            if (stateChanged)
            {
                SwitchProgressFill.Background = brushes.AccentBrush;
                SwitchCapsuleErrorIcon.Visibility = Visibility.Collapsed;
                SwitchRetryButton.Visibility = Visibility.Collapsed;
                SwitchDismissButton.Visibility = Visibility.Collapsed;
                SwitchCapsulePhaseText.Foreground = brushes.PhaseTextBrush;
                SwitchCapsulePercentText.Visibility = Visibility.Visible;
            }

            if (stateChanged || motionChanged)
            {
                if (animationsEnabled)
                {
                    SwitchCapsuleRing.Foreground = brushes.AccentBrush;
                    SwitchCapsuleRing.Visibility = Visibility.Visible;
                    SwitchCapsuleRing.IsActive = true;
                    SwitchCapsuleStaticRing.Visibility = Visibility.Collapsed;
                }
                else
                {
                    SwitchCapsuleRing.IsActive = false;
                    SwitchCapsuleRing.Visibility = Visibility.Collapsed;
                    SwitchCapsuleStaticRing.BorderBrush = brushes.AccentBrush;
                    SwitchCapsuleStaticRing.Visibility = Visibility.Visible;
                }
            }

            if (!string.Equals(channelDisplayName, _lastSwitchUiChannelName, StringComparison.Ordinal) || stateChanged)
            {
                SwitchCapsuleChannelText.Text = channelDisplayName;
                SwitchCapsuleChannelText.Visibility = string.IsNullOrEmpty(channelDisplayName)
                    ? Visibility.Collapsed
                    : Visibility.Visible;
                _lastSwitchUiChannelName = channelDisplayName;
            }

            string phaseLabel = status.Phase.GetStatusLabel();
            if (!string.Equals(phaseLabel, _lastSwitchUiPhaseText, StringComparison.Ordinal))
            {
                SwitchCapsulePhaseText.Text = phaseLabel;
                _lastSwitchUiPhaseText = phaseLabel;
            }

            if (progressPercent != _lastSwitchUiPercent)
            {
                SwitchCapsulePercentText.Text = $"{progressPercent}%";
                _lastSwitchUiPercent = progressPercent;
            }

            string a11yPhase = status.Phase.GetAccessibilityLabel();
            string a11yName = string.IsNullOrEmpty(channelDisplayName) ? a11yPhase : $"{a11yPhase} to {channelDisplayName}";
            if (!string.Equals(a11yName, _lastSwitchCapsuleA11yName, StringComparison.Ordinal))
            {
                AutomationProperties.SetName(SwitchStatusCapsule, a11yName);
                _lastSwitchCapsuleA11yName = a11yName;
            }
        }

        ApplySwitchProgressScale(clampedProgress, animationsEnabled, status.IsFailed);

        _switchChromeVisible = true;
        _lastSwitchIsFailed = status.IsFailed;
        _lastSwitchUiPhase = status.Phase;
        _lastSwitchUiChannelId = status.TargetChannelId;
        _lastSwitchUiError = status.Error;
        _lastSwitchUiRetryVisible = retryVisible;
        _lastSwitchUiAnimationsEnabled = animationsEnabled;
        _lastSwitchUiTheme = theme;
    }

    private string ResolveSwitchDisplayName(ChannelSwitchStatus status)
    {
        if (!string.IsNullOrWhiteSpace(status.DisplayChannelName))
        {
            return status.DisplayChannelName;
        }

        if (!string.IsNullOrWhiteSpace(status.TargetChannelId))
        {
            Channel? match = _session.Channels.FirstOrDefault(
                c => string.Equals(c.Id, status.TargetChannelId, StringComparison.Ordinal));
            if (match is not null && !string.IsNullOrWhiteSpace(match.Name))
            {
                return match.Name;
            }
        }

        return string.Empty;
    }

    private static bool GetAnimationsEnabled()
    {
        try
        {
            return new global::Windows.UI.ViewManagement.UISettings().AnimationsEnabled;
        }
        catch
        {
            return true;
        }
    }

    private async void SwitchRetryButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            await _session.RetryLastChannelSwitchAsync();
        }
        catch
        {
            // Error toast & capsule are already surfaced by MumboSessionStore.
        }
    }

    private void SwitchDismissButton_Click(object sender, RoutedEventArgs e) =>
        _session.DismissChannelSwitchError();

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
        string? focusedPeer = _session.FocusedDirectPeerIdentity;
        if (!string.IsNullOrWhiteSpace(focusedPeer))
        {
            string peerId = focusedPeer.Trim();
            string peerName = ResolveDisplayNameForIdentity(peerId) ?? peerId;
            bool isOnline = _session.ServerParticipants.Any(p => string.Equals(p.Identity, peerId, StringComparison.Ordinal));
            string backChannel = _session.SelectedChannel?.Name ?? _session.ActiveChannel?.Name ?? "channel";
            bool canSendDm = _session.HasActiveJoinToken;

            MessagesPane.LocalIdentity = _session.EffectiveLocalIdentity;
            MessagesPane.ActiveChannelId = null;
            MessagesPane.SetGuestDirectMessageRestricted(_session.IsDirectMessageGuestRestricted);
            MessagesPane.SetDirectConversationHeader(
                isDirect: true,
                peerIdentity: peerId,
                peerDisplayName: peerName,
                isOnline: isOnline,
                backChannelName: backChannel);
            MessagesPane.SetConnected(
                canSendDm,
                canSendDm ? $"Message {peerName}" : "Join channel to send messages…");

            IReadOnlyList<ChatMessage> dmMessages = _session.GetDirectMessages(peerId);
            long dmRevision = _session.ChatMessagesRevision;
            string? latestDmId = dmMessages.Count > 0 ? dmMessages[^1].Id : null;
            if (canSendDm && dmMessages.Count > 0 && !string.IsNullOrEmpty(latestDmId))
            {
                _session.MarkDirectMessageRead(peerId, latestDmId, dmMessages[^1].Seq);
            }

            bool peerChanged = !string.Equals(_lastDirectPeerId, peerId, StringComparison.Ordinal);
            if (peerChanged
                || _lastMessagesChannelId is not null
                || _lastMessagesCount != dmMessages.Count
                || !string.Equals(_lastMessageId, latestDmId, StringComparison.Ordinal)
                || _lastMessagesRevision != dmRevision)
            {
                if (peerChanged || _lastMessagesChannelId is not null)
                {
                    MessagesPane.ResetForChannelSwitch();
                    DecodedImageCache.ClearThumbnails();
                }

                _lastDirectPeerId = peerId;
                _lastMessagesChannelId = null;
                _lastMessagesCount = dmMessages.Count;
                _lastMessageId = latestDmId;
                _lastMessagesRevision = dmRevision;
                MessagesPane.SetMessages(dmMessages, _session.EffectiveLocalIdentity);
            }
            else
            {
                MessagesPane.RefreshReadReceiptCaption();
            }

            UpdateTypingIndicators();
            return;
        }

        if (_lastDirectPeerId is not null)
        {
            _lastDirectPeerId = null;
            MessagesPane.ResetForChannelSwitch();
            DecodedImageCache.ClearThumbnails();
        }

        MessagesPane.SetGuestDirectMessageRestricted(false);
        MessagesPane.SetDirectConversationHeader(isDirect: false);

        Channel? selected = _session.SelectedChannel;
        if (selected is null)
        {
            _wasMessagesJoined = false;
            MessagesPane.ActiveChannelId = null;
            MessagesPane.SetHeader(string.Empty, null);
            MessagesPane.SetConnected(false, "Select a channel to chat...");
            if (_lastMessagesChannelId is not null || _lastMessagesCount != 0)
            {
                _lastMessagesChannelId = null;
                _lastMessagesCount = 0;
                _lastMessageId = null;
                _lastMessagesRevision = -1;
                MessagesPane.ClearPendingAttachments();
                MessagesPane.SetMessages(Array.Empty<ChatMessage>(), _session.EffectiveLocalIdentity);
            }

            UpdateTypingIndicators();
            return;
        }

        bool isJoined = _session.VoiceState == VoiceConnectionState.Connected
            && string.Equals(_session.ActiveChannelId, selected.Id, StringComparison.Ordinal);
        bool joinedJustBecameTrue = isJoined && !_wasMessagesJoined;
        _wasMessagesJoined = isJoined;

        MessagesPane.LocalIdentity = _session.EffectiveLocalIdentity;
        MessagesPane.ActiveChannelId = selected.Id;
        MessagesPane.SetHeader(selected.Name, selected.Description);
        MessagesPane.SetLiveStreamState(
            _session.GetLiveStreamsForChannel(selected.Id).Count,
            _session.IsScreenShareEnabled);
        MessagesPane.SetConnected(isJoined);

        IReadOnlyList<ChatMessage> messages = _session.GetChatMessages(selected.Id);
        long messagesRevision = _session.ChatMessagesRevision;
        string? latestId = messages.Count > 0 ? messages[^1].Id : null;
        if (isJoined)
        {
            _session.MarkChannelRead(selected.Id);
        }

        if (joinedJustBecameTrue)
        {
            _ = RefreshChannelReadCursorsSafeAsync(selected.Id);
        }
        bool channelChanged = !string.Equals(_lastMessagesChannelId, selected.Id, StringComparison.Ordinal);
        if (channelChanged
            || _lastMessagesCount != messages.Count
            || !string.Equals(_lastMessageId, latestId, StringComparison.Ordinal)
            || _lastMessagesRevision != messagesRevision)
        {
            if (channelChanged)
            {
                MessagesPane.ResetForChannelSwitch();
                DecodedImageCache.ClearThumbnails();
            }

            bool canIncrementalAppend =
                !channelChanged
                && _lastMessagesCount >= 1
                && messages.Count == _lastMessagesCount + 1
                && _lastMessagesRevision + 1 == messagesRevision
                && messages.Count >= 2
                && !string.IsNullOrEmpty(_lastMessageId)
                && string.Equals(messages[^2].Id, _lastMessageId, StringComparison.Ordinal);

            _lastMessagesChannelId = selected.Id;
            _lastMessagesCount = messages.Count;
            _lastMessageId = latestId;
            _lastMessagesRevision = messagesRevision;
            if (canIncrementalAppend)
            {
                MessagesPane.AppendMessage(messages[^1], _session.EffectiveLocalIdentity);
            }
            else
            {
                MessagesPane.SetMessages(messages, _session.EffectiveLocalIdentity);
            }
        }
        else
        {
            MessagesPane.RefreshReadReceiptCaption();
        }

        UpdateTypingIndicators();
    }

    private void UpdateTypingIndicators()
    {
        if (!_session.IsConnected)
        {
            MessagesPane.SetTypingParticipants(Array.Empty<TypingParticipant>());
            return;
        }

        string? focusedPeer = _session.FocusedDirectPeerIdentity;
        if (!string.IsNullOrWhiteSpace(focusedPeer))
        {
            MessagesPane.SetTypingParticipants(_session.GetActiveTypingEntries(channelId: null, focusedPeer.Trim()));
            return;
        }

        Channel? selected = _session.SelectedChannel;
        if (selected is null)
        {
            MessagesPane.SetTypingParticipants(Array.Empty<TypingParticipant>());
            return;
        }

        MessagesPane.SetTypingParticipants(_session.GetActiveTypingEntries(selected.Id, directPeerIdentity: null));
    }

    private void UpdateBottomVoiceStrip()
    {
        ElementTheme theme = RootGrid.ActualTheme;
        bool inVoice = _session.VoiceState != VoiceConnectionState.Disconnected;
        _updateService.UpdateActiveCallState(AppUpdateService.IsVoiceCallActive(_session.VoiceState));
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

        JoinVoiceButton.Visibility = inVoice ? Visibility.Collapsed : Visibility.Visible;
        JoinVoiceButton.IsEnabled = selectedChannel is not null && !_session.IsBusy;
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

    private void AcquireLocalMicPreview()
    {
        if (_isClosed)
        {
            return;
        }

        _localMicPreviewLeaseCount++;
        if (_localMicPreviewLeaseCount == 1)
        {
            _micLevelMonitor.Acquire();
            _ = StartTransportMicPreviewSafeAsync();
            UpdateAudioMeterTimerState();
        }
    }

    private void ReleaseLocalMicPreview()
    {
        if (_localMicPreviewLeaseCount <= 0)
        {
            return;
        }

        _localMicPreviewLeaseCount--;
        if (_localMicPreviewLeaseCount == 0)
        {
            _micLevelMonitor.Release();
            _ = StopTransportMicPreviewSafeAsync();
            UpdateAudioMeterTimerState();
        }
    }

    private async Task StartTransportMicPreviewSafeAsync()
    {
        try
        {
            if (!_isClosed)
            {
                await _session.StartLocalMicPreviewAsync();
            }
        }
        catch
        {
            // Non-fatal: WindowsMicLevelMonitor remains active as the local meter source.
        }
    }

    private async Task StopTransportMicPreviewSafeAsync()
    {
        try
        {
            if (!_isClosed)
            {
                await _session.StopLocalMicPreviewAsync();
            }
        }
        catch
        {
            // Non-fatal during teardown.
        }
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

        bool needsMeter = inCall
            || _localMicPreviewLeaseCount > 0
            || _preferencesWindow is not null
            || _activeVadDialog is not null
            || _audioMixerWindow is not null;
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
        if (Interlocked.CompareExchange(ref _isUpdatingAudioMeter, 1, 0) != 0)
        {
            return;
        }

        try
        {
            UpdateAudioMeterCore();
        }
        finally
        {
            Interlocked.Exchange(ref _isUpdatingAudioMeter, 0);
        }
    }

    private void UpdateAudioMeterCore()
    {
        long nowMs = _meterClock.ElapsedMilliseconds;
        double deltaMs = Math.Clamp(nowMs - _lastMeterTickMs, 0.0, 250.0);
        _lastMeterTickMs = nowMs;

        bool inCallActive = _session.VoiceState == VoiceConnectionState.Connected;
        bool isPreviewOpen = _localMicPreviewLeaseCount > 0;
        bool hardMuted = _session.IsMuted
            || _session.IsDeafened
            || _session.IsLocalServerMuted
            || _session.IsLocalServerDeafened;

        bool canCaptureCallMic = inCallActive
            && !hardMuted
            && _session.IsTransmitting
            && _session.LoopbackMode == LoopbackMode.Off
            && !_session.IsLoopbackUplinkPaused
            && (_session.TransmitMode != TransmitMode.PushToTalk || _session.IsPttActive);
        float callMonitorLevel = canCaptureCallMic ? _micLevelMonitor.CurrentLevel : 0f;
        _session.ReportLocalCaptureLevel(callMonitorLevel, deltaMs);

        float transportLevel = (!inCallActive || hardMuted || !_session.IsTransmitting)
            ? 0f
            : Math.Max(_session.LocalAudioLevel, callMonitorLevel);
        float previewLevel = isPreviewOpen
            ? Math.Max(_session.LocalMicPreviewLevel, _micLevelMonitor.CurrentLevel)
            : 0f;

        float rawLevel = isPreviewOpen
            ? Math.Max(transportLevel, previewLevel)
            : transportLevel;
        bool modelSuppressed = isPreviewOpen
            ? false
            : (!inCallActive || hardMuted || !_session.IsTransmitting);

        AudioMeterSnapshot snapshot = _audioMeterModel.Update(
            rawLevel,
            deltaMs,
            _session.VadLowerThreshold,
            _session.VadUpperThreshold,
            modelSuppressed);

        string? micWarning = isPreviewOpen ? _micLevelMonitor.LastError : null;

        float mutedMonitorLevel = (inCallActive && hardMuted)
            ? (_session.LocalInputMonitorLevel > 0f ? _session.LocalInputMonitorLevel : _micLevelMonitor.CurrentLevel)
            : 0f;

        if (_preferencesWindow is not null)
        {
            bool showInputTab = _preferencesWindow.View.SelectedTab == PreferencesTab.Audio;
            float prefsLevel = !showInputTab
                ? 0f
                : (inCallActive && hardMuted ? Math.Max(mutedMonitorLevel, previewLevel) : snapshot.Level);
            _preferencesWindow.View.SetInputLevel(prefsLevel, isMutedMonitor: showInputTab && inCallActive && hardMuted);
            _preferencesWindow.View.SetMicPermissionWarning(showInputTab ? micWarning : null);
        }

        if (_activeVadDialog is not null)
        {
            _activeVadDialog.ApplyMeterSnapshot(snapshot);
            _activeVadDialog.SetMicPermissionWarning(micWarning);
        }

        if (_audioMixerWindow is not null)
        {
            AudioMixerView mixerView = _audioMixerWindow.View;
            mixerView.SetAudioMonitorStatus(inCallActive, isPreviewOpen);
            mixerView.SetMicPermissionWarning(micWarning);
            mixerView.UpdateTrackLevel(AudioMixerView.InputTrackKey, snapshot.Level);
            foreach (ParticipantState p in _session.Participants)
            {
                if (!p.IsLocal)
                {
                    mixerView.UpdateTrackLevel(p.Identity, p.AudioLevel);
                }
            }
        }
    }

    private readonly JsonBookmarkStore _recentStore = new(Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Mumbo", "recent-servers.json"));

    private void RecordRecent(ServerBookmark server, bool remove = false)
    {
        try
        {
            IReadOnlyList<ServerBookmark> updated = RecentServers.Update(_recentStore.Load(), server, remove);
            _recentStore.Save(updated);
            _cachedRecentBookmarks = updated;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            ToastBanner.Show(ToastKind.Error, "Could not update recent servers", ex.Message);
        }
    }

    private void SyncWelcomeServers(bool hydrateIdentities = true)
    {
        var savedItems = _session.Bookmarks
            .Select(b => (Bookmark: b, Ping: _serverLatency.GetResult(ToSavedProbeBookmark(b))))
            .Select(x => new WelcomeServerItem(
                Bookmark: x.Bookmark,
                LatencyMs: x.Ping?.RttMs,
                UserCount: x.Ping?.Failed == true ? null : x.Ping?.ActiveUsers,
                MaxUsers: x.Ping?.Failed == true ? null : x.Ping?.MaxUsers,
                PingFailed: x.Ping?.Failed == true))
            .ToList();

        IReadOnlyList<ServerBookmark> recentBookmarks;
        if (hydrateIdentities || !_hasWelcomeServerSnapshot)
        {
            recentBookmarks = _recentStore.Load();
            _cachedRecentBookmarks = recentBookmarks;
        }
        else
        {
            recentBookmarks = _cachedRecentBookmarks;
        }

        var recentItems = recentBookmarks
            .Select(r => (Bookmark: r, Ping: _serverLatency.GetResult(ToRecentProbeBookmark(r))))
            .Select(x => new WelcomeServerItem(
                Bookmark: x.Bookmark,
                LatencyMs: x.Ping?.RttMs,
                UserCount: x.Ping?.Failed == true ? null : x.Ping?.ActiveUsers,
                MaxUsers: x.Ping?.Failed == true ? null : x.Ping?.MaxUsers,
                PingFailed: x.Ping?.Failed == true))
            .ToList();

        // Passive startup hydration reads only secret-free identity metadata and boolean password flags.
        IEnumerable<string> knownUrls = _session.Bookmarks
            .Select(b => b.BaseUrl)
            .Concat(recentBookmarks.Select(r => r.BaseUrl));
        List<ResolvedIdentitySummary> identitySummaries;
        if (hydrateIdentities)
        {
            Volatile.Write(ref _hydratingWelcomeIdentitiesThreadId, Environment.CurrentManagedThreadId);
            try
            {
                identitySummaries = _session.HydrateSavedIdentities(knownUrls).ToList();
            }
            finally
            {
                Volatile.Write(ref _hydratingWelcomeIdentitiesThreadId, 0);
            }
        }
        else
        {
            identitySummaries = CollectCachedIdentitySummaries(knownUrls);
        }

        HashSet<string> rememberedUrls = new(_session.RememberedPasswordServerUrls, StringComparer.Ordinal);
        bool savedChanged = !_hasWelcomeServerSnapshot
            || !AreWelcomeServerListsEqual(_lastWelcomeSavedItems, savedItems);
        bool recentChanged = !_hasWelcomeServerSnapshot
            || !AreWelcomeServerListsEqual(_lastWelcomeRecentItems, recentItems);
        bool identitiesChanged = !_hasWelcomeServerSnapshot
            || !AreIdentitySummaryListsEqual(_lastWelcomeIdentitySummaries, identitySummaries)
            || !_lastWelcomeRememberedUrls.SetEquals(rememberedUrls);

        if (savedChanged)
        {
            WelcomeView.SetFavouriteServers(savedItems);
        }

        if (recentChanged)
        {
            WelcomeView.SetRecentServers(recentItems);
        }

        if (identitiesChanged)
        {
            WelcomeView.SetSavedIdentities(identitySummaries, rememberedUrls);
        }

        if (savedChanged || recentChanged || identitiesChanged)
        {
            _lastWelcomeSavedItems = savedItems;
            _lastWelcomeRecentItems = recentItems;
            _lastWelcomeIdentitySummaries = identitySummaries;
            _lastWelcomeRememberedUrls = rememberedUrls;
            _hasWelcomeServerSnapshot = true;
        }

        if (hydrateIdentities && _preferencesWindow is not null)
        {
            SyncPreferencesAccountContext();
        }

        // Measure once per visit to Welcome; later calls only probe servers that were added or moved.
        bool refresh = !_welcomePingsFresh;
        _welcomePingsFresh = true;
        if (refresh || hydrateIdentities || savedChanged || recentChanged)
        {
            ProbeWelcomeServers(refresh);
        }

        UpdateWelcomeRefreshTimerState();
    }

    private static bool IsAuthIdentityHydrationProperty(string? propertyName) =>
        propertyName is nameof(MumboSessionStore.ActiveJoinTokenIdentity)
            or nameof(MumboSessionStore.ResolvedIdentity)
            or nameof(MumboSessionStore.IsCredentialStoreLocked)
            or nameof(MumboSessionStore.IsSignedInToServerAccount)
            or nameof(MumboSessionStore.DirectMessageRequiresAccount)
            or nameof(MumboSessionStore.IsDirectMessageGuestRestricted)
            or nameof(MumboSessionStore.EffectiveLocalIdentity)
            or nameof(MumboSessionStore.EffectiveLocalDisplayName)
            or nameof(MumboSessionStore.HasRememberedPasswordForActiveServer)
            or nameof(MumboSessionStore.RememberedPasswordServerUrls);

    private List<ResolvedIdentitySummary> CollectCachedIdentitySummaries(IEnumerable<string> urls)
    {
        List<ResolvedIdentitySummary> summaries = [];
        HashSet<string> seen = new(StringComparer.Ordinal);
        foreach (string rawUrl in urls)
        {
            if (ServerUrlNormalizer.TryCredentialScopeKey(rawUrl, out string canonical)
                && seen.Add(canonical)
                && _session.GetIdentitySummary(canonical) is { } summary)
            {
                summaries.Add(summary);
            }
        }

        return summaries;
    }

    private static bool AreWelcomeServerListsEqual(
        IReadOnlyList<WelcomeServerItem> left,
        IReadOnlyList<WelcomeServerItem> right)
    {
        if (left.Count != right.Count)
        {
            return false;
        }

        for (int i = 0; i < left.Count; i++)
        {
            if (left[i] != right[i])
            {
                return false;
            }
        }

        return true;
    }

    private static bool AreIdentitySummaryListsEqual(
        IReadOnlyList<ResolvedIdentitySummary> left,
        IReadOnlyList<ResolvedIdentitySummary> right)
    {
        if (left.Count != right.Count)
        {
            return false;
        }

        for (int i = 0; i < left.Count; i++)
        {
            if (!MumboSessionStore.AreIdentitySummariesEqual(left[i], right[i]))
            {
                return false;
            }
        }

        return true;
    }

    private bool CanAutoRefreshWelcome =>
        !_isClosed
        && _isWindowActive
        && !_session.IsConnected
        && !_session.IsBusy
        && WelcomeView.Visibility == Visibility.Visible;

    private void UpdateWelcomeRefreshTimerState()
    {
        if (CanAutoRefreshWelcome)
        {
            if (_welcomeRefreshTimer is { IsRunning: false })
            {
                _welcomeRefreshTimer.Start();
            }

            StartWelcomeHealthLoop();
        }
        else
        {
            _welcomeRefreshTimer?.Stop();
            StopWelcomeHealthLoop();
            CancelQuickConnectProbe();
        }
    }

    private void StartWelcomeHealthLoop()
    {
        if (_welcomeHealthLoopCts is not null || !CanAutoRefreshWelcome)
        {
            return;
        }

        var cts = new CancellationTokenSource();
        _welcomeHealthLoopCts = cts;
        _ = RunWelcomeHealthLoopAsync(cts, cts.Token);
    }

    private void StopWelcomeHealthLoop()
    {
        CancellationTokenSource? cts = _welcomeHealthLoopCts;
        _welcomeHealthLoopCts = null;
        if (cts is not null)
        {
            try
            {
                cts.Cancel();
            }
            catch (ObjectDisposedException)
            {
                // Already disposed by loop teardown.
            }
        }
    }

    private async Task RunWelcomeHealthLoopAsync(CancellationTokenSource cts, CancellationToken token)
    {
        try
        {
            // Serial wait-after-complete 1 s GET /healthz loop (never overlapping in-flight cycles).
            while (!token.IsCancellationRequested)
            {
                await Task.Delay(WelcomeHealthPollInterval, token);
                if (token.IsCancellationRequested || !CanAutoRefreshWelcome)
                {
                    break;
                }

                bool includeQuickConnect = _quickConnectProbeTimer?.IsRunning != true && _quickConnectProbeCts is null;
                List<ServerBookmark> targets = CollectWelcomeProbeTargets(
                    _cachedRecentBookmarks,
                    includeQuickConnect,
                    out Dictionary<string, (ServerBookmark Bookmark, bool IsRecent, bool IsQuickConnect)> targetMap);
                if (targets.Count == 0)
                {
                    continue;
                }

                await _serverLatency.ProbeHealthAsync(
                    targets,
                    (probeBookmark, result) => DispatchWelcomeProbeResult(
                        probeBookmark,
                        result,
                        targetMap,
                        preserveUserCounts: true,
                        requireAutoRefreshGate: true,
                        token),
                    token);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
            // Expected on deactivation, connect, busy, hide, or window close.
        }
        finally
        {
            if (ReferenceEquals(_welcomeHealthLoopCts, cts))
            {
                _welcomeHealthLoopCts = null;
            }

            cts.Dispose();
        }
    }

    private void WelcomeRefreshTimer_Tick(DispatcherQueueTimer sender, object args)
    {
        if (!CanAutoRefreshWelcome)
        {
            UpdateWelcomeRefreshTimerState();
            return;
        }

        CancelQuickConnectProbe();
        ProbeWelcomeServers(refresh: true);
    }

    private List<ServerBookmark> CollectWelcomeProbeTargets(
        IReadOnlyList<ServerBookmark> recentBookmarks,
        bool includeQuickConnect,
        out Dictionary<string, (ServerBookmark Bookmark, bool IsRecent, bool IsQuickConnect)> targetMap)
    {
        var targets = new List<ServerBookmark>();
        targetMap = new Dictionary<string, (ServerBookmark Bookmark, bool IsRecent, bool IsQuickConnect)>(StringComparer.Ordinal);

        foreach (ServerBookmark bookmark in _session.Bookmarks)
        {
            ServerBookmark probeBookmark = ToSavedProbeBookmark(bookmark);
            if (targetMap.TryAdd(probeBookmark.Id, (bookmark, IsRecent: false, IsQuickConnect: false)))
            {
                targets.Add(probeBookmark);
            }
        }

        foreach (ServerBookmark recent in recentBookmarks)
        {
            ServerBookmark probeBookmark = ToRecentProbeBookmark(recent);
            if (targetMap.TryAdd(probeBookmark.Id, (recent, IsRecent: true, IsQuickConnect: false)))
            {
                targets.Add(probeBookmark);
            }
        }

        if (includeQuickConnect)
        {
            string? quickUrl = WelcomeView.GetValidatedQuickConnectUrl();
            if (quickUrl is not null)
            {
                var quickBookmark = new ServerBookmark(QuickConnectProbeId, quickUrl, quickUrl, string.Empty, string.Empty);
                if (targetMap.TryAdd(quickBookmark.Id, (quickBookmark, IsRecent: false, IsQuickConnect: true)))
                {
                    targets.Add(quickBookmark);
                }
            }
        }

        return targets;
    }

    private void DispatchWelcomeProbeResult(
        ServerBookmark probeBookmark,
        ServerProbeResult result,
        Dictionary<string, (ServerBookmark Bookmark, bool IsRecent, bool IsQuickConnect)> targetMap,
        bool preserveUserCounts,
        bool requireAutoRefreshGate,
        CancellationToken cancellationToken)
    {
        DispatcherQueue?.TryEnqueue(() =>
        {
            if (_isClosed
                || _session.IsConnected
                || cancellationToken.IsCancellationRequested
                || (requireAutoRefreshGate && !CanAutoRefreshWelcome))
            {
                return;
            }

            if (!targetMap.TryGetValue(probeBookmark.Id, out (ServerBookmark Bookmark, bool IsRecent, bool IsQuickConnect) target))
            {
                return;
            }

            if (target.IsQuickConnect)
            {
                WelcomeView.UpdateQuickConnectStatus(
                    target.Bookmark.BaseUrl,
                    result.RttMs,
                    result.Failed,
                    isProbing: false,
                    result.ActiveUsers,
                    result.MaxUsers,
                    preserveUserCounts);
            }
            else if (target.IsRecent)
            {
                WelcomeView.UpdateRecentServerPing(
                    target.Bookmark,
                    result.RttMs,
                    result.Failed,
                    result.ActiveUsers,
                    result.MaxUsers,
                    preserveUserCounts);
            }
            else
            {
                WelcomeView.UpdateServerPing(
                    target.Bookmark.Id,
                    result.RttMs,
                    result.Failed,
                    result.ActiveUsers,
                    result.MaxUsers,
                    preserveUserCounts);
            }
        });
    }

    private void ProbeWelcomeServers(bool refresh)
    {
        if (_isClosed || _session.IsConnected || _session.IsBusy)
        {
            return;
        }

        IReadOnlyList<ServerBookmark> recentBookmarks = _recentStore.Load();
        _cachedRecentBookmarks = recentBookmarks;
        List<ServerBookmark> targets = CollectWelcomeProbeTargets(
            recentBookmarks,
            includeQuickConnect: true,
            out Dictionary<string, (ServerBookmark Bookmark, bool IsRecent, bool IsQuickConnect)> targetMap);
        if (targets.Count == 0)
        {
            return;
        }

        _ = _serverLatency.ProbeAsync(targets, refresh, (probeBookmark, result) =>
            DispatchWelcomeProbeResult(
                probeBookmark,
                result,
                targetMap,
                preserveUserCounts: false,
                requireAutoRefreshGate: false,
                CancellationToken.None));
    }

    private void WelcomeView_RefreshPingRequested(object? sender, EventArgs e)
    {
        CancelQuickConnectProbe();
        ProbeWelcomeServers(refresh: true);
    }

    private void WelcomeView_QuickConnectUrlChanged(object? sender, string text)
    {
        CancelQuickConnectProbe();
        if (!CanAutoRefreshWelcome)
        {
            return;
        }

        string? canonicalUrl = WelcomeView.GetValidatedQuickConnectUrl();
        if (canonicalUrl is null)
        {
            WelcomeView.ClearQuickConnectStatus();
            return;
        }

        if (_quickConnectProbeTimer is not null)
        {
            _quickConnectProbeTimer.Start();
        }
        else
        {
            StartQuickConnectProbe(canonicalUrl);
        }
    }

    private void QuickConnectProbeTimer_Tick(DispatcherQueueTimer sender, object args)
    {
        if (!CanAutoRefreshWelcome)
        {
            return;
        }

        string? canonicalUrl = WelcomeView.GetValidatedQuickConnectUrl();
        if (canonicalUrl is null)
        {
            WelcomeView.ClearQuickConnectStatus();
            return;
        }

        StartQuickConnectProbe(canonicalUrl);
    }

    private void StartQuickConnectProbe(string canonicalUrl)
    {
        CancelQuickConnectProbe();
        ulong generation = _quickConnectProbeGeneration;
        var cts = new CancellationTokenSource();
        _quickConnectProbeCts = cts;
        CancellationToken token = cts.Token;

        WelcomeView.UpdateQuickConnectStatus(canonicalUrl, latencyMs: null, pingFailed: false, isProbing: true);
        _ = ProbeQuickConnectUrlAsync(canonicalUrl, generation, cts, token);
    }

    private async Task ProbeQuickConnectUrlAsync(
        string canonicalUrl,
        ulong generation,
        CancellationTokenSource cts,
        CancellationToken token)
    {
        try
        {
            var quickBookmark = new ServerBookmark(QuickConnectProbeId, canonicalUrl, canonicalUrl, string.Empty, string.Empty);
            ServerProbeResult? observedResult = null;
            await _serverLatency.ProbeAsync(
                [quickBookmark],
                refresh: true,
                (_, res) => observedResult = res,
                token);
            if (token.IsCancellationRequested || _isClosed || _session.IsConnected)
            {
                return;
            }

            ServerProbeResult result = observedResult ?? new ServerProbeResult(RttMs: null);
            DispatcherQueue?.TryEnqueue(() =>
            {
                if (_isClosed
                    || _session.IsConnected
                    || token.IsCancellationRequested
                    || _quickConnectProbeGeneration != generation
                    || !string.Equals(WelcomeView.GetValidatedQuickConnectUrl(), canonicalUrl, StringComparison.Ordinal))
                {
                    return;
                }

                WelcomeView.UpdateQuickConnectStatus(
                    canonicalUrl,
                    result.RttMs,
                    result.Failed,
                    isProbing: false,
                    result.ActiveUsers,
                    result.MaxUsers);
            });
        }
        catch (OperationCanceledException)
        {
            // Superseded by URL edits, connecting, deactivation, or shutdown.
        }
        catch (Exception)
        {
            if (token.IsCancellationRequested || _isClosed || _session.IsConnected)
            {
                return;
            }

            DispatcherQueue?.TryEnqueue(() =>
            {
                if (_isClosed
                    || _session.IsConnected
                    || token.IsCancellationRequested
                    || _quickConnectProbeGeneration != generation
                    || !string.Equals(WelcomeView.GetValidatedQuickConnectUrl(), canonicalUrl, StringComparison.Ordinal))
                {
                    return;
                }

                WelcomeView.UpdateQuickConnectStatus(canonicalUrl, latencyMs: null, pingFailed: true, isProbing: false);
            });
        }
        finally
        {
            if (ReferenceEquals(_quickConnectProbeCts, cts))
            {
                _quickConnectProbeCts = null;
            }

            cts.Dispose();
        }
    }

    private void CancelQuickConnectProbe()
    {
        _quickConnectProbeGeneration++;
        _quickConnectProbeTimer?.Stop();
        CancellationTokenSource? cts = _quickConnectProbeCts;
        _quickConnectProbeCts = null;
        if (cts is not null)
        {
            try
            {
                cts.Cancel();
            }
            catch (ObjectDisposedException)
            {
                // Already disposed by the probe task's finally block.
            }
        }
    }

    private static ServerBookmark ToSavedProbeBookmark(ServerBookmark bookmark) =>
        bookmark with { Id = $"bookmark:{bookmark.Id}" };

    private static ServerBookmark ToRecentProbeBookmark(ServerBookmark bookmark)
    {
        string normalized = ServerLatencyBoard.TryNormalizeProbeBaseUrl(bookmark.BaseUrl, out string? canonicalUrl)
            ? canonicalUrl
            : bookmark.BaseUrl.Trim().ToLowerInvariant();
        return bookmark with { Id = $"recent:{normalized}\0{bookmark.Identity.Trim()}" };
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
        view.SetAudioQuality(
            _session.AudioBitrateBps,
            _session.HiResAudioEnabled,
            _session.AutoGainControlEnabled,
            _session.AudioQualityProfile);
        view.SetAudioRoleState(
            _session.AudioRole,
            _session.AudioRoleStatus,
            _session.IsConnected);
        view.SetDownlinkAudioState(
            _session.PreferredDownlinkAudioMode,
            _session.DownlinkAudioStatus,
            _session.IsConnected,
            _session.VoiceState != VoiceConnectionState.Disconnected,
            _session.ServerSupportsAudioMix,
            _session.ActiveChannel?.E2eeEnabled == true || _session.E2eeStatus.Enabled);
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

    private void SyncPreferencesSocialLists()
    {
        if (_preferencesWindow is null || _isClosed)
        {
            return;
        }

        _preferencesWindow.View.UpdateSocialLists(_session.SocialLists);
    }

    private void SyncPreferencesAccountContext()
    {
        if (_preferencesWindow is null || _isClosed)
        {
            return;
        }

        string? selfIdentity = _session.EffectiveLocalIdentity;
        string? selfDisplayName = _session.EffectiveLocalDisplayName;
        bool canEditProfile = _session.IsConnected && !string.IsNullOrWhiteSpace(_session.ActiveChannelId) && !string.IsNullOrWhiteSpace(selfIdentity);
        _preferencesWindow.View.SetProfileContext(
            selfIdentity,
            selfDisplayName,
            canEditProfile,
            selfIdentity is not null ? _session.GetCachedUserProfile(selfIdentity) : null);
        _preferencesWindow.View.SetAccountContext(
            selfIdentity,
            selfDisplayName,
            _session.ActiveBookmark?.BaseUrl,
            _session.IsConnected,
            _session.IsSignedInToServerAccount,
            _session.IsCredentialStoreLocked,
            _session.ResolvedIdentity?.AuthMethod,
            _session.ResolvedIdentity?.Username,
            _session.HasRememberedPasswordForActiveServer);
    }

    private async void SidebarSignInButton_Click(object sender, RoutedEventArgs e)
    {
        await OpenAccountAuthDialogAsync();
    }

    private async void AccountSignInRequested_Handler(object? sender, EventArgs e)
    {
        await OpenAccountAuthDialogAsync();
    }

    private async void ToastBanner_ActionInvoked(object? sender, ToastAction action)
    {
        if (action == ToastAction.OpenAccountAuth)
        {
            await OpenAccountAuthDialogAsync();
        }
    }

    private async void PreferencesView_AccountSignOutRequested(object? sender, EventArgs e)
    {
        if (_isClosed || _isDialogOpen || RootGrid.XamlRoot is null)
        {
            return;
        }

        bool canStayAsGuest = string.Equals(_session.ServerInfo?.NormalizedAuthMode, "optional", StringComparison.Ordinal);
        var confirmDialog = new ContentDialog
        {
            Title = AccountAuthLocalization.Get("AuthSignOutConfirmTitle"),
            Content = AccountAuthLocalization.Get("AuthSignOutConfirmBody"),
            PrimaryButtonText = AccountAuthLocalization.Get("AuthSignOutAndClear"),
            CloseButtonText = AccountAuthLocalization.Get("AuthCancel"),
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = RootGrid.XamlRoot,
        };
        if (canStayAsGuest)
        {
            confirmDialog.SecondaryButtonText = AccountAuthLocalization.Get("AuthStayConnectedAsGuest");
        }

        Activate();
        ContentDialogResult? result = await ShowDialogSafeAsync(confirmDialog);
        if (result == ContentDialogResult.Primary)
        {
            await _session.LogoutAndClearCredentialsAsync(keepConnectedAsGuest: false);
        }
        else if (result == ContentDialogResult.Secondary && canStayAsGuest)
        {
            await _session.LogoutAndClearCredentialsAsync(keepConnectedAsGuest: true);
        }
    }

    private async Task OpenAccountAuthDialogAsync(AccountAuthMode? initialMode = null)
    {
        if (_isClosed || _isDialogOpen || !_session.IsConnected || RootGrid.XamlRoot is null)
        {
            return;
        }

        try
        {
            Activate();
            var dialog = new AccountAuthDialog(_session, initialMode);
            await ShowDialogSafeAsync(dialog);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(
                    ToastKind.Error,
                    AccountAuthLocalization.Get("AuthDialogTitle"),
                    AccountAuthLocalization.TranslateStaticMessage(AccountAuthErrorMapper.UserMessage(ex)));
            }
        }
    }

    private void SyncMixerParticipants()
    {
        if (_audioMixerWindow is null || _isClosed)
        {
            return;
        }

        SyncMixerDownlinkAudioContext();
        _audioMixerWindow.View.SetRemoteUsers(_session.Participants);
    }

    private void SyncMixerDownlinkAudioContext()
    {
        if (_audioMixerWindow is null || _isClosed)
        {
            return;
        }

        bool inVoice = _session.VoiceState != VoiceConnectionState.Disconnected;
        bool isE2ee = _session.ActiveChannel?.E2eeEnabled == true || _session.E2eeStatus.Enabled;
        _audioMixerWindow.View.SetAudioMixContext(
            preferredMode: _session.PreferredDownlinkAudioMode,
            status: _session.DownlinkAudioStatus,
            isConnectedToServer: _session.IsConnected,
            isInVoiceChannel: inVoice,
            serverSupportsAudioMix: _session.ServerSupportsAudioMix,
            isE2eeChannel: isE2ee,
            isManualSplitLookup: _session.IsParticipantManualSplit);
    }

    private PerUserAudioMixControlState ResolvePerUserAudioMixControlState(string identity)
    {
        bool inVoice = _session.VoiceState != VoiceConnectionState.Disconnected;
        bool isE2ee = _session.ActiveChannel?.E2eeEnabled == true || _session.E2eeStatus.Enabled;
        return PerUserAudioMixControlState.Resolve(
            participantIdentity: identity,
            userPreferredMode: _session.PreferredDownlinkAudioMode,
            status: _session.DownlinkAudioStatus,
            isManualSplitPinned: _session.IsParticipantManualSplit(identity),
            hasEnabledLocalPlugins: _session.HasEnabledRemoteTrackPlugins(identity),
            isConnectedToServer: _session.IsConnected,
            isInVoiceChannel: inVoice,
            serverSupportsAudioMix: _session.ServerSupportsAudioMix,
            isE2eeChannel: isE2ee);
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

    private async void GoLiveButton_Click(object sender, RoutedEventArgs e) =>
        await OpenGoLiveDialogAsync();

    private async void ChannelTreePane_GoLiveRequested(object? sender, Channel channel) =>
        await OpenGoLiveDialogAsync();

    private async void ChannelTreePane_WatchLiveRequested(object? sender, Channel channel)
    {
        if (_isClosed)
        {
            return;
        }

        _session.SelectedChannelId = channel.Id;
        if (!_session.HasLoadedChatHistory(channel.Id) && !_session.IsLoadingChatHistory(channel.Id))
        {
            _ = _session.LoadChannelHistoryAsync(channel.Id);
        }

        if (_isCompactLayout)
        {
            _compactShowingMessages = true;
            ApplyWorkspaceSplitLayout();
        }

        try
        {
            ChannelLiveResponse live = await _session.RefreshChannelLiveStreamsAsync(channel.Id);
            if (live.Streams.FirstOrDefault(s => s.HasVideo && s.IsActive) is { } first)
            {
                await _session.WatchStreamAsync(first.EffectiveKey);
            }
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Watch live failed", ex.Message);
            }
        }

        LiveStageView.RefreshFromSession(channel.Id);
    }

    private void LiveStageView_FullscreenToggleRequested(object? sender, bool enterFullscreen)
    {
        _isLiveStageFullscreen = enterFullscreen;
        LiveStageView.SetFullscreenState(enterFullscreen);
        try
        {
            AppWindow.SetPresenter(enterFullscreen
                ? AppWindowPresenterKind.FullScreen
                : AppWindowPresenterKind.Default);
        }
        catch
        {
            // Fall back to in-window expanded stage on hosts where fullscreen presenter fails.
        }

        ApplyWorkspaceSplitLayout();
    }

    private async Task OpenGoLiveDialogAsync()
    {
        if (_isClosed || _isDialogOpen || RootGrid.XamlRoot is null)
        {
            return;
        }

        if (_session.VoiceState != VoiceConnectionState.Connected || _session.ActiveChannel is null)
        {
            ToastBanner.Show(ToastKind.Info, "Join a channel first", "Join a voice channel before going live.");
            return;
        }

        try
        {
            _ = await _session.RefreshChannelLiveStreamsAsync(_session.ActiveChannel.Id);
        }
        catch
        {
            // Keep dialog usable with cached state if /live refresh fails transiently.
        }

        try
        {
            var dialog = new GoLiveDialog(_session);
            await ShowDialogSafeAsync(dialog);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Go Live dialog error", ex.Message);
            }
        }
        finally
        {
            _session.CloseGoLiveDialog();
        }
    }

    private Dictionary<string, int> BuildLiveStreamCountsMap()
    {
        var counts = new Dictionary<string, int>(StringComparer.Ordinal);
        foreach ((string channelId, IReadOnlyList<LiveStream> streams) in _session.LiveStreamsByChannel)
        {
            if (streams.Count > 0)
            {
                counts[channelId] = streams.Count;
            }
        }

        return counts;
    }

    private void MixerButton_Click(object sender, RoutedEventArgs e) =>
        OpenAudioMixerWindow();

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

    private async void E2eeSettingsButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isClosed || _isDialogOpen || RootGrid.XamlRoot is null)
        {
            return;
        }

        try
        {
            var dialog = new E2eeSettingsDialog(_session);
            await ShowDialogSafeAsync(dialog);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "E2EE settings error", ex.Message);
            }
        }
    }

    private async void ModerationConsoleButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isClosed || _isDialogOpen || RootGrid.XamlRoot is null)
        {
            return;
        }

        string? baseUrl = _session.ActiveBookmark?.BaseUrl;
        if (string.IsNullOrWhiteSpace(baseUrl))
        {
            ToastBanner.Show(ToastKind.Error, "Moderation Console unavailable", "Connect to a server first.");
            return;
        }

        try
        {
            var apiClient = new MumboApiClient(baseUrl);
            var dialog = new ModerationConsoleDialog(
                apiClient,
                _session.Channels,
                _session.ActiveChannelId,
                _session.ServerInfo);
            await ShowDialogSafeAsync(dialog);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Moderation Console error", ModerationErrorFormatter.FormatError(ex));
            }
        }
    }

    private void PreferencesButton_Click(object sender, RoutedEventArgs e) =>
        OpenPreferencesWindow(PreferencesTab.Audio);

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

    private void UpdateLoopbackUi()
    {
        LoopbackMode mode = _session.LoopbackMode;
        bool isActive = mode != LoopbackMode.Off;
        bool isServer = mode == LoopbackMode.Server;
        bool isDeafened = _session.IsDeafened;

        UiMotionHelper.AnimateVisibility(
            LoopbackActiveBanner,
            visible: isActive,
            UiMotionTokenKind.BannerSlide,
            GetAnimationsEnabled(),
            edge: BannerSlideEdge.Top);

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

        _preferencesWindow?.View.UpdateLoopbackState(
            mode: mode,
            gain: _session.LoopbackGain,
            isDeafened: isDeafened,
            audioLevel: _session.LoopbackAudioLevel,
            vadLower: _session.VadLowerThreshold,
            vadUpper: _session.VadUpperThreshold,
            serverDisabledReason: _session.LoopbackServerDisabledReason,
            telemetry: _session.LoopbackTelemetry);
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

    private async void LeaveVoiceButton_Click(object sender, RoutedEventArgs e)
    {
        if (_session.VoiceState == VoiceConnectionState.Disconnected)
        {
            return;
        }

        try
        {
            await _session.LeaveChannelAsync();
        }
        catch (Exception ex)
        {
            ToastBanner.Show(ToastKind.Error, "Leave failed", ex.Message);
        }
    }

    private async void JoinVoiceButton_Click(object sender, RoutedEventArgs e)
    {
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
        string? promptedPassword = null;
        bool? promptedRemember = null;
        if (bookmark.IsAccountMode && !_session.CanReconnectAccountWithoutPrompt(bookmark))
        {
            (bool accepted, string? password, bool remember) = await PromptForAccountPasswordAsync(bookmark);
            if (!accepted || string.IsNullOrEmpty(password))
            {
                return;
            }

            promptedPassword = password;
            promptedRemember = remember;
        }

        _welcomeRefreshTimer?.Stop();
        StopWelcomeHealthLoop();
        CancelQuickConnectProbe();
        WelcomeView.ClearError();
        WelcomeView.SetBusy(true);
        try
        {
            await _session.ConnectAsync(
                bookmark,
                autoJoinChannelId: null,
                accountPassword: promptedPassword,
                rememberPassword: promptedRemember);
            RecordRecent(bookmark with { RememberPassword = false });
        }
        catch (Exception ex)
        {
            WelcomeView.ShowError(ex.Message);
        }
        finally
        {
            promptedPassword = null;
            if (!_isClosed)
            {
                WelcomeView.SetBusy(_session.IsBusy);
                UpdateWelcomeRefreshTimerState();
            }
        }
    }

    private async Task<(bool Accepted, string? Password, bool Remember)> PromptForAccountPasswordAsync(ServerBookmark bookmark)
    {
        if (_isClosed || _isDialogOpen || RootGrid.XamlRoot is null)
        {
            return (false, null, false);
        }

        var passwordBox = new PasswordBox
        {
            PasswordRevealMode = PasswordRevealMode.Peek,
            PlaceholderText = AccountAuthLocalization.Get("AuthPassword"),
            CornerRadius = new CornerRadius(8),
        };
        AutomationProperties.SetName(passwordBox, AccountAuthLocalization.Get("AuthPassword"));

        var rememberBox = new CheckBox
        {
            Content = AccountAuthLocalization.Get("AuthRememberAccountPassword"),
            IsChecked = bookmark.RememberPassword,
            FontSize = 12,
        };

        var panel = new StackPanel { Spacing = 10, MinWidth = 340 };
        panel.Children.Add(new TextBlock
        {
            Text = AccountAuthLocalization.Get("AuthPasswordPromptBody"),
            FontSize = 12,
            TextWrapping = TextWrapping.Wrap,
        });
        panel.Children.Add(passwordBox);
        panel.Children.Add(rememberBox);

        var dialog = new ContentDialog
        {
            Title = AccountAuthLocalization.Get("AuthSignIn"),
            Content = panel,
            PrimaryButtonText = AccountAuthLocalization.Get("AuthSignIn"),
            CloseButtonText = AccountAuthLocalization.Get("AuthCancel"),
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = RootGrid.XamlRoot,
        };

        string? capturedPassword = null;
        bool capturedRemember = false;
        dialog.PrimaryButtonClick += (_, args) =>
        {
            if (string.IsNullOrEmpty(passwordBox.Password))
            {
                args.Cancel = true;
                return;
            }

            capturedPassword = passwordBox.Password;
            capturedRemember = rememberBox.IsChecked == true;
            passwordBox.Password = string.Empty;
        };
        dialog.Closed += (_, _) => passwordBox.Password = string.Empty;

        ContentDialogResult? result = await ShowDialogSafeAsync(dialog);
        passwordBox.Password = string.Empty;
        return result == ContentDialogResult.Primary && !string.IsNullOrEmpty(capturedPassword)
            ? (true, capturedPassword, capturedRemember)
            : (false, null, false);
    }

    private async void WelcomeView_QuickConnectRequested(object? sender, QuickConnectRequest request)
    {
        _welcomeRefreshTimer?.Stop();
        StopWelcomeHealthLoop();
        CancelQuickConnectProbe();
        WelcomeView.ClearError();
        WelcomeView.SetBusy(true);

        bool isAccountMode = string.Equals(
            BookmarkAuthModes.Normalize(request.AuthMode),
            BookmarkAuthModes.Account,
            StringComparison.Ordinal);
        string? normalizedUser = isAccountMode ? AccountAuthValidation.NormalizeUsername(request.Username) : null;
        // Guest Quick Connect must pass null (never false) so existing saved account passwords are preserved.
        string? accountPassword = isAccountMode ? request.Password : null;
        bool? rememberPassword = isAccountMode ? request.RememberPassword : null;

        var bookmark = new ServerBookmark(
            Id: "active",
            Name: request.BaseUrl,
            BaseUrl: request.BaseUrl,
            Identity: isAccountMode && !string.IsNullOrEmpty(normalizedUser) ? normalizedUser : request.Identity,
            DisplayName: request.DisplayName,
            AuthMode: isAccountMode ? BookmarkAuthModes.Account : BookmarkAuthModes.Guest,
            SavedUsername: isAccountMode && !string.IsNullOrEmpty(normalizedUser) ? normalizedUser : null,
            RememberPassword: isAccountMode && rememberPassword == true);

        try
        {
            await _session.ConnectAsync(
                bookmark,
                autoJoinChannelId: null,
                accountPassword: accountPassword,
                rememberPassword: rememberPassword);
            RecordRecent(bookmark with { RememberPassword = false });
        }
        catch (Exception ex)
        {
            WelcomeView.ShowError(ex.Message);
        }
        finally
        {
            accountPassword = null;
            if (!_isClosed)
            {
                WelcomeView.SetBusy(_session.IsBusy);
                UpdateWelcomeRefreshTimerState();
            }
        }
    }

    private async void WelcomeView_AddFavouriteRequested(object? sender, EventArgs e)
    {
        var dialog = new FavouriteServerDialog();
        try
        {
            if (await ShowDialogSafeAsync(dialog) == ContentDialogResult.Primary && dialog.ResultBookmark is not null)
            {
                _session.SaveBookmarkWithPassword(
                    dialog.ResultBookmark,
                    dialog.ResultPassword,
                    dialog.ResultRememberPassword);
                SyncWelcomeServers();
            }
        }
        finally
        {
            dialog.ClearSecrets();
        }
    }

    private async void WelcomeView_EditFavouriteRequested(object? sender, ServerBookmark bookmark)
    {
        bool hasSavedPassword = _session.HasRememberedPassword(bookmark.BaseUrl);
        var dialog = new FavouriteServerDialog(bookmark, defaultChannel: null, hasRememberedPassword: hasSavedPassword);
        try
        {
            if (await ShowDialogSafeAsync(dialog) == ContentDialogResult.Primary && dialog.ResultBookmark is not null)
            {
                _session.SaveBookmarkWithPassword(
                    dialog.ResultBookmark,
                    dialog.ResultPassword,
                    dialog.ResultRememberPassword);
                SyncWelcomeServers();
            }
        }
        finally
        {
            dialog.ClearSecrets();
        }
    }

    private async void WelcomeView_SignOutRequested(object? sender, ResolvedIdentitySummary summary)
    {
        if (_isClosed || _isDialogOpen || RootGrid.XamlRoot is null)
        {
            return;
        }

        var confirm = new ContentDialog
        {
            Title = AccountAuthLocalization.Get("AuthSignOutConfirmTitle"),
            Content = AccountAuthLocalization.Get("AuthSignOutConfirmBody"),
            PrimaryButtonText = AccountAuthLocalization.Get("AuthSignOutAndClear"),
            CloseButtonText = AccountAuthLocalization.Get("AuthCancel"),
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = RootGrid.XamlRoot,
        };
        if (await ShowDialogSafeAsync(confirm) != ContentDialogResult.Primary)
        {
            return;
        }

        await _session.LogoutAndClearCredentialsAsync(
            serverUrl: summary.CanonicalServerUrl,
            includePassphrase: true,
            keepConnectedAsGuest: false);
        SyncWelcomeServers();
    }

    private async void WelcomeView_DeleteFavouriteRequested(object? sender, ServerBookmark bookmark)
    {
        var confirm = new ContentDialog
        {
            Title = "Remove favourite?",
            Content = $"Remove “{bookmark.Name}” from your favourite servers?",
            PrimaryButtonText = "Remove",
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Close,
        };
        if (await ShowDialogSafeAsync(confirm) != ContentDialogResult.Primary)
        {
            return;
        }
        _session.RemoveBookmark(bookmark.Id);
        SyncWelcomeServers();
    }

    private void WelcomeView_DeleteRecentRequested(object? sender, ServerBookmark bookmark)
    {
        RecordRecent(bookmark, remove: true);
        SyncWelcomeServers();
    }

    private async void WelcomeView_LaunchVadOnboardingRequested(object? sender, EventArgs e) =>
        await ShowVadOnboardingDialogAsync();

    private void WelcomeView_OpenPreferencesRequested(object? sender, EventArgs e) =>
        OpenPreferencesWindow(PreferencesTab.Audio);

    // -------------------------------------------------------------------------
    // ChannelTreePane & MessagesPane Handlers
    // -------------------------------------------------------------------------

    private void ChannelTreePane_ChannelSelected(object? sender, Channel channel)
    {
        _session.SelectedChannelId = channel.Id;
        if (!_session.HasLoadedChatHistory(channel.Id) && !_session.IsLoadingChatHistory(channel.Id))
        {
            _ = _session.LoadChannelHistoryAsync(channel.Id);
        }
    }

    private async void ChannelTreePane_ChannelJoinRequested(object? sender, Channel channel)
    {
        _session.SelectedChannelId = channel.Id;
        await JoinChannelSafeAsync(channel.Id);
        if (_isCompactLayout && _session.ActiveChannelId == channel.Id)
        {
            _compactShowingMessages = true;
            ApplyWorkspaceSplitLayout();
        }
    }

    private async void ChannelTreePane_ChannelInfoRequested(object? sender, Channel channel)
    {
        if (_isClosed || _isDialogOpen || RootGrid.XamlRoot is null)
        {
            return;
        }

        try
        {
            var dialog = ChannelInfoDialog.FromStore(_session, channel);
            await ShowDialogSafeAsync(dialog);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Channel info error", ex.Message);
            }
        }
    }

    private async void ChannelTreePane_ChannelEditRequested(object? sender, Channel channel)
    {
        if (_session.IsAdminAuthenticated && _session.AdminMediaNodes.Count == 0)
        {
            try
            {
                await _session.RefreshMediaNodesAsync();
            }
            catch
            {
                // Best-effort node list fetch; existing bound node IDs still render cleanly.
            }
        }

        var dialog = new ChannelEditDialog(
            channel,
            aclEntries: null,
            canDelete: _session.CanDeleteChannel(channel.Id),
            mediaNodes: _session.AdminMediaNodes,
            canEditMediaNodes: _session.IsAdminAuthenticated);

        ContentDialogResult? result = await ShowDialogSafeAsync(dialog);
        if (dialog.IsDeleteRequested)
        {
            await DeleteChannelSafeAsync(channel.Id);
            return;
        }

        if (result == ContentDialogResult.Primary && dialog.Result is ChannelEditDraft draft)
        {
            if (draft.HasMediaNodeChanges)
            {
                string? voiceNodeUpdate = !string.Equals(
                    draft.VoiceNodeId ?? string.Empty,
                    (channel.VoiceNodeId ?? string.Empty).Trim(),
                    StringComparison.Ordinal)
                    ? (draft.VoiceNodeId ?? string.Empty)
                    : null;
                string? streamNodeUpdate = !string.Equals(
                    draft.StreamNodeId ?? string.Empty,
                    (channel.StreamNodeId ?? string.Empty).Trim(),
                    StringComparison.Ordinal)
                    ? (draft.StreamNodeId ?? string.Empty)
                    : null;
                try
                {
                    await _session.UpdateChannelAsync(
                        channel.Id,
                        new UpdateChannelRequest(
                            VoiceNodeId: voiceNodeUpdate,
                            StreamNodeId: streamNodeUpdate));
                    ToastBanner.Show(
                        ToastKind.Success,
                        $"Media nodes updated — #{draft.Name}",
                        "Channel node routing saved. ACL edits remain staged locally.");
                    return;
                }
                catch (Exception ex)
                {
                    ToastBanner.Show(
                        ToastKind.Error,
                        "Channel node update failed",
                        ChannelSwitchStatus.SanitizeError(ex.Message));
                    return;
                }
            }

            ToastBanner.Show(
                ToastKind.Info,
                $"Channel draft saved — #{draft.Name}",
                "Channel property and ACL updates are staged locally (server update endpoint pending).");
        }
    }

    private async void ChannelTreePane_ChannelCreateRequested(object? sender, Channel parentChannel) =>
        await ShowCreateChannelDialogAsync(parentChannel.Id);

    private async void ChannelTreePane_ChannelDeleteRequested(object? sender, Channel channel)
    {
        if (_isClosed || !_session.CanDeleteChannel(channel.Id))
        {
            return;
        }

        var confirm = new ContentDialog
        {
            Title = $"Delete #{channel.Name}?",
            Content = "This permanently removes the channel and cannot be undone.",
            PrimaryButtonText = "Delete",
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Close,
        };
        if (await ShowDialogSafeAsync(confirm) == ContentDialogResult.Primary)
        {
            await DeleteChannelSafeAsync(channel.Id);
        }
    }

    private void ChannelTreePane_ParticipantAudioSettingsRequested(object? sender, ParticipantState participant)
    {
        if (_isClosed || participant.IsLocal)
        {
            return;
        }

        ParticipantAudioPreference pref = _session.GetParticipantAudioPreference(participant.Identity);
        var flyoutContent = new UserAudioSettingsFlyout();
        flyoutContent.Configure(participant.Identity, participant.DisplayName, pref.Volume, pref.IsLocalMuted);
        flyoutContent.SetAudioMixControlState(ResolvePerUserAudioMixControlState(participant.Identity));

        var flyout = new Flyout { Content = flyoutContent };

        void OnSessionChangedForFlyout(object? _, System.ComponentModel.PropertyChangedEventArgs args)
        {
            if (_isClosed)
            {
                return;
            }

            if (string.Equals(args.PropertyName, nameof(MumboSessionStore.DownlinkAudioStatus), StringComparison.Ordinal)
                || string.Equals(args.PropertyName, nameof(MumboSessionStore.PreferredDownlinkAudioMode), StringComparison.Ordinal)
                || string.Equals(args.PropertyName, nameof(MumboSessionStore.E2eeStatus), StringComparison.Ordinal)
                || string.Equals(args.PropertyName, nameof(MumboSessionStore.VoiceState), StringComparison.Ordinal)
                || string.Equals(args.PropertyName, nameof(MumboSessionStore.ActiveChannel), StringComparison.Ordinal))
            {
                DispatcherQueue?.TryEnqueue(() =>
                {
                    if (!_isClosed)
                    {
                        flyoutContent.SetAudioMixControlState(ResolvePerUserAudioMixControlState(participant.Identity));
                    }
                });
            }
        }

        _session.PropertyChanged += OnSessionChangedForFlyout;
        flyout.Closed += (_, _) => _session.PropertyChanged -= OnSessionChangedForFlyout;

        flyoutContent.VolumeChanged += (_, args) =>
            _session.SetParticipantVolume(args.ParticipantIdentity, args.VolumeLinear);
        flyoutContent.LocalMuteChanged += (_, args) =>
            _session.SetParticipantLocalMuted(args.ParticipantIdentity, args.IsLocalMuted);
        flyoutContent.ManualSplitChanged += async (_, args) =>
        {
            try
            {
                await _session.SetParticipantManualSplitAsync(args.ParticipantIdentity, args.IsManualSplit);
            }
            catch (Exception ex)
            {
                if (!_isClosed)
                {
                    ToastBanner.Show(ToastKind.Error, "Audio routing update failed", ex.Message);
                }
            }
        };
        flyoutContent.SwitchToServerMixedRequested += async (_, _) =>
        {
            try
            {
                await _session.SetDownlinkAudioModeAsync(DownlinkAudioMode.Mixed);
            }
            catch (Exception ex)
            {
                if (!_isClosed)
                {
                    ToastBanner.Show(ToastKind.Error, "Downlink mode switch failed", ex.Message);
                }
            }
        };
        flyoutContent.ResetRequested += (_, args) =>
            _session.ResetParticipantAudio(args.ParticipantIdentity);
        flyoutContent.OpenInMixerRequested += (_, args) =>
        {
            flyout.Hide();
            OpenAudioMixerWindow(args.ParticipantIdentity);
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

    private void ChannelTreePane_ParticipantFriendToggleRequested(object? sender, ParticipantState participant)
    {
        if (_isClosed || participant.IsLocal)
        {
            return;
        }

        _session.ToggleFriend(participant.Identity, participant.DisplayName);
    }

    private void ChannelTreePane_ParticipantIgnoreToggleRequested(object? sender, ParticipantState participant)
    {
        if (_isClosed || participant.IsLocal)
        {
            return;
        }

        _session.ToggleIgnored(participant.Identity, participant.DisplayName);
    }

    private async void ChannelTreePane_ParticipantEditAliasNoteRequested(object? sender, ParticipantState participant)
    {
        if (_isClosed || participant.IsLocal)
        {
            return;
        }

        await OpenSocialEditAliasDialogAsync(participant.Identity, participant.DisplayName, preferredXamlRoot: null);
    }

    private async Task OpenSocialEditAliasDialogAsync(
        string userIdentity,
        string? displayName,
        XamlRoot? preferredXamlRoot)
    {
        if (_isClosed || _isDialogOpen)
        {
            return;
        }

        XamlRoot? targetRoot = preferredXamlRoot ?? RootGrid.XamlRoot;
        if (targetRoot is null)
        {
            return;
        }

        SocialEntry? existing = _session.GetSocialEntry(userIdentity);
        var dialog = new SocialEditAliasDialog(
            userIdentity: userIdentity,
            displayName: displayName ?? existing?.LastKnownDisplayName ?? userIdentity,
            currentAlias: existing?.Alias,
            currentNote: existing?.Note)
        {
            XamlRoot = targetRoot,
        };

        _isDialogOpen = true;
        try
        {
            ContentDialogResult result = await dialog.ShowAsync();
            if (result == ContentDialogResult.Primary && dialog.ShouldSave)
            {
                _session.SetLocalAliasAndNote(userIdentity, dialog.ResultAlias, dialog.ResultNote, displayName);
            }
            else if (result == ContentDialogResult.Secondary && dialog.ShouldClear)
            {
                _session.SetLocalAliasAndNote(userIdentity, null, null, displayName);
            }
        }
        catch (Exception ex)
        {
            ToastBanner.Show(ToastKind.Error, "Alias dialog error", ex.Message);
        }
        finally
        {
            _isDialogOpen = false;
        }
    }

    private async void MessagesPane_MessageWithAttachmentsSubmitted(object? sender, MessageSubmitRequest request)
    {
        string? focusedPeer = _session.FocusedDirectPeerIdentity;
        if (!string.IsNullOrWhiteSpace(focusedPeer))
        {
            if (await _session.SendDirectMessageAsync(
                    focusedPeer,
                    request.Body,
                    request.AttachmentIds,
                    request.MentionIdentities,
                    replyToId: request.ReplyToId)
                && !_isClosed
                && string.Equals(_session.FocusedDirectPeerIdentity, focusedPeer, StringComparison.Ordinal))
            {
                MessagesPane.ClearComposer();
                MessagesPane.ClearPendingAttachments();
            }

            return;
        }

        string? channelId = _session.SelectedChannelId;
        if (string.IsNullOrWhiteSpace(channelId))
        {
            return;
        }

        if (await _session.SendChatMessageAsync(
                channelId,
                request.Body,
                request.AttachmentIds,
                request.MentionIdentities,
                request.MentionAll,
                replyToId: request.ReplyToId)
            && !_isClosed
            && string.IsNullOrWhiteSpace(_session.FocusedDirectPeerIdentity)
            && string.Equals(_session.SelectedChannelId, channelId, StringComparison.Ordinal))
        {
            MessagesPane.ClearComposer();
            MessagesPane.ClearPendingAttachments();
        }
    }

    private async void MessagesPane_MessageReactionToggleRequested(object? sender, MessageReactionRequest request)
    {
        if (_isClosed || request?.Message is null || string.IsNullOrWhiteSpace(request.Emoji))
        {
            return;
        }

        string? focusedPeer = _session.FocusedDirectPeerIdentity;
        if (!string.IsNullOrWhiteSpace(focusedPeer) || request.Message.IsDirectMessage)
        {
            string? peerId = !string.IsNullOrWhiteSpace(focusedPeer)
                ? focusedPeer
                : ReadReceiptPolicy.NonEmptyTrimmed(request.Message.ChannelId);
            if (!string.IsNullOrWhiteSpace(peerId))
            {
                await _session.ToggleDirectMessageReactionAsync(peerId, request.Message.Id, request.Emoji);
            }

            return;
        }

        string? channelId = ReadReceiptPolicy.NonEmptyTrimmed(request.Message.ChannelId) ?? _session.SelectedChannelId;
        if (!string.IsNullOrWhiteSpace(channelId))
        {
            await _session.ToggleChannelMessageReactionAsync(channelId, request.Message.Id, request.Emoji);
        }
    }

    private async void MessagesPane_MessageDeleteRequested(object? sender, ChatMessage message)
    {
        if (_isClosed || message is null || message.IsSystem || message.DeletedAt is not null)
        {
            return;
        }

        bool isZh = CultureInfo.CurrentUICulture.Name.StartsWith("zh", StringComparison.OrdinalIgnoreCase);
        var confirm = new ContentDialog
        {
            Title = isZh ? "删除消息？" : "Delete Message?",
            Content = isZh ? "此消息将被删除并替换为已删除占位提示。" : "This message will be removed and replaced with a deleted placeholder.",
            PrimaryButtonText = isZh ? "删除" : "Delete",
            CloseButtonText = isZh ? "取消" : "Cancel",
            DefaultButton = ContentDialogButton.Close,
        };
        if (await ShowDialogSafeAsync(confirm) != ContentDialogResult.Primary || _isClosed)
        {
            return;
        }

        string? focusedPeer = _session.FocusedDirectPeerIdentity;
        if (!string.IsNullOrWhiteSpace(focusedPeer) || message.IsDirectMessage)
        {
            string? peerId = !string.IsNullOrWhiteSpace(focusedPeer)
                ? focusedPeer
                : ReadReceiptPolicy.NonEmptyTrimmed(message.ChannelId);
            if (!string.IsNullOrWhiteSpace(peerId))
            {
                await _session.DeleteDirectMessageAsync(peerId, message.Id);
            }

            return;
        }

        string? channelId = ReadReceiptPolicy.NonEmptyTrimmed(message.ChannelId) ?? _session.SelectedChannelId;
        if (!string.IsNullOrWhiteSpace(channelId))
        {
            await _session.DeleteChannelMessageAsync(channelId, message.Id);
        }
    }

    private async void MessagesPane_MessageEditSubmitted(object? sender, MessageEditSubmitRequest request)
    {
        if (request.IsDirect)
        {
            string? peerId = ReadReceiptPolicy.NonEmptyTrimmed(request.PeerIdentity);
            if (peerId is null)
            {
                return;
            }

            ChatMessage? previous = _session.GetDirectMessages(peerId)
                .FirstOrDefault(m => string.Equals(m.Id, request.MessageId, StringComparison.Ordinal));
            bool ok = await _session.EditDirectMessageAsync(
                peerId,
                request.MessageId,
                request.Body,
                request.MentionIdentities);
            if (!ok
                && previous is not null
                && !_isClosed
                && string.Equals(_session.FocusedDirectPeerIdentity, peerId, StringComparison.Ordinal))
            {
                MessagesPane.RestoreFailedEdit(previous, request.Body, onlyIfIdle: true);
            }

            return;
        }

        string? channelId = ReadReceiptPolicy.NonEmptyTrimmed(request.ChannelId) ?? _session.SelectedChannelId;
        if (channelId is null)
        {
            return;
        }

        ChatMessage? previousChannel = _session.GetChatMessages(channelId)
            .FirstOrDefault(m => string.Equals(m.Id, request.MessageId, StringComparison.Ordinal));
        bool channelOk = await _session.EditChannelMessageAsync(
            channelId,
            request.MessageId,
            request.Body,
            request.MentionIdentities,
            request.MentionAll);
        if (!channelOk
            && previousChannel is not null
            && !_isClosed
            && string.IsNullOrWhiteSpace(_session.FocusedDirectPeerIdentity)
            && string.Equals(_session.SelectedChannelId, channelId, StringComparison.Ordinal))
        {
            MessagesPane.RestoreFailedEdit(previousChannel, request.Body, onlyIfIdle: true);
        }
    }

    private void ChannelTreePane_DirectConversationSelected(object? sender, string peerIdentity)
    {
        OpenDirectConversationAndHydrate(peerIdentity);
    }

    private void ChannelTreePane_DirectMessageRequested(object? sender, string peerIdentity)
    {
        OpenDirectConversationAndHydrate(peerIdentity);
    }

    private void MessagesPane_DirectMessageRequested(object? sender, string peerIdentity)
    {
        OpenDirectConversationAndHydrate(peerIdentity);
    }

    private void MessagesPane_BackToChannelRequested(object? sender, EventArgs e)
    {
        _session.CloseDirectConversation();
        UpdateUi();
    }

    private void OpenDirectConversationAndHydrate(string peerIdentity)
    {
        string? peer = ReadReceiptPolicy.NonEmptyTrimmed(peerIdentity);
        string? local = ReadReceiptPolicy.NonEmptyTrimmed(_session.EffectiveLocalIdentity);
        if (peer is null || (local is not null && string.Equals(peer, local, StringComparison.Ordinal)))
        {
            return;
        }

        _session.OpenDirectConversation(peer);
        UpdateUi();
        _ = _session.LoadDirectMessagesAsync(peer);
        _ = _session.LoadDirectConversationsAsync();
    }

    private string? ResolveDisplayNameForIdentity(string? identity)
    {
        string? trimmed = ReadReceiptPolicy.NonEmptyTrimmed(identity);
        if (trimmed is null)
        {
            return null;
        }

        PresenceParticipant? presence = _session.ServerParticipants
            .FirstOrDefault(p => string.Equals(p.Identity, trimmed, StringComparison.Ordinal));
        if (!string.IsNullOrWhiteSpace(presence?.DisplayName)
            && !ResolvedIdentitySummary.IsAccountUserId(presence.DisplayName))
        {
            return presence.DisplayName.Trim();
        }

        DirectConversation? conv = _session.GetDirectConversationsSnapshot()
            .FirstOrDefault(c => string.Equals(c.PeerIdentity, trimmed, StringComparison.Ordinal));
        if (!string.IsNullOrWhiteSpace(conv?.PeerDisplayName)
            && !ResolvedIdentitySummary.IsAccountUserId(conv.PeerDisplayName))
        {
            return conv.PeerDisplayName.Trim();
        }

        return DirectMessageDisplayHelper.ResolveTitle(displayName: null, username: null, peerIdentity: trimmed);
    }

    private IReadOnlyList<MentionCandidate> BuildMentionCandidates()
    {
        string? activeChannelId = _session.SelectedChannelId ?? _session.ActiveChannelId;
        var inChannel = new HashSet<string>(StringComparer.Ordinal);
        var byIdentity = new Dictionary<string, MentionCandidate>(StringComparer.Ordinal);

        if (!string.IsNullOrWhiteSpace(activeChannelId))
        {
            foreach (ParticipantState p in _session.GetParticipantsForChannel(activeChannelId))
            {
                string id = p.Identity?.Trim() ?? string.Empty;
                if (id.Length == 0)
                {
                    continue;
                }

                inChannel.Add(id);
                byIdentity[id] = new MentionCandidate(
                    Identity: id,
                    DisplayName: DirectMessageDisplayHelper.ResolveTitle(p.DisplayName, username: null, id),
                    IsAll: false,
                    IsInActiveChannel: true,
                    IsOnline: true,
                    IsRecent: false,
                    IsIgnored: _session.IsIdentityIgnored(id));
            }
        }

        foreach (PresenceParticipant p in _session.ServerParticipants)
        {
            string id = p.Identity?.Trim() ?? string.Empty;
            if (id.Length == 0)
            {
                continue;
            }

            if (!byIdentity.ContainsKey(id))
            {
                byIdentity[id] = new MentionCandidate(
                    Identity: id,
                    DisplayName: DirectMessageDisplayHelper.ResolveTitle(p.DisplayName, username: null, id),
                    IsAll: false,
                    IsInActiveChannel: inChannel.Contains(id),
                    IsOnline: true,
                    IsRecent: false,
                    IsIgnored: _session.IsIdentityIgnored(id));
            }
        }

        foreach (DirectConversation conv in _session.GetDirectConversationsSnapshot())
        {
            string id = conv.PeerIdentity?.Trim() ?? string.Empty;
            if (id.Length == 0 || byIdentity.ContainsKey(id))
            {
                continue;
            }

            byIdentity[id] = new MentionCandidate(
                Identity: id,
                DisplayName: DirectMessageDisplayHelper.ResolveTitle(conv.PeerDisplayName, username: null, id),
                IsAll: false,
                IsInActiveChannel: false,
                IsOnline: false,
                IsRecent: true,
                IsIgnored: _session.IsIdentityIgnored(id));
        }

        return byIdentity.Values.ToArray();
    }

    private void PreferencesView_NotificationPreferencesChanged(object? sender, NotificationPreferencesSnapshot snapshot)
    {
        _notificationPreferences = snapshot;
        ApplyNotificationPreferences();
        SaveNotificationPreferences(snapshot);
    }

    private static string GetNotificationPreferencesPath() =>
        Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Mumbo",
            "notifications.json");

    private void LoadNotificationPreferences()
    {
        try
        {
            string path = GetNotificationPreferencesPath();
            if (!File.Exists(path))
            {
                ApplyNotificationPreferences();
                return;
            }

            string json = File.ReadAllText(path);
            NotificationPreferencesSnapshot? loaded =
                System.Text.Json.JsonSerializer.Deserialize<NotificationPreferencesSnapshot>(json);
            if (loaded is not null)
            {
                _notificationPreferences = loaded;
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Text.Json.JsonException)
        {
            // Keep safe defaults.
        }

        ApplyNotificationPreferences();
    }

    private void ApplyNotificationPreferences()
    {
        _session.NotifyChatMention = _notificationPreferences.ChatMention;
        _session.ShowMessageTextInAlerts = _notificationPreferences.ShowMessageText;
    }

    private static void SaveNotificationPreferences(NotificationPreferencesSnapshot snapshot)
    {
        try
        {
            string path = GetNotificationPreferencesPath();
            string? dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
            }

            string json = System.Text.Json.JsonSerializer.Serialize(snapshot);
            File.WriteAllText(path, json);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            // Non-fatal preference persistence failure.
        }
    }

    private void MessagesPane_FeedbackRequested(object? sender, ComposerFeedbackEventArgs e)
    {
        ToastBanner.Show(e.IsWarning ? ToastKind.Info : ToastKind.Error, e.Title, e.Message);
    }

    private async void MessagesPane_GoLiveRequested(object? sender, EventArgs e) =>
        await OpenGoLiveDialogAsync();

    private async void MessagesPane_WatchLiveRequested(object? sender, EventArgs e)
    {
        Channel? target = _session.ActiveChannel ?? _session.SelectedChannel;
        if (target is not null)
        {
            ChannelTreePane_WatchLiveRequested(this, target);
        }
        else
        {
            await OpenGoLiveDialogAsync();
        }
    }

    private void MessagesPane_PrefetchAttachmentOriginalRequested(object? sender, string attachmentId)
    {
        _ = _session.PrefetchAttachmentOriginalAsync(attachmentId);
    }

    private void MessagesPane_EagerOriginalDownloadRequested(object? sender, IReadOnlyList<string> attachmentIds)
    {
        _session.EnqueueEagerOriginalDownloads(attachmentIds);
    }

    private void MessagesPane_RetryAttachmentOriginalRequested(object? sender, string attachmentId)
    {
        _session.RetryOriginalDownload(attachmentId);
    }

    private void MessagesPane_EnqueueAttachmentOriginalRequested(object? sender, string attachmentId)
    {
        _session.EnqueueEagerOriginalDownloads([attachmentId]);
    }

    private void MessagesPane_SenderProfileRequested(object? sender, SenderProfileRequestedEventArgs e)
    {
        if (_isClosed || string.IsNullOrWhiteSpace(e.SenderIdentity))
        {
            return;
        }

        ShowUserProfileInspectorFlyout(e.SenderIdentity, e.SenderDisplayName, e.AnchorElement);
    }

    private void ChannelTreePane_ParticipantProfileRequested(
        object? sender,
        ParticipantProfileRequestedEventArgs e)
    {
        if (_isClosed || e.Participant is null || string.IsNullOrWhiteSpace(e.Participant.Identity))
        {
            return;
        }

        ShowUserProfileInspectorFlyout(
            e.Participant.Identity,
            e.Participant.DisplayName,
            e.AnchorElement,
            e.Participant);
    }

    private void ShowUserProfileInspectorFlyout(
        string userId,
        string? fallbackDisplayName,
        FrameworkElement anchorElement,
        ParticipantState? knownParticipant = null)
    {
        bool isSelf = string.Equals(userId, _session.EffectiveLocalIdentity, StringComparison.Ordinal);
        ParticipantState? participant = knownParticipant ?? FindParticipantByIdentity(userId);
        ParticipantAudioPreference pref = _session.GetParticipantAudioPreference(userId);
        UserProfile? cachedProfile = _session.GetCachedUserProfile(userId);

        string displayName = !string.IsNullOrWhiteSpace(fallbackDisplayName)
            ? fallbackDisplayName
            : (participant?.DisplayName ?? userId);

        var inspector = new UserProfileInspectorFlyout
        {
            ShowMessageAction = false,
            ShowMixerAction = !isSelf,
            ShowResetBioAction = !isSelf && _session.IsConnected,
            LoadProfileAsync = (id, ct) => _session.FetchUserProfileAsync(id, forceRefresh: false, ct),
            LoadAvatarAsync = (id, etag, ct) => _session.LoadUserAvatarBytesAsync(id, etag, ct),
        };

        var flyout = new Flyout { Content = inspector };

        inspector.VolumeChanged += (_, args) =>
            _session.SetParticipantVolume(args.ParticipantIdentity, args.VolumeLinear);
        inspector.LocalMuteChanged += (_, args) =>
            _session.SetParticipantLocalMuted(args.ParticipantIdentity, args.IsLocalMuted);
        inspector.OpenInMixerRequested += (_, args) =>
        {
            flyout.Hide();
            OpenAudioMixerWindow(args.ParticipantIdentity);
        };
        inspector.ResetBioRequested += async (_, args) =>
        {
            flyout.Hide();
            await OpenAdminResetBioDialogAsync(args.ParticipantIdentity, args.DisplayName);
        };

        inspector.Configure(new UserProfileInspectorTarget(
            UserId: userId,
            DisplayName: displayName,
            IsSelf: isSelf,
            IsTalking: participant?.IsSpeaking == true && participant.IsMuted == false && participant.IsServerMuted == false && participant.IsServerDeafened == false,
            IsPrioritySpeaker: false,
            IsMuted: participant?.IsMuted == true || participant?.IsServerMuted == true,
            IsDeafened: participant?.IsDeafened == true || participant?.IsServerDeafened == true,
            VolumeLinear: pref.Volume,
            IsLocalMuted: pref.IsLocalMuted,
            AvatarETag: cachedProfile?.AvatarETag,
            InitialProfile: cachedProfile));

        flyout.ShowAt(anchorElement);
    }

    private ParticipantState? FindParticipantByIdentity(string identity)
    {
        foreach (IReadOnlyList<ParticipantState> list in _session.ParticipantsByChannel.Values)
        {
            foreach (ParticipantState p in list)
            {
                if (string.Equals(p.Identity, identity, StringComparison.Ordinal))
                {
                    return p;
                }
            }
        }

        return null;
    }

    private async Task OpenAdminResetBioDialogAsync(string targetUserId, string targetDisplayName)
    {
        if (_isClosed || _isDialogOpen || RootGrid.XamlRoot is null)
        {
            return;
        }

        _isDialogOpen = true;
        try
        {
            var dialog = new AdminResetBioDialog
            {
                XamlRoot = RootGrid.XamlRoot,
                ResetHandler = (id, reason, adminToken, ct) =>
                    _session.AdminResetUserBioAsync(id, reason, adminToken, ct),
            };
            dialog.Configure(targetUserId, targetDisplayName);

            ContentDialogResult result = await dialog.ShowAsync();
            if (result == ContentDialogResult.Primary && dialog.ResultResponse is not null)
            {
                ToastBanner.Show(ToastKind.Success, "Bio reset", $"Cleared bio for @{targetUserId}.");
            }
        }
        catch (Exception ex)
        {
            ToastBanner.Show(ToastKind.Error, "Bio reset error", ex.Message);
        }
        finally
        {
            _isDialogOpen = false;
        }
    }

    private void AttachmentCache_OriginalDownloadStateChanged(
        object? sender,
        OriginalDownloadStateChangedEventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        DispatcherQueue?.TryEnqueue(() =>
        {
            if (!_isClosed)
            {
                MessagesPane.NotifyOriginalDownloadStateChanged(e.AttachmentId, e.State);
            }
        });
    }

    private async void MessagesPane_AttachmentGalleryRequested(object? sender, AttachmentGalleryRequest request)
    {
        if (request.AttachmentIds.Count == 0 || _isGalleryOpen)
        {
            return;
        }

        int safeInitial = PhotoStackMath.ClampIndex(request.InitialIndex, request.AttachmentIds.Count);
        string initialId = request.AttachmentIds[safeInitial];
        OriginalDownloadState initialState = _session.GetOriginalDownloadState(initialId);

        switch (QuickLookOpenGate.Evaluate(initialState))
        {
            case QuickLookOpenGateDecision.BlockedExpired:
            case QuickLookOpenGateDecision.BlockedDownloading:
                return;

            case QuickLookOpenGateDecision.RetryRequired:
                _session.RetryOriginalDownload(initialId);
                return;

            case QuickLookOpenGateDecision.BlockedNotReady:
                _session.EnqueueEagerOriginalDownloads([initialId]);
                return;

            case QuickLookOpenGateDecision.Allowed:
                break;
        }

        _isGalleryOpen = true;
        MessagesPane.IsAutoFoldSuspended = true;
        Control? origin = request.OriginElement;
        try
        {
            var dialog = new ImageGalleryDialog(
                attachmentIds: request.AttachmentIds,
                initialIndex: safeInitial,
                metadataProvider: _session.GetAttachmentMetadata,
                loadDataAsync: (id, variant, ct) => _session.LoadAttachmentBytesAsync(id, variant, ct),
                onCleanup: () =>
                {
                    if (origin is not null && !_isClosed && DispatcherQueue is { } queue)
                    {
                        queue.TryEnqueue(() =>
                        {
                            try
                            {
                                if (origin.IsLoaded)
                                {
                                    origin.Focus(FocusState.Programmatic);
                                }
                            }
                            catch
                            {
                                // Element may have been detached during message refresh.
                            }
                        });
                    }
                },
                originBounds: request.OriginBounds,
                preloadedBytesProvider: id => _session.TryGetCachedAttachmentOriginal(id, out byte[]? data) ? data : null,
                dimensionsProvider: _session.ResolveAttachmentDimensions,
                preloadedFilePathProvider: id => _session.TryGetCachedAttachmentOriginalPath(id, out string? path) ? path : null,
                loadLiveVideoFileAsync: (id, ct) => _session.LoadLiveVideoFileAsync(id, ct),
                shouldMuteLivePhotoByDefault: () => _session.ShouldMuteLivePhotoByDefault(isHoverTriggered: false),
                retentionPolicyProvider: () => _session.ServerInfo?.RetentionPolicy,
                originalStateProvider: _session.GetOriginalDownloadState,
                originFillsBounds: request.OriginFillsBounds,
                originFrameResolver: request.OriginFrameResolver);
            await ShowDialogSafeAsync(dialog);
        }
        finally
        {
            _isGalleryOpen = false;
            MessagesPane.IsAutoFoldSuspended = false;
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
            SyncPreferencesMicPreviewLease(_preferencesWindow.View);
            _preferencesWindow.Activate();
            return;
        }

        var window = new PreferencesWindow(initialTab);
        PreferencesView view = window.View;

        view.SetVersionInfo(_appVersionDisplay, _coreVersionDisplay);
        view.SetUpdatePreferences(_updateService.Preferences);
        view.SetUpdateState(_updateService.State);
        view.SetPttHotkeyDisplay(DefaultPttHotkeyDisplay);
        view.SetTransmitMode(_session.TransmitMode);
        view.SetVadThresholds(_session.VadLowerThreshold, _session.VadUpperThreshold);
        view.SetDeafened(_session.IsDeafened || _session.IsLocalServerDeafened);
        view.SetAudioQuality(
            _session.AudioBitrateBps,
            _session.HiResAudioEnabled,
            _session.AutoGainControlEnabled,
            _session.AudioQualityProfile);
        view.SetAudioRoleState(
            _session.AudioRole,
            _session.AudioRoleStatus,
            _session.IsConnected);
        view.SetDownlinkAudioState(
            _session.PreferredDownlinkAudioMode,
            _session.DownlinkAudioStatus,
            _session.IsConnected,
            _session.VoiceState != VoiceConnectionState.Disconnected,
            _session.ServerSupportsAudioMix,
            _session.ActiveChannel?.E2eeEnabled == true || _session.E2eeStatus.Enabled);
        view.UpdateInputDevices(_session.InputDevices, _session.SelectedInputDeviceId);
        view.UpdateOutputDevices(_session.OutputDevices, _session.SelectedOutputDeviceId);
        view.UpdateSocialLists(_session.SocialLists);
        view.SetAudioRackState(_audioRackState);
        view.SetAppearancePreferences(_appearancePrefs);
        view.UpdateLoopbackState(
            mode: _session.LoopbackMode,
            gain: _session.LoopbackGain,
            isDeafened: _session.IsDeafened,
            audioLevel: _session.LoopbackAudioLevel,
            vadLower: _session.VadLowerThreshold,
            vadUpper: _session.VadUpperThreshold,
            serverDisabledReason: _session.LoopbackServerDisabledReason,
            telemetry: _session.LoopbackTelemetry);

        view.RefreshDevicesAsync = async ct =>
        {
            await _session.RefreshAudioDevicesAsync(ct);
            return new AudioDeviceList(
                Inputs: _session.InputDevices,
                Outputs: _session.OutputDevices,
                SelectedInputId: _session.SelectedInputDeviceId,
                SelectedOutputId: _session.SelectedOutputDeviceId);
        };

        string? selfIdentity = _session.EffectiveLocalIdentity;
        string? selfDisplayName = _session.EffectiveLocalDisplayName;
        bool canEditProfile = _session.IsConnected && !string.IsNullOrWhiteSpace(_session.ActiveChannelId) && !string.IsNullOrWhiteSpace(selfIdentity);
        view.WindowHandleProvider = () => WindowNative.GetWindowHandle(window);
        view.LoadProfileAsync = (id, ct) => _session.FetchUserProfileAsync(id, forceRefresh: true, ct);
        view.SaveProfileAsync = (name, bio, ct) => _session.UpdateSelfProfileAsync(name, bio, ct);
        view.UploadAvatarAsync = (data, mime, ct) => _session.UploadSelfAvatarAsync(data, mime, ct);
        view.RemoveAvatarAsync = ct => _session.DeleteSelfAvatarAsync(ct);
        view.LoadAvatarAsync = (id, etag, ct) => _session.LoadUserAvatarBytesAsync(id, etag, ct);
        view.SetProfileContext(
            selfIdentity,
            selfDisplayName,
            canEditProfile,
            selfIdentity is not null ? _session.GetCachedUserProfile(selfIdentity) : null);
        view.SetAccountContext(
            selfIdentity,
            selfDisplayName,
            _session.ActiveBookmark?.BaseUrl,
            _session.IsConnected,
            _session.IsSignedInToServerAccount,
            _session.IsCredentialStoreLocked,
            _session.ResolvedIdentity?.AuthMethod,
            _session.ResolvedIdentity?.Username,
            _session.HasRememberedPasswordForActiveServer);
        ApplyThemeToWindow(window, _appearancePrefs.ThemeMode);

        view.SelectedTabChanged += PreferencesView_SelectedTabChanged;
        view.AccountSignInRequested += AccountSignInRequested_Handler;
        view.AccountSignOutRequested += PreferencesView_AccountSignOutRequested;
        view.SetNotificationPreferences(_notificationPreferences);
        view.NotificationPreferencesChanged += PreferencesView_NotificationPreferencesChanged;
        view.InputDeviceSelected += PreferencesView_InputDeviceSelected;
        view.OutputDeviceSelected += PreferencesView_OutputDeviceSelected;
        view.AudioProfileChanged += PreferencesView_AudioProfileChanged;
        view.AudioBitrateChanged += PreferencesView_AudioBitrateChanged;
        view.HiResAudioChanged += PreferencesView_HiResAudioChanged;
        view.AutoGainControlChanged += PreferencesView_AutoGainControlChanged;
        view.AudioRoleChanged += PreferencesView_AudioRoleChanged;
        view.DownlinkAudioModeChanged += PreferencesView_DownlinkAudioModeChanged;
        view.TransmitModeChanged += PreferencesView_TransmitModeChanged;
        view.VadThresholdsChanged += PreferencesView_VadThresholdsChanged;
        view.VadTutorialRequested += PreferencesView_VadTutorialRequested;
        view.LoopbackModeChanged += PreferencesView_LoopbackModeChanged;
        view.LoopbackStopRequested += PreferencesView_LoopbackStopRequested;
        view.LoopbackGainChanged += PreferencesView_LoopbackGainChanged;
        view.SocialRemoveFriendRequested += PreferencesView_SocialRemoveFriendRequested;
        view.SocialUnignoreRequested += PreferencesView_SocialUnignoreRequested;
        view.SocialEditAliasNoteRequested += PreferencesView_SocialEditAliasNoteRequested;
        view.SocialRemoveEntryRequested += PreferencesView_SocialRemoveEntryRequested;
        view.AudioRackChanged += PreferencesView_AudioRackChanged;
        view.AppearancePreferencesChanged += PreferencesView_AppearancePreferencesChanged;
        view.OpenAudioMixerRequested += PreferencesView_OpenAudioMixerRequested;
        view.ResetPreferencesRequested += PreferencesView_ResetPreferencesRequested;
        view.UpdateCheckRequested += PreferencesView_UpdateCheckRequested;
        view.UpdateDownloadRequested += PreferencesView_UpdateDownloadRequested;
        view.UpdateApplyRequested += PreferencesView_UpdateApplyRequested;
        view.UpdateSkipVersionRequested += PreferencesView_UpdateSkipVersionRequested;
        view.UpdateClearSkippedVersionRequested += PreferencesView_UpdateClearSkippedVersionRequested;
        view.UpdatePreferencesChanged += PreferencesView_UpdatePreferencesChanged;
        view.ExportDiagnosticsAsync = () => ExportRedactedDiagnosticsAsync(WindowNative.GetWindowHandle(window));

        window.Closed += (_, _) =>
        {
            view.RefreshDevicesAsync = null;
            view.WindowHandleProvider = null;
            view.LoadProfileAsync = null;
            view.SaveProfileAsync = null;
            view.UploadAvatarAsync = null;
            view.RemoveAvatarAsync = null;
            view.LoadAvatarAsync = null;
            view.SelectedTabChanged -= PreferencesView_SelectedTabChanged;
            view.AccountSignInRequested -= AccountSignInRequested_Handler;
            view.AccountSignOutRequested -= PreferencesView_AccountSignOutRequested;
            view.NotificationPreferencesChanged -= PreferencesView_NotificationPreferencesChanged;
            view.InputDeviceSelected -= PreferencesView_InputDeviceSelected;
            view.OutputDeviceSelected -= PreferencesView_OutputDeviceSelected;
            view.AudioProfileChanged -= PreferencesView_AudioProfileChanged;
            view.AudioBitrateChanged -= PreferencesView_AudioBitrateChanged;
            view.HiResAudioChanged -= PreferencesView_HiResAudioChanged;
            view.AutoGainControlChanged -= PreferencesView_AutoGainControlChanged;
            view.AudioRoleChanged -= PreferencesView_AudioRoleChanged;
            view.DownlinkAudioModeChanged -= PreferencesView_DownlinkAudioModeChanged;
            view.TransmitModeChanged -= PreferencesView_TransmitModeChanged;
            view.VadThresholdsChanged -= PreferencesView_VadThresholdsChanged;
            view.VadTutorialRequested -= PreferencesView_VadTutorialRequested;
            view.LoopbackModeChanged -= PreferencesView_LoopbackModeChanged;
            view.LoopbackStopRequested -= PreferencesView_LoopbackStopRequested;
            view.LoopbackGainChanged -= PreferencesView_LoopbackGainChanged;
            view.SocialRemoveFriendRequested -= PreferencesView_SocialRemoveFriendRequested;
            view.SocialUnignoreRequested -= PreferencesView_SocialUnignoreRequested;
            view.SocialEditAliasNoteRequested -= PreferencesView_SocialEditAliasNoteRequested;
            view.SocialRemoveEntryRequested -= PreferencesView_SocialRemoveEntryRequested;
            view.AudioRackChanged -= PreferencesView_AudioRackChanged;
            view.AppearancePreferencesChanged -= PreferencesView_AppearancePreferencesChanged;
            view.OpenAudioMixerRequested -= PreferencesView_OpenAudioMixerRequested;
            view.ResetPreferencesRequested -= PreferencesView_ResetPreferencesRequested;
            view.UpdateCheckRequested -= PreferencesView_UpdateCheckRequested;
            view.UpdateDownloadRequested -= PreferencesView_UpdateDownloadRequested;
            view.UpdateApplyRequested -= PreferencesView_UpdateApplyRequested;
            view.UpdateSkipVersionRequested -= PreferencesView_UpdateSkipVersionRequested;
            view.UpdateClearSkippedVersionRequested -= PreferencesView_UpdateClearSkippedVersionRequested;
            view.UpdatePreferencesChanged -= PreferencesView_UpdatePreferencesChanged;
            view.ExportDiagnosticsAsync = null;

            if (ReferenceEquals(_preferencesWindow, window))
            {
                _preferencesWindow = null;
            }

            if (_preferencesHoldsMicPreview)
            {
                _preferencesHoldsMicPreview = false;
                ReleaseLocalMicPreview();
            }

            UpdateAudioMeterTimerState();
        };

        try
        {
            _preferencesWindow = window;
            SyncPreferencesMicPreviewLease(view);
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

            if (_preferencesHoldsMicPreview)
            {
                _preferencesHoldsMicPreview = false;
                ReleaseLocalMicPreview();
            }

            UpdateAudioMeterTimerState();
            ToastBanner.Show(ToastKind.Error, "Preferences error", ex.Message);
        }
    }

    private void SyncPreferencesMicPreviewLease(PreferencesView view)
    {
        bool shouldHold = view.SelectedTab == PreferencesTab.Audio;
        if (shouldHold && !_preferencesHoldsMicPreview)
        {
            _preferencesHoldsMicPreview = true;
            AcquireLocalMicPreview();
        }
        else if (!shouldHold && _preferencesHoldsMicPreview)
        {
            _preferencesHoldsMicPreview = false;
            ReleaseLocalMicPreview();
            view.SetInputLevel(0f);
            view.SetMicPermissionWarning(null);
        }
    }

    private void PreferencesView_SelectedTabChanged(object? sender, PreferencesTab tab)
    {
        if (_isClosed || _preferencesWindow is null)
        {
            return;
        }

        SyncPreferencesMicPreviewLease(_preferencesWindow.View);
    }

    private void PreferencesView_SocialRemoveFriendRequested(object? sender, string userId)
    {
        if (_isClosed)
        {
            return;
        }

        _session.SetFriend(userId, isFriend: false);
    }

    private void PreferencesView_SocialUnignoreRequested(object? sender, string userId)
    {
        if (_isClosed)
        {
            return;
        }

        _session.SetIgnored(userId, isIgnored: false);
    }

    private async void PreferencesView_SocialEditAliasNoteRequested(object? sender, SocialEntry entry)
    {
        if (_isClosed)
        {
            return;
        }

        await OpenSocialEditAliasDialogAsync(
            entry.UserId,
            entry.LastKnownDisplayName,
            preferredXamlRoot: _preferencesWindow?.View.XamlRoot);
    }

    private void PreferencesView_SocialRemoveEntryRequested(object? sender, string userId)
    {
        if (_isClosed)
        {
            return;
        }

        _session.RemoveSocialEntry(userId);
    }

    private void PreferencesView_AudioRackChanged(object? sender, AudioPluginRackState state)
    {
        if (_isClosed)
        {
            return;
        }

        _audioRackState = state.Clone().Normalize();
        try
        {
            _audioRackStore.SaveRack(_audioRackState);
        }
        catch (Exception ex)
        {
            ToastBanner.Show(ToastKind.Error, "Rack save failed", ex.Message);
        }

        _ = _session.SyncAudioPluginRackStateAsync(_audioRackState);
        _audioMixerWindow?.View.SetAudioPluginRackState(_audioRackState);
    }

    private void PreferencesView_AppearancePreferencesChanged(object? sender, AudioAppearancePreferences preferences)
    {
        if (_isClosed)
        {
            return;
        }

        _appearancePrefs = preferences.Normalized();
        try
        {
            _audioRackStore.SaveAppearance(_appearancePrefs);
        }
        catch (Exception ex)
        {
            ToastBanner.Show(ToastKind.Error, "Preferences save failed", ex.Message);
        }

        ApplyThemeMode(_appearancePrefs.ThemeMode);
    }

    private void PreferencesView_OpenAudioMixerRequested(object? sender, EventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        OpenAudioMixerWindow();
    }

    private void UpdateService_StateChanged(object? sender, AppUpdateState state)
    {
        if (_isClosed)
        {
            return;
        }

        DispatcherQueue?.TryEnqueue(() =>
        {
            if (_isClosed)
            {
                return;
            }

            _preferencesWindow?.View.SetUpdateState(state);
            SyncMandatoryUpdateBanner(state);
        });
    }

    private void SyncMandatoryUpdateBanner(AppUpdateState state)
    {
        if (state.IsMandatory && state.HasActionableUpdate && state.Manifest is not null)
        {
            string minVersion = state.Manifest.MinSupportedVersion ?? state.Manifest.Version;
            MandatoryUpdateBannerText.Text = string.Format(
                CultureInfo.CurrentCulture,
                "{0} — {1} ({2} {3}).",
                AppUpdateLocalization.Get("UpdateMandatoryTitle"),
                $"{state.CurrentVersion} → {state.Manifest.Version}",
                AppUpdateLocalization.Get("UpdateMinSupportedLabel"),
                minVersion);
            MandatoryBannerViewUpdateButton.Content = AppUpdateLocalization.Get("UpdateViewUpdateButton");
            UiMotionHelper.AnimateVisibility(
                MandatoryUpdateBanner,
                visible: true,
                UiMotionTokenKind.BannerSlide,
                GetAnimationsEnabled(),
                edge: BannerSlideEdge.Top);
        }
        else
        {
            UiMotionHelper.AnimateVisibility(
                MandatoryUpdateBanner,
                visible: false,
                UiMotionTokenKind.BannerSlide,
                GetAnimationsEnabled(),
                edge: BannerSlideEdge.Top);
        }
    }

    private void MandatoryBannerViewUpdateButton_Click(object sender, RoutedEventArgs e)
    {
        OpenPreferencesWindow(PreferencesTab.About);
    }

    private async Task CheckForUpdatesIfStaleSafeAsync()
    {
        if (_isClosed)
        {
            return;
        }

        try
        {
            AppUpdateState previousState = _updateService.State;
            bool voiceActive = AppUpdateService.IsVoiceCallActive(_session.VoiceState);
            AppUpdateState updateState = await _updateService.CheckForUpdatesIfStaleAsync(voiceActive);
            if (_isClosed || ReferenceEquals(previousState, updateState))
            {
                return;
            }

            if (!AppUpdateService.ShouldPresentUpdatePrompt(updateState, voiceActive) || updateState.Manifest is null)
            {
                return;
            }

            DispatcherQueue?.TryEnqueue(() =>
            {
                if (_isClosed)
                {
                    return;
                }

                SyncMandatoryUpdateBanner(updateState);
                if (updateState.IsMandatory)
                {
                    _ = ShowMandatoryUpdateDialogSafeAsync(updateState);
                }
                else
                {
                    ToastBanner.Show(
                        ToastKind.Info,
                        AppUpdateLocalization.Get("UpdateAvailable"),
                        $"{updateState.CurrentVersion} → {updateState.Manifest.Version}");
                }
            });
        }
        catch
        {
            // Never crash startup or resume flows on background update check failures.
        }
    }

    private async Task ShowMandatoryUpdateDialogSafeAsync(AppUpdateState state)
    {
        if (_isClosed
            || _isDialogOpen
            || RootGrid.XamlRoot is null
            || !state.IsMandatory
            || state.Manifest is null)
        {
            return;
        }

        if (string.Equals(_lastPromptedMandatoryVersion, state.Manifest.Version, StringComparison.Ordinal))
        {
            return;
        }

        _lastPromptedMandatoryVersion = state.Manifest.Version;
        _isDialogOpen = true;
        try
        {
            bool voiceActive = AppUpdateService.IsVoiceCallActive(_session.VoiceState);
            string minVersion = state.Manifest.MinSupportedVersion ?? state.Manifest.Version;
            var body = new StackPanel { Spacing = 10, MaxWidth = 420 };
            body.Children.Add(new TextBlock
            {
                Text = $"{state.CurrentVersion} → {state.Manifest.Version}",
                FontFamily = new FontFamily("Consolas"),
                FontSize = 13,
                FontWeight = FontWeights.SemiBold,
            });
            body.Children.Add(new TextBlock
            {
                Text = $"{AppUpdateLocalization.Get("UpdateMandatoryBodyPrefix")} ({minVersion}). {AppUpdateLocalization.Get("UpdateMandatoryBodySuffix")}",
                TextWrapping = TextWrapping.Wrap,
                FontSize = 12,
            });

            if (voiceActive)
            {
                body.Children.Add(new TextBlock
                {
                    Text = AppUpdateLocalization.Get("UpdateActiveCallMandatoryNote"),
                    TextWrapping = TextWrapping.Wrap,
                    FontSize = 12,
                    Foreground = NeoMumbleThemeHelper.CreateBrush(NeoMumbleThemeHelper.GetSemanticOrange(RootGrid.ActualTheme)),
                });
            }

            var mandatoryDialog = new ContentDialog
            {
                XamlRoot = RootGrid.XamlRoot,
                Title = AppUpdateLocalization.Get("UpdateMandatoryTitle"),
                Content = body,
                PrimaryButtonText = AppUpdateLocalization.Get("UpdateDownloadButton"),
                CloseButtonText = voiceActive
                    ? AppUpdateLocalization.Get("UpdateRemindAfterCallButton")
                    : AppUpdateLocalization.Get("UpdateCloseButton"),
                DefaultButton = ContentDialogButton.Primary,
            };

            ContentDialogResult choice = await mandatoryDialog.ShowAsync();
            if (choice == ContentDialogResult.Primary && !_isClosed)
            {
                OpenPreferencesWindow(PreferencesTab.About);
                _ = _updateService.DownloadAndStageUpdateAsync(
                    AppUpdateService.IsVoiceCallActive(_session.VoiceState));
            }
        }
        catch (Exception ex)
        {
            LogDiagnosticException("ShowMandatoryUpdateDialogSafeAsync", ex);
        }
        finally
        {
            _isDialogOpen = false;
        }
    }

    private async Task ShowSafeModeRecoveryDialogAsync()
    {
        if (_isClosed || _isDialogOpen || RootGrid.XamlRoot is null)
        {
            return;
        }

        _isDialogOpen = true;
        try
        {
            var recoveryDialog = new SafeModeRecoveryDialog(
                snapshot: _initialCrashGuardSnapshot,
                crashLogWriter: CrashLogWriter.Shared,
                audioRackActive: _audioRackState.ActiveSlotCount > 0,
                exportDiagnosticsAsync: () => ExportRedactedDiagnosticsAsync(WindowNative.GetWindowHandle(this)),
                checkForUpdatesAsync: async () =>
                {
                    bool voiceActive = AppUpdateService.IsVoiceCallActive(_session.VoiceState);
                    AppUpdateState checkResult = await _updateService.CheckForUpdatesAsync(manual: true, isVoiceActive: voiceActive);
                    if (checkResult.Manifest is not null && checkResult.Kind == UpdateStateKind.UpdateAvailable)
                    {
                        string label = checkResult.IsMandatory
                            ? AppUpdateLocalization.Get("UpdateRequired")
                            : AppUpdateLocalization.Get("UpdateAvailable");
                        return $"{label}: {checkResult.CurrentVersion} → {checkResult.Manifest.Version}";
                    }

                    if (checkResult.Kind == UpdateStateKind.UpToDate)
                    {
                        return $"{AppUpdateLocalization.Get("UpdateUpToDate")} ({checkResult.CurrentVersion})";
                    }

                    return DiagnosticRedactor.DoubleRedact(checkResult.ErrorMessage ?? AppUpdateLocalization.Get("UpdateFailed"));
                })
            {
                XamlRoot = RootGrid.XamlRoot,
            };

            await recoveryDialog.ShowAsync();
            if (_isClosed)
            {
                return;
            }

            if (recoveryDialog.Choice == SafeModeRecoveryChoice.StartInSafeMode)
            {
                _crashGuard.MarkSafeModeEntered();
                _audioRackState.SafeModeEnabled = true;
                try
                {
                    _audioRackStore.SaveRack(_audioRackState);
                }
                catch (Exception saveEx)
                {
                    LogDiagnosticException("SafeModeSaveRack", saveEx);
                }

                _preferencesWindow?.View.SetAudioRackState(_audioRackState);
                _ = _session.SyncAudioPluginRackStateAsync(_audioRackState);
                _audioMixerWindow?.View.SetAudioPluginRackState(_audioRackState);
                ToastBanner.Show(
                    ToastKind.Info,
                    AppUpdateLocalization.Get("SafeModeBadge"),
                    AppUpdateLocalization.Get("SafeModeExplanation"));
            }
            else
            {
                _crashGuard.AcknowledgeAndResetForNormalLaunch();
                _stabilityTimer?.Start();
            }
        }
        catch (Exception ex)
        {
            LogDiagnosticException("ShowSafeModeRecoveryDialogAsync", ex);
            _crashGuard.AcknowledgeAndResetForNormalLaunch();
            _stabilityTimer?.Start();
        }
        finally
        {
            _isDialogOpen = false;
        }
    }

    private DiagnosticBundleRequest BuildDiagnosticBundleRequest()
    {
        StartupCrashGuardSnapshot guard = _crashGuard.CurrentSnapshot;
        DiagnosticClientStatusSnapshot clientStatus = DiagnosticClientStatusSnapshot.FromMcpSnapshot(
            MumboClientMcpBridge.BuildSanitizedSnapshot(_session, platform: "windows"));
        return new DiagnosticBundleRequest(
            AppVersion: _appVersionDisplay,
            SafeModeActive: guard.SafeModeActive || _audioRackState.SafeModeEnabled,
            CrashLoopCount: guard.ConsecutiveUncleanExits,
            UpdateChannel: _updateService.Preferences.Channel.ToWireString(),
            LastUpdateCheckAtUtc: _updateService.Preferences.LastCheckedAtUtc,
            UpdateStateSummary: _updateService.GetRedactedUpdateStateSummary(),
            CrashBreadcrumb: CrashLogWriter.Shared.TryReadLastCrashBreadcrumb(),
            CrashLogEntries: CrashLogWriter.Shared.ReadRedactedTailLines(),
            ClientStatus: clientStatus);
    }

    private Task<DiagnosticExportResult> ExportRedactedDiagnosticsAsync(nint windowHandle) =>
        DiagnosticExportHelper.ExportAsync(BuildDiagnosticBundleRequest(), windowHandle);

    private async void PreferencesView_UpdateCheckRequested(object? sender, EventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        bool voiceActive = AppUpdateService.IsVoiceCallActive(_session.VoiceState);
        await _updateService.CheckForUpdatesAsync(manual: true, isVoiceActive: voiceActive);
    }

    private async void PreferencesView_UpdateDownloadRequested(object? sender, EventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        bool voiceActive = AppUpdateService.IsVoiceCallActive(_session.VoiceState);
        await _updateService.DownloadAndStageUpdateAsync(isVoiceActive: voiceActive);
    }

    private async void PreferencesView_UpdateApplyRequested(object? sender, bool userConfirmedInterruptingCall)
    {
        if (_isClosed)
        {
            return;
        }

        bool voiceActive = AppUpdateService.IsVoiceCallActive(_session.VoiceState);
        try
        {
            await _updateService.ApplyPreparedUpdateAsync(voiceActive, userConfirmedInterruptingCall);
            Close();
        }
        catch (AppUpdateException ex)
        {
            ToastBanner.Show(ToastKind.Error, AppUpdateLocalization.Get("UpdateFailed"), ex.Message);
        }
    }

    private void PreferencesView_UpdateSkipVersionRequested(object? sender, string version)
    {
        if (_isClosed)
        {
            return;
        }

        try
        {
            _updateService.SkipVersion(version);
            _preferencesWindow?.View.SetUpdatePreferences(_updateService.Preferences);
        }
        catch (AppUpdateException ex)
        {
            ToastBanner.Show(ToastKind.Error, AppUpdateLocalization.Get("UpdateFailed"), ex.Message);
        }
    }

    private void PreferencesView_UpdateClearSkippedVersionRequested(object? sender, EventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        _updateService.ClearSkippedVersion();
        _preferencesWindow?.View.SetUpdatePreferences(_updateService.Preferences);
    }

    private void PreferencesView_UpdatePreferencesChanged(object? sender, AppUpdatePreferences preferences)
    {
        if (_isClosed)
        {
            return;
        }

        try
        {
            _updateService.UpdatePreferences(preferences);
            _preferencesWindow?.View.SetUpdatePreferences(_updateService.Preferences);
        }
        catch (AppUpdateException ex)
        {
            ToastBanner.Show(ToastKind.Error, AppUpdateLocalization.Get("UpdateFailed"), ex.Message);
        }
    }

    private void PreferencesView_ResetPreferencesRequested(object? sender, EventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        // The microphone calibration itself is kept, so the setup hint must not come back.
        _appearancePrefs = AudioAppearancePreferences.CreateDefault() with
        {
            VadOnboardingCompleted = _appearancePrefs.VadOnboardingCompleted,
        };
        _audioRackState = AudioPluginRackState.CreateDefault();

        try
        {
            _audioRackStore.SaveAppearance(_appearancePrefs);
            _audioRackStore.SaveRack(_audioRackState);
        }
        catch (Exception ex)
        {
            ToastBanner.Show(ToastKind.Error, "Reset failed", ex.Message);
            return;
        }

        ApplyThemeMode(_appearancePrefs.ThemeMode);
        _preferencesWindow?.View.SetAppearancePreferences(_appearancePrefs);
        _preferencesWindow?.View.SetAudioRackState(_audioRackState);
        _ = _session.SyncAudioPluginRackStateAsync(_audioRackState);
        _audioMixerWindow?.View.SetAudioPluginRackState(_audioRackState);
        ToastBanner.Show(ToastKind.Info, "Preferences reset", "Appearance, advanced, and DSP rack settings restored to defaults.");
    }

    private void ApplyThemeMode(AppThemeMode mode)
    {
        ElementTheme elementTheme = mode switch
        {
            AppThemeMode.Light => ElementTheme.Light,
            AppThemeMode.Dark => ElementTheme.Dark,
            _ => ElementTheme.Default,
        };

        RootGrid.RequestedTheme = elementTheme;
        if (_preferencesWindow is not null)
        {
            ApplyThemeToWindow(_preferencesWindow, mode);
        }

        if (_audioMixerWindow is not null)
        {
            ApplyThemeToWindow(_audioMixerWindow, mode);
        }

    }

    private static void ApplyThemeToWindow(Window window, AppThemeMode mode)
    {
        if (window.Content is FrameworkElement root)
        {
            root.RequestedTheme = mode switch
            {
                AppThemeMode.Light => ElementTheme.Light,
                AppThemeMode.Dark => ElementTheme.Dark,
                _ => ElementTheme.Default,
            };
        }
    }

    private async void PreferencesView_LoopbackModeChanged(object? sender, LoopbackMode mode)
    {
        if (_isClosed)
        {
            return;
        }

        try
        {
            await _session.SetLoopbackModeAsync(mode);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Loopback failed", ex.Message);
            }
        }
    }

    private async void PreferencesView_LoopbackStopRequested(object? sender, EventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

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

    private async void PreferencesView_LoopbackGainChanged(object? sender, double gain)
    {
        if (_isClosed)
        {
            return;
        }

        try
        {
            await _session.SetLoopbackGainAsync(gain);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Loopback gain failed", ex.Message);
            }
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

    private async void PreferencesView_AudioProfileChanged(object? sender, AudioQualityProfile profile)
    {
        if (_isClosed)
        {
            return;
        }

        try
        {
            await _session.SetAudioQualityProfileAsync(profile);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                _preferencesWindow?.View.SetAudioQuality(
                    _session.AudioBitrateBps,
                    _session.HiResAudioEnabled,
                    _session.AutoGainControlEnabled,
                    _session.AudioQualityProfile);
                ToastBanner.Show(ToastKind.Error, "Audio profile update failed", ex.Message);
            }
        }
    }

    private async void PreferencesView_AudioBitrateChanged(object? sender, uint bitrateBps)
    {
        if (_isClosed)
        {
            return;
        }

        try
        {
            await _session.SetAudioBitrateBpsAsync(bitrateBps);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                _preferencesWindow?.View.SetAudioQuality(
                    _session.AudioBitrateBps,
                    _session.HiResAudioEnabled,
                    _session.AutoGainControlEnabled,
                    _session.AudioQualityProfile);
                ToastBanner.Show(ToastKind.Error, "Bitrate update failed", ex.Message);
            }
        }
    }

    private async void PreferencesView_HiResAudioChanged(object? sender, bool enabled)
    {
        if (_isClosed)
        {
            return;
        }

        try
        {
            await _session.SetHiResAudioEnabledAsync(enabled);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                _preferencesWindow?.View.SetAudioQuality(
                    _session.AudioBitrateBps,
                    _session.HiResAudioEnabled,
                    _session.AutoGainControlEnabled,
                    _session.AudioQualityProfile);
                ToastBanner.Show(ToastKind.Error, "Hi-Res Audio toggle failed", ex.Message);
            }
        }
    }

    private async void PreferencesView_AutoGainControlChanged(object? sender, bool enabled)
    {
        if (_isClosed)
        {
            return;
        }

        try
        {
            await _session.SetAutoGainControlEnabledAsync(enabled);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                _preferencesWindow?.View.SetAudioQuality(
                    _session.AudioBitrateBps,
                    _session.HiResAudioEnabled,
                    _session.AutoGainControlEnabled,
                    _session.AudioQualityProfile);
                ToastBanner.Show(ToastKind.Error, "AGC toggle failed", ex.Message);
            }
        }
    }

    private async void PreferencesView_AudioRoleChanged(object? sender, AudioRole role)
    {
        if (_isClosed)
        {
            return;
        }

        try
        {
            await _session.SetAudioRoleAsync(role);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                _preferencesWindow?.View.SetAudioRoleState(
                    _session.AudioRole,
                    _session.AudioRoleStatus,
                    _session.IsConnected);
                ToastBanner.Show(ToastKind.Error, "Audio role update failed", ex.Message);
            }
        }
    }

    private async void PreferencesView_DownlinkAudioModeChanged(object? sender, DownlinkAudioMode mode)
    {
        if (_isClosed)
        {
            return;
        }

        try
        {
            await _session.SetDownlinkAudioModeAsync(mode);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Downlink audio mode update failed", ex.Message);
            }
        }
        finally
        {
            if (!_isClosed)
            {
                _preferencesWindow?.View.SetDownlinkAudioState(
                    _session.PreferredDownlinkAudioMode,
                    _session.DownlinkAudioStatus,
                    _session.IsConnected,
                    _session.VoiceState != VoiceConnectionState.Disconnected,
                    _session.ServerSupportsAudioMix,
                    _session.ActiveChannel?.E2eeEnabled == true || _session.E2eeStatus.Enabled);
                SyncMixerDownlinkAudioContext();
            }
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

    private void OpenAudioMixerWindow(string? focusParticipantIdentity = null)
    {
        if (_isClosed)
        {
            return;
        }

        if (_audioMixerWindow is not null)
        {
            _audioMixerWindow.View.SetRemoteUsers(_session.Participants);
            if (!string.IsNullOrWhiteSpace(focusParticipantIdentity))
            {
                _audioMixerWindow.View.SelectTrack(focusParticipantIdentity);
            }

            _audioMixerWindow.Activate();
            return;
        }

        var window = new AudioMixerWindow();
        AudioMixerView view = window.View;
        view.ShowsBackButton = false;
        view.SetAudioPluginRackState(_audioRackState);
        view.SetAudioMixContext(
            preferredMode: _session.PreferredDownlinkAudioMode,
            status: _session.DownlinkAudioStatus,
            isConnectedToServer: _session.IsConnected,
            isInVoiceChannel: _session.VoiceState != VoiceConnectionState.Disconnected,
            serverSupportsAudioMix: _session.ServerSupportsAudioMix,
            isE2eeChannel: _session.ActiveChannel?.E2eeEnabled == true || _session.E2eeStatus.Enabled,
            isManualSplitLookup: _session.IsParticipantManualSplit);
        view.SetRemoteUsers(_session.Participants);
        view.SetAudioMonitorStatus(_session.VoiceState == VoiceConnectionState.Connected, _localMicPreviewLeaseCount > 0);
        ApplyThemeToWindow(window, _appearancePrefs.ThemeMode);
        if (!string.IsNullOrWhiteSpace(focusParticipantIdentity))
        {
            view.SelectTrack(focusParticipantIdentity);
        }

        view.TrackChanged += MixerView_TrackChanged;
        view.ResetRequested += MixerView_ResetRequested;
        view.PresetChanged += MixerView_PresetChanged;
        view.EditRackRequested += MixerView_EditRackRequested;
        view.RemoteManualSplitChanged += MixerView_RemoteManualSplitChanged;
        view.SwitchToServerMixedRequested += MixerView_SwitchToServerMixedRequested;
        view.AudioRackChanged += MixerView_AudioRackChanged;

        window.Closed += (_, _) =>
        {
            view.TrackChanged -= MixerView_TrackChanged;
            view.ResetRequested -= MixerView_ResetRequested;
            view.PresetChanged -= MixerView_PresetChanged;
            view.EditRackRequested -= MixerView_EditRackRequested;
            view.RemoteManualSplitChanged -= MixerView_RemoteManualSplitChanged;
            view.SwitchToServerMixedRequested -= MixerView_SwitchToServerMixedRequested;
            view.AudioRackChanged -= MixerView_AudioRackChanged;

            if (ReferenceEquals(_audioMixerWindow, window))
            {
                _audioMixerWindow = null;
            }

            if (_mixerHoldsMicPreview)
            {
                _mixerHoldsMicPreview = false;
                ReleaseLocalMicPreview();
            }

            UpdateToolbarState(_session.IsConnected);
            UpdateAudioMeterTimerState();
        };

        try
        {
            _audioMixerWindow = window;
            if (!_mixerHoldsMicPreview)
            {
                _mixerHoldsMicPreview = true;
                AcquireLocalMicPreview();
            }

            UpdateToolbarState(_session.IsConnected);
            UpdateAudioMeterTimerState();
            window.Activate();
        }
        catch (Exception ex)
        {
            if (ReferenceEquals(_audioMixerWindow, window))
            {
                _audioMixerWindow = null;
            }

            if (_mixerHoldsMicPreview)
            {
                _mixerHoldsMicPreview = false;
                ReleaseLocalMicPreview();
            }

            UpdateToolbarState(_session.IsConnected);
            UpdateAudioMeterTimerState();
            ToastBanner.Show(ToastKind.Error, "Audio Mixer error", ex.Message);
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

    private void MixerView_EditRackRequested(object? sender, EventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        OpenPreferencesWindow(PreferencesTab.Rack);
    }

    private async void MixerView_RemoteManualSplitChanged(object? sender, UserManualSplitChangedEventArgs e)
    {
        if (_isClosed || string.IsNullOrWhiteSpace(e.ParticipantIdentity))
        {
            return;
        }

        try
        {
            await _session.SetParticipantManualSplitAsync(e.ParticipantIdentity, e.IsManualSplit);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Audio routing update failed", ex.Message);
            }
        }
        finally
        {
            if (!_isClosed)
            {
                SyncMixerDownlinkAudioContext();
            }
        }
    }

    private async void MixerView_SwitchToServerMixedRequested(object? sender, EventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        try
        {
            await _session.SetDownlinkAudioModeAsync(DownlinkAudioMode.Mixed);
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                ToastBanner.Show(ToastKind.Error, "Downlink mode switch failed", ex.Message);
            }
        }
        finally
        {
            if (!_isClosed)
            {
                SyncMixerDownlinkAudioContext();
            }
        }
    }

    private void MixerView_AudioRackChanged(object? sender, AudioPluginRackState state)
    {
        if (_isClosed)
        {
            return;
        }

        _audioRackState = state.Clone().Normalize();
        try
        {
            _audioRackStore.SaveRack(_audioRackState);
        }
        catch (Exception ex)
        {
            ToastBanner.Show(ToastKind.Error, "Rack save failed", ex.Message);
        }

        _ = _session.SyncAudioPluginRackStateAsync(_audioRackState);
        _preferencesWindow?.View.SetAudioRackState(_audioRackState);
        SyncMixerDownlinkAudioContext();
    }

    private void MixerView_PresetChanged(object? sender, string presetName)
    {
        if (_isClosed)
        {
            return;
        }

        if (!_audioRackState.ApplyPreset(presetName))
        {
            return;
        }

        try
        {
            _audioRackStore.SaveRack(_audioRackState);
        }
        catch (Exception ex)
        {
            ToastBanner.Show(ToastKind.Error, "Preset save failed", ex.Message);
        }

        _preferencesWindow?.View.SetAudioRackState(_audioRackState);
        _ = _session.SyncAudioPluginRackStateAsync(_audioRackState);
        _audioMixerWindow?.View.SetAudioPluginRackState(_audioRackState);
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

    private void MarkVadOnboardingCompleted()
    {
        if (_appearancePrefs.VadOnboardingCompleted)
        {
            return;
        }

        _appearancePrefs = _appearancePrefs with { VadOnboardingCompleted = true };
        WelcomeView.SetMicrophoneCalibrated(true);
        _preferencesWindow?.View.SetAppearancePreferences(_appearancePrefs);
        _audioRackStore.SaveAppearance(_appearancePrefs);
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
                AcquireLocalMicPreview();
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
                MarkVadOnboardingCompleted();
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
                ReleaseLocalMicPreview();
            }

            UpdateAudioMeterTimerState();
        }
    }

    private static void LogDiagnosticException(string context, Exception ex)
    {
        CrashLogWriter.Shared.TryWriteException(context, ex);
    }

    private static string FormatExceptionToastMessage(Exception ex)
    {
        string tag = string.Create(CultureInfo.InvariantCulture, $"[{ex.GetType().Name} 0x{ex.HResult:X8}]");
        string message = ex.Message?.Trim() ?? string.Empty;
        return string.IsNullOrEmpty(message) ? tag : $"{tag} {message}";
    }

    private async Task ShowCreateChannelDialogAsync(string parentId)
    {
        if (_session.IsAdminAuthenticated && _session.AdminMediaNodes.Count == 0)
        {
            try
            {
                await _session.RefreshMediaNodesAsync();
            }
            catch
            {
                // Best-effort node list fetch; allow channel creation with default routing.
            }
        }

        var nameBox = new TextBox { Header = "Channel name", PlaceholderText = "General" };
        var descBox = new TextBox { Header = "Description", PlaceholderText = "Optional description" };
        var maxUsersBox = new TextBox { Header = "Max users (0 = unlimited)", PlaceholderText = "0" };
        var panel = new StackPanel { Spacing = 8 };
        panel.Children.Add(nameBox);
        panel.Children.Add(descBox);
        panel.Children.Add(maxUsersBox);

        ComboBox? voiceNodeBox = null;
        ComboBox? streamNodeBox = null;
        if (_session.IsAdminAuthenticated && _session.AdminMediaNodes.Count > 0)
        {
            voiceNodeBox = new ComboBox { Header = "Voice Node", HorizontalAlignment = HorizontalAlignment.Stretch };
            voiceNodeBox.Items.Add(new ComboBoxItem { Content = "Default Node", Tag = string.Empty });
            streamNodeBox = new ComboBox { Header = "Live-Stream Node", HorizontalAlignment = HorizontalAlignment.Stretch };
            streamNodeBox.Items.Add(new ComboBoxItem { Content = "Default Node", Tag = string.Empty });

            foreach (MediaNode node in _session.AdminMediaNodes.Where(n => n.Enabled))
            {
                if (node.SupportsVoice)
                {
                    voiceNodeBox.Items.Add(new ComboBoxItem { Content = node.DisplayLabel, Tag = node.Id });
                }

                if (node.SupportsStream)
                {
                    streamNodeBox.Items.Add(new ComboBoxItem { Content = node.DisplayLabel, Tag = node.Id });
                }
            }

            voiceNodeBox.SelectedIndex = 0;
            streamNodeBox.SelectedIndex = 0;
            panel.Children.Add(voiceNodeBox);
            panel.Children.Add(streamNodeBox);
        }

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
        string? selectedVoiceNodeId = voiceNodeBox?.SelectedItem is ComboBoxItem { Tag: string vTag } && !string.IsNullOrWhiteSpace(vTag)
            ? vTag.Trim()
            : null;
        string? selectedStreamNodeId = streamNodeBox?.SelectedItem is ComboBoxItem { Tag: string sTag } && !string.IsNullOrWhiteSpace(sTag)
            ? sTag.Trim()
            : null;
        try
        {
            await _session.CreateChannelAsync(new CreateChannelRequest(
                ParentId: parentId,
                Name: nameBox.Text.Trim(),
                Description: descBox.Text.Trim(),
                MaxUsers: maxUsers,
                VoiceNodeId: selectedVoiceNodeId,
                StreamNodeId: selectedStreamNodeId));
        }
        catch
        {
            // Error toast is already surfaced by MumboSessionStore.
        }
    }

    private void ForceReleaseLocalMicPreview()
    {
        _preferencesHoldsMicPreview = false;
        _mixerHoldsMicPreview = false;
        while (_localMicPreviewLeaseCount > 0)
        {
            ReleaseLocalMicPreview();
        }
        _audioMixerWindow?.View.SetMicPermissionWarning(null);
        _audioMixerWindow?.View.UpdateTrackLevel(AudioMixerView.InputTrackKey, 0f);
        UpdateAudioMeterTimerState();
    }

    private async Task RefreshChannelReadCursorsSafeAsync(string channelId)
    {
        try
        {
            await _session.RefreshChannelReadCursorsAsync(channelId);
        }
        catch
        {
            // Best-effort read-cursor hydration on join transition.
        }
    }

    private async Task JoinChannelSafeAsync(string channelId)
    {
        try
        {
            ForceReleaseLocalMicPreview();
            await _session.JoinChannelAsync(channelId);
        }
        catch (MumboApiException ex)
            when (ChannelPasswordPromptValidator.IsPasswordChallengeError((int)ex.StatusCode, ex.ErrorCode))
        {
            Channel? channel = _session.Channels
                .FirstOrDefault(c => string.Equals(c.Id, channelId, StringComparison.Ordinal));
            if (channel is not null && !_isClosed)
            {
                string message = ChannelPasswordPromptValidator.FormatChallengeMessage(
                    (int)ex.StatusCode,
                    ex.ErrorCode,
                    channel.Name);
                string? password = await ShowChannelPasswordPromptAsync(channel, message);
                // Clear transient password immediately; server join-token password field is not yet supported in JoinTokenRequest.
                if (password is not null)
                {
                    password = null;
                    ToastBanner.Show(
                        ToastKind.Info,
                        "Password join pending",
                        "Password prompt submitted; server join-token password support is pending on Windows.");
                }
            }
        }
        catch
        {
            // Error toast is already surfaced by MumboSessionStore.
        }
    }

    /// <summary>
    /// Displays <see cref="ChannelPasswordPromptDialog"/> for a password-protected channel.
    /// Returns the transient password once if submitted, or <see langword="null"/> if cancelled.
    /// </summary>
    internal async Task<string?> ShowChannelPasswordPromptAsync(
        Channel channel,
        string? errorMessage = null,
        string primaryButtonText = "Join",
        string? subtitle = null)
    {
        if (_isClosed || _isDialogOpen || RootGrid.XamlRoot is null)
        {
            return null;
        }

        var prompt = new ChannelPasswordPromptDialog(
            channelName: channel.Name,
            errorMessage: errorMessage,
            primaryButtonText: primaryButtonText,
            subtitle: subtitle);
        _ = await ShowDialogSafeAsync(prompt);
        return prompt.TakeSubmittedPassword();
    }

    private void RootGrid_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (!_session.IsConnected || SidebarPane.Visibility != Visibility.Visible)
        {
            return;
        }

        if (e.Key != global::Windows.System.VirtualKey.F)
        {
            return;
        }

        static bool IsDown(global::Windows.System.VirtualKey key) =>
            (InputKeyboardSource.GetKeyStateForCurrentThread(key) & global::Windows.UI.Core.CoreVirtualKeyStates.Down) ==
            global::Windows.UI.Core.CoreVirtualKeyStates.Down;

        bool ctrlDown = IsDown(global::Windows.System.VirtualKey.Control);
        bool altOrWinDown = IsDown(global::Windows.System.VirtualKey.Menu)
            || IsDown(global::Windows.System.VirtualKey.LeftWindows)
            || IsDown(global::Windows.System.VirtualKey.RightWindows);

        if (ctrlDown && !altOrWinDown)
        {
            ChannelTreePane.ShowAndFocusSearch();
            e.Handled = true;
        }
    }

    private async void ChannelTreePane_ParticipantMoveRequested(object? sender, ParticipantMoveRequestEventArgs e)
    {
        await MoveParticipantWithPasswordFlowAsync(
            e.SourceChannelId,
            e.TargetChannelId,
            e.Identity,
            e.DisplayName);
    }

    private async void ChannelTreePane_ParticipantMovePickerRequested(object? sender, ParticipantMovePickerRequestEventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        IReadOnlyList<Channel> channels = _session.Channels;
        if (channels.Count < 2)
        {
            return;
        }

        var searchBox = new TextBox
        {
            PlaceholderText = "Filter channels",
            CornerRadius = new CornerRadius(14),
            Margin = new Thickness(0, 0, 0, 8),
        };
        AutomationProperties.SetName(searchBox, "Filter destination channels");

        var listView = new ListView
        {
            Height = 280,
            SelectionMode = ListViewSelectionMode.Single,
        };

        void PopulateList(string filter)
        {
            listView.Items.Clear();
            string q = filter.Trim();
            foreach (Channel ch in channels)
            {
                if (q.Length > 0 && !ch.Name.Contains(q, StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }

                bool isCurrent = string.Equals(ch.Id, e.SourceChannelId, StringComparison.Ordinal);
                bool canMove = !isCurrent && _session.CanMoveParticipant(e.SourceChannelId, ch.Id, e.Participant);
                var label = new StackPanel { Orientation = Orientation.Vertical, Spacing = 1 };
                label.Children.Add(new TextBlock
                {
                    Text = $"# {ch.Name}",
                    FontWeight = FontWeights.Medium,
                    Opacity = canMove ? 1.0 : 0.45,
                });
                if (isCurrent)
                {
                    label.Children.Add(new TextBlock
                    {
                        Text = "Current channel",
                        FontSize = 11,
                        Opacity = 0.6,
                    });
                }
                else if (!canMove)
                {
                    label.Children.Add(new TextBlock
                    {
                        Text = "Move permission required",
                        FontSize = 11,
                        Opacity = 0.6,
                    });
                }

                var item = new ListViewItem
                {
                    Content = label,
                    Tag = ch.Id,
                    IsEnabled = canMove,
                };
                listView.Items.Add(item);
            }
        }

        PopulateList(string.Empty);
        searchBox.TextChanged += (_, _) => PopulateList(searchBox.Text ?? string.Empty);

        var body = new StackPanel { Spacing = 4, MinWidth = 320 };
        body.Children.Add(searchBox);
        body.Children.Add(listView);

        var dialog = new ContentDialog
        {
            Title = $"Move {e.Participant.DisplayName}",
            Content = body,
            PrimaryButtonText = "Move",
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Primary,
            IsPrimaryButtonEnabled = false,
            XamlRoot = RootGrid.XamlRoot,
        };

        listView.SelectionChanged += (_, _) =>
        {
            dialog.IsPrimaryButtonEnabled = listView.SelectedItem is ListViewItem { IsEnabled: true, Tag: string };
        };

        if (await ShowDialogSafeAsync(dialog) == ContentDialogResult.Primary
            && listView.SelectedItem is ListViewItem { Tag: string targetChannelId })
        {
            await MoveParticipantWithPasswordFlowAsync(
                e.SourceChannelId,
                targetChannelId,
                e.Participant.Identity,
                e.Participant.DisplayName);
        }
    }

    private async Task MoveParticipantWithPasswordFlowAsync(
        string sourceChannelId,
        string targetChannelId,
        string identity,
        string displayName)
    {
        string? password = null;
        while (!_isClosed)
        {
            ParticipantMoveResult result = await _session.MoveParticipantAsync(
                sourceChannelId,
                targetChannelId,
                identity,
                password: password);
            password = null;

            if (result.Succeeded || !result.RequiresPassword)
            {
                return;
            }

            Channel? targetChannel = _session.Channels
                .FirstOrDefault(c => string.Equals(c.Id, targetChannelId, StringComparison.Ordinal));
            string targetName = targetChannel?.Name ?? targetChannelId;
            string promptMessage = result.IsInvalidPassword
                ? ChannelPasswordPromptValidator.FormatChallengeMessage(403, "invalid_channel_password", targetName)
                : $"Enter the password for \"{targetName}\" to move {displayName}.";
            var prompt = new ChannelPasswordPromptDialog(
                channelName: targetName,
                errorMessage: result.IsInvalidPassword ? promptMessage : null,
                primaryButtonText: "Move",
                subtitle: $"Enter the password for \"{targetName}\" to move {displayName}.");
            _ = await ShowDialogSafeAsync(prompt);
            password = prompt.TakeSubmittedPassword();
            if (string.IsNullOrEmpty(password))
            {
                return;
            }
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
