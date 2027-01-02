using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;

[assembly: InternalsVisibleTo("Mumbo.Core.Tests")]

namespace Mumbo.Core.Services;

/// <summary>
/// Immutable upload conversation target ensuring image attachments are bound strictly
/// to either a single channel (<c>channel_id</c>) or a single direct-message peer
/// (<c>recipient_identity</c>), never both.
/// </summary>
public readonly record struct AttachmentUploadTarget
{
    public bool IsDirect { get; }
    public string? ChannelId { get; }
    public string? RecipientIdentity { get; }

    public bool IsValid =>
        IsDirect
            ? !string.IsNullOrWhiteSpace(RecipientIdentity) && ChannelId is null
            : !string.IsNullOrWhiteSpace(ChannelId) && RecipientIdentity is null;

    private AttachmentUploadTarget(bool isDirect, string? channelId, string? recipientIdentity)
    {
        IsDirect = isDirect;
        ChannelId = channelId;
        RecipientIdentity = recipientIdentity;
    }

    public static AttachmentUploadTarget ForChannel(string channelId)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        return new AttachmentUploadTarget(isDirect: false, channelId: channelId.Trim(), recipientIdentity: null);
    }

    public static AttachmentUploadTarget ForDirect(string recipientIdentity)
    {
        if (string.IsNullOrWhiteSpace(recipientIdentity))
        {
            throw new ArgumentException("Recipient identity must not be empty.", nameof(recipientIdentity));
        }

        return new AttachmentUploadTarget(isDirect: true, channelId: null, recipientIdentity: recipientIdentity.Trim());
    }

    public bool Matches(AttachmentUploadTarget other) =>
        IsDirect == other.IsDirect
        && string.Equals(ChannelId, other.ChannelId, StringComparison.Ordinal)
        && string.Equals(RecipientIdentity, other.RecipientIdentity, StringComparison.Ordinal);

    public override string ToString() => IsDirect ? "Direct" : "Channel";
}

/// <summary>
/// Persistence abstraction for saved server bookmarks.
/// </summary>
public interface IBookmarkStore
{
    IReadOnlyList<ServerBookmark> Load();

    void Save(IReadOnlyList<ServerBookmark> bookmarks);
}

/// <summary>
/// Persistence abstraction for preferred audio input/output device IDs.
/// </summary>
public interface IAudioDevicePreferenceStore
{
    AudioDevicePreferences Load();

    void Save(AudioDevicePreferences preferences);
}

/// <summary>
/// Platform-specific audio device enumeration fallback (for example, WinRT
/// <c>Windows.Devices.Enumeration</c>) used when native voice transport enumeration
/// returns empty lists or fails.
/// </summary>
public interface IAudioDeviceEnumerator
{
    /// <summary>Raised when OS audio capture or render endpoints change.</summary>
    event EventHandler? DevicesChanged;

    /// <summary>Asynchronously enumerates available OS audio input and output devices.</summary>
    Task<AudioDeviceList> EnumerateDevicesAsync(CancellationToken cancellationToken = default);

    /// <summary>Updates the preferred desktop audio role used when resolving default endpoints.</summary>
    void SetPreferredAudioRole(AudioRole role) { }

    /// <summary>Enumerates OS audio devices using the specified default-endpoint role preference.</summary>
    Task<AudioDeviceList> EnumerateDevicesAsync(
        AudioRole audioRole,
        CancellationToken cancellationToken = default)
    {
        SetPreferredAudioRole(audioRole);
        return EnumerateDevicesAsync(cancellationToken);
    }

    /// <summary>Resolves the normalized OS default capture endpoint ID for <paramref name="role"/>, if available.</summary>
    string? ResolveDefaultInputDeviceId(AudioRole role) => null;

    /// <summary>Resolves the normalized OS default render endpoint ID for <paramref name="role"/>, if available.</summary>
    string? ResolveDefaultOutputDeviceId(AudioRole role) => null;
}

/// <summary>
/// Stateful session coordinator shared by WinUI 3 views and unit tests.
/// Uses <see cref="MumboCoreNative"/> for deterministic channel tree building/flattening
/// and <see cref="IVoiceTransport"/> for decoupled voice session control.
/// </summary>
public sealed class MumboSessionStore : INotifyPropertyChanged, IDisposable
{
    internal static readonly TimeSpan DefaultPresencePollInterval = TimeSpan.FromSeconds(5);
    internal static readonly TimeSpan DefaultServerLatencyPollInterval = TimeSpan.FromSeconds(1);
    internal static readonly TimeSpan DefaultServerLatencyProbeTimeout = TimeSpan.FromMilliseconds(2500);
    internal static readonly TimeSpan SpeculativeTokenTtl = TimeSpan.FromSeconds(30);
    public static readonly TimeSpan AccessTokenRefreshLeeway = TimeSpan.FromSeconds(60);
    internal const int MaxChatMessagesPerChannel = 200;

    private sealed record SpeculativeTokenResult(
        JoinTokenResponse Token,
        ServerTimingMetrics ServerTiming,
        double ElapsedMs);

    private sealed record PendingSpeculativeJoinToken(
        ulong ScopeGeneration,
        string ChannelId,
        DownlinkAudioMode PreferredAudioMixMode,
        CancellationTokenSource Cts,
        Task<SpeculativeTokenResult?> Task,
        DateTimeOffset CreatedAtUtc);

    private static readonly AsyncLocal<bool> InPresencePoll = new();

    private readonly object _stateSync = new();
    private readonly object _audioRefreshSync = new();
    private readonly object _audioRestoreSync = new();
    private Task? _inFlightAudioRefreshTask;
    private CancellationTokenSource? _audioRefreshCts;
    private Task? _inFlightAudioRestoreTask;
    private CancellationTokenSource? _prewarmCts;
    private CancellationTokenSource? _micPublishCts;
    private PendingSpeculativeJoinToken? _speculativeJoinToken;
    private JoinTimingDiagnostics _lastJoinTimingDiagnostics = JoinTimingDiagnostics.Empty;
    private double? _lastServerConnectMs;
    internal Func<MumboApiClient, string, CancellationToken, Task<bool>>? LiveKitPrewarmHandler { get; set; }
    internal bool HasSpeculativeJoinToken
    {
        get
        {
            lock (_stateSync)
            {
                return _speculativeJoinToken is not null;
            }
        }
    }
    private readonly IVoiceTransport _transport;
    private readonly IBookmarkStore? _bookmarkStore;
    private readonly IAuthCredentialStore? _authCredentialStore;
    private readonly Func<DateTimeOffset> _nowProvider;
    private readonly IAudioDevicePreferenceStore? _audioDevicePreferenceStore;
    private readonly IAudioDeviceEnumerator? _audioDeviceEnumerator;
    private readonly ISocialListStore? _socialListStore;
    private SocialListPreferences _socialLists;
    private readonly Func<string, MumboApiClient> _clientFactory;
    private readonly TimeSpan _presencePollInterval;
    private readonly TimeSpan _serverLatencyPollInterval;
    private readonly TimeSpan _serverLatencyProbeTimeout;
    private readonly Func<MumboApiClient, CancellationToken, Task<long>> _serverLatencyProbe;
    private readonly Func<TimeSpan, CancellationToken, Task> _serverLatencyDelay;
    private readonly ReconnectPolicy _eventReconnectPolicy;
    private readonly MumboAttachmentCache _attachmentCache;
    private readonly List<ServerBookmark> _bookmarks = [];
    private readonly Dictionary<string, List<ChatMessage>> _chatMessagesByChannel =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, string> _chatHistoryCursorByChannel =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, bool> _chatHistoryHasMoreByChannel =
        new(StringComparer.Ordinal);
    private readonly HashSet<string> _isLoadingChatHistoryByChannel =
        new(StringComparer.Ordinal);

    // Channels whose in-flight history request was sent without a join token, and whether a join asked for
    // the history meanwhile. The server refuses such a request, so the joined load has to run after it.
    private readonly Dictionary<string, bool> _joinedReloadWantedByChannel = new(StringComparer.Ordinal);
    private readonly Dictionary<string, long> _chatHistoryGenerationByChannel =
        new(StringComparer.Ordinal);
    private long _chatSessionEpoch;
    private readonly Dictionary<string, AttachmentResponse> _attachmentMetadataById =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, AttachmentUploadTarget> _attachmentUploadTargetsById =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, ParticipantAudioPreference> _participantAudioPreferences =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, Dictionary<string, ParticipantAudioPreference>> _perServerParticipantAudioPreferences =
        new(StringComparer.OrdinalIgnoreCase);
    private readonly AudioMixSessionCoordinator _audioMixCoordinator;
    private DownlinkAudioMode _preferredDownlinkAudioMode = DownlinkAudioMode.Mixed;
    private CancellationTokenSource? _joinTokenRefreshCts;
    private ulong _joinTokenRefreshGeneration;
    internal Func<TimeSpan, CancellationToken, Task>? JoinTokenRefreshDelayScheduler { get; set; }
    internal AudioMixSessionCoordinator AudioMixCoordinator => _audioMixCoordinator;

    private MumboApiClient? _apiClient;
    private string? _activeJoinToken;
    private string? _activeJoinTokenChannelId;
    private string? _activeJoinTokenIdentity;
    private StoredAuthSession? _activeAuthSession;
    private ResolvedIdentitySummary? _resolvedIdentity;
    private readonly Dictionary<string, ResolvedIdentitySummary> _identityCache = new(StringComparer.Ordinal);
    private readonly HashSet<string> _rememberedPasswordServerUrls = new(StringComparer.Ordinal);
    private readonly HashSet<string> _lockedServerUrls = new(StringComparer.Ordinal);
    private bool _isCredentialStoreLocked;
    private bool _directMessageRequiresAccount;
    private ulong _authOperationGeneration;
    private string? _adminBearerToken;
    private string? _adminCsrfToken;
    private bool _canModerateParticipants;
    private string? _activeVoiceServerUrl;
    internal static readonly TimeSpan DefaultPostJoinRefreshDelay = TimeSpan.FromMilliseconds(275);
    private readonly TimeSpan _postJoinRefreshDelay;
    private readonly Func<TimeSpan, CancellationToken, Task> _postJoinRefreshDelayScheduler;
    private ulong _switchGeneration;
    private CancellationTokenSource? _switchCts;
    private ulong _postJoinRefreshGeneration;
    private CancellationTokenSource? _postJoinRefreshCts;
    private ChannelSwitchStatus _channelSwitchStatus = ChannelSwitchStatus.Idle;
    private bool _hasNotifiedChannelSwitchStatus;
    private ChannelSwitchPhase _lastNotifiedSwitchPhase = ChannelSwitchPhase.Idle;
    private bool _lastNotifiedIsChannelSwitching;
    private string? _lastNotifiedSwitchingChannelId;
    private float _lastNotifiedSwitchProgress;
    private string? _lastNotifiedSwitchTargetChannelId;
    private string? _lastNotifiedSwitchError;
    private long _attachmentSessionEpoch;
    private CancellationTokenSource? _presencePollCts;
    private Task? _presencePollTask;
    private CancellationTokenSource? _serverLatencyPollCts;
    private Task? _serverLatencyPollTask;
    private ulong _serverLatencyPollGeneration;
    private bool _isForegroundActive = true;
    private bool _disposed;
    private ServerBookmark? _activeBookmark;
    private ServerInfo? _serverInfo;
    private IReadOnlyList<Channel> _channels = [];
    private IReadOnlyList<ChannelNode> _channelTree = [];
    private IReadOnlyList<FlatChannelEntry> _flatChannels = [];
    private IReadOnlyList<PresenceParticipant> _serverParticipants = [];
    private IReadOnlyDictionary<string, IReadOnlyList<ParticipantState>> _participantsByChannel =
        new Dictionary<string, IReadOnlyList<ParticipantState>>(StringComparer.Ordinal);
    private IReadOnlyList<AudioDeviceInfo> _inputDevices = [];
    private IReadOnlyList<AudioDeviceInfo> _outputDevices = [];
    private string? _selectedInputDeviceId;
    private string? _selectedOutputDeviceId;
    private AudioQualityProfile _audioQualityProfile = AudioQualityProfile.Voice;
    private uint _audioBitrateBps = AudioQualityDefaults.DefaultBitrateBps;
    private bool _hiResAudioEnabled;
    private bool _autoGainControlEnabled = true;
    private AudioRole _audioRole = AudioRole.NonDuckingMedia;
    private AudioRoleStatus _audioRoleStatus = AudioRoleStatus.CreateDefault(AudioRole.NonDuckingMedia);
    private string? _pinnedDefaultInputId;
    private string? _pinnedDefaultOutputId;
    private bool _audioPreferencesRestored;
    private bool _isRefreshingAudioDevices;
    private string? _audioDeviceStatusMessage;
    private string? _lastAudioDeviceError;
    private string _searchQuery = string.Empty;
    private string? _selectedChannelId;
    private long? _latencyMs;
    private bool _isConnected;
    private bool _isBusy;
    private bool _isSidebarCollapsed;
    private bool _isScreenShareEnabled;
    private bool _isCameraEnabled;
    private readonly Dictionary<string, IReadOnlyList<LiveStream>> _liveStreamsByChannel =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, ChannelLiveResponse> _liveConfigByChannel =
        new(StringComparer.Ordinal);
    private readonly List<string> _subscribedStreamIds = [];
    private readonly Dictionary<string, float> _streamAudioOverrides =
        new(StringComparer.Ordinal);
    private string? _watchedStreamId;
    private bool _autoWatchLive;
    private string _screenSharePreset = LiveStageConstants.Preset720p30;
    private bool _screenShareIncludeCursor = true;
    private string? _localScreenShareError;
    private LiveTracksSnapshot _liveTracksSnapshot = LiveTracksSnapshot.Empty;
    private IReadOnlyList<MediaNode> _adminMediaNodes = [];
    private string? _activeVoiceNodeId;
    private string? _activeVoiceNodeRegion;
    private string? _activeStreamNodeId;
    private string? _activeStreamNodeRegion;
    private bool _isActiveChannelStreamSplit;
    private string? _activeLiveRoomName;
    private LiveStreamTokenRole? _activeLiveTokenRole;
    private StreamRoomStatusSnapshot _splitStreamStatus = StreamRoomStatusSnapshot.Disconnected;
    private string? _splitStreamError;
    private ulong _splitStreamGeneration;
    private CancellationTokenSource? _splitStreamCts;
    private EphemeralWhipSession? _ephemeralWhipSession;
    private bool _isGoLiveDialogOpen;
    private bool _isWhipBusy;
    private string? _whipError;
    private const double DefaultVadSilenceHoldMs = 100.0;

    private float _localAudioLevel;
    private readonly LocalVadGate _localCaptureVadGate = new();
    private bool _localCaptureVadOpen;
    private float _localCaptureFallbackLevel;
    private float _vadLowerThreshold = VadMeterZones.DefaultLowerThreshold;
    private float _vadUpperThreshold = VadMeterZones.DefaultUpperThreshold;
    private double _vadSilenceHoldMs = DefaultVadSilenceHoldMs;
    private TransmitMode _transmitMode = TransmitMode.VoiceActivity;
    private bool _isLocalPttActive;
    private ToastMessage? _latestToast;
    private CancellationTokenSource? _eventStreamCts;
    private Task? _eventStreamTask;
    private string? _lastEventId;
    private string? _activeEventStreamToken;
    private ulong _sessionScopeGeneration;
    private ulong _eventSequenceApplied;
    private long _chatMessagesRevision;
    private TimeSpan _readCursorDebounceDelay = TimeSpan.FromMilliseconds(350);
    private readonly Dictionary<string, List<ReadCursor>> _channelReadCursorsByChannel = new(StringComparer.Ordinal);
    private readonly Dictionary<string, int> _channelUnreadCountsByChannel = new(StringComparer.Ordinal);
    private readonly Dictionary<string, ReadCursor> _channelSelfCursorsByChannel = new(StringComparer.Ordinal);
    private readonly Dictionary<string, DirectReadCursor> _directSelfCursorsByPeer = new(StringComparer.Ordinal);
    private readonly Dictionary<string, PeerReadReceipt> _directPeerReceiptsByPeer = new(StringComparer.Ordinal);
    private readonly Dictionary<string, int> _directUnreadCountsByPeer = new(StringComparer.Ordinal);
    private readonly Dictionary<string, List<ChatMessage>> _directMessagesByPeer = new(StringComparer.Ordinal);
    private readonly List<DirectConversation> _directConversations = [];
    private ulong _directConversationsMutationGeneration;
    private readonly Dictionary<string, int> _channelMentionUnreadByChannel = new(StringComparer.Ordinal);
    private readonly HashSet<string> _ignoredIdentities = new(StringComparer.Ordinal);
    private bool _notifyChatMention = true;
    private bool _showMessageTextInAlerts = true;
    private bool _isMainWindowActive = true;
    private readonly Dictionary<string, CancellationTokenSource> _channelCursorDebounceCts = new(StringComparer.Ordinal);
    private readonly Dictionary<string, CancellationTokenSource> _directCursorDebounceCts = new(StringComparer.Ordinal);
    private readonly TypingIndicatorTracker _typingTracker = new();
    private CancellationTokenSource? _typingExpiryCts;
    private readonly Dictionary<string, string> _lastSentChannelCursorByChannel = new(StringComparer.Ordinal);
    private readonly Dictionary<string, string> _lastSentDirectCursorByPeer = new(StringComparer.Ordinal);
    private const int MaxCachedUserAvatars = 128;
    private readonly Dictionary<string, (byte[] Data, string? ETag)> _userAvatarCacheByKey = new(StringComparer.Ordinal);
    private readonly LinkedList<string> _userAvatarCacheLru = new();
    private readonly Dictionary<string, UserProfile> _userProfilesById = new(StringComparer.Ordinal);
    private string? _focusedDirectPeerIdentity;
    private Func<string, string?>? _socialAliasProvider;
    private readonly record struct SessionScopeSnapshot(
        ulong ScopeGeneration,
        string ServerKey,
        string Identity,
        string? JoinToken,
        MumboApiClient? Client,
        ulong EventSequence);

    /// <summary>Optional lookup mapping a user identity to a local user-configured social alias/nickname.</summary>
    public Func<string, string?>? SocialAliasProvider
    {
        get
        {
            lock (_stateSync)
            {
                return _socialAliasProvider;
            }
        }
        set
        {
            lock (_stateSync)
            {
                _socialAliasProvider = value;
            }
        }
    }

    /// <summary>Gets or sets the currently focused DM peer identity so join-time hydration refreshes it too.</summary>
    public string? FocusedDirectPeerIdentity
    {
        get
        {
            lock (_stateSync)
            {
                return _focusedDirectPeerIdentity;
            }
        }
        set
        {
            lock (_stateSync)
            {
                _focusedDirectPeerIdentity = ReadReceiptPolicy.NonEmptyTrimmed(value);
            }
        }
    }

    /// <summary>Gets or sets whether incoming @mentions and DMs raise toast/notification callbacks (default: true).</summary>
    public bool NotifyChatMention
    {
        get
        {
            lock (_stateSync)
            {
                return _notifyChatMention;
            }
        }
        set
        {
            lock (_stateSync)
            {
                _notifyChatMention = value;
            }
        }
    }

    /// <summary>Raised when a non-ignored incoming @mention or DM triggers a notification while <see cref="NotifyChatMention"/> is enabled.</summary>
    public event EventHandler<MentionNotificationEventArgs>? MentionNotificationRaised;

    /// <summary>
    /// Raised once for each incoming mention or direct message that needs a system notification,
    /// following <see cref="MessageAlertPolicy"/>.
    /// </summary>
    public event EventHandler<MessageAlert>? MessageAlertRaised;

    /// <summary>Gets or sets whether system notifications include the message text (default: true).</summary>
    public bool ShowMessageTextInAlerts
    {
        get
        {
            lock (_stateSync)
            {
                return _showMessageTextInAlerts;
            }
        }
        set
        {
            lock (_stateSync)
            {
                _showMessageTextInAlerts = value;
            }
        }
    }

    /// <summary>Gets or sets whether the main window has focus, so that the open conversation is being read.</summary>
    public bool IsMainWindowActive
    {
        get
        {
            lock (_stateSync)
            {
                return _isMainWindowActive;
            }
        }
        set
        {
            lock (_stateSync)
            {
                _isMainWindowActive = value;
            }
        }
    }
    private LoopbackMode _loopbackMode = LoopbackMode.Off;
    private double _loopbackGain = LoopbackDefaults.DefaultGain;
    private bool _isLoopbackUplinkPaused;
    private float _loopbackAudioLevel;
    private LoopbackTelemetry? _loopbackTelemetry;
    private string? _activeLoopbackSessionId;
    private string? _loopbackError;
    private long _loopbackGeneration;

    // Cached transport snapshot for diffing OnTransportStateChanged notifications.
    private VoiceConnectionState _lastVoiceState = VoiceConnectionState.Disconnected;
    private string? _lastActiveChannelId;
    private bool _lastIsMuted;
    private bool _lastIsDeafened;
    private bool _lastIsTransmitting;
    private bool _lastIsLocalServerMuted;
    private bool _lastIsLocalServerDeafened;
    private bool _lastIsLocalSpeaking;
    private bool _lastReportedLocalMicPreviewActive;
    private float _lastReportedLocalMicPreviewLevel;
    private float _lastReportedLocalAudioLevel;
    private float _lastReportedLocalInputMonitorLevel;
    private float _lastReportedLocalInputMonitorDbfs = MumboVoiceNative.MinMonitorDbfs;
    private IReadOnlyList<ParticipantState> _lastParticipantsSnapshot = [];
    private int _participantsStructuralRevision;
    private int _participantsByChannelStructuralRevision;
    private LoopbackMode _lastReportedLoopbackMode = LoopbackMode.Off;
    private double _lastReportedLoopbackGain = LoopbackDefaults.DefaultGain;
    private bool _lastReportedLoopbackUplinkPaused;
    private float _lastReportedLoopbackAudioLevel;
    private LoopbackTelemetry? _lastReportedLoopbackTelemetry;
    private string? _lastReportedLoopbackServerDisabledReason;
    private bool _lastReportedServerLoopbackAvailable;
    private string? _lastReportedLoopbackError;

    public MumboSessionStore(
        IVoiceTransport transport,
        IBookmarkStore? bookmarkStore = null,
        Func<string, MumboApiClient>? clientFactory = null,
        ReconnectPolicy? eventReconnectPolicy = null,
        TimeSpan? presencePollInterval = null,
        IAudioDevicePreferenceStore? audioDevicePreferenceStore = null,
        IAudioDeviceEnumerator? audioDeviceEnumerator = null,
        MumboAttachmentCache? attachmentCache = null,
        ISocialListStore? socialListStore = null,
        TimeSpan? serverLatencyPollInterval = null,
        TimeSpan? serverLatencyProbeTimeout = null,
        Func<MumboApiClient, CancellationToken, Task<long>>? serverLatencyProbe = null,
        Func<TimeSpan, CancellationToken, Task>? serverLatencyDelay = null,
        IAuthCredentialStore? authCredentialStore = null,
        Func<DateTimeOffset>? nowProvider = null,
        TimeSpan? postJoinRefreshDelay = null,
        Func<TimeSpan, CancellationToken, Task>? postJoinRefreshDelayScheduler = null)
    {
        _transport = transport ?? throw new ArgumentNullException(nameof(transport));
        _bookmarkStore = bookmarkStore;
        _authCredentialStore = authCredentialStore;
        _nowProvider = nowProvider ?? (() => DateTimeOffset.UtcNow);
        _audioDevicePreferenceStore = audioDevicePreferenceStore;
        _audioDeviceEnumerator = audioDeviceEnumerator;
        _socialListStore = socialListStore;
        _socialLists = LoadSocialListsSafe(socialListStore);
        _attachmentCache = attachmentCache ?? new MumboAttachmentCache();
        _clientFactory = clientFactory ?? (url => new MumboApiClient(url));
        TimeSpan resolvedInterval = presencePollInterval ?? DefaultPresencePollInterval;
        if (resolvedInterval <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(presencePollInterval), "Presence poll interval must be positive.");
        }

        TimeSpan resolvedLatencyInterval = serverLatencyPollInterval ?? DefaultServerLatencyPollInterval;
        if (resolvedLatencyInterval <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(serverLatencyPollInterval), "Server latency poll interval must be positive.");
        }

        TimeSpan resolvedLatencyTimeout = serverLatencyProbeTimeout ?? DefaultServerLatencyProbeTimeout;
        if (resolvedLatencyTimeout <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(serverLatencyProbeTimeout), "Server latency probe timeout must be positive.");
        }

        _eventReconnectPolicy = eventReconnectPolicy ?? new ReconnectPolicy(
            baseDelay: TimeSpan.FromMilliseconds(250),
            maxDelay: TimeSpan.FromSeconds(15),
            maxAttempts: int.MaxValue);

        TimeSpan resolvedPostJoinDelay = postJoinRefreshDelay ?? DefaultPostJoinRefreshDelay;
        if (resolvedPostJoinDelay < TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(postJoinRefreshDelay), "Post-join refresh delay must be non-negative.");
        }

        _presencePollInterval = resolvedInterval;
        _serverLatencyPollInterval = resolvedLatencyInterval;
        _serverLatencyProbeTimeout = resolvedLatencyTimeout;
        _serverLatencyProbe = serverLatencyProbe ?? DefaultServerLatencyProbeAsync;
        _serverLatencyDelay = serverLatencyDelay ?? Task.Delay;
        _postJoinRefreshDelay = resolvedPostJoinDelay;
        _postJoinRefreshDelayScheduler = postJoinRefreshDelayScheduler ?? Task.Delay;
        _audioMixCoordinator = new AudioMixSessionCoordinator(
            _transport,
            GetParticipantAudioPreference,
            SnapshotParticipantAudioPreferences,
            () => Participants);
        _audioMixCoordinator.StatusChanged += OnAudioMixCoordinatorStatusChanged;
        _transport.StateChanged += OnTransportStateChanged;
        if (_audioDeviceEnumerator is not null)
        {
            _audioDeviceEnumerator.DevicesChanged += OnAudioDevicesChanged;
        }

        IReadOnlyList<ServerBookmark>? loaded = _bookmarkStore?.Load();
        if (loaded is { Count: > 0 })
        {
            _bookmarks.AddRange(loaded.Select(b => b.NormalizedForPersistence()));
        }
        else
        {
            _bookmarks.Add(ServerBookmark.CreateDefault());
        }

        _lastReportedLoopbackServerDisabledReason = LoopbackServerDisabledReason;
        _lastReportedServerLoopbackAvailable = IsServerLoopbackAvailable;
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    public IReadOnlyList<ServerBookmark> Bookmarks => _bookmarks.AsReadOnly();

    public ServerBookmark? ActiveBookmark
    {
        get => _activeBookmark;
        private set => SetProperty(ref _activeBookmark, value);
    }

    public string? ActiveJoinTokenIdentity
    {
        get
        {
            lock (_stateSync)
            {
                return _activeJoinToken is null ? null : _activeJoinTokenIdentity;
            }
        }
    }

    public ResolvedIdentitySummary? ResolvedIdentity
    {
        get
        {
            lock (_stateSync)
            {
                return _resolvedIdentity;
            }
        }
    }

    public bool IsCredentialStoreLocked
    {
        get
        {
            lock (_stateSync)
            {
                return _isCredentialStoreLocked;
            }
        }
    }

    public bool DirectMessageRequiresAccount
    {
        get
        {
            lock (_stateSync)
            {
                return _directMessageRequiresAccount;
            }
        }
        private set
        {
            bool changed;
            lock (_stateSync)
            {
                changed = _directMessageRequiresAccount != value;
                if (changed)
                {
                    _directMessageRequiresAccount = value;
                }
            }

            if (changed)
            {
                OnPropertyChanged(nameof(DirectMessageRequiresAccount));
                OnPropertyChanged(nameof(IsDirectMessageGuestRestricted));
            }
        }
    }

    public bool IsSignedInToServerAccount
    {
        get
        {
            lock (_stateSync)
            {
                return IsSignedInToServerAccountUnderLock();
            }
        }
    }

    public bool IsDirectMessageGuestRestricted
    {
        get
        {
            lock (_stateSync)
            {
                return !IsSignedInToServerAccountUnderLock()
                    && (_serverInfo?.AreGuestDirectMessagesExplicitlyDisabled == true
                        || _directMessageRequiresAccount);
            }
        }
    }

    /// <summary>
    /// Authoritative local identity for outbound sends, edits, typing, read cursors,
    /// mention self-filtering, and <c>isFromSelf</c> checks:
    /// 1. Server-confirmed <see cref="ActiveJoinTokenIdentity"/> (bound to active join token)
    /// 2. Active-server signed-in <c>user.user_id</c> (or locked cached non-guest identity)
    /// 3. Guest fallback <c>ActiveBookmark.Identity</c>
    /// </summary>
    public string? EffectiveLocalIdentity
    {
        get
        {
            lock (_stateSync)
            {
                return GetEffectiveLocalIdentityUnderLock();
            }
        }
    }

    /// <summary>Authoritative display name matching <see cref="EffectiveLocalIdentity"/>.</summary>
    public string? EffectiveLocalDisplayName
    {
        get
        {
            lock (_stateSync)
            {
                return GetEffectiveLocalDisplayNameUnderLock();
            }
        }
    }

    private StoredAuthSession? GetActiveServerScopedAuthSessionUnderLock()
    {
        if (_activeAuthSession is null || _activeBookmark is null)
        {
            return null;
        }

        if (!ServerUrlNormalizer.TryCredentialScopeKey(_activeBookmark.BaseUrl, out string canonical))
        {
            return null;
        }

        return string.Equals(_activeAuthSession.CanonicalServerUrl, canonical, StringComparison.Ordinal)
            ? _activeAuthSession
            : null;
    }

    private bool IsSignedInToServerAccountUnderLock()
    {
        StoredAuthSession? session = GetActiveServerScopedAuthSessionUnderLock();
        if (session is not null)
        {
            return !session.IsGuest;
        }

        if (_resolvedIdentity is not null
            && _resolvedIdentity.IsSignedInAccount
            && _activeBookmark is not null
            && ServerUrlNormalizer.TryCredentialScopeKey(_activeBookmark.BaseUrl, out string canonical)
            && string.Equals(_resolvedIdentity.CanonicalServerUrl, canonical, StringComparison.Ordinal))
        {
            return true;
        }

        return false;
    }

    private string? GetEffectiveLocalIdentityUnderLock()
    {
        if (!string.IsNullOrEmpty(_activeJoinToken) && !string.IsNullOrWhiteSpace(_activeJoinTokenIdentity))
        {
            return _activeJoinTokenIdentity.Trim();
        }

        StoredAuthSession? session = GetActiveServerScopedAuthSessionUnderLock();
        if (session is not null && !session.IsGuest && !string.IsNullOrWhiteSpace(session.User.UserId))
        {
            return session.User.UserId.Trim();
        }

        if (_resolvedIdentity is not null
            && _resolvedIdentity.IsSignedInAccount
            && _activeBookmark is not null
            && ServerUrlNormalizer.TryCredentialScopeKey(_activeBookmark.BaseUrl, out string canonical)
            && string.Equals(_resolvedIdentity.CanonicalServerUrl, canonical, StringComparison.Ordinal)
            && !string.IsNullOrWhiteSpace(_resolvedIdentity.UserId))
        {
            return _resolvedIdentity.UserId.Trim();
        }

        return string.IsNullOrWhiteSpace(_activeBookmark?.Identity)
            ? null
            : _activeBookmark.Identity.Trim();
    }

    private string? GetEffectiveLocalDisplayNameUnderLock()
    {
        StoredAuthSession? session = GetActiveServerScopedAuthSessionUnderLock();
        if (session is not null && !session.IsGuest)
        {
            return ResolvedIdentitySummary.ResolvePreferredDisplayLabel(
                session.User.DisplayName,
                session.User.Username,
                session.User.UserId,
                isGuest: false);
        }

        if (_resolvedIdentity is not null
            && _resolvedIdentity.IsSignedInAccount
            && _activeBookmark is not null
            && ServerUrlNormalizer.TryCredentialScopeKey(_activeBookmark.BaseUrl, out string canonical)
            && string.Equals(_resolvedIdentity.CanonicalServerUrl, canonical, StringComparison.Ordinal))
        {
            return _resolvedIdentity.PreferredDisplayLabel;
        }

        if (_activeBookmark is not null)
        {
            if (_activeBookmark.IsAccountMode)
            {
                return ResolvedIdentitySummary.ResolvePreferredDisplayLabel(
                    _activeBookmark.DisplayName,
                    _activeBookmark.SavedUsername,
                    _activeBookmark.Identity,
                    isGuest: false);
            }

            string displayName = (_activeBookmark.DisplayName ?? string.Empty).Trim();
            if (displayName.Length > 0 && !ResolvedIdentitySummary.IsAccountUserId(displayName))
            {
                return displayName;
            }
        }

        string? fallbackIdentity = GetEffectiveLocalIdentityUnderLock();
        if (!string.IsNullOrWhiteSpace(fallbackIdentity) && !ResolvedIdentitySummary.IsAccountUserId(fallbackIdentity))
        {
            return fallbackIdentity.Trim();
        }

        return IsSignedInToServerAccountUnderLock() ? "Member" : null;
    }

    private string? GetActiveServerAccessTokenUnderLock()
    {
        StoredAuthSession? session = GetActiveServerScopedAuthSessionUnderLock();
        if (session is null || string.IsNullOrWhiteSpace(session.AccessToken))
        {
            return null;
        }

        return session.AccessToken.Trim();
    }

    /// <summary>Canonical server URLs currently known to have a remembered account password in secure storage.</summary>
    public IReadOnlyCollection<string> RememberedPasswordServerUrls
    {
        get
        {
            lock (_stateSync)
            {
                return _rememberedPasswordServerUrls.ToArray();
            }
        }
    }

    /// <summary>Whether the active (or resolved identity) server has a remembered account password.</summary>
    public bool HasRememberedPasswordForActiveServer
    {
        get
        {
            string? url;
            lock (_stateSync)
            {
                url = _activeBookmark?.BaseUrl ?? _resolvedIdentity?.CanonicalServerUrl;
            }

            return HasRememberedPassword(url);
        }
    }

    /// <summary>Returns <see langword="true"/> when a remembered account password is recorded for <paramref name="serverUrl"/>.</summary>
    public bool HasRememberedPassword(string? serverUrl)
    {
        if (!ServerUrlNormalizer.TryCredentialScopeKey(serverUrl, out string canonical))
        {
            return false;
        }

        lock (_stateSync)
        {
            if (_rememberedPasswordServerUrls.Contains(canonical))
            {
                return true;
            }
        }

        if (_authCredentialStore is null)
        {
            return false;
        }

        try
        {
            bool exists = _authCredentialStore.HasAccountPassword(canonical);
            if (exists)
            {
                lock (_stateSync)
                {
                    _rememberedPasswordServerUrls.Add(canonical);
                }
            }

            return exists;
        }
        catch
        {
            return false;
        }
    }

    /// <summary>Returns <see langword="true"/> when passive hydration observed a transiently locked vault for <paramref name="serverUrl"/>.</summary>
    public bool IsServerCredentialStoreLocked(string? serverUrl)
    {
        if (!ServerUrlNormalizer.TryCredentialScopeKey(serverUrl, out string canonical))
        {
            return false;
        }

        lock (_stateSync)
        {
            return _lockedServerUrls.Contains(canonical);
        }
    }

    /// <summary>
    /// Returns <see langword="true"/> if connecting to <paramref name="bookmark"/> can proceed without
    /// prompting for a password (Guest mode, transiently locked vault, matching cached non-guest session,
    /// or remembered password strictly matching <c>(canonicalUrl, normalizedUsername)</c>).
    /// Fails closed when the password owner metadata is missing or mismatches.
    /// </summary>
    public bool CanReconnectAccountWithoutPrompt(ServerBookmark bookmark)
    {
        ArgumentNullException.ThrowIfNull(bookmark);
        if (!bookmark.IsAccountMode)
        {
            return true;
        }

        if (!ServerUrlNormalizer.TryCredentialScopeKey(bookmark.BaseUrl, out string canonical))
        {
            return false;
        }

        string expectedUsername = AccountAuthValidation.NormalizeUsername(bookmark.SavedUsername);
        if (expectedUsername.Length == 0)
        {
            return false;
        }

        if (_authCredentialStore is null)
        {
            lock (_stateSync)
            {
                if (_activeAuthSession is { IsGuest: false } active
                    && string.Equals(active.CanonicalServerUrl, canonical, StringComparison.Ordinal))
                {
                    string sessionUser = AccountAuthValidation.NormalizeUsername(active.User.Username);
                    if (string.Equals(sessionUser, expectedUsername, StringComparison.Ordinal))
                    {
                        return true;
                    }
                }
            }

            return false;
        }

        try
        {
            StoredAuthSession? session = _authCredentialStore.LoadAuthSession(canonical);
            if (session is { IsGuest: false })
            {
                string sessionUser = AccountAuthValidation.NormalizeUsername(session.User.Username);
                if (string.Equals(sessionUser, expectedUsername, StringComparison.Ordinal))
                {
                    return true;
                }
            }
        }
        catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
        {
            // Never prompt for a password when DPAPI is transiently locked; preserve vault-lock non-downgrade.
            return true;
        }
        catch
        {
            // Fall through to remembered-password check.
        }

        try
        {
            StoredAccountPassword? record = _authCredentialStore.LoadAccountPasswordRecord(canonical);
            if (record is null || string.IsNullOrEmpty(record.Password))
            {
                return false;
            }

            string owner = AccountAuthValidation.NormalizeUsername(record.NormalizedUsername);
            if (owner.Length == 0)
            {
                return false;
            }

            return string.Equals(owner, expectedUsername, StringComparison.Ordinal);
        }
        catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
        {
            return true;
        }
        catch
        {
            return false;
        }
    }

    private void RaiseAuthIdentityPropertiesChanged()
    {
        OnPropertyChanged(nameof(ActiveJoinTokenIdentity));
        OnPropertyChanged(nameof(ResolvedIdentity));
        OnPropertyChanged(nameof(IsCredentialStoreLocked));
        OnPropertyChanged(nameof(IsSignedInToServerAccount));
        OnPropertyChanged(nameof(DirectMessageRequiresAccount));
        OnPropertyChanged(nameof(IsDirectMessageGuestRestricted));
        OnPropertyChanged(nameof(EffectiveLocalIdentity));
        OnPropertyChanged(nameof(EffectiveLocalDisplayName));
        OnPropertyChanged(nameof(HasRememberedPasswordForActiveServer));
        OnPropertyChanged(nameof(RememberedPasswordServerUrls));
    }

    public ServerInfo? ServerInfo
    {
        get => _serverInfo;
        private set
        {
            if (SetProperty(ref _serverInfo, value))
            {
                OnPropertyChanged(nameof(IsDirectMessageGuestRestricted));
            }
        }
    }

    public IReadOnlyList<Channel> Channels
    {
        get => _channels;
        private set => SetProperty(ref _channels, value);
    }

    public IReadOnlyList<ChannelNode> ChannelTree
    {
        get => _channelTree;
        private set => SetProperty(ref _channelTree, value);
    }

    public IReadOnlyList<FlatChannelEntry> FlatChannels
    {
        get => _flatChannels;
        private set => SetProperty(ref _flatChannels, value);
    }

    public string SearchQuery
    {
        get => _searchQuery;
        set
        {
            if (SetProperty(ref _searchQuery, value))
            {
                RebuildFilteredTree();
            }
        }
    }

    public string? SelectedChannelId
    {
        get => _selectedChannelId;
        set
        {
            if (SetProperty(ref _selectedChannelId, value))
            {
                if (!string.IsNullOrWhiteSpace(value))
                {
                    bool clearedMention = false;
                    lock (_stateSync)
                    {
                        clearedMention = _channelMentionUnreadByChannel.Remove(value.Trim());
                    }

                    if (clearedMention)
                    {
                        OnPropertyChanged("ReadReceipts");
                    }
                }

                OnPropertyChanged(nameof(SelectedChannel));
                if (!string.IsNullOrWhiteSpace(value) && _apiClient is not null)
                {
                    _ = LoadChannelHistoryIfNeededAsync(value);
                }
            }
        }
    }

    public Channel? SelectedChannel =>
        _selectedChannelId is string id
            ? _channels.FirstOrDefault(c => string.Equals(c.Id, id, StringComparison.Ordinal))
            : null;

    public Channel? ActiveChannel =>
        ActiveChannelId is string id
            ? _channels.FirstOrDefault(c => string.Equals(c.Id, id, StringComparison.Ordinal))
            : null;

    public long? LatencyMs
    {
        get
        {
            lock (_stateSync)
            {
                return _latencyMs;
            }
        }
        private set
        {
            bool changed;
            lock (_stateSync)
            {
                changed = _latencyMs != value;
                if (changed)
                {
                    _latencyMs = value;
                }
            }

            if (changed)
            {
                OnPropertyChanged(nameof(LatencyMs));
                OnPropertyChanged(nameof(ActiveLatencyTier));
            }
        }
    }

    public LatencyTier ActiveLatencyTier => WorkspaceFormatting.GetLatencyTier(LatencyMs);

    /// <summary>Whether the host window is currently foreground-active for background keep-alive probing.</summary>
    public bool IsForegroundActive
    {
        get
        {
            lock (_stateSync)
            {
                return _isForegroundActive;
            }
        }
    }

    /// <summary>
    /// Pauses or resumes the in-channel <c>1 s</c> <c>GET /healthz</c> keep-alive loop in response
    /// to host window activation changes. Resuming while connected performs an immediate probe.
    /// </summary>
    public void SetForegroundActive(bool active)
    {
        CancellationTokenSource? ctsToCancel = null;
        Task? taskToCancel = null;
        MumboApiClient? clientToResume = null;
        lock (_stateSync)
        {
            if (_disposed || _isForegroundActive == active)
            {
                return;
            }

            _isForegroundActive = active;
            if (!active)
            {
                _serverLatencyPollGeneration++;
                ctsToCancel = _serverLatencyPollCts;
                taskToCancel = _serverLatencyPollTask;
                _serverLatencyPollCts = null;
                _serverLatencyPollTask = null;
            }
            else if (_isConnected && _apiClient is not null)
            {
                clientToResume = _apiClient;
            }
        }

        if (!active)
        {
            CancelAndDisposeWhenDone(ctsToCancel, taskToCancel);
            return;
        }

        if (clientToResume is not null)
        {
            StartServerLatencyPolling(clientToResume, delayFirst: false);
        }
    }

    public bool IsConnected
    {
        get => _isConnected;
        private set => SetProperty(ref _isConnected, value);
    }

    public bool IsBusy
    {
        get => _isBusy;
        private set => SetProperty(ref _isBusy, value);
    }

    /// <summary>Strictly redacted state snapshot of the latest channel switch transition.</summary>
    public ChannelSwitchStatus ChannelSwitchStatus
    {
        get
        {
            lock (_stateSync)
            {
                return _channelSwitchStatus;
            }
        }
    }

    /// <summary>True while a channel switch transition is actively in flight.</summary>
    public bool IsChannelSwitching => ChannelSwitchStatus.IsInFlight;

    /// <summary>Target channel ID currently switching, or <see langword="null"/> when idle/failed.</summary>
    public string? SwitchingChannelId
    {
        get
        {
            ChannelSwitchStatus status = ChannelSwitchStatus;
            return status.IsInFlight ? status.TargetChannelId : null;
        }
    }

    /// <summary>Current phase of the channel switch transition.</summary>
    public ChannelSwitchPhase SwitchPhase => ChannelSwitchStatus.Phase;

    /// <summary>
    /// Privacy-safe per-phase timing breakdown (in milliseconds) for the most recent
    /// connect and channel-join flow. Never contains JWTs, identities, passwords, or URLs.
    /// </summary>
    public JoinTimingDiagnostics LastJoinTimingDiagnostics
    {
        get
        {
            lock (_stateSync)
            {
                return _lastJoinTimingDiagnostics;
            }
        }
    }

    public bool IsSidebarCollapsed
    {
        get => _isSidebarCollapsed;
        set => SetProperty(ref _isSidebarCollapsed, value);
    }

    public bool IsScreenShareEnabled
    {
        get => _isScreenShareEnabled;
        private set => SetProperty(ref _isScreenShareEnabled, value);
    }

    public bool IsCameraEnabled
    {
        get => _isCameraEnabled;
        private set => SetProperty(ref _isCameraEnabled, value);
    }

    /// <summary>Sanitized active live streams grouped by channel ID.</summary>
    public IReadOnlyDictionary<string, IReadOnlyList<LiveStream>> LiveStreamsByChannel
    {
        get
        {
            lock (_stateSync)
            {
                return _liveStreamsByChannel.ToDictionary(
                    kv => kv.Key,
                    kv => (IReadOnlyList<LiveStream>)kv.Value.ToList(),
                    StringComparer.Ordinal);
            }
        }
    }

    /// <summary>Per-channel live capability metadata returned by <c>GET /api/v1/channels/{id}/live</c>.</summary>
    public IReadOnlyDictionary<string, ChannelLiveResponse> LiveConfigByChannel
    {
        get
        {
            lock (_stateSync)
            {
                return new Dictionary<string, ChannelLiveResponse>(_liveConfigByChannel, StringComparer.Ordinal);
            }
        }
    }

    /// <summary>Currently focused remote stream/track identifier in <c>LiveStageView</c>, if any.</summary>
    public string? WatchedStreamId
    {
        get => _watchedStreamId;
        private set => SetProperty(ref _watchedStreamId, value);
    }

    /// <summary>Currently subscribed remote stream/track identifiers (capped at max concurrent streams).</summary>
    public IReadOnlyList<string> SubscribedStreamIds
    {
        get
        {
            lock (_stateSync)
            {
                return [.. _subscribedStreamIds];
            }
        }
    }

    /// <summary>Whether entering a channel automatically subscribes to live streams (default <see langword="false"/>).</summary>
    public bool AutoWatchLive
    {
        get => _autoWatchLive;
        set => SetProperty(ref _autoWatchLive, value);
    }

    /// <summary>Independent per-stream audio volume overrides in <c>[0.0, 1.0]</c>.</summary>
    public IReadOnlyDictionary<string, float> StreamAudioOverrides
    {
        get
        {
            lock (_stateSync)
            {
                return new Dictionary<string, float>(_streamAudioOverrides, StringComparer.Ordinal);
            }
        }
    }

    /// <summary>
    /// Monotonic revision incremented whenever channel or direct messages are added, updated in place,
    /// or rolled back so <c>MainWindow.UpdateMessagesPane()</c> refreshes edits even when count and
    /// latest message ID are unchanged.
    /// </summary>
    public long ChatMessagesRevision
    {
        get
        {
            lock (_stateSync)
            {
                return _chatMessagesRevision;
            }
        }
    }

    /// <summary>Selected preset for local screen-share publishing (<c>720p30</c> or <c>1080p60</c>).</summary>
    public string ScreenSharePreset
    {
        get => _screenSharePreset;
        set
        {
            if (LiveStageConstants.IsValidScreenSharePreset(value))
            {
                SetProperty(ref _screenSharePreset, value);
            }
        }
    }

    /// <summary>Whether the cursor is captured in local screen-share publishing.</summary>
    public bool ScreenShareIncludeCursor
    {
        get => _screenShareIncludeCursor;
        set => SetProperty(ref _screenShareIncludeCursor, value);
    }

    /// <summary>Latest redacted error from local screen-share publishing, if any.</summary>
    public string? LocalScreenShareError
    {
        get => _localScreenShareError;
        private set => SetProperty(ref _localScreenShareError, value);
    }

    /// <summary>Latest redacted track snapshot polled from the voice transport.</summary>
    public LiveTracksSnapshot LiveTracksSnapshot
    {
        get
        {
            lock (_stateSync)
            {
                return _liveTracksSnapshot;
            }
        }
    }

    /// <summary>Whether an admin/moderator bearer or CSRF session is currently authenticated.</summary>
    public bool IsAdminAuthenticated
    {
        get
        {
            lock (_stateSync)
            {
                return _adminBearerToken is not null || _adminCsrfToken is not null;
            }
        }
    }

    /// <summary>Cached read-only media node list from <c>GET /api/v1/admin/nodes</c>.</summary>
    public IReadOnlyList<MediaNode> AdminMediaNodes
    {
        get
        {
            lock (_stateSync)
            {
                return _adminMediaNodes;
            }
        }
    }

    public string? ActiveVoiceNodeId
    {
        get
        {
            lock (_stateSync)
            {
                return _activeVoiceNodeId;
            }
        }
    }

    public string? ActiveVoiceNodeRegion
    {
        get
        {
            lock (_stateSync)
            {
                return _activeVoiceNodeRegion;
            }
        }
    }

    public string? ActiveStreamNodeId
    {
        get
        {
            lock (_stateSync)
            {
                return _activeStreamNodeId;
            }
        }
    }

    public string? ActiveStreamNodeRegion
    {
        get
        {
            lock (_stateSync)
            {
                return _activeStreamNodeRegion;
            }
        }
    }

    public bool IsActiveChannelStreamSplit
    {
        get
        {
            lock (_stateSync)
            {
                return _isActiveChannelStreamSplit;
            }
        }
    }

    public string? ActiveLiveRoomName
    {
        get
        {
            lock (_stateSync)
            {
                return _activeLiveRoomName;
            }
        }
    }

    public LiveStreamTokenRole? ActiveLiveTokenRole
    {
        get
        {
            lock (_stateSync)
            {
                return _activeLiveTokenRole;
            }
        }
    }

    /// <summary>Strictly redacted connection snapshot for the secondary Live-Stream room.</summary>
    public StreamRoomStatusSnapshot SplitStreamStatus
    {
        get
        {
            lock (_stateSync)
            {
                return _splitStreamStatus;
            }
        }
    }

    /// <summary>Non-destructive redacted Node B error displayed while primary Voice stays connected.</summary>
    public string? SplitStreamError
    {
        get
        {
            lock (_stateSync)
            {
                return _splitStreamError;
            }
        }
    }

    /// <summary>Compact read-only split badge label matching Apple <c>Stream · &lt;region&gt;</c>.</summary>
    public string? SplitNodeBadgeLabel
    {
        get
        {
            bool split;
            string? streamRegion;
            string? streamNodeId;
            string? activeChannelId;
            lock (_stateSync)
            {
                split = _isActiveChannelStreamSplit;
                streamRegion = _activeStreamNodeRegion;
                streamNodeId = _activeStreamNodeId;
                activeChannelId = _transport.ActiveChannelId ?? _selectedChannelId;
                if (!split && !string.IsNullOrEmpty(activeChannelId)
                    && _liveConfigByChannel.TryGetValue(activeChannelId, out ChannelLiveResponse? cfg))
                {
                    return cfg.SplitBadgeLabel;
                }
            }

            return StreamRoomStatusSnapshot.FormatSplitBadgeLabel(split, streamRegion, streamNodeId);
        }
    }

    /// <summary>Compact read-only voice node badge label (<c>Voice · &lt;region&gt;</c>).</summary>
    public string? ActiveVoiceNodeBadgeLabel
    {
        get
        {
            lock (_stateSync)
            {
                return StreamRoomStatusSnapshot.FormatVoiceBadgeLabel(_activeVoiceNodeRegion, _activeVoiceNodeId);
            }
        }
    }

    /// <summary>Concise non-secret routing origin metadata for the LiveStage stats HUD.</summary>
    public string SplitStreamOriginMetadata
    {
        get
        {
            lock (_stateSync)
            {
                return StreamRoomStatusSnapshot.FormatOriginMetadata(
                    _isActiveChannelStreamSplit,
                    _activeVoiceNodeRegion,
                    _activeVoiceNodeId,
                    _activeStreamNodeRegion,
                    _activeStreamNodeId,
                    _activeLiveRoomName);
            }
        }
    }

    /// <summary>
    /// In-memory-only one-time WHIP session holding the ephemeral <c>stream_key</c> and <c>whip_url</c>.
    /// Automatically wiped on Stop, Reset, dialog close, channel switch, reconnect, leave, disconnect, server switch, and dispose.
    /// </summary>
    public EphemeralWhipSession? EphemeralWhipSession
    {
        get
        {
            lock (_stateSync)
            {
                return _ephemeralWhipSession;
            }
        }
    }

    public bool IsGoLiveDialogOpen
    {
        get => _isGoLiveDialogOpen;
        set
        {
            if (SetProperty(ref _isGoLiveDialogOpen, value) && !value)
            {
                WipeEphemeralWhipSession();
            }
        }
    }

    public bool IsWhipBusy
    {
        get => _isWhipBusy;
        private set => SetProperty(ref _isWhipBusy, value);
    }

    public string? WhipError
    {
        get => _whipError;
        private set => SetProperty(ref _whipError, value);
    }

    public float VadLowerThreshold => Volatile.Read(ref _vadLowerThreshold);

    public float VadUpperThreshold => Volatile.Read(ref _vadUpperThreshold);

    public bool IsLocalServerMuted => GetLocalParticipant()?.IsServerMuted ?? false;

    public bool IsLocalServerDeafened => GetLocalParticipant()?.IsServerDeafened ?? false;

    public TransmitMode TransmitMode
    {
        get => _transmitMode;
        set
        {
            if (SetProperty(ref _transmitMode, value))
            {
                if (value == TransmitMode.PushToTalk && !IsEffectivePttActive())
                {
                    ResetLocalCaptureVad();
                }

                _ = SyncTransmitModeSafeAsync(value);
            }
        }
    }

    public ToastMessage? LatestToast
    {
        get => _latestToast;
        private set => SetProperty(ref _latestToast, value);
    }

    public VoiceConnectionState VoiceState => _transport.ConnectionState;

    public string? ActiveChannelId => _transport.ActiveChannelId;

    public bool IsMuted => _transport.IsMuted;

    public bool IsDeafened => _transport.IsDeafened;

    public LoopbackMode LoopbackMode => _loopbackMode;

    public double LoopbackGain => _loopbackGain;

    public bool IsLoopbackUplinkPaused => _isLoopbackUplinkPaused;

    public float LoopbackAudioLevel => IsDeafened || _loopbackMode == LoopbackMode.Off ? 0f : _loopbackAudioLevel;

    public LoopbackTelemetry? LoopbackTelemetry => _loopbackTelemetry;

    public string? LoopbackError => _loopbackError;

    public string? LoopbackServerDisabledReason
    {
        get
        {
            if (!_isConnected || _serverInfo is null)
            {
                return "Connect to a Mumbo server to enable Server loopback.";
            }

            if (_serverInfo.ServerLoopbackEnabled is false)
            {
                return "Server loopback is disabled by this server's configuration.";
            }

            if (_serverInfo.ServerLoopbackEnabled is null)
            {
                return "Server loopback is not advertised by this server.";
            }

            return null;
        }
    }

    public bool IsServerLoopbackAvailable => LoopbackServerDisabledReason is null;

    public bool IsTransmitting => _transport.IsTransmitting;

    public bool IsPttActive => IsEffectivePttActive();

    public bool IsLocalMicPreviewActive => _transport.IsLocalMicPreviewActive;

    public float LocalMicPreviewLevel => _transport.LocalMicPreviewLevel;

    public bool IsLocalSpeaking => ResolveLocalSpeaking(GetLocalParticipant());

    public float LocalAudioLevel
    {
        get
        {
            bool suppressed = IsLocalCaptureSuppressed(GetLocalParticipant());
            if (_transport is NativeVoiceTransport native)
            {
                return suppressed
                    ? 0f
                    : Math.Max(native.LocalAudioLevel, Volatile.Read(ref _localCaptureFallbackLevel));
            }

            float participantLevel = suppressed
                ? 0f
                : Math.Max(
                    _transport.Participants.FirstOrDefault(p => p.IsLocal)?.AudioLevel ?? 0f,
                    Volatile.Read(ref _localCaptureFallbackLevel));
            return Math.Max(participantLevel, Volatile.Read(ref _localAudioLevel));
        }
    }

    /// <summary>
    /// Pre-mute normalized local input monitor level in [0.0, 1.0].
    /// Stays live while muted or deafened; strictly 0.0 when disconnected.
    /// </summary>
    public float LocalInputMonitorLevel =>
        VoiceState == VoiceConnectionState.Disconnected ? 0f : _transport.LocalInputMonitorLevel;

    /// <summary>
    /// Pre-mute calibrated local input monitor level in dBFS ([-60.0, 0.0]).
    /// Strictly -60.0 when disconnected or silent.
    /// </summary>
    public float LocalInputMonitorDbfs =>
        VoiceState == VoiceConnectionState.Disconnected
            ? MumboVoiceNative.MinMonitorDbfs
            : _transport.LocalInputMonitorDbfs;

    /// <summary>Monotonic session scope generation bumped on connect, disconnect, server switch, or identity switch.</summary>
    public ulong SessionScopeGeneration
    {
        get
        {
            lock (_stateSync)
            {
                return _sessionScopeGeneration;
            }
        }
    }

    /// <summary>Monotonic counter incremented whenever an SSE state mutation event is applied.</summary>
    public ulong EventSequenceApplied
    {
        get
        {
            lock (_stateSync)
            {
                return _eventSequenceApplied;
            }
        }
    }

    /// <summary>Configures the read-cursor PUT debounce delay (default 350ms; lowered only in offline tests).</summary>
    internal TimeSpan ReadCursorDebounceDelay
    {
        get => _readCursorDebounceDelay;
        set => _readCursorDebounceDelay = value < TimeSpan.Zero ? TimeSpan.Zero : value;
    }

    public IReadOnlyList<ParticipantState> Participants => _transport.Participants;

    public IReadOnlyList<AudioDeviceInfo> InputDevices
    {
        get => _inputDevices;
        private set => SetProperty(ref _inputDevices, value);
    }

    public IReadOnlyList<AudioDeviceInfo> OutputDevices
    {
        get => _outputDevices;
        private set => SetProperty(ref _outputDevices, value);
    }

    public string? SelectedInputDeviceId
    {
        get => _selectedInputDeviceId;
        private set => SetProperty(ref _selectedInputDeviceId, value);
    }

    public string? SelectedOutputDeviceId
    {
        get => _selectedOutputDeviceId;
        private set => SetProperty(ref _selectedOutputDeviceId, value);
    }

    /// <summary>Selected audio quality preset profile (<c>LowBandwidth</c>, <c>Voice</c>, <c>MusicHiFi</c>, or <c>Custom</c>).</summary>
    public AudioQualityProfile AudioQualityProfile
    {
        get => _audioQualityProfile;
        private set => SetProperty(ref _audioQualityProfile, value);
    }

    /// <summary>Target Opus audio bitrate in bps (<c>12_000..510_000</c>, default <c>128_000</c>).</summary>
    public uint AudioBitrateBps
    {
        get => _audioBitrateBps;
        private set => SetProperty(ref _audioBitrateBps, value);
    }

    /// <summary>Whether Hi-Res Audio mode (stereo 48 kHz, DTX off, RED/FEC on, voice processing &amp; post-VAD AGC bypassed) is enabled.</summary>
    public bool HiResAudioEnabled
    {
        get => _hiResAudioEnabled;
        private set
        {
            if (SetProperty(ref _hiResAudioEnabled, value))
            {
                OnPropertyChanged(nameof(IsEffectivePostVadAgcEnabled));
            }
        }
    }

    /// <summary>User preference for speech-only post-VAD automatic gain control (pre-VAD capture AGC is always off).</summary>
    public bool AutoGainControlEnabled
    {
        get => _autoGainControlEnabled;
        private set
        {
            if (SetProperty(ref _autoGainControlEnabled, value))
            {
                OnPropertyChanged(nameof(IsEffectivePostVadAgcEnabled));
            }
        }
    }

    /// <summary>Effective post-VAD AGC state (automatically bypassed while <see cref="HiResAudioEnabled"/> is true).</summary>
    public bool IsEffectivePostVadAgcEnabled => !_hiResAudioEnabled && _autoGainControlEnabled;

    /// <summary>Desktop audio session role controlling OS ducking and Bluetooth profile behavior.</summary>
    public AudioRole AudioRole
    {
        get => _audioRole;
        private set => SetProperty(ref _audioRole, value);
    }

    /// <summary>Strictly redacted audio role and software AEC3 status snapshot from the transport.</summary>
    public AudioRoleStatus AudioRoleStatus
    {
        get => _audioRoleStatus;
        private set
        {
            if (SetProperty(ref _audioRoleStatus, value))
            {
                OnPropertyChanged(nameof(ActiveAecMode));
            }
        }
    }

    /// <summary>Truthful active acoustic echo cancellation mode reported by the voice transport.</summary>
    public ActiveAecMode ActiveAecMode => _audioRoleStatus.ActiveAecMode;

    public bool IsRefreshingAudioDevices
    {
        get => _isRefreshingAudioDevices;
        private set => SetProperty(ref _isRefreshingAudioDevices, value);
    }

    public string? AudioDeviceStatusMessage
    {
        get => _audioDeviceStatusMessage;
        private set => SetProperty(ref _audioDeviceStatusMessage, value);
    }

    public string? LastAudioDeviceError
    {
        get => _lastAudioDeviceError;
        private set => SetProperty(ref _lastAudioDeviceError, value);
    }

    /// <summary>
    /// Synchronously refreshes available audio input and output devices from the active transport.
    /// Prefer <see cref="RefreshAudioDevicesAsync"/> on UI threads to avoid blocking STA threads.
    /// </summary>
    public void RefreshAudioDevices()
    {
        try
        {
            AudioDeviceList devices = _transport.ListAudioDevices();
            ApplyAudioDeviceList(devices, nativeError: null, usedFallback: false, fallbackError: null);
        }
        catch (Exception ex)
        {
            LastAudioDeviceError = ex.Message;
            AudioDeviceStatusMessage = $"Audio device enumeration failed: {ex.Message}";
        }
    }

    /// <summary>
    /// Asynchronously refreshes available audio input and output devices off the caller thread,
    /// falling back to the optional <see cref="IAudioDeviceEnumerator"/> when the native transport
    /// returns empty lists or throws. Concurrent calls are deduplicated into a single refresh.
    /// </summary>
    public async Task RefreshAudioDevicesAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (IsDisposed())
        {
            return;
        }

        Task sharedTask;
        lock (_audioRefreshSync)
        {
            if (IsDisposed())
            {
                return;
            }

            if (_inFlightAudioRefreshTask is { IsCompleted: false } existing)
            {
                sharedTask = existing;
            }
            else
            {
                _audioRefreshCts?.Dispose();
                var cts = new CancellationTokenSource();
                _audioRefreshCts = cts;
                Task started = RunRefreshAudioDevicesCoreAsync(cts.Token);
                _inFlightAudioRefreshTask = started;
                sharedTask = started;
                _ = started.ContinueWith(
                    completed =>
                    {
                        lock (_audioRefreshSync)
                        {
                            if (ReferenceEquals(_inFlightAudioRefreshTask, completed))
                            {
                                _inFlightAudioRefreshTask = null;
                            }

                            if (ReferenceEquals(_audioRefreshCts, cts))
                            {
                                _audioRefreshCts = null;
                            }
                        }

                        cts.Dispose();
                    },
                    CancellationToken.None,
                    TaskContinuationOptions.ExecuteSynchronously,
                    TaskScheduler.Default);
            }
        }

        await sharedTask.WaitAsync(cancellationToken).ConfigureAwait(false);
    }

    private async Task RunRefreshAudioDevicesCoreAsync(CancellationToken cancellationToken)
    {
        if (IsDisposed())
        {
            return;
        }

        IsRefreshingAudioDevices = true;
        try
        {
            AudioDeviceList nativeList = AudioDeviceList.Empty;
            string? nativeError = null;
            try
            {
                nativeList = _transport is NativeVoiceTransport nativeTransport
                    ? await nativeTransport.ListAudioDevicesAsync(cancellationToken).ConfigureAwait(false)
                    : await Task.Run(_transport.ListAudioDevices, cancellationToken).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                throw;
            }
            catch (Exception ex)
            {
                nativeError = ex.Message;
            }

            AudioDeviceList effective = nativeList;
            bool usedFallback = false;
            string? fallbackError = null;
            bool needsInputFallback = effective.Inputs.Count == 0;
            bool needsOutputFallback = effective.Outputs.Count == 0;

            if ((needsInputFallback || needsOutputFallback) && _audioDeviceEnumerator is not null)
            {
                try
                {
                    AudioDeviceList fallbackList = await Task.Run(
                        () => _audioDeviceEnumerator.EnumerateDevicesAsync(cancellationToken),
                        cancellationToken).ConfigureAwait(false);

                    IReadOnlyList<AudioDeviceInfo> mergedInputs = needsInputFallback && fallbackList.Inputs.Count > 0
                        ? fallbackList.Inputs
                        : effective.Inputs;
                    IReadOnlyList<AudioDeviceInfo> mergedOutputs = needsOutputFallback && fallbackList.Outputs.Count > 0
                        ? fallbackList.Outputs
                        : effective.Outputs;

                    if ((needsInputFallback && fallbackList.Inputs.Count > 0)
                        || (needsOutputFallback && fallbackList.Outputs.Count > 0))
                    {
                        usedFallback = true;
                    }

                    effective = new AudioDeviceList(
                        Inputs: mergedInputs,
                        Outputs: mergedOutputs,
                        SelectedInputId: effective.SelectedInputId ?? fallbackList.SelectedInputId,
                        SelectedOutputId: effective.SelectedOutputId ?? fallbackList.SelectedOutputId);
                }
                catch (OperationCanceledException)
                {
                    throw;
                }
                catch (Exception ex)
                {
                    fallbackError = ex.Message;
                }
            }

            if (IsDisposed())
            {
                return;
            }

            ApplyAudioDeviceList(effective, nativeError, usedFallback, fallbackError);
        }
        finally
        {
            IsRefreshingAudioDevices = false;
        }
    }

    /// <summary>
    /// Restores persisted audio input/output device preferences. If a saved device is
    /// missing or fails to activate, gracefully falls back to the system default device
    /// and surfaces a non-fatal warning toast.
    /// </summary>
    public async Task RestoreAudioDevicePreferencesAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (IsDisposed())
        {
            return;
        }

        Task restoreTask;
        lock (_audioRestoreSync)
        {
            if (_inFlightAudioRestoreTask is { IsCompleted: false } existing)
            {
                restoreTask = existing;
            }
            else
            {
                Task started = RestoreAudioDevicePreferencesCoreAsync(CancellationToken.None);
                _inFlightAudioRestoreTask = started;
                restoreTask = started;
                _ = started.ContinueWith(
                    completed =>
                    {
                        lock (_audioRestoreSync)
                        {
                            if (ReferenceEquals(_inFlightAudioRestoreTask, completed))
                            {
                                _inFlightAudioRestoreTask = null;
                            }
                        }
                    },
                    CancellationToken.None,
                    TaskContinuationOptions.ExecuteSynchronously,
                    TaskScheduler.Default);
            }
        }

        await restoreTask.WaitAsync(cancellationToken).ConfigureAwait(false);
    }

    private async Task RestoreAudioDevicePreferencesCoreAsync(CancellationToken cancellationToken)
    {
        AudioDevicePreferences? prefs = _audioDevicePreferenceStore?.Load();
        AudioRole resolvedRole = AudioRoleDefaults.ParseAudioRole(prefs?.AudioRole);
        _audioDeviceEnumerator?.SetPreferredAudioRole(resolvedRole);

        await RefreshAudioDevicesAsync(cancellationToken).ConfigureAwait(false);
        if (IsDisposed())
        {
            return;
        }

        _audioPreferencesRestored = true;

        if (prefs is null)
        {
            AudioRole = resolvedRole;
            await ApplyAudioRoleToTransportSafeAsync(resolvedRole, cancellationToken).ConfigureAwait(false);
            await SyncSystemDefaultEndpointPinningAsync(resolvedRole, cancellationToken).ConfigureAwait(false);
            RefreshAudioRoleStatusFromTransport();
            return;
        }

        var missingWarnings = new List<string>();
        string? savedInput = NormalizeDeviceId(prefs.InputDeviceId);
        if (savedInput is not null)
        {
            if (_inputDevices.Count == 0)
            {
                // Transient empty enumeration: preserve saved preference without spurious fallback toast.
                SelectedInputDeviceId = savedInput;
            }
            else
            {
                bool exists = _inputDevices.Any(d => string.Equals(d.Id, savedInput, StringComparison.Ordinal));
                (bool applied, _) = exists
                    ? await TryApplyInputDeviceAsync(savedInput, cancellationToken).ConfigureAwait(false)
                    : (false, (string?)null);
                if (!applied)
                {
                    await TryApplyInputDeviceAsync(null, cancellationToken).ConfigureAwait(false);
                    SelectedInputDeviceId = null;
                    missingWarnings.Add($"microphone \"{savedInput}\"");
                }
                else
                {
                    SelectedInputDeviceId = savedInput;
                }
            }
        }

        string? savedOutput = NormalizeDeviceId(prefs.OutputDeviceId);
        if (savedOutput is not null)
        {
            if (_outputDevices.Count == 0)
            {
                // Transient empty enumeration: preserve saved preference without spurious fallback toast.
                SelectedOutputDeviceId = savedOutput;
            }
            else
            {
                bool exists = _outputDevices.Any(d => string.Equals(d.Id, savedOutput, StringComparison.Ordinal));
                (bool applied, _) = exists
                    ? await TryApplyOutputDeviceAsync(savedOutput, cancellationToken).ConfigureAwait(false)
                    : (false, (string?)null);
                if (!applied)
                {
                    await TryApplyOutputDeviceAsync(null, cancellationToken).ConfigureAwait(false);
                    SelectedOutputDeviceId = null;
                    missingWarnings.Add($"output device \"{savedOutput}\"");
                }
                else
                {
                    SelectedOutputDeviceId = savedOutput;
                }
            }
        }

        bool hasAudioQualityPrefs = prefs.AudioProfile is not null
            || prefs.AudioBitrateBps is not null
            || prefs.HiResAudioEnabled is not null
            || prefs.AutoGainControlEnabled is not null;
        if (hasAudioQualityPrefs)
        {
            AudioQualityProfile parsedProfile = prefs.AudioProfile is not null
                ? AudioQualityDefaults.ParseProfile(prefs.AudioProfile)
                : AudioQualityDefaults.InferProfile(
                    prefs.AudioBitrateBps ?? _audioBitrateBps,
                    prefs.HiResAudioEnabled ?? _hiResAudioEnabled);

            (uint presetBitrate, bool presetHiRes) = AudioQualityDefaults.GetPresetValues(
                parsedProfile,
                _audioBitrateBps,
                _hiResAudioEnabled);
            uint rawBitrate = prefs.AudioBitrateBps ?? presetBitrate;
            uint resolvedBitrate = rawBitrate == 0
                ? AudioQualityDefaults.DefaultBitrateBps
                : AudioQualityDefaults.ClampBitrateBps(rawBitrate);
            bool resolvedHiRes = prefs.HiResAudioEnabled ?? presetHiRes;
            bool resolvedAgc = prefs.AutoGainControlEnabled ?? _autoGainControlEnabled;

            if (prefs.AudioProfile is null
                || ((prefs.AudioBitrateBps is not null || prefs.HiResAudioEnabled is not null)
                    && parsedProfile != AudioQualityProfile.Custom
                    && (resolvedBitrate != presetBitrate || resolvedHiRes != presetHiRes)))
            {
                parsedProfile = AudioQualityDefaults.InferProfile(resolvedBitrate, resolvedHiRes);
            }

            try
            {
                await _transport.SetAudioQualityAsync(
                    resolvedBitrate,
                    resolvedHiRes,
                    resolvedAgc,
                    cancellationToken).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                // Non-fatal: still update store properties so UI reflects persisted preferences.
            }

            AudioBitrateBps = resolvedBitrate;
            HiResAudioEnabled = resolvedHiRes;
            AutoGainControlEnabled = resolvedAgc;
            AudioQualityProfile = parsedProfile;
        }

        AudioRole = resolvedRole;
        await ApplyAudioRoleToTransportSafeAsync(resolvedRole, cancellationToken).ConfigureAwait(false);
        await SyncSystemDefaultEndpointPinningAsync(resolvedRole, cancellationToken).ConfigureAwait(false);
        RefreshAudioRoleStatusFromTransport();

        DownlinkAudioMode restoredDownlinkMode = DownlinkAudioModeExtensions.ParseOrDefault(
            prefs.DownlinkAudioMode,
            DownlinkAudioMode.Mixed);
        lock (_stateSync)
        {
            _preferredDownlinkAudioMode = restoredDownlinkMode;
            if (prefs.PerServerParticipantAudio is { Count: > 0 } savedPerServer)
            {
                foreach ((string serverKey, Dictionary<string, ParticipantAudioPreference>? speakerMap) in savedPerServer)
                {
                    if (string.IsNullOrWhiteSpace(serverKey) || speakerMap is null)
                    {
                        continue;
                    }

                    string normalizedServerKey = NormalizeAudioMixServerKey(serverKey);
                    if (!_perServerParticipantAudioPreferences.TryGetValue(normalizedServerKey, out Dictionary<string, ParticipantAudioPreference>? bucket))
                    {
                        bucket = new Dictionary<string, ParticipantAudioPreference>(StringComparer.Ordinal);
                        _perServerParticipantAudioPreferences[normalizedServerKey] = bucket;
                    }

                    foreach ((string speakerId, ParticipantAudioPreference? pref) in speakerMap)
                    {
                        if (string.IsNullOrWhiteSpace(speakerId)
                            || pref is null
                            || AudioMixConstants.IsMixerIdentity(speakerId))
                        {
                            continue;
                        }

                        var clean = new ParticipantAudioPreference(
                            Volume: ParticipantAudioPreference.NormalizeVolume(pref.Volume),
                            IsLocalMuted: pref.IsLocalMuted,
                            IsManualSplit: pref.IsManualSplit);
                        if (!clean.IsDefault && !bucket.ContainsKey(speakerId))
                        {
                            bucket[speakerId] = clean;
                        }
                    }
                }

                string activeKey = GetCurrentAudioMixServerKeyLocked();
                if (_perServerParticipantAudioPreferences.TryGetValue(activeKey, out Dictionary<string, ParticipantAudioPreference>? activeBucket))
                {
                    foreach ((string speakerId, ParticipantAudioPreference pref) in activeBucket)
                    {
                        if (!_participantAudioPreferences.ContainsKey(speakerId))
                        {
                            _participantAudioPreferences[speakerId] = pref;
                        }
                    }
                }
            }
        }

        _audioMixCoordinator.RestorePreferredMode(restoredDownlinkMode);
        OnPropertyChanged(nameof(PreferredDownlinkAudioMode));
        OnPropertyChanged(nameof(DownlinkAudioStatus));
        OnPropertyChanged(nameof(DownlinkAudioStatsSummary));

        if (missingWarnings.Count > 0)
        {
            PushToast(
                "Audio device unavailable",
                $"Saved {string.Join(" and ", missingWarnings)} could not be found. Using system default.",
                ToastSeverity.Warning);
        }
    }

    /// <summary>
    /// Switches the active audio input (microphone) device off the caller thread and persists
    /// the selection. Falls back to system default with a warning toast if unavailable.
    /// </summary>
    public async Task SetInputDeviceAsync(string? deviceId, CancellationToken cancellationToken = default)
    {
        string? normalized = NormalizeDeviceId(deviceId);
        if (normalized is not null
            && _inputDevices.Count > 0
            && !_inputDevices.Any(d => string.Equals(d.Id, normalized, StringComparison.Ordinal)))
        {
            await TryApplyInputDeviceAsync(null, cancellationToken).ConfigureAwait(false);
            SelectedInputDeviceId = null;
            string unavailableMessage = $"Input device \"{normalized}\" is unavailable. Using system default.";
            LastAudioDeviceError = unavailableMessage;
            AudioDeviceStatusMessage = unavailableMessage;
            PushToast(
                "Audio device unavailable",
                unavailableMessage,
                ToastSeverity.Warning);
            return;
        }

        string? transportInputId = ResolveTransportDeviceId(normalized, isInput: true, _audioRole);
        (bool applied, string? error) = await TryApplyInputDeviceAsync(transportInputId, cancellationToken)
            .ConfigureAwait(false);
        if (!applied && normalized is null && transportInputId is not null)
        {
            // Pinned eConsole endpoint disappeared between lookup and apply; clear pin cleanly.
            (applied, error) = await TryApplyInputDeviceAsync(null, cancellationToken).ConfigureAwait(false);
            transportInputId = null;
        }

        if (!applied)
        {
            if (normalized is not null)
            {
                await TryApplyInputDeviceAsync(null, cancellationToken).ConfigureAwait(false);
            }

            _pinnedDefaultInputId = null;
            SelectedInputDeviceId = null;
            string failureMessage = normalized is not null
                ? $"Failed to switch input device to \"{normalized}\". Using system default."
                : "Failed to reset input device to system default.";
            LastAudioDeviceError = string.IsNullOrWhiteSpace(error) ? failureMessage : error;
            AudioDeviceStatusMessage = string.IsNullOrWhiteSpace(error)
                ? failureMessage
                : $"{failureMessage} ({error})";
            PushToast(
                "Audio device unavailable",
                failureMessage,
                ToastSeverity.Warning);
            RefreshAudioRoleStatusFromTransport();
            return;
        }

        _pinnedDefaultInputId = normalized is null ? transportInputId : null;
        SelectedInputDeviceId = normalized;
        LastAudioDeviceError = null;
        SaveAudioDevicePreferences();
        RefreshAudioRoleStatusFromTransport();
    }

    /// <summary>
    /// Switches the active audio output (speaker/headset) device off the caller thread and persists
    /// the selection. Falls back to system default with a warning toast if unavailable.
    /// </summary>
    public async Task SetOutputDeviceAsync(string? deviceId, CancellationToken cancellationToken = default)
    {
        string? normalized = NormalizeDeviceId(deviceId);
        if (normalized is not null
            && _outputDevices.Count > 0
            && !_outputDevices.Any(d => string.Equals(d.Id, normalized, StringComparison.Ordinal)))
        {
            await TryApplyOutputDeviceAsync(null, cancellationToken).ConfigureAwait(false);
            SelectedOutputDeviceId = null;
            string unavailableMessage = $"Output device \"{normalized}\" is unavailable. Using system default.";
            LastAudioDeviceError = unavailableMessage;
            AudioDeviceStatusMessage = unavailableMessage;
            PushToast(
                "Audio device unavailable",
                unavailableMessage,
                ToastSeverity.Warning);
            return;
        }

        string? transportOutputId = ResolveTransportDeviceId(normalized, isInput: false, _audioRole);
        (bool applied, string? error) = await TryApplyOutputDeviceAsync(transportOutputId, cancellationToken)
            .ConfigureAwait(false);
        if (!applied && normalized is null && transportOutputId is not null)
        {
            // Pinned eConsole endpoint disappeared between lookup and apply; clear pin cleanly.
            (applied, error) = await TryApplyOutputDeviceAsync(null, cancellationToken).ConfigureAwait(false);
            transportOutputId = null;
        }

        if (!applied)
        {
            if (normalized is not null)
            {
                await TryApplyOutputDeviceAsync(null, cancellationToken).ConfigureAwait(false);
            }

            _pinnedDefaultOutputId = null;
            SelectedOutputDeviceId = null;
            string failureMessage = normalized is not null
                ? $"Failed to switch output device to \"{normalized}\". Using system default."
                : "Failed to reset output device to system default.";
            LastAudioDeviceError = string.IsNullOrWhiteSpace(error) ? failureMessage : error;
            AudioDeviceStatusMessage = string.IsNullOrWhiteSpace(error)
                ? failureMessage
                : $"{failureMessage} ({error})";
            PushToast(
                "Audio device unavailable",
                failureMessage,
                ToastSeverity.Warning);
            RefreshAudioRoleStatusFromTransport();
            return;
        }

        _pinnedDefaultOutputId = normalized is null ? transportOutputId : null;
        SelectedOutputDeviceId = normalized;
        LastAudioDeviceError = null;
        SaveAudioDevicePreferences();
        RefreshAudioRoleStatusFromTransport();
    }

    /// <summary>
    /// Applies an audio quality preset profile (<c>LowBandwidth</c>, <c>Voice</c>, <c>MusicHiFi</c>, or <c>Custom</c>)
    /// onto the voice transport and persists the selection.
    /// </summary>
    public async Task SetAudioQualityProfileAsync(
        AudioQualityProfile profile,
        CancellationToken cancellationToken = default)
    {
        (uint bitrate, bool hiRes) = AudioQualityDefaults.GetPresetValues(
            profile,
            _audioBitrateBps,
            _hiResAudioEnabled);
        await _transport.SetAudioQualityAsync(
            bitrate,
            hiRes,
            _autoGainControlEnabled,
            cancellationToken).ConfigureAwait(false);
        AudioBitrateBps = bitrate;
        HiResAudioEnabled = hiRes;
        AudioQualityProfile = profile;
        SaveAudioDevicePreferences();
        RefreshAudioRoleStatusFromTransport();
    }

    /// <summary>
    /// Updates Opus bitrate, Hi-Res Audio mode, and speech-only post-VAD AGC on the voice transport.
    /// Passing <c>0</c> for <paramref name="targetBitrateBps"/> resets to <see cref="AudioQualityDefaults.DefaultBitrateBps"/>.
    /// </summary>
    public async Task SetAudioQualityAsync(
        uint targetBitrateBps,
        bool hiResAudio,
        bool postVadAgcEnabled,
        CancellationToken cancellationToken = default)
    {
        uint clamped = targetBitrateBps == 0
            ? AudioQualityDefaults.DefaultBitrateBps
            : AudioQualityDefaults.ClampBitrateBps(targetBitrateBps);
        await _transport.SetAudioQualityAsync(
            clamped,
            hiResAudio,
            postVadAgcEnabled,
            cancellationToken).ConfigureAwait(false);
        AudioBitrateBps = clamped;
        HiResAudioEnabled = hiResAudio;
        AutoGainControlEnabled = postVadAgcEnabled;
        AudioQualityProfile = AudioQualityDefaults.InferProfile(clamped, hiResAudio);
        SaveAudioDevicePreferences();
        RefreshAudioRoleStatusFromTransport();
    }

    public Task SetAudioBitrateBpsAsync(uint bitrateBps, CancellationToken cancellationToken = default) =>
        SetAudioQualityAsync(bitrateBps, _hiResAudioEnabled, _autoGainControlEnabled, cancellationToken);

    public Task SetHiResAudioEnabledAsync(bool enabled, CancellationToken cancellationToken = default) =>
        SetAudioQualityAsync(_audioBitrateBps, enabled, _autoGainControlEnabled, cancellationToken);

    public Task SetAutoGainControlEnabledAsync(bool enabled, CancellationToken cancellationToken = default) =>
        SetAudioQualityAsync(_audioBitrateBps, _hiResAudioEnabled, enabled, cancellationToken);

    /// <summary>
    /// Switches the desktop audio session role (<see cref="AudioRole.NonDuckingMedia"/> vs
    /// <see cref="AudioRole.SystemCallMode"/>), persists it, re-evaluates device defaults, and
    /// pins or clears the concrete <c>eConsole</c> endpoint GUID when System Default is active.
    /// </summary>
    public async Task SetAudioRoleAsync(AudioRole role, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        AudioRole previousRole = _audioRole;
        _audioDeviceEnumerator?.SetPreferredAudioRole(role);
        try
        {
            await _transport.SetAudioRoleAsync(role, cancellationToken).ConfigureAwait(false);
        }
        catch
        {
            _audioDeviceEnumerator?.SetPreferredAudioRole(previousRole);
            throw;
        }

        AudioRole = role;
        SaveAudioDevicePreferences();
        await RefreshAudioDevicesAsync(cancellationToken).ConfigureAwait(false);
        await SyncSystemDefaultEndpointPinningAsync(role, cancellationToken).ConfigureAwait(false);
        RefreshAudioRoleStatusFromTransport();
    }

    private async Task ApplyAudioRoleToTransportSafeAsync(AudioRole role, CancellationToken cancellationToken)
    {
        try
        {
            await _transport.SetAudioRoleAsync(role, cancellationToken).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            // Non-fatal during startup restore; UI reflects persisted role preference.
        }
    }

    private string? ResolveTransportDeviceId(string? normalizedSelection, bool isInput, AudioRole role)
    {
        if (normalizedSelection is not null || role != AudioRole.NonDuckingMedia)
        {
            return normalizedSelection;
        }

        string? fromEnumerator = isInput
            ? _audioDeviceEnumerator?.ResolveDefaultInputDeviceId(role)
            : _audioDeviceEnumerator?.ResolveDefaultOutputDeviceId(role);
        if (!string.IsNullOrWhiteSpace(fromEnumerator))
        {
            return fromEnumerator.Trim();
        }

        IReadOnlyList<AudioDeviceInfo> devices = isInput ? _inputDevices : _outputDevices;
        AudioDeviceInfo? defaultDevice = devices.FirstOrDefault(d => d.IsDefault);
        if (defaultDevice is not null && AudioRoleDefaults.IsWasapiEndpointId(defaultDevice.Id))
        {
            return defaultDevice.Id.Trim();
        }

        return null;
    }

    private async Task SyncSystemDefaultEndpointPinningAsync(AudioRole role, CancellationToken cancellationToken)
    {
        if (_selectedInputDeviceId is null)
        {
            if (role == AudioRole.NonDuckingMedia)
            {
                string? targetInput = ResolveTransportDeviceId(null, isInput: true, role);
                if (targetInput is not null)
                {
                    (bool ok, _) = await TryApplyInputDeviceAsync(targetInput, cancellationToken).ConfigureAwait(false);
                    _pinnedDefaultInputId = ok ? targetInput : null;
                }
            }
            else if (_pinnedDefaultInputId is not null)
            {
                await TryApplyInputDeviceAsync(null, cancellationToken).ConfigureAwait(false);
                _pinnedDefaultInputId = null;
            }
        }

        if (_selectedOutputDeviceId is null)
        {
            if (role == AudioRole.NonDuckingMedia)
            {
                string? targetOutput = ResolveTransportDeviceId(null, isInput: false, role);
                if (targetOutput is not null)
                {
                    (bool ok, _) = await TryApplyOutputDeviceAsync(targetOutput, cancellationToken).ConfigureAwait(false);
                    _pinnedDefaultOutputId = ok ? targetOutput : null;
                }
            }
            else if (_pinnedDefaultOutputId is not null)
            {
                await TryApplyOutputDeviceAsync(null, cancellationToken).ConfigureAwait(false);
                _pinnedDefaultOutputId = null;
            }
        }
    }

    private void RefreshAudioRoleStatusFromTransport()
    {
        AudioRoleStatus = _transport.AudioRoleStatus;
    }

    private void ApplyAudioDeviceList(
        AudioDeviceList devices,
        string? nativeError,
        bool usedFallback,
        string? fallbackError)
    {
        InputDevices = devices.Inputs;
        OutputDevices = devices.Outputs;
        if (_selectedInputDeviceId is null
            && devices.SelectedInputId is not null
            && !string.Equals(devices.SelectedInputId, _pinnedDefaultInputId, StringComparison.OrdinalIgnoreCase))
        {
            SelectedInputDeviceId = AudioDeviceInfo.ResolveSelectedDeviceId(devices.SelectedInputId, devices.Inputs);
        }
        else if (_selectedInputDeviceId is not null
            && devices.Inputs.Count > 0
            && AudioDeviceInfo.ResolveSelectedDeviceId(_selectedInputDeviceId, devices.Inputs) is null)
        {
            SelectedInputDeviceId = null;
        }

        if (_selectedOutputDeviceId is null
            && devices.SelectedOutputId is not null
            && !string.Equals(devices.SelectedOutputId, _pinnedDefaultOutputId, StringComparison.OrdinalIgnoreCase))
        {
            SelectedOutputDeviceId = AudioDeviceInfo.ResolveSelectedDeviceId(devices.SelectedOutputId, devices.Outputs);
        }
        else if (_selectedOutputDeviceId is not null
            && devices.Outputs.Count > 0
            && AudioDeviceInfo.ResolveSelectedDeviceId(_selectedOutputDeviceId, devices.Outputs) is null)
        {
            SelectedOutputDeviceId = null;
        }

        if (nativeError is not null && fallbackError is not null)
        {
            string combined = $"Native: {nativeError}; Fallback: {fallbackError}";
            LastAudioDeviceError = combined;
            AudioDeviceStatusMessage = $"Audio device enumeration failed ({combined}).";
        }
        else if (nativeError is not null && usedFallback)
        {
            LastAudioDeviceError = nativeError;
            AudioDeviceStatusMessage =
                $"Native audio enumeration failed ({nativeError}); using Windows device fallback ({devices.Inputs.Count} input, {devices.Outputs.Count} output).";
        }
        else if (nativeError is not null)
        {
            LastAudioDeviceError = nativeError;
            AudioDeviceStatusMessage = $"Native audio enumeration failed: {nativeError}";
        }
        else if (fallbackError is not null)
        {
            LastAudioDeviceError = fallbackError;
            AudioDeviceStatusMessage = $"Fallback audio enumeration failed: {fallbackError}";
        }
        else if (usedFallback)
        {
            LastAudioDeviceError = null;
            AudioDeviceStatusMessage =
                $"Using Windows audio device fallback ({devices.Inputs.Count} input, {devices.Outputs.Count} output).";
        }
        else if (devices.Inputs.Count == 0 && devices.Outputs.Count == 0)
        {
            LastAudioDeviceError = null;
            AudioDeviceStatusMessage = "No audio input or output devices were detected.";
        }
        else
        {
            LastAudioDeviceError = null;
            AudioDeviceStatusMessage =
                $"Loaded {devices.Inputs.Count} input and {devices.Outputs.Count} output device(s).";
        }
    }

    private void OnAudioDevicesChanged(object? sender, EventArgs e)
    {
        if (IsDisposed())
        {
            return;
        }

        _ = RefreshAudioDevicesSafeAsync();
    }

    private async Task RefreshAudioDevicesSafeAsync()
    {
        try
        {
            await RefreshAudioDevicesAsync().ConfigureAwait(false);
            if (!IsDisposed() && _audioPreferencesRestored && _audioRole == AudioRole.NonDuckingMedia)
            {
                await SyncSystemDefaultEndpointPinningAsync(_audioRole, CancellationToken.None).ConfigureAwait(false);
                RefreshAudioRoleStatusFromTransport();
            }
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            if (!IsDisposed())
            {
                LastAudioDeviceError = ex.Message;
                AudioDeviceStatusMessage = $"Audio device refresh failed: {ex.Message}";
            }
        }
    }

    private static string? NormalizeDeviceId(string? deviceId) =>
        AudioDeviceInfo.IsSystemDefaultSelection(deviceId) ? null : deviceId!.Trim();

    private void SaveAudioDevicePreferences()
    {
        DownlinkAudioMode downlinkMode;
        Dictionary<string, Dictionary<string, ParticipantAudioPreference>>? perServerSnapshot = null;
        lock (_stateSync)
        {
            downlinkMode = _preferredDownlinkAudioMode;
            if (_perServerParticipantAudioPreferences.Count > 0)
            {
                var copy = new Dictionary<string, Dictionary<string, ParticipantAudioPreference>>(StringComparer.OrdinalIgnoreCase);
                foreach ((string serverKey, Dictionary<string, ParticipantAudioPreference> map) in _perServerParticipantAudioPreferences)
                {
                    if (map.Count == 0)
                    {
                        continue;
                    }

                    var inner = new Dictionary<string, ParticipantAudioPreference>(StringComparer.Ordinal);
                    foreach ((string speakerId, ParticipantAudioPreference pref) in map)
                    {
                        if (!pref.IsDefault && !AudioMixConstants.IsMixerIdentity(speakerId))
                        {
                            inner[speakerId] = pref;
                        }
                    }

                    if (inner.Count > 0)
                    {
                        copy[serverKey] = inner;
                    }
                }

                if (copy.Count > 0)
                {
                    perServerSnapshot = copy;
                }
            }
        }

        _audioDevicePreferenceStore?.Save(new AudioDevicePreferences(
            InputDeviceId: _selectedInputDeviceId,
            OutputDeviceId: _selectedOutputDeviceId,
            AudioProfile: AudioQualityDefaults.ToWireName(_audioQualityProfile),
            AudioBitrateBps: _audioBitrateBps,
            HiResAudioEnabled: _hiResAudioEnabled,
            AutoGainControlEnabled: _autoGainControlEnabled,
            AudioRole: AudioRoleDefaults.ToWireName(_audioRole),
            DownlinkAudioMode: downlinkMode.ToWireName(),
            PerServerParticipantAudio: perServerSnapshot));
    }

    private async Task<(bool Success, string? ErrorMessage)> TryApplyInputDeviceAsync(
        string? deviceId,
        CancellationToken cancellationToken)
    {
        try
        {
            await Task.Run(
                () => _transport.SetInputDeviceAsync(deviceId, cancellationToken),
                cancellationToken).ConfigureAwait(false);
            return (true, null);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            return (false, ex.Message);
        }
    }

    private async Task<(bool Success, string? ErrorMessage)> TryApplyOutputDeviceAsync(
        string? deviceId,
        CancellationToken cancellationToken)
    {
        try
        {
            await Task.Run(
                () => _transport.SetOutputDeviceAsync(deviceId, cancellationToken),
                cancellationToken).ConfigureAwait(false);
            return (true, null);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            return (false, ex.Message);
        }
    }

    public IReadOnlyList<PresenceParticipant> ServerParticipants
    {
        get
        {
            lock (_stateSync)
            {
                return _serverParticipants;
            }
        }
    }

    /// <summary>
    /// Monotonically incremented only when <see cref="Participants"/> changes structurally
    /// (join/leave/mute/deafen/volume/rename/avatar). Speaking-only flips leave this unchanged.
    /// </summary>
    public int ParticipantsStructuralRevision => Volatile.Read(ref _participantsStructuralRevision);

    /// <summary>
    /// Monotonically incremented only when <see cref="ParticipantsByChannel"/> changes structurally
    /// (join/leave/mute/deafen/volume/rename/avatar/social-list metadata). Speaking-only flips leave this unchanged.
    /// </summary>
    public int ParticipantsByChannelStructuralRevision => Volatile.Read(ref _participantsByChannelStructuralRevision);

    public IReadOnlyDictionary<string, IReadOnlyList<ParticipantState>> ParticipantsByChannel
    {
        get
        {
            lock (_stateSync)
            {
                return _participantsByChannel;
            }
        }
    }

    public IReadOnlyList<ParticipantState> GetParticipantsForChannel(string channelId)
    {
        if (string.IsNullOrEmpty(channelId))
        {
            return [];
        }

        lock (_stateSync)
        {
            return _participantsByChannel.TryGetValue(channelId, out IReadOnlyList<ParticipantState>? participants)
                ? participants
                : [];
        }
    }

    public void SetLocalAudioLevel(float level)
    {
        float clamped = float.IsFinite(level) ? Math.Clamp(level, 0f, 1f) : 0f;
        float previous = Volatile.Read(ref _localAudioLevel);
        if (Math.Abs(clamped - previous) <= 0.0005f)
        {
            return;
        }

        Volatile.Write(ref _localAudioLevel, clamped);
        Volatile.Write(ref _lastReportedLocalAudioLevel, clamped);
        OnPropertyChanged(nameof(LocalAudioLevel));
    }

    public void SetVadThresholds(float lower, float upper)
    {
        (float normalizedLower, float normalizedUpper) = VadMeterZones.NormalizeThresholds(lower, upper);
        bool changed = false;
        if (Math.Abs(normalizedLower - Volatile.Read(ref _vadLowerThreshold)) > 0.0005f)
        {
            Volatile.Write(ref _vadLowerThreshold, normalizedLower);
            changed = true;
            OnPropertyChanged(nameof(VadLowerThreshold));
        }

        if (Math.Abs(normalizedUpper - Volatile.Read(ref _vadUpperThreshold)) > 0.0005f)
        {
            Volatile.Write(ref _vadUpperThreshold, normalizedUpper);
            changed = true;
            OnPropertyChanged(nameof(VadUpperThreshold));
        }

        if (changed)
        {
            OnPropertyChanged(nameof(LocalAudioLevel));
        }
    }

    public void ReportLocalCaptureLevel(float level, double deltaMs)
    {
        ParticipantState? localParticipant = GetLocalParticipant();
        bool suppressed = IsLocalCaptureSuppressed(localParticipant);
        float lower = Volatile.Read(ref _vadLowerThreshold);
        float upper = Volatile.Read(ref _vadUpperThreshold);
        double silenceHoldMs = Volatile.Read(ref _vadSilenceHoldMs);
        float clampedLevel = (!suppressed && float.IsFinite(level))
            ? Math.Clamp(level, 0f, 1f)
            : 0f;

        bool gateFlipped;
        lock (_stateSync)
        {
            if (_disposed)
            {
                return;
            }

            bool nextOpen = _localCaptureVadGate.Evaluate(
                level,
                deltaMs,
                lower,
                upper,
                silenceHoldMs,
                suppressed);
            Volatile.Write(ref _localCaptureFallbackLevel, clampedLevel);
            bool previousOpen = Volatile.Read(ref _localCaptureVadOpen);
            gateFlipped = nextOpen != previousOpen;
            if (gateFlipped)
            {
                Volatile.Write(ref _localCaptureVadOpen, nextOpen);
            }
        }

        if (gateFlipped)
        {
            RebuildParticipantsByChannel();
            bool isLocalSpeaking = IsLocalSpeaking;
            if (_lastIsLocalSpeaking != isLocalSpeaking)
            {
                _lastIsLocalSpeaking = isLocalSpeaking;
                OnPropertyChanged(nameof(IsLocalSpeaking));
            }
        }
    }

    private void ResetLocalCaptureVad(bool rebuild = true)
    {
        bool wasOpen;
        lock (_stateSync)
        {
            _localCaptureVadGate.Reset();
            Volatile.Write(ref _localCaptureFallbackLevel, 0f);
            wasOpen = Volatile.Read(ref _localCaptureVadOpen);
            Volatile.Write(ref _localCaptureVadOpen, false);
        }

        if (rebuild && wasOpen)
        {
            RebuildParticipantsByChannel();
            bool isLocalSpeaking = IsLocalSpeaking;
            if (_lastIsLocalSpeaking != isLocalSpeaking)
            {
                _lastIsLocalSpeaking = isLocalSpeaking;
                OnPropertyChanged(nameof(IsLocalSpeaking));
            }
        }
    }

    private bool IsEffectivePttActive() =>
        _isLocalPttActive
        || (_transport is NativeVoiceTransport native && native.IsPttActive)
        || (_transport is MockVoiceTransport mock && mock.IsPttActive);

    private bool IsLocalCaptureSuppressed(ParticipantState? localParticipant) =>
        _transport.ConnectionState != VoiceConnectionState.Connected
        || _transport.IsMuted
        || _transport.IsDeafened
        || (localParticipant?.IsMuted ?? false)
        || (localParticipant?.IsDeafened ?? false)
        || (localParticipant?.IsServerMuted ?? false)
        || (localParticipant?.IsServerDeafened ?? false)
        || _loopbackMode != LoopbackMode.Off
        || _transport.LoopbackMode != LoopbackMode.Off
        || _isLoopbackUplinkPaused
        || _transport.IsLoopbackUplinkPaused
        || !_transport.IsTransmitting
        || (_transmitMode == TransmitMode.PushToTalk && !IsEffectivePttActive());

    public bool ToggleScreenShare()
    {
        Channel? channel = ActiveChannel;
        if (VoiceState != VoiceConnectionState.Connected || channel is null)
        {
            PushToast("Screen share unavailable", "Join a voice channel before sharing your screen.", ToastSeverity.Warning);
            return false;
        }

        if (!channel.AllowScreenShare && !IsScreenShareEnabled)
        {
            PushToast("Screen share disabled", $"#{channel.Name} does not allow screen sharing.", ToastSeverity.Warning);
            return false;
        }

        bool next = !IsScreenShareEnabled;
        var options = new ScreenSharePresetOptions(_screenSharePreset, _screenShareIncludeCursor);
        if (next && IsActiveChannelStreamSplit && ActiveLiveTokenRole != LiveStreamTokenRole.Broadcaster)
        {
            // Upgrade to a broadcaster token on Node B asynchronously without blocking the UI thread.
            _ = SetScreenShareEnabledAsync(true, options, CancellationToken.None);
            return true;
        }

        if (!next && IsActiveChannelStreamSplit)
        {
            _ = SetScreenShareEnabledAsync(false, null, CancellationToken.None);
            return false;
        }

        Task<int> task = _transport.SetScreenShareEnabledAsync(next, next ? options : null, CancellationToken.None);
        if (task.IsCompletedSuccessfully)
        {
            int status = task.Result;
            if (status == MumboVoiceNative.StatusOk)
            {
                IsScreenShareEnabled = next;
                LocalScreenShareError = null;
                RefreshLiveTracksSnapshot();
                PushToast(
                    next ? "Screen share active" : "Screen share stopped",
                    next
                        ? $"Sharing screen in #{channel.Name} ({options.Preset}, video only)."
                        : $"Stopped screen share for #{channel.Name}.",
                    ToastSeverity.Info);
            }
            else
            {
                string err = DescribeNativeStageError(status);
                LocalScreenShareError = err;
                PushToast("Screen share failed", err, ToastSeverity.Error);
            }

            return IsScreenShareEnabled;
        }

        _ = CompleteToggleScreenShareAsync(task, next, channel.Name, options.Preset);
        return next;
    }

    private async Task CompleteToggleScreenShareAsync(
        Task<int> task,
        bool next,
        string channelName,
        string preset)
    {
        try
        {
            int status = await task.ConfigureAwait(false);
            if (IsDisposed())
            {
                return;
            }

            if (status == MumboVoiceNative.StatusOk)
            {
                IsScreenShareEnabled = next;
                LocalScreenShareError = null;
                RefreshLiveTracksSnapshot();
                PushToast(
                    next ? "Screen share active" : "Screen share stopped",
                    next
                        ? $"Sharing screen in #{channelName} ({preset}, video only)."
                        : $"Stopped screen share for #{channelName}.",
                    ToastSeverity.Info);
            }
            else
            {
                string err = DescribeNativeStageError(status);
                LocalScreenShareError = err;
                PushToast("Screen share failed", err, ToastSeverity.Error);
            }
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            if (!IsDisposed())
            {
                LocalScreenShareError = ex.Message;
                PushToast("Screen share failed", ex.Message, ToastSeverity.Error);
            }
        }
    }

    /// <summary>Returns sanitized active live streams for <paramref name="channelId"/>.</summary>
    public IReadOnlyList<LiveStream> GetLiveStreamsForChannel(string? channelId)
    {
        if (string.IsNullOrEmpty(channelId))
        {
            return [];
        }

        lock (_stateSync)
        {
            return _liveStreamsByChannel.TryGetValue(channelId, out IReadOnlyList<LiveStream>? streams)
                ? streams
                : [];
        }
    }

    /// <summary>Returns cached channel live capability metadata for <paramref name="channelId"/>, if fetched.</summary>
    public ChannelLiveResponse? GetLiveConfigForChannel(string? channelId)
    {
        if (string.IsNullOrEmpty(channelId))
        {
            return null;
        }

        lock (_stateSync)
        {
            return _liveConfigByChannel.TryGetValue(channelId, out ChannelLiveResponse? cfg) ? cfg : null;
        }
    }

    /// <summary>Returns the count of active live streams in <paramref name="channelId"/>.</summary>
    public int GetLiveStreamCountForChannel(string? channelId) =>
        GetLiveStreamsForChannel(channelId).Count;

    /// <summary>Returns the effective independent stream audio volume in <c>[0.0, 1.0]</c>.</summary>
    public float GetStreamAudioVolume(string? trackSidOrKey)
    {
        if (!string.IsNullOrWhiteSpace(trackSidOrKey))
        {
            lock (_stateSync)
            {
                if (_streamAudioOverrides.TryGetValue(trackSidOrKey.Trim(), out float overridden))
                {
                    return overridden;
                }
            }
        }

        return LiveTracksSnapshot.DefaultScreenAudioVolume;
    }

    /// <summary>Returns the reported backend identifier for screen/WHIP audio volume control.</summary>
    public string GetScreenAudioVolumeBackend(string? trackSid = null)
    {
        LiveTracksSnapshot snapshot = LiveTracksSnapshot;
        if (!string.IsNullOrWhiteSpace(trackSid))
        {
            LiveScreenAudioTrackSnapshot? match = snapshot.ScreenAudioTracks.FirstOrDefault(
                t => string.Equals(t.TrackSid, trackSid.Trim(), StringComparison.Ordinal));
            if (match is not null && !string.IsNullOrWhiteSpace(match.VolumeBackend))
            {
                return match.VolumeBackend;
            }
        }

        return snapshot.ScreenAudioTracks.FirstOrDefault()?.VolumeBackend
            ?? LiveStageConstants.HardMuteAndSoftwareGainPendingBackend;
    }

    /// <summary>Refreshes and caches the latest <see cref="LiveTracksSnapshot"/> from the transport.</summary>
    public LiveTracksSnapshot RefreshLiveTracksSnapshot()
    {
        LiveTracksSnapshot next = _transport.GetLiveTracksSnapshot() ?? LiveTracksSnapshot.Empty;
        bool changed = false;
        lock (_stateSync)
        {
            if (!Equals(_liveTracksSnapshot, next))
            {
                _liveTracksSnapshot = next;
                changed = true;
            }
        }

        if (changed)
        {
            OnPropertyChanged(nameof(LiveTracksSnapshot));
        }

        return next;
    }

    /// <summary>Polls a decoded RGBA8888 frame for a subscribed remote video track directly from the transport.</summary>
    public VideoFramePollStatus TryPollVideoFrameRgba(
        string trackSid,
        Span<byte> destination,
        out VideoFrameMetadata metadata) =>
        _transport.TryPollVideoFrameRgba(trackSid, destination, out metadata);

    /// <summary>Fetches sanitized live streams and capability metadata from <c>GET /api/v1/channels/{id}/live</c>.</summary>
    public async Task<ChannelLiveResponse> RefreshChannelLiveStreamsAsync(
        string channelId,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        MumboApiClient client = RequireClient();
        string? token = string.Equals(GetActiveJoinTokenChannelId(), channelId, StringComparison.Ordinal)
            ? GetActiveJoinToken()
            : null;
        ChannelLiveResponse response = await client.GetChannelLiveStreamsAsync(
            channelId, token, cancellationToken).ConfigureAwait(false);

        ApplyChannelLiveResponse(response);
        if (_autoWatchLive && string.Equals(ActiveChannelId, channelId, StringComparison.Ordinal))
        {
            int limit = Math.Max(1, Math.Min(response.MaxConcurrentStreams, LiveStageConstants.MaxConcurrentStreams));
            foreach (LiveStream stream in response.Streams)
            {
                if (!stream.HasVideo || !stream.IsActive)
                {
                    continue;
                }

                if (SubscribedStreamIds.Count >= limit)
                {
                    break;
                }

                await WatchStreamAsync(stream.EffectiveKey, cancellationToken).ConfigureAwait(false);
            }
        }

        return response;
    }

    /// <summary>
    /// Enables or disables Track 1 direct screen sharing via <see cref="IVoiceTransport.SetScreenShareEnabledAsync"/>.
    /// Video-only capture limitation of Rust <c>DesktopCapturer</c> applies.
    /// </summary>
    public async Task<bool> SetScreenShareEnabledAsync(
        bool enabled,
        ScreenSharePresetOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        Channel? channel = ActiveChannel;
        if (enabled && (VoiceState != VoiceConnectionState.Connected || channel is null))
        {
            const string msg = "Join a voice channel before sharing your screen.";
            LocalScreenShareError = msg;
            PushToast("Screen share unavailable", msg, ToastSeverity.Warning);
            return false;
        }

        if (enabled && channel is not null && !channel.AllowScreenShare)
        {
            string msg = $"#{channel.Name} does not allow screen sharing.";
            LocalScreenShareError = msg;
            PushToast("Screen share disabled", msg, ToastSeverity.Warning);
            return false;
        }

        ScreenSharePresetOptions effective = options ?? new ScreenSharePresetOptions(_screenSharePreset, _screenShareIncludeCursor);
        if (enabled && !LiveStageConstants.IsValidScreenSharePreset(effective.Preset))
        {
            const string msg = "Screen share preset must be 720p30 or 1080p60.";
            LocalScreenShareError = msg;
            PushToast("Invalid preset", msg, ToastSeverity.Error);
            return false;
        }

        if (enabled)
        {
            ScreenSharePreset = effective.Preset;
            ScreenShareIncludeCursor = effective.IncludeCursor;
            if (IsActiveChannelStreamSplit && ActiveLiveTokenRole != LiveStreamTokenRole.Broadcaster && channel is not null)
            {
                string? voiceToken = GetActiveJoinToken();
                if (string.IsNullOrEmpty(voiceToken))
                {
                    const string msg = "Join a voice channel before sharing your screen.";
                    LocalScreenShareError = msg;
                    PushToast("Screen share unavailable", msg, ToastSeverity.Warning);
                    return false;
                }

                BroadcasterUpgradeOutcome upgrade;
                try
                {
                    upgrade = await EnsureSplitStreamBroadcasterConnectionAsync(
                        channel.Id,
                        voiceToken,
                        cancellationToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException)
                {
                    throw;
                }
                catch (MumboApiException ex) when (ex.IsE2eeLiveSplitForbidden)
                {
                    const string msg = "Split-node live broadcasting is disabled for end-to-end encrypted channels.";
                    LocalScreenShareError = msg;
                    SetSplitStreamError(msg, StreamRoomConnectionPhase.Failed);
                    PushToast("Screen share unavailable", msg, ToastSeverity.Warning);
                    return false;
                }
                catch (Exception ex)
                {
                    string safe = ChannelSwitchStatus.SanitizeError(ex.Message);
                    LocalScreenShareError = safe;
                    SetSplitStreamError(safe, StreamRoomConnectionPhase.Failed);
                    PushToast("Live-Stream node unavailable", safe, ToastSeverity.Error);
                    return false;
                }

                if (upgrade == BroadcasterUpgradeOutcome.Superseded)
                {
                    return false;
                }

                if (upgrade == BroadcasterUpgradeOutcome.NotSplit)
                {
                    // Server reported 409 stream_not_split; fall back cleanly to primary room.
                    await TeardownSplitStreamRoomAsync(clearRoutingMetadata: true, cancellationToken)
                        .ConfigureAwait(false);
                }
            }
        }

        int status = await _transport.SetScreenShareEnabledAsync(enabled, enabled ? effective : null, cancellationToken)
            .ConfigureAwait(false);
        if (status != MumboVoiceNative.StatusOk)
        {
            string err = DescribeNativeStageError(status);
            LocalScreenShareError = err;
            PushToast("Screen share failed", err, ToastSeverity.Error);
            return IsScreenShareEnabled;
        }

        LocalScreenShareError = null;
        IsScreenShareEnabled = enabled;
        RefreshLiveTracksSnapshot();
        if (!enabled)
        {
            await TeardownSplitStreamRoomIfIdleAsync(cancellationToken).ConfigureAwait(false);
        }

        if (channel is not null)
        {
            PushToast(
                enabled ? "Screen share active" : "Screen share stopped",
                enabled
                    ? $"Sharing screen in #{channel.Name} ({effective.Preset}, video only)."
                    : $"Stopped screen share for #{channel.Name}.",
                ToastSeverity.Info);
        }

        return enabled;
    }

    /// <summary>Subscribes to a remote stream/track on demand (capped at 2 concurrent streams).</summary>
    public async Task<bool> WatchStreamAsync(
        string streamOrTrackId,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(streamOrTrackId))
        {
            return false;
        }

        string trimmed = streamOrTrackId.Trim();
        string resolvedTrackSid = ResolveTrackSidForStreamKey(trimmed);

        int maxAllowed = GetEffectiveMaxConcurrentStreams();
        bool alreadySubscribed;
        int currentCount;
        lock (_stateSync)
        {
            alreadySubscribed = _subscribedStreamIds.Exists(id => string.Equals(id, trimmed, StringComparison.Ordinal))
                || _subscribedStreamIds.Exists(id => string.Equals(id, resolvedTrackSid, StringComparison.Ordinal));
            currentCount = _subscribedStreamIds.Count;
        }

        if (alreadySubscribed)
        {
            WatchedStreamId = resolvedTrackSid;
            return true;
        }

        if (currentCount >= maxAllowed)
        {
            PushToast(
                "Stream limit reached",
                $"You can watch at most {maxAllowed} live streams at the same time. Stop one to watch another.",
                ToastSeverity.Warning);
            return false;
        }

        if (IsActiveChannelStreamSplit && !SplitStreamStatus.IsConnected)
        {
            string? activeChannelId = ActiveChannelId;
            string? voiceToken = GetActiveJoinToken();
            if (!string.IsNullOrEmpty(activeChannelId) && !string.IsNullOrEmpty(voiceToken))
            {
                bool ready = await ConnectSplitStreamRoomNowAsync(
                    activeChannelId,
                    voiceToken,
                    ActiveLiveTokenRole ?? LiveStreamTokenRole.Viewer,
                    expectedSwitchGeneration: Volatile.Read(ref _switchGeneration),
                    cancellationToken: cancellationToken).ConfigureAwait(false);
                if (!ready && IsActiveChannelStreamSplit)
                {
                    return false;
                }
            }
        }

        int status = await _transport.SetVideoTrackSubscribedAsync(resolvedTrackSid, true, cancellationToken)
            .ConfigureAwait(false);
        if (status == MumboVoiceNative.ErrLimit)
        {
            PushToast(
                "Stream limit reached",
                $"You can watch at most {maxAllowed} live streams at the same time.",
                ToastSeverity.Warning);
            return false;
        }

        if (status != MumboVoiceNative.StatusOk)
        {
            PushToast("Unable to watch stream", DescribeNativeStageError(status), ToastSeverity.Error);
            return false;
        }

        lock (_stateSync)
        {
            if (!_subscribedStreamIds.Exists(id => string.Equals(id, resolvedTrackSid, StringComparison.Ordinal)))
            {
                _subscribedStreamIds.Add(resolvedTrackSid);
            }
        }

        WatchedStreamId = resolvedTrackSid;
        OnPropertyChanged(nameof(SubscribedStreamIds));
        RefreshLiveTracksSnapshot();
        return true;
    }

    /// <summary>Stops watching a specific stream/track, or all subscribed streams when <paramref name="streamOrTrackId"/> is null/empty.</summary>
    public async Task StopWatchingStreamAsync(
        string? streamOrTrackId = null,
        CancellationToken cancellationToken = default)
    {
        List<string> toUnsubscribe;
        lock (_stateSync)
        {
            if (string.IsNullOrWhiteSpace(streamOrTrackId))
            {
                toUnsubscribe = [.. _subscribedStreamIds];
            }
            else
            {
                string trimmed = streamOrTrackId.Trim();
                string resolved = ResolveTrackSidForStreamKey(trimmed);
                toUnsubscribe = _subscribedStreamIds
                    .Where(id => string.Equals(id, trimmed, StringComparison.Ordinal)
                        || string.Equals(id, resolved, StringComparison.Ordinal))
                    .ToList();
                if (toUnsubscribe.Count == 0)
                {
                    toUnsubscribe.Add(resolved);
                }
            }
        }

        foreach (string trackSid in toUnsubscribe)
        {
            _ = await _transport.SetVideoTrackSubscribedAsync(trackSid, false, cancellationToken)
                .ConfigureAwait(false);
        }

        string? nextFocus = null;
        bool changed = false;
        lock (_stateSync)
        {
            foreach (string trackSid in toUnsubscribe)
            {
                changed |= _subscribedStreamIds.Remove(trackSid);
            }

            if (_subscribedStreamIds.Count == 0)
            {
                nextFocus = null;
            }
            else if (_watchedStreamId is null || !_subscribedStreamIds.Exists(id => string.Equals(id, _watchedStreamId, StringComparison.Ordinal)))
            {
                nextFocus = _subscribedStreamIds[0];
            }
            else
            {
                nextFocus = _watchedStreamId;
            }
        }

        WatchedStreamId = nextFocus;
        if (changed)
        {
            OnPropertyChanged(nameof(SubscribedStreamIds));
        }

        RefreshLiveTracksSnapshot();
        await TeardownSplitStreamRoomIfIdleAsync(cancellationToken).ConfigureAwait(false);
    }

    /// <summary>Switches the focused primary stream among currently subscribed streams.</summary>
    public void FocusWatchedStream(string streamOrTrackId)
    {
        if (string.IsNullOrWhiteSpace(streamOrTrackId))
        {
            return;
        }

        string resolved = ResolveTrackSidForStreamKey(streamOrTrackId.Trim());
        lock (_stateSync)
        {
            if (!_subscribedStreamIds.Exists(id => string.Equals(id, resolved, StringComparison.Ordinal)))
            {
                return;
            }
        }

        WatchedStreamId = resolved;
    }

    /// <summary>
    /// Sets independent playback volume for a screen_share_audio / WHIP audio track in <c>[0.0, 1.0]</c>
    /// without modifying voice channel mute/deafen or participant mic volume.
    /// </summary>
    public async Task<int> SetStreamAudioVolumeAsync(
        string? trackSid,
        float volume,
        CancellationToken cancellationToken = default)
    {
        float clamped = LiveStageConstants.ClampScreenAudioVolume(volume);
        string? normalized = string.IsNullOrWhiteSpace(trackSid) ? null : trackSid.Trim();
        int status = await _transport.SetScreenAudioVolumeAsync(normalized, clamped, cancellationToken)
            .ConfigureAwait(false);
        if (status == MumboVoiceNative.StatusOk)
        {
            lock (_stateSync)
            {
                if (normalized is not null)
                {
                    _streamAudioOverrides[normalized] = clamped;
                }
            }

            OnPropertyChanged(nameof(StreamAudioOverrides));
            RefreshLiveTracksSnapshot();
        }

        return status;
    }

    /// <summary>
    /// Creates an ephemeral WHIP ingress endpoint for the currently joined channel.
    /// Fails closed on E2EE channels and never persists, logs, or toasts <c>stream_key</c> or <c>whip_url</c>.
    /// </summary>
    public async Task<EphemeralWhipSession?> CreateWhipIngressAsync(
        string? title = null,
        string preset = LiveStageConstants.PresetBypass,
        string? password = null,
        CancellationToken cancellationToken = default)
    {
        MumboApiClient client = RequireClient();
        Channel? channel = ActiveChannel;
        string? joinToken = GetActiveJoinToken();
        if (VoiceState != VoiceConnectionState.Connected || channel is null || string.IsNullOrEmpty(joinToken))
        {
            const string msg = "Join a voice channel before creating a WHIP stream.";
            WhipError = msg;
            PushToast("WHIP unavailable", msg, ToastSeverity.Warning);
            return null;
        }

        ChannelLiveResponse? liveCfg = GetLiveConfigForChannel(channel.Id);
        if (channel.E2eeEnabled || (liveCfg is not null && liveCfg.E2eeEnabled))
        {
            const string msg = "WHIP ingest is unavailable in end-to-end encrypted channels. Use Quick Share instead.";
            WhipError = msg;
            PushToast("Disabled in E2EE channel", msg, ToastSeverity.Warning);
            return null;
        }

        string normalizedPreset = string.IsNullOrWhiteSpace(preset)
            ? LiveStageConstants.PresetBypass
            : preset.Trim();
        if (!LiveStageConstants.IsValidWhipPreset(normalizedPreset))
        {
            const string msg = "Invalid live preset. Choose bypass, 720p30, or 1080p60.";
            WhipError = msg;
            PushToast("Invalid preset", msg, ToastSeverity.Error);
            return null;
        }

        string? normalizedTitle = string.IsNullOrWhiteSpace(title) ? null : title.Trim();
        if (!LiveStageConstants.IsValidWhipTitle(normalizedTitle))
        {
            string msg = $"Stream title must be {LiveStageConstants.MaxWhipTitleRunes} characters or fewer.";
            WhipError = msg;
            PushToast("Invalid title", msg, ToastSeverity.Error);
            return null;
        }

        string? memoryPassword = string.IsNullOrEmpty(password) ? null : password;
        IsWhipBusy = true;
        WhipError = null;
        WipeEphemeralWhipSession();
        try
        {
            CreateWhipIngressResponse response = await client.CreateWhipIngressAsync(
                channel.Id,
                joinToken,
                new CreateWhipIngressRequest(
                    Title: normalizedTitle,
                    Preset: normalizedPreset,
                    Password: memoryPassword),
                cancellationToken).ConfigureAwait(false);

            // Abort storing the secret if user disconnected or switched rooms while in flight.
            if (IsDisposed()
                || VoiceState != VoiceConnectionState.Connected
                || !string.Equals(ActiveChannelId, channel.Id, StringComparison.Ordinal))
            {
                try
                {
                    _ = await client.DeleteWhipIngressAsync(
                        channel.Id, joinToken, response.IngressId, CancellationToken.None).ConfigureAwait(false);
                }
                catch
                {
                    // Best-effort cleanup of orphaned ingress.
                }

                return null;
            }

            var session = new EphemeralWhipSession(response);
            lock (_stateSync)
            {
                _ephemeralWhipSession?.Wipe();
                _ephemeralWhipSession = session;
            }

            OnPropertyChanged(nameof(EphemeralWhipSession));
            PushToast("WHIP endpoint ready", "One-time stream key generated. Copy it before closing the dialog.", ToastSeverity.Success);
            return session;
        }
        catch (MumboApiException ex)
        {
            string friendly = MapLiveApiError(ex);
            WhipError = friendly;
            PushToast("WHIP creation failed", friendly, ToastSeverity.Error);
            return null;
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            string safe = ChannelSwitchStatus.SanitizeError(ex.Message);
            WhipError = safe;
            PushToast("WHIP creation failed", safe, ToastSeverity.Error);
            return null;
        }
        finally
        {
            IsWhipBusy = false;
        }
    }

    /// <summary>Deletes the active WHIP ingress endpoint (if any) and unconditionally wipes the in-memory secret.</summary>
    public async Task StopWhipIngressAsync(CancellationToken cancellationToken = default)
    {
        EphemeralWhipSession? session;
        lock (_stateSync)
        {
            session = _ephemeralWhipSession;
        }

        string? ingressId = session?.IngressId;
        string? channelId = session?.ChannelId;
        string? joinToken = GetActiveJoinToken();
        MumboApiClient? client = _apiClient;

        IsWhipBusy = true;
        try
        {
            if (client is not null
                && !string.IsNullOrEmpty(joinToken)
                && !string.IsNullOrEmpty(ingressId)
                && !string.IsNullOrEmpty(channelId))
            {
                _ = await client.DeleteWhipIngressAsync(channelId, joinToken, ingressId, cancellationToken)
                    .ConfigureAwait(false);
            }

            WhipError = null;
            PushToast("WHIP stream stopped", "Ingress endpoint deleted and stream key cleared from memory.", ToastSeverity.Info);
        }
        catch (MumboApiException ex)
        {
            string friendly = MapLiveApiError(ex);
            WhipError = friendly;
            PushToast("Stop WHIP failed", friendly, ToastSeverity.Error);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            string safe = ChannelSwitchStatus.SanitizeError(ex.Message);
            WhipError = safe;
            PushToast("Stop WHIP failed", safe, ToastSeverity.Error);
        }
        finally
        {
            WipeEphemeralWhipSession();
            IsWhipBusy = false;
        }
    }

    /// <summary>Stops any active WHIP ingress endpoint, wipes its secret, and creates a fresh endpoint.</summary>
    public async Task<EphemeralWhipSession?> ResetWhipIngressAsync(
        string? title = null,
        string preset = LiveStageConstants.PresetBypass,
        string? password = null,
        CancellationToken cancellationToken = default)
    {
        if (EphemeralWhipSession is not null)
        {
            await StopWhipIngressAsync(cancellationToken).ConfigureAwait(false);
        }
        else
        {
            WipeEphemeralWhipSession();
        }

        return await CreateWhipIngressAsync(title, preset, password, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>Closes the Go Live dialog and immediately zeroizes any held WHIP secret.</summary>
    public void CloseGoLiveDialog()
    {
        IsGoLiveDialogOpen = false;
        WipeEphemeralWhipSession();
        WhipError = null;
    }

    /// <summary>Cryptographically zeroizes and releases the in-memory WHIP session immediately.</summary>
    public void WipeEphemeralWhipSession()
    {
        EphemeralWhipSession? existing;
        lock (_stateSync)
        {
            existing = _ephemeralWhipSession;
            _ephemeralWhipSession = null;
        }

        if (existing is not null)
        {
            existing.Wipe();
            OnPropertyChanged(nameof(EphemeralWhipSession));
        }
    }

    /// <summary>Maps control-plane live/WHIP error codes to concise user-facing messages.</summary>
    public static string MapLiveApiError(MumboApiException ex)
    {
        ArgumentNullException.ThrowIfNull(ex);
        return ex.ErrorCode switch
        {
            "e2ee_ingress_forbidden" => "WHIP ingest is disabled in end-to-end encrypted channels. Use Quick Share instead.",
            "live_stream_limit_reached" => "This channel has reached its maximum number of concurrent live streams.",
            "screen_share_forbidden" => "You do not have permission to broadcast in this channel.",
            "stream_not_split" => "This channel is using single-node routing instead of a split Live-Stream node.",
            "e2ee_live_split_forbidden" => "Split-node live streaming is disabled for end-to-end encrypted channels.",
            "channel_password_required" => "This channel requires a password to start a WHIP stream.",
            "invalid_channel_password" => "The channel password you entered is incorrect.",
            "ingress_unavailable" => "WHIP live streaming is currently unavailable on this server.",
            "ingress_error" => "The streaming ingress service encountered an error. Please try again.",
            "invalid_live_preset" => "Invalid stream preset. Select bypass, 720p30, or 1080p60.",
            "ingress_not_found" => "This WHIP stream endpoint no longer exists.",
            "invalid_request" => "The stream request was invalid. Check title length and preset.",
            "unauthorized" => "Your channel session expired. Rejoin the channel and try again.",
            "forbidden" => "You do not have permission to perform this live stream action.",
            _ => ChannelSwitchStatus.SanitizeError(ex.Message),
        };
    }

    private static string DescribeNativeStageError(int statusCode) => statusCode switch
    {
        MumboVoiceNative.ErrLimit => "Maximum of 2 concurrent live streams reached.",
        MumboVoiceNative.ErrInvalidArg => "Screen sharing is not permitted or the preset is invalid.",
        MumboVoiceNative.ErrJson => "Invalid screen share configuration payload.",
        MumboVoiceNative.ErrTransport => "Screen share capture is unavailable or voice transport is disconnected.",
        MumboVoiceNative.ErrNull => "Voice transport handle is not initialized.",
        _ => $"Live stage operation failed (code {statusCode}).",
    };

    private int GetEffectiveMaxConcurrentStreams()
    {
        string? channelId = ActiveChannelId;
        ChannelLiveResponse? cfg = GetLiveConfigForChannel(channelId);
        int serverMax = cfg is { MaxConcurrentStreams: > 0 }
            ? cfg.MaxConcurrentStreams
            : LiveStageConstants.MaxConcurrentStreams;
        return Math.Max(1, Math.Min(serverMax, LiveStageConstants.MaxConcurrentStreams));
    }

    private string ResolveTrackSidForStreamKey(string key)
    {
        lock (_stateSync)
        {
            foreach (IReadOnlyList<LiveStream> list in _liveStreamsByChannel.Values)
            {
                LiveStream? match = list.FirstOrDefault(s =>
                    string.Equals(s.StreamId, key, StringComparison.Ordinal)
                    || string.Equals(s.TrackSid, key, StringComparison.Ordinal));
                if (match is not null && !string.IsNullOrWhiteSpace(match.TrackSid))
                {
                    return match.TrackSid;
                }
            }
        }

        return key;
    }

    private void ApplyChannelLiveResponse(ChannelLiveResponse response)
    {
        List<LiveStream> active = (response.Streams ?? [])
            .Where(s => s.IsActive)
            .ToList();
        bool configChanged;
        bool streamsChanged;
        bool badgeChanged;
        lock (_stateSync)
        {
            string? prevBadge = _liveConfigByChannel.TryGetValue(response.ChannelId, out ChannelLiveResponse? prevConfig)
                ? prevConfig.SplitBadgeLabel
                : null;
            configChanged = prevConfig is null || !ChannelLiveResponsesEqual(prevConfig, response);
            if (configChanged)
            {
                _liveConfigByChannel[response.ChannelId] = response;
            }

            streamsChanged = !_liveStreamsByChannel.TryGetValue(response.ChannelId, out IReadOnlyList<LiveStream>? prevStreams)
                || !LiveStreamListsEqual(prevStreams, active);
            if (streamsChanged)
            {
                _liveStreamsByChannel[response.ChannelId] = active;
            }

            badgeChanged = !string.Equals(prevBadge, response.SplitBadgeLabel, StringComparison.Ordinal);
        }

        if (configChanged)
        {
            OnPropertyChanged(nameof(LiveConfigByChannel));
        }

        if (streamsChanged)
        {
            OnPropertyChanged(nameof(LiveStreamsByChannel));
        }

        if (badgeChanged)
        {
            OnPropertyChanged(nameof(SplitNodeBadgeLabel));
        }
    }

    private void UpsertLiveStream(LiveStream stream)
    {
        if (string.IsNullOrWhiteSpace(stream.ChannelId) || string.IsNullOrWhiteSpace(stream.StreamId))
        {
            return;
        }

        lock (_stateSync)
        {
            var next = _liveStreamsByChannel.TryGetValue(stream.ChannelId, out IReadOnlyList<LiveStream>? existing)
                ? existing.ToList()
                : [];
            int index = next.FindIndex(s => string.Equals(s.StreamId, stream.StreamId, StringComparison.Ordinal));
            if (index >= 0)
            {
                next[index] = stream;
            }
            else
            {
                next.Add(stream);
            }

            _liveStreamsByChannel[stream.ChannelId] = next;
        }

        OnPropertyChanged(nameof(LiveStreamsByChannel));
    }

    private string? RemoveLiveStream(LiveStream stream, out bool listChanged)
    {
        listChanged = false;
        if (string.IsNullOrWhiteSpace(stream.ChannelId) || string.IsNullOrWhiteSpace(stream.StreamId))
        {
            return null;
        }

        string? removedTrackKey = null;
        lock (_stateSync)
        {
            if (_liveStreamsByChannel.TryGetValue(stream.ChannelId, out IReadOnlyList<LiveStream>? existing))
            {
                LiveStream? match = existing.FirstOrDefault(s =>
                    string.Equals(s.StreamId, stream.StreamId, StringComparison.Ordinal));
                if (match is not null)
                {
                    removedTrackKey = !string.IsNullOrWhiteSpace(match.TrackSid)
                        ? match.TrackSid
                        : (!string.IsNullOrWhiteSpace(stream.TrackSid) ? stream.TrackSid : stream.StreamId);
                    var next = existing.Where(s =>
                        !string.Equals(s.StreamId, stream.StreamId, StringComparison.Ordinal)).ToList();
                    if (next.Count == 0)
                    {
                        _liveStreamsByChannel.Remove(stream.ChannelId);
                    }
                    else
                    {
                        _liveStreamsByChannel[stream.ChannelId] = next;
                    }

                    listChanged = true;
                }
            }
        }

        return removedTrackKey ?? (!string.IsNullOrWhiteSpace(stream.TrackSid) ? stream.TrackSid : stream.StreamId);
    }

    private void ResetLiveStageLocalState(bool clearChannelStreams)
    {
        List<string> toUnsubscribe;
        bool hadSubs;
        bool hadOverrides;
        bool hadStreams = false;
        lock (_stateSync)
        {
            toUnsubscribe = [.. _subscribedStreamIds];
            hadSubs = _subscribedStreamIds.Count > 0;
            _subscribedStreamIds.Clear();
            hadOverrides = _streamAudioOverrides.Count > 0;
            _streamAudioOverrides.Clear();
            _liveTracksSnapshot = LiveTracksSnapshot.Empty;
            if (clearChannelStreams)
            {
                hadStreams = _liveStreamsByChannel.Count > 0 || _liveConfigByChannel.Count > 0;
                _liveStreamsByChannel.Clear();
                _liveConfigByChannel.Clear();
            }
        }

        foreach (string trackSid in toUnsubscribe)
        {
            try
            {
                _ = _transport.SetVideoTrackSubscribedAsync(trackSid, false, CancellationToken.None);
            }
            catch
            {
                // Best-effort unsubscribe during cleanup.
            }
        }

        if (_isScreenShareEnabled)
        {
            try
            {
                _ = _transport.SetScreenShareEnabledAsync(false, null, CancellationToken.None);
            }
            catch
            {
                // Best-effort stop during cleanup.
            }

            IsScreenShareEnabled = false;
        }

        LocalScreenShareError = null;
        WatchedStreamId = null;
        if (hadSubs)
        {
            OnPropertyChanged(nameof(SubscribedStreamIds));
        }

        if (hadOverrides)
        {
            OnPropertyChanged(nameof(StreamAudioOverrides));
        }

        if (hadStreams)
        {
            OnPropertyChanged(nameof(LiveStreamsByChannel));
            OnPropertyChanged(nameof(LiveConfigByChannel));
        }

        OnPropertyChanged(nameof(LiveTracksSnapshot));
    }

    private async Task RefreshChannelLiveStreamsSilentAsync(
        string channelId,
        ulong generation,
        ulong postJoinGeneration,
        CancellationToken cancellationToken)
    {
        try
        {
            if (!await WaitForPostJoinDeferralAsync(generation, postJoinGeneration, cancellationToken)
                    .ConfigureAwait(false))
            {
                return;
            }

            await RefreshChannelLiveStreamsAsync(channelId, cancellationToken).ConfigureAwait(false);
        }
        catch
        {
            // Keep existing live stream state if server does not support /live, is cancelled, or returns transient error.
        }
    }

    public bool ToggleCamera()
    {
        Channel? channel = ActiveChannel;
        if (VoiceState != VoiceConnectionState.Connected || channel is null)
        {
            PushToast("Camera unavailable", "Join a voice channel before enabling camera video.", ToastSeverity.Warning);
            return false;
        }

        if (!channel.AllowVideo && !IsCameraEnabled)
        {
            PushToast("Camera disabled", $"#{channel.Name} does not allow camera video.", ToastSeverity.Warning);
            return false;
        }

        IsCameraEnabled = !IsCameraEnabled;
        PushToast(
            IsCameraEnabled ? "Camera requested" : "Camera turned off",
            IsCameraEnabled
                ? $"Camera state active for #{channel.Name}. Media publishing requires native LiveKit video track support."
                : $"Turned off camera for #{channel.Name}.",
            ToastSeverity.Info);
        return IsCameraEnabled;
    }

    public IReadOnlyList<ChatMessage> GetChatMessages(string? channelId)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            return [];
        }

        lock (_stateSync)
        {
            return _chatMessagesByChannel.TryGetValue(channelId, out List<ChatMessage>? list)
                ? list.ToArray()
                : [];
        }
    }

    /// <summary>
    /// Legacy offline local-memory send stub retained for unit-test compatibility.
    /// Production WinUI submissions route through <see cref="SendChatMessageAsync"/>.
    /// </summary>
    public bool SendChatMessage(string channelId, string body)
    {
        if (string.IsNullOrWhiteSpace(channelId) || string.IsNullOrWhiteSpace(body))
        {
            return false;
        }

        if (VoiceState != VoiceConnectionState.Connected
            || !string.Equals(ActiveChannelId, channelId, StringComparison.Ordinal))
        {
            PushToast("Chat unavailable", "Join this channel to send messages.", ToastSeverity.Warning);
            return false;
        }

        string trimmed = body.Trim();
        string identity;
        string displayName;
        lock (_stateSync)
        {
            identity = GetEffectiveLocalIdentityUnderLock() ?? "local";
            displayName = GetEffectiveLocalDisplayNameUnderLock() ?? identity;
        }
        var message = new ChatMessage(
            Id: Guid.NewGuid().ToString("N"),
            ChannelId: channelId,
            SenderIdentity: identity,
            SenderDisplayName: displayName,
            Body: trimmed,
            SentAt: DateTimeOffset.Now,
            IsSystem: false);

        if (UpsertChatMessageLocked(message))
        {
            OnPropertyChanged("ChatMessages");
        }

        return true;
    }

    public bool HasLoadedChatHistory(string channelId)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            return false;
        }

        lock (_stateSync)
        {
            return _chatHistoryHasMoreByChannel.ContainsKey(channelId.Trim());
        }
    }

    public bool IsLoadingChatHistory(string channelId)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            return false;
        }

        lock (_stateSync)
        {
            return _isLoadingChatHistoryByChannel.Contains(channelId.Trim());
        }
    }

    /// <summary>
    /// Loads cursor-paginated channel history from <c>GET /api/v1/channels/{id}/messages</c>.
    /// Reverses newest-first server pages into chronological order, deduplicates idempotently,
    /// and guards against stale session/channel responses.
    /// </summary>
    public Task<bool> LoadChannelHistoryAsync(
        string channelId,
        bool loadMore = false,
        int limit = 50,
        CancellationToken cancellationToken = default) =>
        LoadChannelHistoryCoreAsync(
            channelId,
            loadMore,
            limit,
            SynchronizationContext.Current,
            cancellationToken);

    private Task<bool> LoadChannelHistoryIfNeededAsync(string channelId)
    {
        if (HasLoadedChatHistory(channelId) || IsLoadingChatHistory(channelId))
        {
            return Task.FromResult(false);
        }

        return LoadChannelHistorySilentAsync(channelId);
    }

    private async Task<bool> LoadChannelHistorySilentAsync(string channelId)
    {
        try
        {
            return await LoadChannelHistoryCoreAsync(
                channelId,
                loadMore: false,
                limit: 50,
                uiContext: SynchronizationContext.Current,
                cancellationToken: CancellationToken.None).ConfigureAwait(false);
        }
        catch
        {
            return false;
        }
    }

    private async Task<bool> LoadChannelHistoryCoreAsync(
        string channelId,
        bool loadMore,
        int limit,
        SynchronizationContext? uiContext,
        CancellationToken cancellationToken)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            return false;
        }

        string trimmedChannelId = channelId.Trim();
        SessionScopeSnapshot scope;
        string? cursor = null;
        long expectedEpoch;
        long expectedChannelGeneration;

        lock (_stateSync)
        {
            if (_disposed || _apiClient is null)
            {
                return false;
            }

            string? channelToken = !string.IsNullOrEmpty(_activeJoinToken)
                && string.Equals(_activeJoinTokenChannelId, trimmedChannelId, StringComparison.Ordinal)
                ? _activeJoinToken
                : null;

            if (_isLoadingChatHistoryByChannel.Contains(trimmedChannelId))
            {
                if (channelToken is not null && _joinedReloadWantedByChannel.ContainsKey(trimmedChannelId))
                {
                    _joinedReloadWantedByChannel[trimmedChannelId] = true;
                }

                return false;
            }

            if (loadMore
                && _chatHistoryHasMoreByChannel.TryGetValue(trimmedChannelId, out bool hasMore)
                && !hasMore)
            {
                return false;
            }

            if (loadMore)
            {
                _chatHistoryCursorByChannel.TryGetValue(trimmedChannelId, out cursor);
            }

            scope = CaptureSessionScopeUnderLock(channelToken);
            expectedEpoch = _chatSessionEpoch;
            _chatHistoryGenerationByChannel.TryGetValue(trimmedChannelId, out expectedChannelGeneration);
            _isLoadingChatHistoryByChannel.Add(trimmedChannelId);
            if (channelToken is null)
            {
                _joinedReloadWantedByChannel[trimmedChannelId] = false;
            }
            else
            {
                _joinedReloadWantedByChannel.Remove(trimmedChannelId);
            }
        }

        MumboApiClient client = scope.Client!;
        string? bearerToken = scope.JoinToken;

        try
        {
            MessageListResponse response = await client.ListChannelMessagesAsync(
                channelId: trimmedChannelId,
                before: cursor,
                limit: limit,
                bearerToken: bearerToken,
                cancellationToken: cancellationToken).ConfigureAwait(false);

            bool anyChanged = false;
            bool readStateChanged = false;
            bool accepted;
            lock (_stateSync)
            {
                _chatHistoryGenerationByChannel.TryGetValue(trimmedChannelId, out long currentChannelGeneration);
                if (_disposed
                    || _chatSessionEpoch != expectedEpoch
                    || currentChannelGeneration != expectedChannelGeneration
                    || !IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: false))
                {
                    accepted = false;
                }
                else
                {
                    accepted = true;
                    IReadOnlyList<MessageDto> page = response.Messages ?? [];
                    for (int i = page.Count - 1; i >= 0; i--)
                    {
                        MessageDto dto = page[i];
                        if (!IsPublicChannelMessage(dto))
                        {
                            continue;
                        }

                        if (!string.IsNullOrWhiteSpace(dto.ChannelId)
                            && !string.Equals(dto.ChannelId.Trim(), trimmedChannelId, StringComparison.Ordinal))
                        {
                            continue;
                        }

                        ChatMessage mapped = MapMessageDtoToChatMessage(dto, trimmedChannelId);
                        if (UpsertChatMessageUnderLock(mapped))
                        {
                            anyChanged = true;
                        }
                    }

                    if (!string.IsNullOrWhiteSpace(response.NextCursor))
                    {
                        _chatHistoryCursorByChannel[trimmedChannelId] = response.NextCursor.Trim();
                    }
                    else if (!response.HasMore)
                    {
                        _chatHistoryCursorByChannel.Remove(trimmedChannelId);
                    }

                    _chatHistoryHasMoreByChannel[trimmedChannelId] = response.HasMore;

                    if (response.ReadCursor is { } readCursor)
                    {
                        if (MergeChannelReadCursorsUnderLock(trimmedChannelId, [readCursor]))
                        {
                            readStateChanged = true;
                        }

                        if (ApplySelfChannelCursorUnreadUnderLock(trimmedChannelId, readCursor, scope.EventSequence))
                        {
                            readStateChanged = true;
                        }
                    }

                    if (response.ReadCursors is { Count: > 0 } readCursors
                        && MergeChannelReadCursorsUnderLock(trimmedChannelId, readCursors))
                    {
                        readStateChanged = true;
                    }
                }
            }

            if (accepted && anyChanged)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            if (accepted && readStateChanged)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ReadReceipts"));
            }

            return accepted;
        }
        catch (OperationCanceledException)
        {
            return false;
        }
        catch (Exception)
        {
            return false;
        }
        finally
        {
            bool reloadAfterJoin = false;
            lock (_stateSync)
            {
                if (_chatSessionEpoch == expectedEpoch)
                {
                    _chatHistoryGenerationByChannel.TryGetValue(trimmedChannelId, out long currentChannelGeneration);
                    if (currentChannelGeneration == expectedChannelGeneration)
                    {
                        _isLoadingChatHistoryByChannel.Remove(trimmedChannelId);
                        _joinedReloadWantedByChannel.Remove(trimmedChannelId, out reloadAfterJoin);
                    }
                }
            }

            if (reloadAfterJoin)
            {
                _ = LoadChannelHistoryCoreAsync(trimmedChannelId, loadMore: false, limit: 50, uiContext, CancellationToken.None);
            }
        }
    }

    public MumboAttachmentCache AttachmentCache => _attachmentCache;

    public bool HasActiveJoinToken
    {
        get
        {
            lock (_stateSync)
            {
                return !string.IsNullOrEmpty(_activeJoinToken);
            }
        }
    }

    public AttachmentResponse? GetAttachmentMetadata(string? attachmentId)
    {
        if (string.IsNullOrWhiteSpace(attachmentId))
        {
            return null;
        }

        lock (_stateSync)
        {
            return _attachmentMetadataById.TryGetValue(attachmentId, out AttachmentResponse? meta)
                ? meta
                : null;
        }
    }

    public void RememberAttachmentMetadata(AttachmentResponse attachment)
    {
        ArgumentNullException.ThrowIfNull(attachment);
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachment.Id))
        {
            return;
        }

        lock (_stateSync)
        {
            if (_disposed)
            {
                return;
            }

            _attachmentMetadataById[attachment.Id] = attachment;
        }
    }

    /// <summary>
    /// Maps attachment upload or picker exceptions to concise, visible, zero-secret error strings.
    /// Never echoes local file paths, tokens, URLs, server error bodies, or direct-message content.
    /// </summary>
    public static string FormatAttachmentUploadFailureMessage(
        Exception ex,
        string fallback = "Image upload failed.") => ex switch
    {
        TimeoutException or TaskCanceledException => "Request timed out. Please try again.",
        MumboApiException api when api.StatusCode == HttpStatusCode.RequestEntityTooLarge =>
            $"Image exceeds the {AttachmentUploadLimits.FormatFileSize(AttachmentUploadLimits.MaxUploadBytes)} upload limit.",
        MumboApiException api when api.StatusCode == HttpStatusCode.UnsupportedMediaType =>
            "Only PNG, JPEG, GIF, and WebP images are supported.",
        MumboApiException api when api.StatusCode == HttpStatusCode.TooManyRequests =>
            "Too many uploads right now. Please wait and try again.",
        MumboApiException api when api.StatusCode == HttpStatusCode.Unauthorized =>
            "Your session expired. Rejoin a channel and try again.",
        MumboApiException api when api.StatusCode == HttpStatusCode.Forbidden =>
            "You do not have permission to upload images here.",
        MumboApiException api when api.StatusCode == HttpStatusCode.Conflict
            && string.Equals(api.ErrorCode, "e2ee_attachment_plaintext_forbidden", StringComparison.OrdinalIgnoreCase) =>
            "Plaintext images cannot be uploaded to an encrypted channel.",
        MumboApiException api when api.StatusCode == HttpStatusCode.Conflict
            && string.Equals(api.ErrorCode, "direct_messages_disabled", StringComparison.OrdinalIgnoreCase) =>
            "Direct messages are disabled on this server.",
        MumboApiException api when api.StatusCode == HttpStatusCode.Conflict =>
            "The server rejected this image for the current conversation. Remove and re-attach it.",
        MumboApiException api when api.StatusCode == HttpStatusCode.NotFound =>
            "Upload endpoint or recipient was not found.",
        MumboApiException api when api.StatusCode == HttpStatusCode.BadRequest =>
            "The server rejected this image upload request.",
        MumboApiException api when (int)api.StatusCode >= 500 =>
            $"Server error ({(int)api.StatusCode}). Please try again.",
        MumboApiException api => $"Upload failed ({(int)api.StatusCode}).",
        HttpRequestException => "Unable to reach the server. Check your connection and try again.",
        InvalidDataException => "The image file is invalid or exceeds the processing limit.",
        UnauthorizedAccessException => "Permission denied while reading the file.",
        IOException => "Could not read the image file or connection was lost.",
        InvalidOperationException op when op.Message is
            "Connect to a server first."
            or "Join a channel to authenticate image attachment requests."
            or "Join a channel before uploading image attachments." => op.Message,
        ArgumentException => "Invalid image upload target or payload.",
        _ => fallback,
    };

    /// <summary>
    /// Uploads an image attachment using the in-memory channel join JWT without logging or caching the token.
    /// Sends strictly one of <c>channel_id</c> or <c>recipient_identity</c> (never both), and records the
    /// bound target so an uploaded attachment cannot be sent to a different conversation after switching.
    /// </summary>
    public async Task<AttachmentResponse> UploadPendingAttachmentAsync(
        byte[] data,
        string mimeType,
        string fileName,
        string? channelId = null,
        string? recipientIdentity = null,
        CancellationToken cancellationToken = default)
    {
        string? trimmedChannelId = string.IsNullOrWhiteSpace(channelId) ? null : channelId.Trim();
        string? trimmedRecipient = string.IsNullOrWhiteSpace(recipientIdentity) ? null : recipientIdentity.Trim();
        if (trimmedChannelId is not null && trimmedRecipient is not null)
        {
            throw new ArgumentException(
                "Specify either channelId or recipientIdentity, not both.",
                nameof(recipientIdentity));
        }

        MumboApiClient client;
        string token;
        SessionScopeSnapshot scope;
        long expectedAttachmentEpoch;
        string? targetChannelId;
        string? targetRecipientIdentity;

        lock (_stateSync)
        {
            if (_disposed || _apiClient is null)
            {
                throw new InvalidOperationException("Connect to a server first.");
            }

            if (string.IsNullOrEmpty(_activeJoinToken))
            {
                throw new InvalidOperationException("Join a channel to authenticate image attachment requests.");
            }

            client = _apiClient;
            token = _activeJoinToken;
            scope = CaptureSessionScopeUnderLock(token);
            expectedAttachmentEpoch = Volatile.Read(ref _attachmentSessionEpoch);

            if (trimmedRecipient is not null)
            {
                targetRecipientIdentity = trimmedRecipient;
                targetChannelId = null;
            }
            else if (trimmedChannelId is not null)
            {
                targetRecipientIdentity = null;
                targetChannelId = trimmedChannelId;
            }
            else if (!string.IsNullOrWhiteSpace(_focusedDirectPeerIdentity))
            {
                targetRecipientIdentity = _focusedDirectPeerIdentity.Trim();
                targetChannelId = null;
            }
            else
            {
                string? fallbackChannel = !string.IsNullOrWhiteSpace(_activeJoinTokenChannelId)
                    ? _activeJoinTokenChannelId.Trim()
                    : (string.IsNullOrWhiteSpace(_transport.ActiveChannelId) ? null : _transport.ActiveChannelId.Trim());
                targetRecipientIdentity = null;
                targetChannelId = fallbackChannel;
            }
        }

        if (targetChannelId is null && targetRecipientIdentity is null)
        {
            throw new InvalidOperationException("Join a channel before uploading image attachments.");
        }

        AttachmentUploadTarget boundTarget = targetRecipientIdentity is not null
            ? AttachmentUploadTarget.ForDirect(targetRecipientIdentity)
            : AttachmentUploadTarget.ForChannel(targetChannelId!);

        AttachmentResponse uploaded = await client.UploadAttachmentAsync(
            data: data,
            mimeType: mimeType,
            fileName: fileName,
            bearerToken: token,
            channelId: targetChannelId,
            recipientIdentity: targetRecipientIdentity,
            cancellationToken: cancellationToken).ConfigureAwait(false);

        if (AttachmentUploadLimits.IsValidAttachmentId(uploaded.Id))
        {
            lock (_stateSync)
            {
                if (!_disposed
                    && Volatile.Read(ref _attachmentSessionEpoch) == expectedAttachmentEpoch
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true))
                {
                    _attachmentMetadataById[uploaded.Id] = uploaded;
                    _attachmentUploadTargetsById[uploaded.Id] = boundTarget;
                }
            }
        }

        return uploaded;
    }

    private bool HasMismatchedAttachmentTargetUnderLock(
        IReadOnlyList<string> attachmentIds,
        AttachmentUploadTarget expectedTarget)
    {
        foreach (string id in attachmentIds)
        {
            if (_attachmentUploadTargetsById.TryGetValue(id, out AttachmentUploadTarget boundTarget)
                && !boundTarget.Matches(expectedTarget))
            {
                return true;
            }
        }

        return false;
    }

    /// <summary>Gets whether a voice call session is currently active or connecting.</summary>
    public bool IsVoiceCallActive =>
        VoiceState is VoiceConnectionState.Connected
            or VoiceConnectionState.Connecting
            or VoiceConnectionState.Reconnecting;

    /// <summary>
    /// Computes whether Live Photo playback should start muted by default
    /// (always muted during an active voice call, when deafened, or on hover preview).
    /// </summary>
    public bool ShouldMuteLivePhotoByDefault(bool isHoverTriggered = true) =>
        LivePhotoPlaybackAudioPolicy.ShouldDefaultMuted(IsVoiceCallActive, IsDeafened, isHoverTriggered);

    /// <summary>
    /// Uploads a Live Photo companion video (<c>video/mp4</c> or <c>video/quicktime</c>) for an existing
    /// attachment using the in-memory channel join JWT without logging IDs, peer identities, URLs, or tokens.
    /// </summary>
    public async Task<AttachmentResponse> UploadPendingLiveVideoAsync(
        string attachmentId,
        byte[] data,
        string mimeType,
        CancellationToken cancellationToken = default)
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            throw new ArgumentException("Attachment ID must match ^att_[0-9a-f]{32}$.", nameof(attachmentId));
        }

        MumboApiClient client = RequireClient();
        string token = RequireJoinToken();
        string serverKey = client.BaseUri.AbsoluteUri;
        string identity = EffectiveLocalIdentity ?? string.Empty;

        try
        {
            AttachmentResponse updated = await client.UploadAttachmentLiveVideoAsync(
                attachmentId: attachmentId,
                data: data,
                mimeType: mimeType,
                bearerToken: token,
                cancellationToken: cancellationToken).ConfigureAwait(false);

            RememberAttachmentMetadata(updated);
            return updated;
        }
        catch (MumboApiException ex) when (ex.IsAttachmentExpired)
        {
            _attachmentCache.MarkExpired(attachmentId, serverKey, identity);
            throw;
        }
    }

    /// <summary>
    /// Downloads a Live Photo companion video (<c>variant=live_video</c>) into the bounded
    /// <c>0700</c>/<c>0600</c> temp-disk cache (cleared on channel/server/identity switch &amp; dispose).
    /// Transitions <c>410 Gone</c> to terminal expired state without logging or toasts.
    /// </summary>
    public async Task<string?> LoadLiveVideoFileAsync(
        string attachmentId,
        CancellationToken cancellationToken = default)
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            throw new ArgumentException("Attachment ID must match ^att_[0-9a-f]{32}$.", nameof(attachmentId));
        }

        long epoch = Volatile.Read(ref _attachmentSessionEpoch);
        MumboApiClient? client = _apiClient;
        string? token = GetActiveJoinToken();
        string serverKey = client?.BaseUri.AbsoluteUri ?? _activeBookmark?.BaseUrl ?? string.Empty;
        string identity = EffectiveLocalIdentity ?? string.Empty;

        if (_attachmentCache.GetOriginalDownloadState(attachmentId, serverKey, identity).IsExpired)
        {
            throw new MumboApiException(
                System.Net.HttpStatusCode.Gone,
                "attachment_expired",
                ExpiredMediaLabel.EnglishTitle);
        }

        string? cachedPath = _attachmentCache.GetCachedLiveVideoFilePath(attachmentId, serverKey, identity);
        if (!string.IsNullOrEmpty(cachedPath))
        {
            return cachedPath;
        }

        if (client is null || string.IsNullOrEmpty(token))
        {
            throw new InvalidOperationException("Join a channel to load Live Photo video.");
        }

        AttachmentDownloadResult result;
        try
        {
            result = await client.DownloadAttachmentAsync(
                attachmentId: attachmentId,
                bearerToken: token,
                variant: AttachmentVariant.LiveVideo,
                ifNoneMatch: null,
                maxResponseBytes: AttachmentUploadLimits.MaxLiveVideoBytes,
                cancellationToken: cancellationToken).ConfigureAwait(false);
        }
        catch (MumboApiException ex) when (ex.IsAttachmentExpired)
        {
            _attachmentCache.MarkExpired(attachmentId, serverKey, identity);
            throw;
        }

        if (result.Data is null || result.Data.Length == 0 || string.IsNullOrWhiteSpace(result.MimeType))
        {
            throw new InvalidDataException("Live Photo video download returned empty data.");
        }

        if (Volatile.Read(ref _attachmentSessionEpoch) != epoch)
        {
            return null;
        }

        return _attachmentCache.StoreLiveVideoFile(
            attachmentId,
            result.Data,
            result.MimeType,
            serverUrl: serverKey,
            identity: identity);
    }

    /// <summary>
    /// Downloads a byte range of a Live Photo companion video (<c>variant=live_video</c>)
    /// preserving HTTP <c>206 Partial Content</c> metadata and handling <c>410 Gone</c> cleanly.
    /// </summary>
    public async Task<AttachmentDownloadResult> LoadLiveVideoRangeAsync(
        string attachmentId,
        string? rangeHeader = null,
        CancellationToken cancellationToken = default)
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            throw new ArgumentException("Attachment ID must match ^att_[0-9a-f]{32}$.", nameof(attachmentId));
        }

        MumboApiClient? client = _apiClient;
        string? token = GetActiveJoinToken();
        string serverKey = client?.BaseUri.AbsoluteUri ?? _activeBookmark?.BaseUrl ?? string.Empty;
        string identity = EffectiveLocalIdentity ?? string.Empty;

        if (_attachmentCache.GetOriginalDownloadState(attachmentId, serverKey, identity).IsExpired)
        {
            _attachmentCache.MarkExpired(attachmentId, serverKey, identity);
            return AttachmentDownloadResult.Expired();
        }

        if (client is null || string.IsNullOrEmpty(token))
        {
            throw new InvalidOperationException("Join a channel to load Live Photo video.");
        }

        try
        {
            return await client.DownloadAttachmentAsync(
                attachmentId: attachmentId,
                bearerToken: token,
                variant: AttachmentVariant.LiveVideo,
                ifNoneMatch: null,
                maxResponseBytes: AttachmentUploadLimits.MaxLiveVideoBytes,
                cancellationToken: cancellationToken,
                rangeHeader: rangeHeader).ConfigureAwait(false);
        }
        catch (MumboApiException ex) when (ex.IsAttachmentExpired)
        {
            _attachmentCache.MarkExpired(attachmentId, serverKey, identity);
            return AttachmentDownloadResult.Expired();
        }
    }

    /// <summary>
    /// Downloads an authenticated attachment variant (<c>thumb</c>, <c>original</c>, or <c>live_video</c>),
    /// reusing <see cref="MumboAttachmentCache"/> with <c>If-None-Match</c> ETag revalidation.
    /// Maps <c>410 Gone</c> (<c>attachment_expired</c>) to terminal expired state without toast spam or secret logging.
    /// </summary>
    public async Task<byte[]> LoadAttachmentBytesAsync(
        string attachmentId,
        AttachmentVariant variant = AttachmentVariant.Thumb,
        CancellationToken cancellationToken = default)
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            throw new ArgumentException("Attachment ID must match ^att_[0-9a-f]{32}$.", nameof(attachmentId));
        }

        long epoch = Volatile.Read(ref _attachmentSessionEpoch);
        MumboApiClient? client = _apiClient;
        string? token = GetActiveJoinToken();
        string serverKey = client?.BaseUri.AbsoluteUri ?? _activeBookmark?.BaseUrl ?? string.Empty;
        string identity = EffectiveLocalIdentity ?? string.Empty;

        if (_attachmentCache.GetOriginalDownloadState(attachmentId, serverKey, identity).IsExpired)
        {
            throw new MumboApiException(
                System.Net.HttpStatusCode.Gone,
                "attachment_expired",
                ExpiredMediaLabel.EnglishTitle);
        }

        CachedAttachmentEntry? cached = null;
        bool hasCached = variant != AttachmentVariant.LiveVideo
            && _attachmentCache.TryGet(
                attachmentId,
                variant,
                out cached,
                serverUrl: serverKey,
                identity: identity);

        if (client is null || string.IsNullOrEmpty(token))
        {
            if (hasCached && cached is not null)
            {
                return cached.Data;
            }

            throw new InvalidOperationException("Join a channel to load image attachments.");
        }

        AttachmentDownloadResult result;
        try
        {
            result = await client.DownloadAttachmentAsync(
                attachmentId: attachmentId,
                bearerToken: token,
                variant: variant,
                ifNoneMatch: hasCached ? cached?.ETag : null,
                cancellationToken: cancellationToken).ConfigureAwait(false);

            if (result.IsNotModified)
            {
                if (hasCached && cached is not null)
                {
                    return cached.Data;
                }

                // Server returned 304 without a local entry; refetch unconditionally once.
                result = await client.DownloadAttachmentAsync(
                    attachmentId: attachmentId,
                    bearerToken: token,
                    variant: variant,
                    ifNoneMatch: null,
                    cancellationToken: cancellationToken).ConfigureAwait(false);
            }
        }
        catch (MumboApiException ex) when (ex.IsAttachmentExpired)
        {
            _attachmentCache.MarkExpired(attachmentId, serverKey, identity);
            throw;
        }

        if (result.Data is null || string.IsNullOrWhiteSpace(result.MimeType))
        {
            throw new InvalidDataException("Attachment download returned empty data.");
        }

        if (variant != AttachmentVariant.LiveVideo && Volatile.Read(ref _attachmentSessionEpoch) == epoch)
        {
            _attachmentCache.Set(
                attachmentId,
                variant,
                result.Data,
                result.MimeType,
                result.ETag,
                serverUrl: serverKey,
                identity: identity);
        }

        return result.Data;
    }

    /// <summary>
    /// Sends a chat message with optional image attachment IDs (up to 10; body optional when attachments exist)
    /// and optional structured <c>@user</c>/<c>@all</c> mention metadata.
    /// Posts to the control plane when an active join JWT is present, and appends locally in offline sessions.
    /// </summary>
    public async Task<bool> SendChatMessageAsync(
        string channelId,
        string body,
        IReadOnlyList<string>? attachmentIds = null,
        CancellationToken cancellationToken = default) =>
        await SendChatMessageAsync(channelId, body, attachmentIds, mentionIdentities: null, mentionAll: false, cancellationToken)
            .ConfigureAwait(false);

    /// <summary>
    /// Sends a channel chat message with optional image attachments, structured mention metadata, and reply target.
    /// </summary>
    public async Task<bool> SendChatMessageAsync(
        string channelId,
        string body,
        IReadOnlyList<string>? attachmentIds,
        IReadOnlyList<string>? mentionIdentities,
        bool mentionAll,
        CancellationToken cancellationToken = default,
        string? replyToId = null)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            return false;
        }

        string trimmed = (body ?? string.Empty).Trim();
        var validatedIds = new List<string>();
        if (attachmentIds is not null)
        {
            if (attachmentIds.Count > AttachmentUploadLimits.MaxAttachmentsPerMessage)
            {
                PushToast(
                    "Too many attachments",
                    $"A message can include at most {AttachmentUploadLimits.MaxAttachmentsPerMessage} images.",
                    ToastSeverity.Warning);
                return false;
            }

            foreach (string id in attachmentIds)
            {
                if (!AttachmentUploadLimits.IsValidAttachmentId(id))
                {
                    PushToast("Invalid attachment", "One or more attachment IDs are invalid.", ToastSeverity.Error);
                    return false;
                }

                validatedIds.Add(id);
            }
        }

        if (trimmed.Length == 0 && validatedIds.Count == 0)
        {
            return false;
        }

        string trimmedChannelId = channelId.Trim();
        if (VoiceState != VoiceConnectionState.Connected
            || !string.Equals(ActiveChannelId, trimmedChannelId, StringComparison.Ordinal))
        {
            PushToast("Chat unavailable", "Join this channel to send messages.", ToastSeverity.Warning);
            return false;
        }

        IReadOnlyList<string>? payloadAttachments = validatedIds.Count > 0 ? validatedIds : null;
        IReadOnlyList<string>? normalizedMentions = MentionTokenizer.NormalizeMentionIdentities(mentionIdentities);
        SessionScopeSnapshot scope;
        bool tokenChannelMismatch;
        bool attachmentTargetMismatch;
        long expectedEpoch;
        long expectedChannelGeneration;
        string identity;
        string displayName;
        lock (_stateSync)
        {
            if (_disposed)
            {
                return false;
            }

            attachmentTargetMismatch = HasMismatchedAttachmentTargetUnderLock(
                validatedIds,
                AttachmentUploadTarget.ForChannel(trimmedChannelId));
            expectedEpoch = _chatSessionEpoch;
            _chatHistoryGenerationByChannel.TryGetValue(trimmedChannelId, out expectedChannelGeneration);
            identity = GetEffectiveLocalIdentityUnderLock() ?? "local";
            displayName = GetEffectiveLocalDisplayNameUnderLock() ?? identity;

            bool hasToken = !string.IsNullOrEmpty(_activeJoinToken);
            bool tokenMatchesChannel = hasToken
                && string.Equals(_activeJoinTokenChannelId, trimmedChannelId, StringComparison.Ordinal);
            string? channelToken = tokenMatchesChannel ? _activeJoinToken : null;
            scope = CaptureSessionScopeUnderLock(channelToken);
            tokenChannelMismatch = hasToken && !tokenMatchesChannel;
        }

        if (attachmentTargetMismatch)
        {
            PushToast(
                "Attachment target mismatch",
                "An image was uploaded for a different conversation. Remove and re-attach it.",
                ToastSeverity.Warning);
            return false;
        }

        MumboApiClient? client = scope.Client;
        string? token = scope.JoinToken;

        if (tokenChannelMismatch)
        {
            PushToast("Chat unavailable", "Join this channel to send messages.", ToastSeverity.Warning);
            return false;
        }

        SynchronizationContext? uiContext = SynchronizationContext.Current;
        if (client is not null && !string.IsNullOrEmpty(token))
        {
            string clientMsgId = Guid.NewGuid().ToString("D").ToLowerInvariant();
            string? normalizedReplyToId = ReadReceiptPolicy.NonEmptyTrimmed(replyToId);
            var optimistic = new ChatMessage(
                Id: clientMsgId,
                ChannelId: trimmedChannelId,
                SenderIdentity: identity,
                SenderDisplayName: displayName,
                Body: trimmed,
                SentAt: DateTimeOffset.UtcNow,
                IsSystem: false,
                AttachmentIds: payloadAttachments,
                ClientMsgId: clientMsgId,
                Seq: null,
                MentionIdentities: normalizedMentions,
                MentionAll: mentionAll,
                IsDirectMessage: false,
                ReplyToId: normalizedReplyToId);

            bool optimisticAdded;
            lock (_stateSync)
            {
                if (!IsChatSessionCurrentUnderLock(trimmedChannelId, expectedEpoch, expectedChannelGeneration, client))
                {
                    return false;
                }

                optimisticAdded = UpsertChatMessageUnderLock(optimistic);
            }

            if (optimisticAdded)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            try
            {
                var request = new CreateMessageRequest(
                    ClientMsgId: clientMsgId,
                    Body: trimmed,
                    Format: "plain",
                    SenderIdentity: identity,
                    SenderDisplayName: displayName,
                    ReplyToId: normalizedReplyToId,
                    AttachmentIds: payloadAttachments,
                    MentionIdentities: normalizedMentions,
                    MentionAll: mentionAll);

                MessageMutationResponse response = await client.SendChannelMessageAsync(
                    channelId: trimmedChannelId,
                    request: request,
                    bearerToken: token,
                    cancellationToken: cancellationToken).ConfigureAwait(false);

                MessageDto dto = response.Message;
                ChatMessage persisted = MapMessageDtoToChatMessage(
                    dto,
                    trimmedChannelId,
                    fallbackIdentity: identity,
                    fallbackDisplayName: displayName,
                    fallbackBody: trimmed,
                    fallbackAttachmentIds: payloadAttachments,
                    fallbackClientMsgId: clientMsgId);

                bool sessionStillCurrent;
                bool upserted = false;
                lock (_stateSync)
                {
                    sessionStillCurrent = IsChatSessionCurrentUnderLock(
                        trimmedChannelId, expectedEpoch, expectedChannelGeneration, client)
                        && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
                    if (sessionStillCurrent)
                    {
                        upserted = UpsertChatMessageUnderLock(persisted);
                    }
                }

                if (!sessionStillCurrent)
                {
                    return false;
                }

                if (upserted)
                {
                    DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
                }

                return true;
            }
            catch (OperationCanceledException)
            {
                if (RemoveUnconfirmedOptimisticMessageLocked(
                        trimmedChannelId, clientMsgId, expectedEpoch, expectedChannelGeneration, client))
                {
                    DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
                }

                throw;
            }
            catch (Exception ex)
            {
                bool isSessionCurrent;
                bool removed;
                lock (_stateSync)
                {
                    isSessionCurrent = IsChatSessionCurrentUnderLock(
                        trimmedChannelId, expectedEpoch, expectedChannelGeneration, client);
                    removed = isSessionCurrent
                        && RemoveUnconfirmedOptimisticMessageUnderLock(trimmedChannelId, clientMsgId);
                }

                if (removed)
                {
                    DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
                }

                if (isSessionCurrent)
                {
                    PushToast("Message failed", ex.Message, ToastSeverity.Error);
                }

                return false;
            }
        }

        var localMessage = new ChatMessage(
            Id: Guid.NewGuid().ToString("N"),
            ChannelId: trimmedChannelId,
            SenderIdentity: identity,
            SenderDisplayName: displayName,
            Body: trimmed,
            SentAt: DateTimeOffset.Now,
            IsSystem: false,
            AttachmentIds: payloadAttachments,
            MentionIdentities: normalizedMentions,
            MentionAll: mentionAll,
            IsDirectMessage: false);

        if (UpsertChatMessageLocked(localMessage))
        {
            DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
        }

        return true;
    }

    public override string ToString()
    {
        bool hasToken = HasActiveJoinToken;
        return $"MumboSessionStore(Connected={IsConnected}, Channel={ActiveChannelId ?? "none"}, TokenPresent={hasToken})";
    }

    public void AppendSystemChatMessage(string channelId, string text)
    {
        if (string.IsNullOrWhiteSpace(channelId) || string.IsNullOrWhiteSpace(text))
        {
            return;
        }

        var message = new ChatMessage(
            Id: Guid.NewGuid().ToString("N"),
            ChannelId: channelId,
            SenderIdentity: "system",
            SenderDisplayName: "System",
            Body: text.Trim(),
            SentAt: DateTimeOffset.Now,
            IsSystem: true);

        if (UpsertChatMessageLocked(message))
        {
            OnPropertyChanged("ChatMessages");
        }
    }

    /// <summary>User's persisted preferred downlink audio mode (defaults to <see cref="DownlinkAudioMode.Mixed"/>).</summary>
    public DownlinkAudioMode PreferredDownlinkAudioMode
    {
        get
        {
            lock (_stateSync)
            {
                return _preferredDownlinkAudioMode;
            }
        }
    }

    /// <summary>Whether the currently connected server advertises <c>capabilities.server_audio_mix == true</c>.</summary>
    public bool ServerSupportsAudioMix => ServerInfo?.SupportsServerAudioMix == true;

    /// <summary>Live redacted downlink audio-mix status for UI and diagnostics.</summary>
    public AudioMixDownlinkStatus DownlinkAudioStatus => _audioMixCoordinator.Status;

    /// <summary>Live downlink audio mode and track-count summary for <c>ConnectionStatsDialog</c>.</summary>
    public DownlinkAudioStatsSummary DownlinkAudioStatsSummary
    {
        get
        {
            AudioMixDownlinkStatus status = _audioMixCoordinator.Status;
            int remoteCount = Participants.Count(p =>
                !p.IsLocal && !AudioMixConstants.IsMixerIdentity(p.Identity, status.MixerIdentity));
            return AudioMixStatsFormatter.FromStatus(status, remoteCount);
        }
    }

    /// <summary>Returns whether <paramref name="identity"/> has persisted manual track split enabled for the active server.</summary>
    public bool IsParticipantManualSplit(string identity) =>
        GetParticipantAudioPreference(identity).IsManualSplit;

    /// <summary>Returns whether <paramref name="identity"/> currently has at least one enabled local DSP plugin.</summary>
    public bool HasEnabledRemoteTrackPlugins(string identity) =>
        _audioMixCoordinator.HasEnabledRemotePlugins(identity);

    /// <summary>
    /// Updates and persists the user's preferred downlink audio mode, performing a live in-room
    /// <c>Mixed &lt;-&gt; Direct</c> hot-switch (zero reconnect, zero token re-mint) when in a voice channel.
    /// </summary>
    public async Task<bool> SetDownlinkAudioModeAsync(
        DownlinkAudioMode mode,
        CancellationToken cancellationToken = default)
    {
        lock (_stateSync)
        {
            _preferredDownlinkAudioMode = mode;
        }

        // Invalidate any speculative join token fetched for the previous preferred mode.
        CancelAndClearSpeculativeJoinToken();
        SaveAudioDevicePreferences();
        OnPropertyChanged(nameof(PreferredDownlinkAudioMode));

        bool switched = await _audioMixCoordinator
            .SetPreferredModeAsync(mode, cancellationToken)
            .ConfigureAwait(false);
        OnPropertyChanged(nameof(DownlinkAudioStatus));
        OnPropertyChanged(nameof(DownlinkAudioStatsSummary));
        return switched;
    }

    /// <summary>
    /// Persists a remote participant's manual split preference (<c>Independent Track</c> vs <c>Server Mix</c>)
    /// per <c>(server, remote_user)</c> and executes anti-double-audio split-out / re-fold when in <c>Mixed</c> mode.
    /// </summary>
    public async Task SetParticipantManualSplitAsync(
        string identity,
        bool isManualSplit,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(identity) || AudioMixConstants.IsMixerIdentity(identity))
        {
            return;
        }

        lock (_stateSync)
        {
            ParticipantAudioPreference current = _participantAudioPreferences.TryGetValue(identity, out ParticipantAudioPreference? existing)
                ? existing
                : new ParticipantAudioPreference();
            ParticipantAudioPreference next = current with { IsManualSplit = isManualSplit };
            SetParticipantAudioPreferenceLocked(identity, next);
        }

        SaveAudioDevicePreferences();
        await _audioMixCoordinator
            .OnSpeakerManualSplitChangedAsync(identity, isManualSplit, cancellationToken)
            .ConfigureAwait(false);
        RebuildParticipantsByChannel();
        OnPropertyChanged(nameof(DownlinkAudioStatus));
        OnPropertyChanged(nameof(DownlinkAudioStatsSummary));
    }

    /// <summary>
    /// Synchronizes per-track remote DSP plugin state (<c>remoteUser:&lt;identity&gt;</c>) with the
    /// audio-mix coordinator so enabling plugins auto-splits and removing all enabled plugins auto re-folds
    /// (unless manual split is pinned).
    /// </summary>
    public Task SyncAudioPluginRackStateAsync(
        AudioPluginRackState rackState,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(rackState);
        HashSet<string> enabledRemoteIds = rackState.GetRemoteIdentitiesWithEnabledPlugins();
        return _audioMixCoordinator.SyncRemoteTrackPluginsAsync(enabledRemoteIds, cancellationToken);
    }

    /// <summary>
    /// Resets server-side audio-mix preferences for the active channel via
    /// <c>DELETE /api/v1/channels/{id}/audio-mix/preferences</c>.
    /// </summary>
    public Task ResetAudioMixPreferencesAsync(CancellationToken cancellationToken = default) =>
        _audioMixCoordinator.ResetAllPreferencesOnServerAsync(cancellationToken);

    /// <summary>
    /// Refreshes the active channel's join JWT via <c>POST /api/v1/channels/{id}/token/refresh</c>,
    /// ALWAYS reading the latest <see cref="PreferredDownlinkAudioMode"/> dynamically and sending
    /// explicit <c>preferred_audio_mix_mode</c> (<c>"mixed"</c> or <c>"direct"</c>).
    /// </summary>
    public async Task<JoinTokenResponse?> RefreshActiveJoinTokenAsync(CancellationToken cancellationToken = default)
    {
        MumboApiClient? client;
        string? channelId;
        string? previousToken;
        string identity;
        string displayName;
        string? bearerAccessToken;
        DownlinkAudioMode latestPreferredMode;

        lock (_stateSync)
        {
            if (_disposed || !_isConnected)
            {
                return null;
            }

            client = _apiClient;
            channelId = _activeJoinTokenChannelId ?? _transport.ActiveChannelId;
            previousToken = _activeJoinToken;
            identity = _activeJoinTokenIdentity ?? GetEffectiveLocalIdentityUnderLock() ?? string.Empty;
            displayName = _activeAuthSession?.User.DisplayName
                ?? _activeBookmark?.DisplayName
                ?? identity;
            bearerAccessToken = _activeAuthSession?.AccessToken;
            // Stage 2 red line: dynamically read latest user preference right before sending refresh.
            latestPreferredMode = _preferredDownlinkAudioMode;
        }

        if (client is null || string.IsNullOrWhiteSpace(channelId) || string.IsNullOrWhiteSpace(identity))
        {
            return null;
        }

        var refreshRequest = new RefreshJoinTokenRequest(
            Identity: identity,
            DisplayName: displayName,
            PreferredAudioMixMode: latestPreferredMode.ToWireName(),
            PreviousToken: previousToken);

        JoinTokenResponse refreshed = await client
            .RefreshJoinTokenAsync(channelId, refreshRequest, cancellationToken, bearerAccessToken)
            .ConfigureAwait(false);

        bool stillSameChannel;
        lock (_stateSync)
        {
            stillSameChannel = !_disposed
                && string.Equals(_activeJoinTokenChannelId ?? _transport.ActiveChannelId, channelId, StringComparison.Ordinal);
        }

        if (!stillSameChannel)
        {
            return refreshed;
        }

        SetActiveJoinToken(refreshed.Token, channelId, refreshed.Identity);
        ScheduleJoinTokenRefresh(channelId, refreshed);
        return refreshed;
    }

    public ParticipantAudioPreference GetParticipantAudioPreference(string identity)
    {
        if (string.IsNullOrWhiteSpace(identity))
        {
            return new ParticipantAudioPreference();
        }

        lock (_stateSync)
        {
            return _participantAudioPreferences.TryGetValue(identity, out ParticipantAudioPreference? pref)
                ? pref
                : new ParticipantAudioPreference();
        }
    }

    public void SetParticipantVolume(string identity, double volume)
    {
        if (string.IsNullOrWhiteSpace(identity) || AudioMixConstants.IsMixerIdentity(identity))
        {
            return;
        }

        double normalized = ParticipantAudioPreference.NormalizeVolume(volume);
        ParticipantAudioPreference next;
        lock (_stateSync)
        {
            ParticipantAudioPreference current = _participantAudioPreferences.TryGetValue(identity, out ParticipantAudioPreference? existing)
                ? existing
                : new ParticipantAudioPreference();
            next = current with { Volume = normalized };
            SetParticipantAudioPreferenceLocked(identity, next);
        }

        SaveAudioDevicePreferences();
        _audioMixCoordinator.OnSpeakerVolumeOrMuteChanged(identity, next);
        RebuildParticipantsByChannel();
    }

    public void SetParticipantLocalMuted(string identity, bool isLocalMuted)
    {
        if (string.IsNullOrWhiteSpace(identity) || AudioMixConstants.IsMixerIdentity(identity))
        {
            return;
        }

        ParticipantAudioPreference next;
        lock (_stateSync)
        {
            ParticipantAudioPreference current = _participantAudioPreferences.TryGetValue(identity, out ParticipantAudioPreference? existing)
                ? existing
                : new ParticipantAudioPreference();
            next = current with { IsLocalMuted = isLocalMuted };
            SetParticipantAudioPreferenceLocked(identity, next);
        }

        SaveAudioDevicePreferences();
        _audioMixCoordinator.OnSpeakerVolumeOrMuteChanged(identity, next);
        RebuildParticipantsByChannel();
    }

    public void ResetParticipantAudio(string identity)
    {
        if (string.IsNullOrWhiteSpace(identity) || AudioMixConstants.IsMixerIdentity(identity))
        {
            return;
        }

        bool changed;
        lock (_stateSync)
        {
            changed = _participantAudioPreferences.Remove(identity);
            string serverKey = GetCurrentAudioMixServerKeyLocked();
            if (_perServerParticipantAudioPreferences.TryGetValue(serverKey, out Dictionary<string, ParticipantAudioPreference>? bucket))
            {
                changed |= bucket.Remove(identity);
            }
        }

        if (changed)
        {
            SaveAudioDevicePreferences();
            _audioMixCoordinator.OnSpeakerAudioReset(identity);
            RebuildParticipantsByChannel();
        }
    }

    private IReadOnlyDictionary<string, ParticipantAudioPreference> SnapshotParticipantAudioPreferences()
    {
        lock (_stateSync)
        {
            return new Dictionary<string, ParticipantAudioPreference>(_participantAudioPreferences, StringComparer.Ordinal);
        }
    }

    private void SetParticipantAudioPreferenceLocked(string identity, ParticipantAudioPreference next)
    {
        string serverKey = GetCurrentAudioMixServerKeyLocked();
        if (next.IsDefault)
        {
            _participantAudioPreferences.Remove(identity);
            if (_perServerParticipantAudioPreferences.TryGetValue(serverKey, out Dictionary<string, ParticipantAudioPreference>? bucket))
            {
                bucket.Remove(identity);
            }
        }
        else
        {
            _participantAudioPreferences[identity] = next;
            if (!_perServerParticipantAudioPreferences.TryGetValue(serverKey, out Dictionary<string, ParticipantAudioPreference>? bucket))
            {
                bucket = new Dictionary<string, ParticipantAudioPreference>(StringComparer.Ordinal);
                _perServerParticipantAudioPreferences[serverKey] = bucket;
            }

            bucket[identity] = next;
        }
    }

    private void SwitchParticipantAudioPreferencesToServerLocked(string? baseUrl, bool switchingServer)
    {
        string targetKey = NormalizeAudioMixServerKey(baseUrl);
        if (switchingServer)
        {
            _participantAudioPreferences.Clear();
        }

        if (_perServerParticipantAudioPreferences.TryGetValue(targetKey, out Dictionary<string, ParticipantAudioPreference>? bucket))
        {
            foreach ((string speakerId, ParticipantAudioPreference pref) in bucket)
            {
                if (!pref.IsDefault && !AudioMixConstants.IsMixerIdentity(speakerId))
                {
                    _participantAudioPreferences[speakerId] = pref;
                }
            }
        }
    }

    private string GetCurrentAudioMixServerKeyLocked() =>
        NormalizeAudioMixServerKey(_activeBookmark?.BaseUrl);

    private static string NormalizeAudioMixServerKey(string? baseUrl)
    {
        if (string.IsNullOrWhiteSpace(baseUrl))
        {
            return "default";
        }

        string canonical = ServerUrlNormalizer.CredentialScopeKey(baseUrl);
        return string.IsNullOrWhiteSpace(canonical) ? baseUrl.Trim().ToLowerInvariant() : canonical;
    }

    private void OnAudioMixCoordinatorStatusChanged(object? sender, EventArgs e)
    {
        OnPropertyChanged(nameof(DownlinkAudioStatus));
        OnPropertyChanged(nameof(DownlinkAudioStatsSummary));
    }

    internal static TimeSpan? ComputeJoinTokenRefreshDelay(JoinTokenResponse token, DateTimeOffset nowUtc)
    {
        if (token.TokenTtlSeconds is int ttlSeconds && ttlSeconds > 0)
        {
            double seconds = Math.Max(5.0, ttlSeconds * 0.75);
            return TimeSpan.FromSeconds(seconds);
        }

        if (!string.IsNullOrWhiteSpace(token.ExpiresAt)
            && DateTimeOffset.TryParse(
                token.ExpiresAt,
                System.Globalization.CultureInfo.InvariantCulture,
                System.Globalization.DateTimeStyles.AssumeUniversal | System.Globalization.DateTimeStyles.AdjustToUniversal,
                out DateTimeOffset expiresAtUtc))
        {
            DateTimeOffset referenceNow = nowUtc;
            if (!string.IsNullOrWhiteSpace(token.ServerTime)
                && DateTimeOffset.TryParse(
                    token.ServerTime,
                    System.Globalization.CultureInfo.InvariantCulture,
                    System.Globalization.DateTimeStyles.AssumeUniversal | System.Globalization.DateTimeStyles.AdjustToUniversal,
                    out DateTimeOffset serverTimeUtc))
            {
                referenceNow = serverTimeUtc;
            }

            TimeSpan remaining = expiresAtUtc - referenceNow;
            if (remaining > TimeSpan.FromSeconds(10))
            {
                double seconds = Math.Max(5.0, remaining.TotalSeconds * 0.75);
                return TimeSpan.FromSeconds(seconds);
            }
        }

        return null;
    }

    private void ScheduleJoinTokenRefresh(string channelId, JoinTokenResponse token)
    {
        TimeSpan? delay = ComputeJoinTokenRefreshDelay(token, _nowProvider());
        CancellationTokenSource? previous;
        CancellationTokenSource? next = null;
        ulong refreshGen;

        lock (_stateSync)
        {
            previous = _joinTokenRefreshCts;
            _joinTokenRefreshCts = null;
            refreshGen = ++_joinTokenRefreshGeneration;
            if (!_disposed && delay is { } d && d > TimeSpan.Zero)
            {
                next = new CancellationTokenSource();
                _joinTokenRefreshCts = next;
            }
        }

        TryCancel(previous);
        previous?.Dispose();

        if (next is not null && delay is { } waitDelay)
        {
            _ = RunScheduledJoinTokenRefreshAsync(channelId, refreshGen, waitDelay, next);
        }
    }

    private void CancelJoinTokenRefresh()
    {
        CancellationTokenSource? previous;
        lock (_stateSync)
        {
            _joinTokenRefreshGeneration++;
            previous = _joinTokenRefreshCts;
            _joinTokenRefreshCts = null;
        }

        TryCancel(previous);
        previous?.Dispose();
    }

    private async Task RunScheduledJoinTokenRefreshAsync(
        string channelId,
        ulong refreshGen,
        TimeSpan delay,
        CancellationTokenSource cts)
    {
        try
        {
            Func<TimeSpan, CancellationToken, Task> scheduler = JoinTokenRefreshDelayScheduler ?? Task.Delay;
            await scheduler(delay, cts.Token).ConfigureAwait(false);

            bool stillCurrent;
            lock (_stateSync)
            {
                stillCurrent = !_disposed
                    && _joinTokenRefreshGeneration == refreshGen
                    && string.Equals(_activeJoinTokenChannelId ?? _transport.ActiveChannelId, channelId, StringComparison.Ordinal);
            }

            if (!stillCurrent)
            {
                return;
            }

            // Dynamically reads latest PreferredDownlinkAudioMode AFTER delay completes.
            _ = await RefreshActiveJoinTokenAsync(cts.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            // Expected on leave, channel switch, disconnect, or newer refresh.
        }
        catch
        {
            // Non-fatal background token refresh failure.
        }
        finally
        {
            cts.Dispose();
        }
    }

    // -------------------------------------------------------------------------
    // Local-Only Social Lists (Friends, Ignore, Aliases, Notes)
    // -------------------------------------------------------------------------

    /// <summary>Optional persistence store backing local-only social lists.</summary>
    public ISocialListStore? SocialListStore => _socialListStore;

    /// <summary>Returns a cloned snapshot of current local-only social list preferences.</summary>
    public SocialListPreferences SocialLists
    {
        get
        {
            lock (_stateSync)
            {
                return _socialLists.Clone();
            }
        }
    }

    public bool IsFriend(string? identity)
    {
        lock (_stateSync)
        {
            return _socialLists.IsFriend(identity);
        }
    }

    public bool IsIgnored(string? identity)
    {
        lock (_stateSync)
        {
            return _socialLists.IsIgnored(identity);
        }
    }

    public string? GetLocalAlias(string? identity)
    {
        lock (_stateSync)
        {
            return _socialLists.GetAlias(identity);
        }
    }

    public string? GetLocalNote(string? identity)
    {
        lock (_stateSync)
        {
            return _socialLists.GetNote(identity);
        }
    }

    public SocialEntry? GetSocialEntry(string? identity)
    {
        lock (_stateSync)
        {
            return _socialLists.GetEntry(identity);
        }
    }

    /// <summary>
    /// Resolves a user's display name using precedence:
    /// local alias -&gt; <paramref name="fallbackDisplayName"/> -&gt; <paramref name="identity"/>.
    /// </summary>
    public string ResolveSocialDisplayName(string? identity, string? fallbackDisplayName = null)
    {
        lock (_stateSync)
        {
            return _socialLists.ResolveDisplayName(identity, fallbackDisplayName);
        }
    }

    /// <summary>
    /// Toggles friend status for a non-local user and returns the resulting friend state.
    /// Returns <see langword="false"/> without mutating if <paramref name="identity"/> is blank or self.
    /// </summary>
    public bool ToggleFriend(string identity, string? displayName = null)
    {
        string? key = SocialEntry.NormalizeUserId(identity);
        if (key is null)
        {
            return false;
        }

        SocialListPreferences? snapshotToSave = null;
        bool nextFriendState = false;
        lock (_stateSync)
        {
            if (IsSelfIdentityLocked(key))
            {
                return false;
            }

            nextFriendState = !_socialLists.IsFriend(key);
            if (_socialLists.SetFriend(key, nextFriendState, displayName))
            {
                snapshotToSave = _socialLists.Clone();
            }
        }

        if (snapshotToSave is not null)
        {
            CommitSocialLists(snapshotToSave);
        }

        return nextFriendState;
    }

    /// <summary>
    /// Toggles ignore status for a non-local user and returns the resulting ignored state.
    /// Returns <see langword="false"/> without mutating if <paramref name="identity"/> is blank or self.
    /// </summary>
    public bool ToggleIgnored(string identity, string? displayName = null)
    {
        string? key = SocialEntry.NormalizeUserId(identity);
        if (key is null)
        {
            return false;
        }

        SocialListPreferences? snapshotToSave = null;
        bool nextIgnoredState = false;
        lock (_stateSync)
        {
            if (IsSelfIdentityLocked(key))
            {
                return false;
            }

            nextIgnoredState = !_socialLists.IsIgnored(key);
            if (_socialLists.SetIgnored(key, nextIgnoredState, displayName))
            {
                snapshotToSave = _socialLists.Clone();
            }
        }

        if (snapshotToSave is not null)
        {
            CommitSocialLists(snapshotToSave);
        }

        return nextIgnoredState;
    }

    public void SetFriend(string identity, bool isFriend, string? displayName = null)
    {
        string? key = SocialEntry.NormalizeUserId(identity);
        if (key is null)
        {
            return;
        }

        SocialListPreferences? snapshotToSave = null;
        lock (_stateSync)
        {
            if (IsSelfIdentityLocked(key))
            {
                return;
            }

            if (_socialLists.SetFriend(key, isFriend, displayName))
            {
                snapshotToSave = _socialLists.Clone();
            }
        }

        if (snapshotToSave is not null)
        {
            CommitSocialLists(snapshotToSave);
        }
    }

    public void SetIgnored(string identity, bool isIgnored, string? displayName = null)
    {
        string? key = SocialEntry.NormalizeUserId(identity);
        if (key is null)
        {
            return;
        }

        SocialListPreferences? snapshotToSave = null;
        lock (_stateSync)
        {
            if (IsSelfIdentityLocked(key))
            {
                return;
            }

            if (_socialLists.SetIgnored(key, isIgnored, displayName))
            {
                snapshotToSave = _socialLists.Clone();
            }
        }

        if (snapshotToSave is not null)
        {
            CommitSocialLists(snapshotToSave);
        }
    }

    public void SetIgnoreVoiceUnmuteOverride(string identity, bool unmuteOverride)
    {
        string? key = SocialEntry.NormalizeUserId(identity);
        if (key is null)
        {
            return;
        }

        SocialListPreferences? snapshotToSave = null;
        lock (_stateSync)
        {
            if (_socialLists.SetIgnoreVoiceUnmuteOverride(key, unmuteOverride))
            {
                snapshotToSave = _socialLists.Clone();
            }
        }

        if (snapshotToSave is not null)
        {
            CommitSocialLists(snapshotToSave);
        }
    }

    public void SetLocalAliasAndNote(string identity, string? alias, string? note, string? displayName = null)
    {
        string? key = SocialEntry.NormalizeUserId(identity);
        if (key is null)
        {
            return;
        }

        SocialListPreferences? snapshotToSave = null;
        lock (_stateSync)
        {
            if (_socialLists.SetAliasAndNote(key, alias, note, displayName))
            {
                snapshotToSave = _socialLists.Clone();
            }
        }

        if (snapshotToSave is not null)
        {
            CommitSocialLists(snapshotToSave);
        }
    }

    public void RemoveSocialEntry(string identity)
    {
        string? key = SocialEntry.NormalizeUserId(identity);
        if (key is null)
        {
            return;
        }

        SocialListPreferences? snapshotToSave = null;
        lock (_stateSync)
        {
            if (_socialLists.RemoveEntry(key))
            {
                snapshotToSave = _socialLists.Clone();
            }
        }

        if (snapshotToSave is not null)
        {
            CommitSocialLists(snapshotToSave);
        }
    }

    private bool IsSelfIdentityLocked(string normalizedIdentity)
    {
        string? localIdentity = SocialEntry.NormalizeUserId(GetEffectiveLocalIdentityUnderLock());
        return localIdentity is not null
            && string.Equals(localIdentity, normalizedIdentity, StringComparison.Ordinal);
    }

    private void CommitSocialLists(SocialListPreferences snapshot)
    {
        try
        {
            _socialListStore?.Save(snapshot);
        }
        catch
        {
            // Keep in-memory state responsive if disk persistence fails transiently.
        }

        Interlocked.Increment(ref _participantsByChannelStructuralRevision);
        OnPropertyChanged(nameof(SocialLists));
        OnPropertyChanged(nameof(ParticipantsByChannel));
    }

    private static SocialListPreferences LoadSocialListsSafe(ISocialListStore? store)
    {
        if (store is null)
        {
            return SocialListPreferences.CreateEmpty();
        }

        try
        {
            SocialListPreferences loaded = store.Load() ?? SocialListPreferences.CreateEmpty();
            SocialListPreferences copy = loaded.Clone();
            copy.Prune();
            return copy;
        }
        catch
        {
            return SocialListPreferences.CreateEmpty();
        }
    }

    public bool CanDeleteChannel(string channelId)
    {
        Channel? channel = _channels.FirstOrDefault(c => string.Equals(c.Id, channelId, StringComparison.Ordinal));
        if (channel is null)
        {
            return false;
        }

        int childCount = _channels.Count(c => string.Equals(c.ParentId, channelId, StringComparison.Ordinal));
        int participantCount = GetParticipantsForChannel(channelId).Count;
        return WorkspaceFormatting.CanDeleteChannel(channel, _serverInfo?.RootChannelId, childCount, participantCount);
    }

    public void AddOrUpdateBookmark(ServerBookmark bookmark)
    {
        ArgumentNullException.ThrowIfNull(bookmark);
        ServerBookmark normalized = bookmark.NormalizedForPersistence();
        ServerBookmark? previous = null;
        List<ServerBookmark> snapshot;
        lock (_stateSync)
        {
            int index = _bookmarks.FindIndex(b => b.Id == normalized.Id);
            if (index >= 0)
            {
                previous = _bookmarks[index];
                _bookmarks[index] = normalized;
            }
            else
            {
                _bookmarks.Add(normalized);
            }

            snapshot = _bookmarks.ToList();
        }

        _bookmarkStore?.Save(snapshot);
        if (previous is not null && previous.IsAccountMode && previous.RememberPassword)
        {
            bool movedUrl = !SameCanonicalUrl(previous.BaseUrl, normalized.BaseUrl);
            bool disabledRemember = !normalized.IsAccountMode || !normalized.RememberPassword;
            bool changedUsername = !string.Equals(
                AccountAuthValidation.NormalizeUsername(previous.SavedUsername),
                AccountAuthValidation.NormalizeUsername(normalized.SavedUsername),
                StringComparison.Ordinal);

            if ((movedUrl || disabledRemember || changedUsername)
                && ServerUrlNormalizer.TryCredentialScopeKey(previous.BaseUrl, out string prevCanonical))
            {
                DeleteAccountPasswordIfUnreferenced(
                    prevCanonical,
                    excludingBookmarkId: null,
                    targetNormalizedUsername: AccountAuthValidation.NormalizeUsername(previous.SavedUsername));
            }
        }

        OnPropertyChanged(nameof(Bookmarks));
    }

    /// <summary>
    /// Saves a bookmark together with an optional remembered account password change.
    /// Turning <paramref name="rememberPassword"/> off cleans up the vault only when no other
    /// opted-in bookmark for the same canonical URL and owner references it (ref-counted cleanup).
    /// Leaving <paramref name="accountPassword"/> blank while keeping <c>RememberPassword == true</c>
    /// preserves the existing saved password (unless the username changed).
    /// </summary>
    public void SaveBookmarkWithPassword(
        ServerBookmark bookmark,
        string? accountPassword,
        bool? rememberPassword)
    {
        ArgumentNullException.ThrowIfNull(bookmark);
        ServerBookmark normalized = bookmark.NormalizedForPersistence();
        bool hasPasswordInput = !string.IsNullOrEmpty(accountPassword);
        ServerBookmark? previous;
        lock (_stateSync)
        {
            previous = _bookmarks.FirstOrDefault(b => string.Equals(b.Id, normalized.Id, StringComparison.Ordinal));
        }

        bool usernameChanged = previous is not null
            && !string.Equals(
                AccountAuthValidation.NormalizeUsername(previous.SavedUsername),
                AccountAuthValidation.NormalizeUsername(normalized.SavedUsername),
                StringComparison.Ordinal);
        bool urlChanged = previous is not null && !SameCanonicalUrl(previous.BaseUrl, normalized.BaseUrl);

        if (normalized.IsAccountMode
            && rememberPassword == true
            && !hasPasswordInput
            && (usernameChanged || urlChanged || previous?.RememberPassword != true)
            && !HasMatchingRememberedPasswordForUser(normalized.BaseUrl, normalized.SavedUsername))
        {
            normalized = normalized with { RememberPassword = false };
        }
        else if (rememberPassword.HasValue)
        {
            normalized = normalized with { RememberPassword = normalized.IsAccountMode && rememberPassword.Value };
        }

        AddOrUpdateBookmark(normalized);

        if (!ServerUrlNormalizer.TryCredentialScopeKey(normalized.BaseUrl, out string canonical))
        {
            return;
        }

        if (normalized.IsAccountMode && rememberPassword == true && hasPasswordInput)
        {
            string owner = AccountAuthValidation.NormalizeUsername(normalized.SavedUsername);
            if (owner.Length > 0)
            {
                SaveRememberedAccountPassword(canonical, owner, accountPassword!, activeBookmarkId: normalized.Id);
            }
        }
        else if (!normalized.IsAccountMode || rememberPassword == false)
        {
            DeleteAccountPasswordIfUnreferenced(
                canonical,
                excludingBookmarkId: null,
                targetNormalizedUsername: AccountAuthValidation.NormalizeUsername(normalized.SavedUsername));
        }
    }

    public void RemoveBookmark(string bookmarkId)
    {
        List<ServerBookmark> removed;
        List<ServerBookmark> snapshot;
        lock (_stateSync)
        {
            removed = _bookmarks.Where(b => b.Id == bookmarkId).ToList();
            _bookmarks.RemoveAll(b => b.Id == bookmarkId);
            snapshot = _bookmarks.ToList();
        }

        if (removed.Count == 0)
        {
            return;
        }

        _bookmarkStore?.Save(snapshot);
        foreach (ServerBookmark item in removed)
        {
            if (item.IsAccountMode
                && item.RememberPassword
                && ServerUrlNormalizer.TryCredentialScopeKey(item.BaseUrl, out string canonical))
            {
                DeleteAccountPasswordIfUnreferenced(
                    canonical,
                    excludingBookmarkId: null,
                    targetNormalizedUsername: AccountAuthValidation.NormalizeUsername(item.SavedUsername));
            }
        }

        OnPropertyChanged(nameof(Bookmarks));
    }

    private static bool SameCanonicalUrl(string? first, string? second) =>
        ServerUrlNormalizer.TryCredentialScopeKey(first, out string a)
        && ServerUrlNormalizer.TryCredentialScopeKey(second, out string b)
        && string.Equals(a, b, StringComparison.Ordinal);

    private bool HasMatchingRememberedPasswordForUser(string serverUrl, string? username)
    {
        if (_authCredentialStore is null
            || !ServerUrlNormalizer.TryCredentialScopeKey(serverUrl, out string canonical))
        {
            return false;
        }

        string expected = AccountAuthValidation.NormalizeUsername(username);
        if (expected.Length == 0)
        {
            return false;
        }

        try
        {
            StoredAccountPassword? record = _authCredentialStore.LoadAccountPasswordRecord(canonical);
            return record is not null
                && !string.IsNullOrEmpty(record.Password)
                && string.Equals(AccountAuthValidation.NormalizeUsername(record.NormalizedUsername), expected, StringComparison.Ordinal);
        }
        catch
        {
            return false;
        }
    }

    private bool HasOtherOptedInBookmarkForServerUnderLock(
        string canonicalUrl,
        string? excludingBookmarkId,
        string? targetNormalizedUsername)
    {
        string normalizedTarget = AccountAuthValidation.NormalizeUsername(targetNormalizedUsername);
        foreach (ServerBookmark b in _bookmarks)
        {
            if (excludingBookmarkId is not null && string.Equals(b.Id, excludingBookmarkId, StringComparison.Ordinal))
            {
                continue;
            }

            if (!b.IsAccountMode || !b.RememberPassword)
            {
                continue;
            }

            if (!ServerUrlNormalizer.TryCredentialScopeKey(b.BaseUrl, out string bCanon)
                || !string.Equals(bCanon, canonicalUrl, StringComparison.Ordinal))
            {
                continue;
            }

            if (normalizedTarget.Length == 0)
            {
                return true;
            }

            string bOwner = AccountAuthValidation.NormalizeUsername(b.SavedUsername);
            if (bOwner.Length == 0 || string.Equals(bOwner, normalizedTarget, StringComparison.Ordinal))
            {
                return true;
            }
        }

        return false;
    }

    private void SaveRememberedAccountPassword(
        string canonicalUrl,
        string normalizedOwner,
        string password,
        string? activeBookmarkId)
    {
        if (_authCredentialStore is null || normalizedOwner.Length == 0 || string.IsNullOrEmpty(password))
        {
            return;
        }

        _authCredentialStore.SaveAccountPasswordRecord(canonicalUrl, normalizedOwner, password);

        bool bookmarksMutated = false;
        List<ServerBookmark>? snapshot = null;
        lock (_stateSync)
        {
            _rememberedPasswordServerUrls.Add(canonicalUrl);
            for (int i = 0; i < _bookmarks.Count; i++)
            {
                ServerBookmark bm = _bookmarks[i];
                if (!ServerUrlNormalizer.TryCredentialScopeKey(bm.BaseUrl, out string bCanon)
                    || !string.Equals(bCanon, canonicalUrl, StringComparison.Ordinal))
                {
                    continue;
                }

                if (activeBookmarkId is not null && string.Equals(bm.Id, activeBookmarkId, StringComparison.Ordinal))
                {
                    if (!bm.RememberPassword || !string.Equals(bm.SavedUsername, normalizedOwner, StringComparison.Ordinal))
                    {
                        _bookmarks[i] = bm with
                        {
                            AuthMode = BookmarkAuthModes.Account,
                            SavedUsername = normalizedOwner,
                            RememberPassword = true,
                        };
                        bookmarksMutated = true;
                    }

                    continue;
                }

                string bmUser = AccountAuthValidation.NormalizeUsername(bm.SavedUsername);
                if (bm.RememberPassword && bmUser.Length > 0 && !string.Equals(bmUser, normalizedOwner, StringComparison.Ordinal))
                {
                    // Single vault slot per canonical URL: keep other accounts' bookmarks honest.
                    _bookmarks[i] = bm with { RememberPassword = false };
                    bookmarksMutated = true;
                }
            }

            if (bookmarksMutated)
            {
                snapshot = _bookmarks.ToList();
            }
        }

        if (snapshot is not null)
        {
            _bookmarkStore?.Save(snapshot);
            OnPropertyChanged(nameof(Bookmarks));
        }

        RaiseAuthIdentityPropertiesChanged();
    }

    private void ClearBookmarkRememberPassword(string bookmarkId, string canonicalUrl, string? normalizedUsername)
    {
        List<ServerBookmark>? snapshot = null;
        lock (_stateSync)
        {
            int idx = _bookmarks.FindIndex(b => string.Equals(b.Id, bookmarkId, StringComparison.Ordinal));
            if (idx >= 0 && _bookmarks[idx].RememberPassword)
            {
                _bookmarks[idx] = _bookmarks[idx] with { RememberPassword = false };
                snapshot = _bookmarks.ToList();
            }
        }

        if (snapshot is not null)
        {
            _bookmarkStore?.Save(snapshot);
            OnPropertyChanged(nameof(Bookmarks));
        }

        DeleteAccountPasswordIfUnreferenced(canonicalUrl, excludingBookmarkId: bookmarkId, normalizedUsername);
    }

    private void DeleteAccountPasswordIfUnreferenced(
        string canonicalUrl,
        string? excludingBookmarkId,
        string? targetNormalizedUsername)
    {
        string? ownerToProtect = AccountAuthValidation.NormalizeUsername(targetNormalizedUsername);
        if (_authCredentialStore is not null)
        {
            try
            {
                StoredAccountPassword? record = _authCredentialStore.LoadAccountPasswordRecord(canonicalUrl);
                if (record is not null && !string.IsNullOrWhiteSpace(record.NormalizedUsername))
                {
                    ownerToProtect = AccountAuthValidation.NormalizeUsername(record.NormalizedUsername);
                }
            }
            catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
            {
                return;
            }
            catch
            {
                // Keep ownerToProtect from caller when metadata cannot be loaded.
            }
        }

        bool protectedByAnother;
        lock (_stateSync)
        {
            protectedByAnother = HasOtherOptedInBookmarkForServerUnderLock(
                canonicalUrl,
                excludingBookmarkId,
                ownerToProtect);
        }

        if (protectedByAnother)
        {
            return;
        }

        if (_authCredentialStore is not null)
        {
            try
            {
                _authCredentialStore.DeleteAccountPassword(canonicalUrl);
            }
            catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
            {
                return;
            }
            catch
            {
                // Ignore unexpected delete failures.
            }
        }

        lock (_stateSync)
        {
            _rememberedPasswordServerUrls.Remove(canonicalUrl);
        }

        RaiseAuthIdentityPropertiesChanged();
    }

    internal bool NeedsAccessTokenRefresh(StoredAuthSession session)
    {
        ArgumentNullException.ThrowIfNull(session);
        if (string.IsNullOrWhiteSpace(session.AccessToken) || string.IsNullOrWhiteSpace(session.AccessExpiresAt))
        {
            return true;
        }

        if (!DateTimeOffset.TryParse(
                session.AccessExpiresAt,
                CultureInfo.InvariantCulture,
                DateTimeStyles.RoundtripKind,
                out DateTimeOffset expiresAt))
        {
            return true;
        }

        return expiresAt - _nowProvider() <= AccessTokenRefreshLeeway;
    }

    private static bool IsRefreshAuthRejectedError(Exception ex)
    {
        if (ex is not MumboApiException apiEx)
        {
            return false;
        }

        if (apiEx.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden)
        {
            return true;
        }

        string code = (apiEx.ErrorCode ?? string.Empty).Trim().ToLowerInvariant();
        return code.Contains("expired", StringComparison.Ordinal)
            || code.Contains("revoked", StringComparison.Ordinal)
            || code is "invalid_token" or "invalid_refresh_token" or "unauthorized";
    }

    /// <summary>
    /// Passively hydrates secret-free saved identity summaries and remembered-password boolean flags
    /// for bookmarks and <paramref name="additionalServerUrls"/> with zero auth prompts, zero network calls,
    /// and zero audio/microphone initialization.
    /// </summary>
    public IReadOnlyList<ResolvedIdentitySummary> HydrateSavedIdentities(
        IEnumerable<string>? additionalServerUrls = null)
    {
        List<string> canonicalUrls = [];
        HashSet<string> seen = new(StringComparer.Ordinal);

        void AddUrl(string? raw)
        {
            if (ServerUrlNormalizer.TryCredentialScopeKey(raw, out string canonical)
                && seen.Add(canonical))
            {
                canonicalUrls.Add(canonical);
            }
        }

        lock (_stateSync)
        {
            foreach (ServerBookmark bm in _bookmarks)
            {
                AddUrl(bm.BaseUrl);
            }
        }

        if (additionalServerUrls is not null)
        {
            foreach (string raw in additionalServerUrls)
            {
                AddUrl(raw);
            }
        }

        List<ResolvedIdentitySummary> hydrated = [];
        HashSet<string> updatedRemembered = new(StringComparer.Ordinal);
        HashSet<string> updatedLocked = new(StringComparer.Ordinal);

        if (_authCredentialStore is not null)
        {
            foreach (string canonical in canonicalUrls)
            {
                try
                {
                    if (_authCredentialStore.HasAccountPassword(canonical))
                    {
                        updatedRemembered.Add(canonical);
                    }
                }
                catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
                {
                    updatedLocked.Add(canonical);
                }
                catch
                {
                    // Skip unreadable metadata during passive startup hydration.
                }

                try
                {
                    StoredAuthSession? session = _authCredentialStore.LoadAuthSession(canonical);
                    if (session is not null)
                    {
                        ResolvedIdentitySummary summary = session.ToRedactedSummary(
                            hasStoredCredentials: true,
                            isCredentialStoreLocked: false);
                        hydrated.Add(summary);
                    }
                }
                catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
                {
                    updatedLocked.Add(canonical);
                }
                catch
                {
                    // Skip corrupt/unreadable session entries during passive startup hydration.
                }
            }
        }

        for (int i = 0; i < hydrated.Count; i++)
        {
            if (updatedLocked.Contains(hydrated[i].CanonicalServerUrl))
            {
                hydrated[i] = hydrated[i].WithCredentialStoreLocked(true);
            }
        }

        bool changed = false;
        lock (_stateSync)
        {
            if (!_rememberedPasswordServerUrls.SetEquals(updatedRemembered))
            {
                _rememberedPasswordServerUrls.Clear();
                foreach (string url in updatedRemembered)
                {
                    _rememberedPasswordServerUrls.Add(url);
                }

                changed = true;
            }

            List<string>? unlockedUrls = null;
            foreach (string previouslyLocked in _lockedServerUrls)
            {
                if (!updatedLocked.Contains(previouslyLocked))
                {
                    (unlockedUrls ??= []).Add(previouslyLocked);
                }
            }

            if (!_lockedServerUrls.SetEquals(updatedLocked))
            {
                _lockedServerUrls.Clear();
                foreach (string url in updatedLocked)
                {
                    _lockedServerUrls.Add(url);
                }

                changed = true;
            }

            foreach (ResolvedIdentitySummary summary in hydrated)
            {
                if (!_identityCache.TryGetValue(summary.CanonicalServerUrl, out ResolvedIdentitySummary? existing)
                    || !AreIdentitySummariesEqual(existing, summary))
                {
                    _identityCache[summary.CanonicalServerUrl] = summary;
                    changed = true;
                }
            }

            if (unlockedUrls is not null)
            {
                foreach (string unlockedUrl in unlockedUrls)
                {
                    if (_identityCache.TryGetValue(unlockedUrl, out ResolvedIdentitySummary? existing)
                        && existing.IsCredentialStoreLocked)
                    {
                        _identityCache[unlockedUrl] = existing.WithCredentialStoreLocked(false);
                        changed = true;
                    }
                }
            }

            foreach (string lockedUrl in updatedLocked)
            {
                if (_identityCache.TryGetValue(lockedUrl, out ResolvedIdentitySummary? existing)
                    && !existing.IsCredentialStoreLocked)
                {
                    _identityCache[lockedUrl] = existing.WithCredentialStoreLocked(true);
                    changed = true;
                }
            }
        }

        if (changed)
        {
            RaiseAuthIdentityPropertiesChanged();
        }

        return hydrated;
    }

    /// <summary>
    /// Compares two <see cref="ResolvedIdentitySummary"/> instances structurally, including
    /// element-by-element ordinal comparison of <see cref="ResolvedIdentitySummary.Roles"/>
    /// (treating <see langword="null"/> and empty role lists as equivalent).
    /// </summary>
    public static bool AreIdentitySummariesEqual(
        ResolvedIdentitySummary? left,
        ResolvedIdentitySummary? right)
    {
        if (ReferenceEquals(left, right))
        {
            return true;
        }

        if (left is null || right is null)
        {
            return false;
        }

        return string.Equals(left.CanonicalServerUrl, right.CanonicalServerUrl, StringComparison.Ordinal)
            && string.Equals(left.UserId, right.UserId, StringComparison.Ordinal)
            && string.Equals(left.DisplayName, right.DisplayName, StringComparison.Ordinal)
            && string.Equals(left.Username, right.Username, StringComparison.Ordinal)
            && string.Equals(left.Provider, right.Provider, StringComparison.Ordinal)
            && string.Equals(left.AuthMethod, right.AuthMethod, StringComparison.Ordinal)
            && left.HasStoredCredentials == right.HasStoredCredentials
            && left.IsCredentialStoreLocked == right.IsCredentialStoreLocked
            && AreStringListsEqual(left.Roles, right.Roles);
    }

    private static bool AreStringListsEqual(
        IReadOnlyList<string>? left,
        IReadOnlyList<string>? right)
    {
        if (ReferenceEquals(left, right))
        {
            return true;
        }

        int leftCount = left?.Count ?? 0;
        int rightCount = right?.Count ?? 0;
        if (leftCount != rightCount)
        {
            return false;
        }

        for (int i = 0; i < leftCount; i++)
        {
            if (!StringComparer.Ordinal.Equals(left![i], right![i]))
            {
                return false;
            }
        }

        return true;
    }

    /// <summary>
    /// Returns the secret-free saved identity summary for <paramref name="serverUrl"/> without
    /// triggering auth prompts, network calls, or microphone/audio initialization.
    /// </summary>
    public ResolvedIdentitySummary? GetSavedIdentitySummaryForServer(string serverUrl)
    {
        if (!ServerUrlNormalizer.TryCredentialScopeKey(serverUrl, out string canonical))
        {
            return null;
        }

        ResolvedIdentitySummary? cached;
        lock (_stateSync)
        {
            cached = _identityCache.GetValueOrDefault(canonical);
        }

        if (_authCredentialStore is null)
        {
            return cached;
        }

        try
        {
            StoredAuthSession? loaded = _authCredentialStore.LoadAuthSession(canonical);
            if (loaded is null)
            {
                return cached;
            }

            ResolvedIdentitySummary summary = loaded.ToRedactedSummary(
                hasStoredCredentials: true,
                isCredentialStoreLocked: false);
            lock (_stateSync)
            {
                _identityCache[canonical] = summary;
                _lockedServerUrls.Remove(canonical);
            }

            return summary;
        }
        catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
        {
            lock (_stateSync)
            {
                _lockedServerUrls.Add(canonical);
            }

            return cached?.WithCredentialStoreLocked(true);
        }
        catch
        {
            return cached;
        }
    }

    public Task ConnectAsync(ServerBookmark bookmark, CancellationToken cancellationToken = default) =>
        ConnectAsync(bookmark, autoJoinChannelId: null, accountPassword: null, rememberPassword: null, cancellationToken);

    public Task ConnectAsync(
        ServerBookmark bookmark,
        string? autoJoinChannelId,
        CancellationToken cancellationToken = default) =>
        ConnectAsync(bookmark, autoJoinChannelId, accountPassword: null, rememberPassword: null, cancellationToken);

    /// <summary>
    /// Connects to the control plane by resolving/refreshing auth credentials FIRST (pre-connect
    /// <c>Account</c> <c>local_login</c>, <c>&lt;= 60 s</c> <c>POST /api/v1/auth/refresh</c>, and
    /// owner-bound remembered-password re-auth fallback), then executing <c>GetHealthAsync</c>,
    /// <c>GetServerInfoAsync</c>, <c>ListChannelsAsync</c>, and <c>TryListPresenceAsync</c> concurrently
    /// alongside an optional speculative join token fetch (zero Guest flash, zero double-join).
    /// Protects active Server A auth/connection state on Server B failure and guards every async
    /// boundary with <c>_authOperationGeneration</c> against concurrent disconnects, sign-outs, or switches.
    /// </summary>
    public async Task ConnectAsync(
        ServerBookmark bookmark,
        string? autoJoinChannelId,
        string? accountPassword,
        bool? rememberPassword,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(bookmark);
        ServerBookmark normalizedBookmark = bookmark.NormalizedForPersistence();
        bool isAccountMode = normalizedBookmark.IsAccountMode;
        string? normalizedSavedUsername = isAccountMode && !string.IsNullOrWhiteSpace(normalizedBookmark.SavedUsername)
            ? AccountAuthValidation.NormalizeUsername(normalizedBookmark.SavedUsername)
            : null;
        // Guest mode must NEVER pass rememberPassword: false or wipe any saved account password.
        bool? effectiveRememberFlag = isAccountMode ? rememberPassword : null;
        bool resolvedRememberPassword = isAccountMode && (rememberPassword ?? normalizedBookmark.RememberPassword);
        string? explicitPassword = !string.IsNullOrEmpty(accountPassword) ? accountPassword : null;
        normalizedBookmark = normalizedBookmark with { RememberPassword = resolvedRememberPassword };

        bool hasCanonicalUrl = ServerUrlNormalizer.TryCredentialScopeKey(normalizedBookmark.BaseUrl, out string canonicalUrl);

        bool switchingServerOrIdentity;
        ulong connectAuthGen;
        ServerBookmark? previousActiveBookmark;
        StoredAuthSession? previousAuthSession;
        ResolvedIdentitySummary? previousResolvedIdentity;
        bool previousVaultLocked;
        bool previousDmRequiresAccount;
        string? previousJoinTokenIdentity;
        lock (_stateSync)
        {
            previousActiveBookmark = _activeBookmark;
            previousAuthSession = _activeAuthSession;
            previousResolvedIdentity = _resolvedIdentity;
            previousVaultLocked = _isCredentialStoreLocked;
            previousDmRequiresAccount = _directMessageRequiresAccount;
            previousJoinTokenIdentity = _activeJoinTokenIdentity;

            switchingServerOrIdentity = _activeBookmark is not null
                && (!string.Equals(_activeBookmark.BaseUrl, normalizedBookmark.BaseUrl, StringComparison.OrdinalIgnoreCase)
                    || !string.Equals(_activeBookmark.Identity, normalizedBookmark.Identity, StringComparison.Ordinal));
            connectAuthGen = ++_authOperationGeneration;
        }

        bool IsConnectStillCurrent()
        {
            lock (_stateSync)
            {
                return !_disposed
                    && _authOperationGeneration == connectAuthGen
                    && !cancellationToken.IsCancellationRequested;
            }
        }

        bool didMutateSameServerSession = false;
        void RestorePreviousAuthContextIfCurrent()
        {
            if (didMutateSameServerSession)
            {
                return;
            }

            lock (_stateSync)
            {
                if (_disposed || _authOperationGeneration != connectAuthGen)
                {
                    return;
                }

                _activeAuthSession = previousAuthSession;
                _resolvedIdentity = previousResolvedIdentity;
                _isCredentialStoreLocked = previousVaultLocked;
                _directMessageRequiresAccount = previousDmRequiresAccount;
                _activeJoinTokenIdentity = previousJoinTokenIdentity;
            }

            RaiseAuthIdentityPropertiesChanged();
        }

        CancellationTokenSource? speculativeCts = null;
        Task<SpeculativeTokenResult?>? speculativeTask = null;
        bool prewarmStarted = false;

        IsBusy = true;
        try
        {
            MumboApiClient client = _clientFactory(normalizedBookmark.BaseUrl);

            // Step 1: Load stored session passively (never clobbering Server A's active context yet).
            StoredAuthSession? preConnectSession = null;
            bool preConnectLocked = false;
            if (hasCanonicalUrl)
            {
                if (previousAuthSession is not null
                    && string.Equals(previousAuthSession.CanonicalServerUrl, canonicalUrl, StringComparison.Ordinal)
                    && !previousVaultLocked)
                {
                    preConnectSession = previousAuthSession;
                }
                else if (_authCredentialStore is not null)
                {
                    try
                    {
                        preConnectSession = _authCredentialStore.LoadAuthSession(canonicalUrl);
                    }
                    catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
                    {
                        preConnectLocked = true;
                    }
                    catch
                    {
                        preConnectSession = null;
                    }
                }
            }

            if (!IsConnectStillCurrent())
            {
                return;
            }

            // Step 2: Pre-connect Account local_login, <= 60s refresh, or owner-bound remembered-password re-auth
            // BEFORE launching speculative join token fetch or tearing down Server A.
            StoredAuthSession? resolvedSession = null;
            bool sessionMatchesBookmarkUser = preConnectSession is { IsGuest: false }
                && (string.IsNullOrEmpty(normalizedSavedUsername)
                    || string.Equals(
                        AccountAuthValidation.NormalizeUsername(preConnectSession.User.Username),
                        normalizedSavedUsername,
                        StringComparison.Ordinal));

            if (isAccountMode && explicitPassword is not null && !string.IsNullOrEmpty(normalizedSavedUsername))
            {
                string? optionalDisplayName = string.IsNullOrWhiteSpace(normalizedBookmark.DisplayName)
                    || ResolvedIdentitySummary.IsAccountUserId(normalizedBookmark.DisplayName)
                    ? null
                    : normalizedBookmark.DisplayName.Trim();
                AuthSessionResponse loginResponse = await client
                    .CreateAuthSessionAsync(
                        new AuthSessionRequest(
                            Mode: AccountAuthMode.LocalLogin.ToWireValue(),
                            DisplayName: optionalDisplayName,
                            Username: normalizedSavedUsername,
                            Password: explicitPassword),
                        cancellationToken)
                    .ConfigureAwait(false);

                if (!IsConnectStillCurrent())
                {
                    return;
                }

                StoredAuthSession stored = StoredAuthSession.FromResponse(
                    hasCanonicalUrl ? canonicalUrl : normalizedBookmark.BaseUrl,
                    loginResponse);
                if (hasCanonicalUrl)
                {
                    try
                    {
                        _authCredentialStore?.SaveAuthSession(stored);
                    }
                    catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
                    {
                        preConnectLocked = true;
                    }

                    didMutateSameServerSession = previousActiveBookmark is not null
                        && SameCanonicalUrl(previousActiveBookmark.BaseUrl, canonicalUrl);
                    if (effectiveRememberFlag == true && !preConnectLocked)
                    {
                        string owner = AccountAuthValidation.NormalizeUsername(loginResponse.User.Username ?? normalizedSavedUsername);
                        if (owner.Length > 0)
                        {
                            try
                            {
                                SaveRememberedAccountPassword(canonicalUrl, owner, explicitPassword, activeBookmarkId: normalizedBookmark.Id);
                            }
                            catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
                            {
                                preConnectLocked = true;
                            }
                        }
                    }
                    else if (effectiveRememberFlag == false)
                    {
                        ClearBookmarkRememberPassword(normalizedBookmark.Id, canonicalUrl, normalizedSavedUsername);
                    }
                }

                resolvedSession = stored;
            }
            else if (preConnectLocked)
            {
                // Vault transiently locked: never downgrade to Guest or clear passwords.
                resolvedSession = null;
            }
            else if (preConnectSession is { IsGuest: false } && (!isAccountMode || sessionMatchesBookmarkUser))
            {
                resolvedSession = preConnectSession;
                if (NeedsAccessTokenRefresh(preConnectSession))
                {
                    try
                    {
                        AuthSessionResponse refreshed = await client
                            .RefreshAuthSessionAsync(
                                new AuthRefreshRequest(preConnectSession.RefreshToken),
                                cancellationToken)
                            .ConfigureAwait(false);

                        if (!IsConnectStillCurrent())
                        {
                            return;
                        }

                        StoredAuthSession rotated = StoredAuthSession.FromResponse(
                            canonicalUrl,
                            refreshed,
                            preConnectSession.Roles);
                        try
                        {
                            _authCredentialStore?.SaveAuthSession(rotated);
                        }
                        catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
                        {
                            preConnectLocked = true;
                        }

                        didMutateSameServerSession = previousActiveBookmark is not null
                            && SameCanonicalUrl(previousActiveBookmark.BaseUrl, canonicalUrl);
                        resolvedSession = rotated;
                    }
                    catch (OperationCanceledException)
                    {
                        throw;
                    }
                    catch (Exception refreshEx) when (IsRefreshAuthRejectedError(refreshEx))
                    {
                        if (!IsConnectStillCurrent())
                        {
                            return;
                        }

                        string sessionUsername = AccountAuthValidation.NormalizeUsername(preConnectSession.User.Username);
                        bool optedIn;
                        lock (_stateSync)
                        {
                            optedIn = rememberPassword == true
                                || (isAccountMode
                                    && normalizedBookmark.RememberPassword
                                    && string.Equals(normalizedSavedUsername, sessionUsername, StringComparison.Ordinal))
                                || HasOtherOptedInBookmarkForServerUnderLock(canonicalUrl, excludingBookmarkId: null, sessionUsername);
                        }

                        StoredAccountPassword? pwRecord = null;
                        if (optedIn && sessionUsername.Length > 0 && _authCredentialStore is not null)
                        {
                            try
                            {
                                pwRecord = _authCredentialStore.LoadAccountPasswordRecord(canonicalUrl);
                            }
                            catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
                            {
                                preConnectLocked = true;
                            }
                            catch
                            {
                                pwRecord = null;
                            }
                        }

                        // Strict fail-closed owner binding: owner metadata must be non-empty and match sessionUsername.
                        bool ownerMatches = pwRecord is not null
                            && !string.IsNullOrEmpty(pwRecord.Password)
                            && sessionUsername.Length > 0
                            && string.Equals(AccountAuthValidation.NormalizeUsername(pwRecord.NormalizedUsername), sessionUsername, StringComparison.Ordinal);

                        if (preConnectLocked)
                        {
                            resolvedSession = null;
                        }
                        else if (optedIn && ownerMatches && pwRecord is not null)
                        {
                            AuthSessionResponse reauthResponse = await client
                                .CreateAuthSessionAsync(
                                    new AuthSessionRequest(
                                        Mode: AccountAuthMode.LocalLogin.ToWireValue(),
                                        Username: sessionUsername,
                                        Password: pwRecord.Password),
                                    cancellationToken)
                                .ConfigureAwait(false);

                            if (!IsConnectStillCurrent())
                            {
                                return;
                            }

                            StoredAuthSession reauthed = StoredAuthSession.FromResponse(
                                canonicalUrl,
                                reauthResponse,
                                preConnectSession.Roles);
                            try
                            {
                                _authCredentialStore?.SaveAuthSession(reauthed);
                            }
                            catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
                            {
                                preConnectLocked = true;
                            }

                            didMutateSameServerSession = previousActiveBookmark is not null
                                && SameCanonicalUrl(previousActiveBookmark.BaseUrl, canonicalUrl);
                            resolvedSession = reauthed;
                        }
                        else
                        {
                            RestorePreviousAuthContextIfCurrent();
                            throw new InvalidOperationException(AccountAuthCopy.SessionExpiredToast, refreshEx);
                        }
                    }
                    catch
                    {
                        if (!IsConnectStillCurrent())
                        {
                            return;
                        }

                        // Non-401/403 transient refresh failures preserve the existing cached session.
                        resolvedSession = preConnectSession;
                    }
                }

                if (isAccountMode && effectiveRememberFlag == false && !preConnectLocked && hasCanonicalUrl && IsConnectStillCurrent())
                {
                    ClearBookmarkRememberPassword(normalizedBookmark.Id, canonicalUrl, normalizedSavedUsername);
                }
            }
            else if (isAccountMode)
            {
                if (effectiveRememberFlag == false && hasCanonicalUrl)
                {
                    ClearBookmarkRememberPassword(normalizedBookmark.Id, canonicalUrl, normalizedSavedUsername);
                }

                StoredAccountPassword? pwRecord = null;
                if (resolvedRememberPassword && !string.IsNullOrEmpty(normalizedSavedUsername) && hasCanonicalUrl && _authCredentialStore is not null)
                {
                    try
                    {
                        pwRecord = _authCredentialStore.LoadAccountPasswordRecord(canonicalUrl);
                    }
                    catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
                    {
                        preConnectLocked = true;
                    }
                    catch
                    {
                        pwRecord = null;
                    }
                }

                if (!preConnectLocked)
                {
                    // Strict fail-closed owner binding: missing or mismatched owner refuses to use stored password.
                    bool ownerMatches = pwRecord is not null
                        && !string.IsNullOrEmpty(pwRecord.Password)
                        && !string.IsNullOrEmpty(normalizedSavedUsername)
                        && string.Equals(AccountAuthValidation.NormalizeUsername(pwRecord.NormalizedUsername), normalizedSavedUsername, StringComparison.Ordinal);

                    if (!resolvedRememberPassword || !ownerMatches || pwRecord is null)
                    {
                        RestorePreviousAuthContextIfCurrent();
                        throw new InvalidOperationException(AccountAuthCopy.PasswordRequiredToast);
                    }

                    string? optionalDisplayName = string.IsNullOrWhiteSpace(normalizedBookmark.DisplayName)
                        || ResolvedIdentitySummary.IsAccountUserId(normalizedBookmark.DisplayName)
                        ? null
                        : normalizedBookmark.DisplayName.Trim();
                    AuthSessionResponse loginResponse = await client
                        .CreateAuthSessionAsync(
                            new AuthSessionRequest(
                                Mode: AccountAuthMode.LocalLogin.ToWireValue(),
                                DisplayName: optionalDisplayName,
                                Username: normalizedSavedUsername,
                                Password: pwRecord.Password),
                            cancellationToken)
                        .ConfigureAwait(false);

                    if (!IsConnectStillCurrent())
                    {
                        return;
                    }

                    StoredAuthSession stored = StoredAuthSession.FromResponse(canonicalUrl, loginResponse);
                    try
                    {
                        _authCredentialStore?.SaveAuthSession(stored);
                    }
                    catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
                    {
                        preConnectLocked = true;
                    }

                    didMutateSameServerSession = previousActiveBookmark is not null
                        && SameCanonicalUrl(previousActiveBookmark.BaseUrl, canonicalUrl);
                    resolvedSession = stored;
                }
            }
            else if (preConnectSession is not null)
            {
                resolvedSession = preConnectSession;
            }

            if (!IsConnectStillCurrent())
            {
                return;
            }

            bool skipSpeculativeForLockedVault = preConnectLocked;
            string? initialBearerAccessToken = !preConnectLocked ? resolvedSession?.AccessToken : null;
            string? initialEffectiveIdentity = !preConnectLocked && resolvedSession is { IsGuest: false } resolvedAccount
                ? resolvedAccount.User.UserId
                : normalizedBookmark.Identity;
            string? initialEffectiveDisplayName = !preConnectLocked && resolvedSession is { IsGuest: false } resolvedNameSession
                ? ResolvedIdentitySummary.ResolvePreferredDisplayLabel(
                    resolvedNameSession.User.DisplayName,
                    resolvedNameSession.User.Username,
                    resolvedNameSession.User.UserId,
                    isGuest: false)
                : normalizedBookmark.PreferredDisplayLabel;

            string? normalizedAutoJoinTarget = string.IsNullOrWhiteSpace(autoJoinChannelId)
                ? null
                : autoJoinChannelId.Trim();

            var connectStopwatch = Stopwatch.StartNew();
            prewarmStarted = true;
            CancellationTokenSource prewarmCts = ResetPrewarmCts(cancellationToken);
            Task<long> healthTask = MeasureHealthAsync(client, cancellationToken);
            Task<ServerInfo> infoTask = FetchServerInfoAndPrewarmAsync(client, prewarmCts.Token, cancellationToken);
            Task<IReadOnlyList<Channel>> channelsTask = client.ListChannelsAsync(cancellationToken);
            Task<IReadOnlyList<PresenceParticipant>?> presenceTask = TryListPresenceAsync(client, cancellationToken);

            DownlinkAudioMode speculativeMixMode = PreferredDownlinkAudioMode;
            if (normalizedAutoJoinTarget is not null && !skipSpeculativeForLockedVault)
            {
                speculativeCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
                speculativeTask = TryFetchSpeculativeJoinTokenAsync(
                    client,
                    normalizedBookmark,
                    normalizedAutoJoinTarget,
                    speculativeMixMode,
                    speculativeCts.Token,
                    initialBearerAccessToken,
                    initialEffectiveIdentity,
                    initialEffectiveDisplayName);
            }

            await Task.WhenAll(healthTask, infoTask, channelsTask, presenceTask).ConfigureAwait(false);
            connectStopwatch.Stop();

            if (!IsConnectStillCurrent())
            {
                if (speculativeCts is not null)
                {
                    TryCancel(speculativeCts);
                    speculativeCts.Dispose();
                    speculativeCts = null;
                }

                return;
            }

            long healthLatencyMs = await healthTask.ConfigureAwait(false);
            ServerInfo info = await infoTask.ConfigureAwait(false);
            IReadOnlyList<Channel> channels = await channelsTask.ConfigureAwait(false);
            IReadOnlyList<PresenceParticipant>? presence = await presenceTask.ConfigureAwait(false);
            double serverConnectMs = connectStopwatch.Elapsed.TotalMilliseconds;

            // Tear down previous server resources only AFTER target auth + initial fetch succeeded.
            CancelActiveSwitch();
            CancelAndClearSpeculativeJoinToken();
            CancelJoinTokenRefresh();
            _audioMixCoordinator.LeaveOrResetRoom(preserveServerCapability: false);
            WipeEphemeralWhipSession();
            ResetLiveStageLocalState(clearChannelStreams: true);
            await TeardownSplitStreamRoomAsync(clearRoutingMetadata: true, cancellationToken).ConfigureAwait(false);
            ClearJoinTokenAndAttachmentState(clearFocusedDirectPeer: switchingServerOrIdentity);
            ClearModeratorSession();
            _activeVoiceServerUrl = null;
            await StopLoopbackAsync(cancellationToken).ConfigureAwait(false);
            await StopServerLatencyPollingAsync().ConfigureAwait(false);
            if (_transport.ConnectionState != VoiceConnectionState.Disconnected)
            {
                await _transport.DisconnectAsync(cancellationToken).ConfigureAwait(false);
            }

            await StopEventStreamAsync().ConfigureAwait(false);

            if (!IsConnectStillCurrent())
            {
                if (speculativeCts is not null)
                {
                    TryCancel(speculativeCts);
                    speculativeCts.Dispose();
                    speculativeCts = null;
                }

                return;
            }

            ResetChatHistoryTracking();
            ClearReadReceiptAndDirectState(bumpScopeGeneration: true, clearFocusedDirectPeer: switchingServerOrIdentity);
            ulong connectedScopeGen;
            lock (_stateSync)
            {
                if (_disposed || _authOperationGeneration != connectAuthGen)
                {
                    if (speculativeCts is not null)
                    {
                        TryCancel(speculativeCts);
                        speculativeCts.Dispose();
                        speculativeCts = null;
                    }

                    return;
                }

                connectedScopeGen = _sessionScopeGeneration;
                _lastServerConnectMs = serverConnectMs;

                if (preConnectLocked)
                {
                    _activeAuthSession = null;
                    _isCredentialStoreLocked = true;
                    _directMessageRequiresAccount = false;
                    if (hasCanonicalUrl)
                    {
                        _lockedServerUrls.Add(canonicalUrl);
                        if (_identityCache.TryGetValue(canonicalUrl, out ResolvedIdentitySummary? cachedLocked))
                        {
                            ResolvedIdentitySummary lockedSummary = cachedLocked.WithCredentialStoreLocked(true);
                            _identityCache[canonicalUrl] = lockedSummary;
                            _resolvedIdentity = lockedSummary;
                        }
                        else
                        {
                            _resolvedIdentity = null;
                        }
                    }
                }
                else if (resolvedSession is not null)
                {
                    ResolvedIdentitySummary summary = resolvedSession.ToRedactedSummary(
                        hasStoredCredentials: _authCredentialStore is not null,
                        isCredentialStoreLocked: false);
                    _identityCache[resolvedSession.CanonicalServerUrl] = summary;
                    _lockedServerUrls.Remove(resolvedSession.CanonicalServerUrl);
                    _activeAuthSession = resolvedSession;
                    _resolvedIdentity = summary;
                    _isCredentialStoreLocked = false;
                    _directMessageRequiresAccount = false;
                }
                else
                {
                    _activeAuthSession = null;
                    _resolvedIdentity = null;
                    _isCredentialStoreLocked = false;
                    _directMessageRequiresAccount = false;
                    if (hasCanonicalUrl)
                    {
                        _lockedServerUrls.Remove(canonicalUrl);
                    }
                }
            }

            _apiClient = client;
            _lastEventId = null;
            ActiveBookmark = normalizedBookmark;
            lock (_stateSync)
            {
                SwitchParticipantAudioPreferencesToServerLocked(normalizedBookmark.BaseUrl, switchingServerOrIdentity);
            }
            ServerInfo = info;
            _audioMixCoordinator.SetServerCapabilities(info.SupportsServerAudioMix);
            OnPropertyChanged(nameof(ServerSupportsAudioMix));
            LatencyMs = healthLatencyMs;
            IsConnected = true;

            RaiseAuthIdentityPropertiesChanged();

            SetJoinTimingDiagnostics(new JoinTimingDiagnostics(ServerConnectMs: serverConnectMs));

            ApplyServerParticipants(presence ?? []);
            ApplyChannels(channels);
            string? initialChannelId = SelectedChannelId ?? info.RootChannelId;
            SelectedChannelId ??= info.RootChannelId;

            if (normalizedAutoJoinTarget is not null && speculativeCts is not null && speculativeTask is not null)
            {
                bool targetExists = channels.Any(c =>
                    string.Equals(c.Id, normalizedAutoJoinTarget, StringComparison.Ordinal));
                if (targetExists)
                {
                    SetSpeculativeJoinToken(new PendingSpeculativeJoinToken(
                        ScopeGeneration: connectedScopeGen,
                        ChannelId: normalizedAutoJoinTarget,
                        PreferredAudioMixMode: speculativeMixMode,
                        Cts: speculativeCts,
                        Task: speculativeTask,
                        CreatedAtUtc: DateTimeOffset.UtcNow));
                    speculativeCts = null;
                }
                else
                {
                    // Target channel deleted/missing: cancel speculative fetch and stay in browsing state.
                    TryCancel(speculativeCts);
                    speculativeCts.Dispose();
                    speculativeCts = null;
                }
            }

            StartPresencePolling(client);
            StartEventStream(client);
            StartServerLatencyPolling(client, delayFirst: true);
            PushToast("Connected", $"Connected to {info.Name} ({LatencyMs} ms).", ToastSeverity.Success);
            if (!string.IsNullOrWhiteSpace(initialChannelId))
            {
                _ = LoadChannelHistoryIfNeededAsync(initialChannelId);
            }
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            if (prewarmStarted)
            {
                CancelPrewarm();
            }

            if (speculativeCts is not null)
            {
                TryCancel(speculativeCts);
                speculativeCts.Dispose();
                speculativeCts = null;
            }

            if (IsConnectStillCurrent())
            {
                RestorePreviousAuthContextIfCurrent();
                string message = ex is MumboApiException
                    ? AccountAuthErrorMapper.UserMessage(ex)
                    : ex.Message;
                PushToast("Connection failed", message, ToastSeverity.Error);
            }

            throw;
        }
        catch
        {
            if (prewarmStarted)
            {
                CancelPrewarm();
            }

            if (speculativeCts is not null)
            {
                TryCancel(speculativeCts);
                speculativeCts.Dispose();
                speculativeCts = null;
            }

            RestorePreviousAuthContextIfCurrent();
            throw;
        }
        finally
        {
            bool shouldResetBusy;
            lock (_stateSync)
            {
                shouldResetBusy = _authOperationGeneration == connectAuthGen;
            }

            if (shouldResetBusy)
            {
                IsBusy = false;
            }
        }
    }

    private static async Task<long> MeasureHealthAsync(MumboApiClient client, CancellationToken cancellationToken)
    {
        long start = Stopwatch.GetTimestamp();
        if (ServerLatencyBoard.TryNormalizeProbeBaseUrl(client.BaseUri.AbsoluteUri, out _))
        {
            _ = await client.ProbeHealthAsync(cancellationToken).ConfigureAwait(false);
        }
        else
        {
            _ = await client.GetHealthAsync(cancellationToken).ConfigureAwait(false);
        }

        return (long)Stopwatch.GetElapsedTime(start).TotalMilliseconds;
    }

    private async Task<ServerInfo> FetchServerInfoAndPrewarmAsync(
        MumboApiClient client,
        CancellationToken prewarmToken,
        CancellationToken cancellationToken)
    {
        ServerInfo info = await client.GetServerInfoAsync(cancellationToken).ConfigureAwait(false);
        TriggerLiveKitPrewarm(client, info.LiveKitUrl, prewarmToken);
        return info;
    }

    private CancellationTokenSource ResetPrewarmCts(CancellationToken callerToken)
    {
        var next = CancellationTokenSource.CreateLinkedTokenSource(callerToken);
        CancellationTokenSource? previous;
        lock (_stateSync)
        {
            previous = _prewarmCts;
            _prewarmCts = next;
        }

        TryCancel(previous);
        previous?.Dispose();
        return next;
    }

    private void CancelPrewarm()
    {
        CancellationTokenSource? previous;
        lock (_stateSync)
        {
            previous = _prewarmCts;
            _prewarmCts = null;
        }

        TryCancel(previous);
        previous?.Dispose();
    }

    private void TriggerLiveKitPrewarm(MumboApiClient client, string? liveKitUrl, CancellationToken prewarmToken)
    {
        if (string.IsNullOrWhiteSpace(liveKitUrl) || prewarmToken.IsCancellationRequested || IsDisposed())
        {
            return;
        }

        if (!MumboApiClient.TryValidatePrewarmEndpoint(liveKitUrl, out _, out _))
        {
            return;
        }

        Func<MumboApiClient, string, CancellationToken, Task<bool>>? handler = LiveKitPrewarmHandler;
        _ = RunLiveKitPrewarmSafeAsync(client, liveKitUrl, handler, prewarmToken);
    }

    private static async Task RunLiveKitPrewarmSafeAsync(
        MumboApiClient client,
        string liveKitUrl,
        Func<MumboApiClient, string, CancellationToken, Task<bool>>? handler,
        CancellationToken cancellationToken)
    {
        try
        {
            if (handler is not null)
            {
                _ = await handler(client, liveKitUrl, cancellationToken).ConfigureAwait(false);
            }
            else
            {
                _ = await client.PrewarmLiveKitEndpointAsync(liveKitUrl, cancellationToken).ConfigureAwait(false);
            }
        }
        catch
        {
            // Best-effort non-fatal SFU pre-warm.
        }
    }

    private static async Task<SpeculativeTokenResult?> TryFetchSpeculativeJoinTokenAsync(
        MumboApiClient client,
        ServerBookmark bookmark,
        string channelId,
        DownlinkAudioMode preferredAudioMixMode,
        CancellationToken cancellationToken,
        string? bearerAccessToken = null,
        string? effectiveIdentity = null,
        string? effectiveDisplayName = null)
    {
        try
        {
            string identity = !string.IsNullOrWhiteSpace(effectiveIdentity)
                ? effectiveIdentity.Trim()
                : bookmark.Identity;
            string displayName = !string.IsNullOrWhiteSpace(effectiveDisplayName)
                ? effectiveDisplayName.Trim()
                : (string.IsNullOrWhiteSpace(bookmark.DisplayName) ? identity : bookmark.DisplayName);
            var tokenRequest = new JoinTokenRequest(
                Identity: identity,
                DisplayName: displayName,
                PreferredAudioMixMode: preferredAudioMixMode.ToWireName());
            var sw = Stopwatch.StartNew();
            (JoinTokenResponse token, ServerTimingMetrics timing) = await client
                .RequestJoinTokenWithTimingAsync(channelId, tokenRequest, cancellationToken, bearerAccessToken)
                .ConfigureAwait(false);
            sw.Stop();
            return new SpeculativeTokenResult(token, timing, sw.Elapsed.TotalMilliseconds);
        }
        catch
        {
            // Speculative token fetch must never fail idle connect or touch audio hardware.
            return null;
        }
    }

    private void SetSpeculativeJoinToken(PendingSpeculativeJoinToken pending)
    {
        PendingSpeculativeJoinToken? previous;
        lock (_stateSync)
        {
            if (_disposed)
            {
                previous = pending;
            }
            else
            {
                previous = _speculativeJoinToken;
                _speculativeJoinToken = pending;
            }
        }

        if (previous is not null)
        {
            TryCancel(previous.Cts);
            previous.Cts.Dispose();
        }
    }

    private void CancelAndClearSpeculativeJoinToken()
    {
        PendingSpeculativeJoinToken? previous;
        lock (_stateSync)
        {
            previous = _speculativeJoinToken;
            _speculativeJoinToken = null;
        }

        if (previous is not null)
        {
            TryCancel(previous.Cts);
            previous.Cts.Dispose();
        }
    }

    private PendingSpeculativeJoinToken? ConsumeMatchingSpeculativeJoinToken(string channelId)
    {
        PendingSpeculativeJoinToken? taken;
        ulong currentScopeGen;
        DownlinkAudioMode currentPreferredMode;
        lock (_stateSync)
        {
            taken = _speculativeJoinToken;
            _speculativeJoinToken = null;
            currentScopeGen = _sessionScopeGeneration;
            currentPreferredMode = _preferredDownlinkAudioMode;
        }

        if (taken is null)
        {
            return null;
        }

        bool matches = taken.ScopeGeneration == currentScopeGen
            && string.Equals(taken.ChannelId, channelId, StringComparison.Ordinal)
            && taken.PreferredAudioMixMode == currentPreferredMode
            && DateTimeOffset.UtcNow - taken.CreatedAtUtc <= SpeculativeTokenTtl;
        if (matches)
        {
            return taken;
        }

        TryCancel(taken.Cts);
        taken.Cts.Dispose();
        return null;
    }

    public async Task DisconnectAsync(CancellationToken cancellationToken = default)
    {
        // Immediately bump generation and unlock busy state so concurrent connects cannot write back
        // and UI controls never remain stuck disabled while transport teardown completes.
        lock (_stateSync)
        {
            _authOperationGeneration++;
        }

        IsBusy = false;
        CancelActiveSwitch();
        CancelJoinTokenRefresh();
        _audioMixCoordinator.LeaveOrResetRoom(preserveServerCapability: false);
        CancelPrewarm();
        CancelAndClearSpeculativeJoinToken();
        WipeEphemeralWhipSession();
        ResetLiveStageLocalState(clearChannelStreams: true);
        await TeardownSplitStreamRoomAsync(clearRoutingMetadata: true, cancellationToken).ConfigureAwait(false);
        await StopEventStreamAsync().ConfigureAwait(false);
        ClearJoinTokenAndAttachmentState(restartEventStream: false);
        ClearModeratorSession();
        _activeVoiceServerUrl = null;
        await StopLoopbackAsync(cancellationToken).ConfigureAwait(false);
        await StopPresencePollingAsync().ConfigureAwait(false);
        await StopServerLatencyPollingAsync().ConfigureAwait(false);
        await _transport.DisconnectAsync(cancellationToken).ConfigureAwait(false);
        _apiClient = null;
        _lastEventId = null;
        ActiveBookmark = null;
        ServerInfo = null;
        LatencyMs = null;
        IsConnected = false;
        SelectedChannelId = null;
        IsScreenShareEnabled = false;
        IsCameraEnabled = false;
        _isLocalPttActive = false;
        ResetLocalCaptureVad();
        SetLocalAudioLevel(0f);
        lock (_stateSync)
        {
            _activeAuthSession = null;
            _resolvedIdentity = null;
            _isCredentialStoreLocked = false;
            _directMessageRequiresAccount = false;
            _activeJoinTokenIdentity = null;
            _chatSessionEpoch++;
            _chatMessagesByChannel.Clear();
            _chatHistoryCursorByChannel.Clear();
            _chatHistoryHasMoreByChannel.Clear();
            _isLoadingChatHistoryByChannel.Clear();
            _chatHistoryGenerationByChannel.Clear();
        }

        RaiseAuthIdentityPropertiesChanged();

        ClearReadReceiptAndDirectState(bumpScopeGeneration: true);
        ApplyServerParticipants([]);
        ApplyChannels([]);
        OnPropertyChanged("ChatMessages");
        OnPropertyChanged("ReadReceipts");
        PushToast("Disconnected", "Disconnected from server.", ToastSeverity.Info);
    }

    // =========================================================================
    // Account Auth Sessions, Vault-Lock Preservation & Post-Sign-In Re-Mint
    // =========================================================================

    /// <summary>
    /// Persists an authenticated session strictly via <see cref="IAuthCredentialStore"/>
    /// keyed by canonical server URL. Never writes tokens to plaintext JSON, logs, or MCP snapshots.
    /// </summary>
    public ResolvedIdentitySummary SaveAuthenticatedSession(
        AuthSessionResponse response,
        string serverUrl,
        IReadOnlyList<string>? roles = null)
    {
        ArgumentNullException.ThrowIfNull(response);
        StoredAuthSession stored = StoredAuthSession.FromResponse(serverUrl, response, roles);
        _authCredentialStore?.SaveAuthSession(stored);

        bool hasStored = _authCredentialStore is not null;
        ResolvedIdentitySummary summary = stored.ToRedactedSummary(
            hasStoredCredentials: hasStored,
            isCredentialStoreLocked: false);

        lock (_stateSync)
        {
            _identityCache[stored.CanonicalServerUrl] = summary;
            _activeAuthSession = stored;
            _resolvedIdentity = summary;
            _isCredentialStoreLocked = false;
            _directMessageRequiresAccount = false;
        }

        RaiseAuthIdentityPropertiesChanged();
        return summary;
    }

    /// <summary>Returns the secret-free cached identity summary for <paramref name="serverUrl"/>, if any.</summary>
    public ResolvedIdentitySummary? GetIdentitySummary(string serverUrl)
    {
        if (!ServerUrlNormalizer.TryCredentialScopeKey(serverUrl, out string canonical))
        {
            return null;
        }

        lock (_stateSync)
        {
            return _identityCache.GetValueOrDefault(canonical);
        }
    }

    /// <summary>
    /// Restores stored credentials for <paramref name="serverUrl"/> during connect or reconnect.
    /// Never silently downgrades identity to Guest when the credential store is transiently locked.
    /// </summary>
    public IdentityResolutionOutcome RestoreSessionForReconnect(string serverUrl)
    {
        if (!ServerUrlNormalizer.TryCredentialScopeKey(serverUrl, out string canonical))
        {
            return new IdentityResolutionOutcome(IdentityResolutionKind.None);
        }

        ResolvedIdentitySummary? cached;
        lock (_stateSync)
        {
            cached = _identityCache.GetValueOrDefault(canonical);
        }

        if (_authCredentialStore is null)
        {
            if (cached is not null)
            {
                lock (_stateSync)
                {
                    _resolvedIdentity = cached;
                    _isCredentialStoreLocked = false;
                }

                RaiseAuthIdentityPropertiesChanged();
                return new IdentityResolutionOutcome(IdentityResolutionKind.PreservedCachedIdentity, Summary: cached);
            }

            lock (_stateSync)
            {
                _isCredentialStoreLocked = false;
            }

            return new IdentityResolutionOutcome(IdentityResolutionKind.None);
        }

        try
        {
            StoredAuthSession? loaded = _authCredentialStore.LoadAuthSession(canonical);
            if (loaded is null)
            {
                if (cached is not null && cached.IsSignedInAccount)
                {
                    lock (_stateSync)
                    {
                        _identityCache.Remove(canonical);
                        if (_resolvedIdentity?.CanonicalServerUrl == canonical)
                        {
                            _resolvedIdentity = null;
                        }

                        _activeAuthSession = null;
                        _isCredentialStoreLocked = false;
                    }

                    RaiseAuthIdentityPropertiesChanged();
                    return new IdentityResolutionOutcome(IdentityResolutionKind.None);
                }

                lock (_stateSync)
                {
                    _isCredentialStoreLocked = false;
                }

                return new IdentityResolutionOutcome(IdentityResolutionKind.None);
            }

            ResolvedIdentitySummary summary = loaded.ToRedactedSummary(
                hasStoredCredentials: true,
                isCredentialStoreLocked: false);
            lock (_stateSync)
            {
                _identityCache[canonical] = summary;
                _activeAuthSession = loaded;
                _resolvedIdentity = summary;
                _isCredentialStoreLocked = false;
            }

            RaiseAuthIdentityPropertiesChanged();
            return new IdentityResolutionOutcome(
                IdentityResolutionKind.Resolved,
                Session: loaded,
                Summary: summary);
        }
        catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
        {
            ResolvedIdentitySummary? lockedSummary = cached?.WithCredentialStoreLocked(true);
            lock (_stateSync)
            {
                if (lockedSummary is not null)
                {
                    _identityCache[canonical] = lockedSummary;
                    _resolvedIdentity = lockedSummary;
                }

                _activeAuthSession = null;
                _isCredentialStoreLocked = true;
            }

            RaiseAuthIdentityPropertiesChanged();
            return new IdentityResolutionOutcome(
                IdentityResolutionKind.DeferredVaultLocked,
                Summary: lockedSummary,
                ErrorMessage: AccountAuthCopy.VaultLockedToast);
        }
        catch (Exception ex)
        {
            if (cached is not null)
            {
                lock (_stateSync)
                {
                    _resolvedIdentity = cached;
                }

                RaiseAuthIdentityPropertiesChanged();
            }

            return new IdentityResolutionOutcome(
                IdentityResolutionKind.Failed,
                Summary: cached,
                ErrorMessage: ex.Message);
        }
    }

    /// <summary>
    /// Creates an account auth session on the connected server, stores credentials solely in
    /// <see cref="IAuthCredentialStore"/>, cancels any guest speculative join token, immediately
    /// re-mints the active channel join token with <c>Authorization: Bearer &lt;access_token&gt;</c>,
    /// restarts SSE / reconnects voice session when in a channel, and reloads DMs.
    /// Clears stale Guest join tokens on failed re-mint and guards every async boundary against
    /// server switches, disconnects, and concurrent logouts.
    /// </summary>
    public async Task<ResolvedIdentitySummary> AuthenticateSessionAsync(
        AuthSessionRequest request,
        IReadOnlyList<string>? roles = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(request);

        MumboApiClient initialClient;
        ServerBookmark initialBookmark;
        ulong expectedScope;
        string expectedServerKey;
        string expectedBookmarkUrl;
        string expectedBaseUrl;
        ulong expectedAuthGen;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || _activeBookmark is null)
            {
                throw new InvalidOperationException("Not connected to a Mumbo server.");
            }

            initialClient = _apiClient;
            initialBookmark = _activeBookmark;
            expectedScope = _sessionScopeGeneration;
            expectedServerKey = _apiClient.BaseUri.AbsoluteUri;
            expectedBookmarkUrl = _activeBookmark.BaseUrl;
            expectedBaseUrl = _apiClient.BaseUri.AbsoluteUri;
            expectedAuthGen = _authOperationGeneration;
        }

        AuthSessionResponse response = await initialClient
            .CreateAuthSessionAsync(request, cancellationToken)
            .ConfigureAwait(false);

        ulong postSaveAuthGen;
        bool isStillSameContext;
        lock (_stateSync)
        {
            isStillSameContext = !_disposed
                && _sessionScopeGeneration == expectedScope
                && _authOperationGeneration == expectedAuthGen
                && _apiClient is not null
                && string.Equals(_apiClient.BaseUri.AbsoluteUri, expectedBaseUrl, StringComparison.OrdinalIgnoreCase)
                && _activeBookmark is not null
                && string.Equals(_activeBookmark.BaseUrl, expectedBookmarkUrl, StringComparison.OrdinalIgnoreCase);
            postSaveAuthGen = isStillSameContext ? ++_authOperationGeneration : _authOperationGeneration;
        }

        if (!isStillSameContext)
        {
            throw new OperationCanceledException("Server context changed while signing in.");
        }

        ResolvedIdentitySummary summary = SaveAuthenticatedSession(
            response,
            expectedBookmarkUrl,
            roles);

        CancelAndClearSpeculativeJoinToken();

        string? activeChannelId = ActiveChannelId;
        bool channelExists = !string.IsNullOrWhiteSpace(activeChannelId)
            && _channels.Any(c => string.Equals(c.Id, activeChannelId, StringComparison.Ordinal));
        bool reminted = false;

        if (!string.IsNullOrWhiteSpace(activeChannelId))
        {
            if (channelExists)
            {
                try
                {
                    reminted = await JoinChannelCoreAsync(
                        activeChannelId,
                        forceRemint: true,
                        disconnectBeforeConnect: true,
                        bypassSpeculative: true,
                        cancellationToken: cancellationToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException)
                {
                    throw;
                }
                catch
                {
                    reminted = false;
                }
            }

            bool postRemintCurrent;
            MumboApiClient? currentClient;
            lock (_stateSync)
            {
                postRemintCurrent = !_disposed
                    && _sessionScopeGeneration == expectedScope
                    && _authOperationGeneration == postSaveAuthGen
                    && _apiClient is not null
                    && string.Equals(_apiClient.BaseUri.AbsoluteUri, expectedServerKey, StringComparison.OrdinalIgnoreCase)
                    && _activeBookmark is not null
                    && string.Equals(_activeBookmark.BaseUrl, expectedBookmarkUrl, StringComparison.OrdinalIgnoreCase);
                currentClient = _apiClient;
            }

            if (!postRemintCurrent)
            {
                throw new OperationCanceledException("Server context changed while refreshing channel session.");
            }

            if (!reminted)
            {
                // Never leave a stale Guest join token bound or reuse it for SSE/DM after signing in.
                CancelJoinTokenRefresh();
                _audioMixCoordinator.LeaveOrResetRoom(preserveServerCapability: IsConnected);
                await _transport.DisconnectAsync(CancellationToken.None).ConfigureAwait(false);
                bool afterDisconnectCurrent;
                lock (_stateSync)
                {
                    afterDisconnectCurrent = !_disposed
                        && _sessionScopeGeneration == expectedScope
                        && _authOperationGeneration == postSaveAuthGen
                        && _apiClient is not null
                        && string.Equals(_apiClient.BaseUri.AbsoluteUri, expectedServerKey, StringComparison.OrdinalIgnoreCase)
                        && _activeBookmark is not null
                        && string.Equals(_activeBookmark.BaseUrl, expectedBookmarkUrl, StringComparison.OrdinalIgnoreCase);
                    currentClient = _apiClient;
                }

                if (!afterDisconnectCurrent)
                {
                    throw new OperationCanceledException("Server context changed while disconnecting stale guest session.");
                }

                ClearJoinTokenAndAttachmentState(restartEventStream: false, clearFocusedDirectPeer: false);
                _activeVoiceServerUrl = null;
                if (currentClient is not null)
                {
                    StartEventStream(currentClient);
                }

                RaiseAuthIdentityPropertiesChanged();
                PushToast("Signed in", AccountAuthCopy.SignedInRejoinToast, ToastSeverity.Info);
            }
        }
        else if (!string.IsNullOrEmpty(GetActiveJoinToken()))
        {
            ClearJoinTokenAndAttachmentState(restartEventStream: true, clearFocusedDirectPeer: false);
        }

        if (reminted && !string.IsNullOrEmpty(GetActiveJoinToken()))
        {
            _ = await LoadDirectConversationsAsync(cancellationToken: cancellationToken).ConfigureAwait(false);
            bool postInboxCurrent;
            string? focusedPeer;
            lock (_stateSync)
            {
                postInboxCurrent = !_disposed
                    && _sessionScopeGeneration == expectedScope
                    && _authOperationGeneration == postSaveAuthGen
                    && _apiClient is not null
                    && string.Equals(_apiClient.BaseUri.AbsoluteUri, expectedServerKey, StringComparison.OrdinalIgnoreCase)
                    && _activeBookmark is not null
                    && string.Equals(_activeBookmark.BaseUrl, expectedBookmarkUrl, StringComparison.OrdinalIgnoreCase);
                focusedPeer = _focusedDirectPeerIdentity;
            }

            if (!postInboxCurrent)
            {
                throw new OperationCanceledException("Server context changed while loading direct messages.");
            }

            if (!string.IsNullOrWhiteSpace(focusedPeer))
            {
                _ = await LoadDirectMessagesAsync(focusedPeer, cancellationToken: cancellationToken)
                    .ConfigureAwait(false);
            }
        }

        return summary;
    }

    /// <summary>
    /// Validates the active stored session via <c>GET /api/v1/auth/me</c> with generation,
    /// server, and session guards so stale replies never resurrect cleared sessions.
    /// </summary>
    public async Task<IdentityResolutionOutcome> ValidateAuthenticatedSessionAsync(
        string? serverUrl = null,
        CancellationToken cancellationToken = default)
    {
        string? targetUrl;
        lock (_stateSync)
        {
            targetUrl = serverUrl ?? _activeBookmark?.BaseUrl ?? _resolvedIdentity?.CanonicalServerUrl;
        }

        if (string.IsNullOrWhiteSpace(targetUrl))
        {
            return new IdentityResolutionOutcome(IdentityResolutionKind.None);
        }

        IdentityResolutionOutcome initial = RestoreSessionForReconnect(targetUrl);
        if (initial.Kind != IdentityResolutionKind.Resolved
            || initial.Session is not { } session
            || initial.Summary is not { } summary)
        {
            return initial;
        }

        if (string.IsNullOrWhiteSpace(session.AccessToken))
        {
            return new IdentityResolutionOutcome(IdentityResolutionKind.PreservedCachedIdentity, Summary: summary);
        }

        MumboApiClient? initialClient;
        ulong expectedScope;
        ulong expectedAuthGen;
        string expectedServerKey;
        string expectedCanonical = session.CanonicalServerUrl;
        string expectedAccessToken = session.AccessToken;
        lock (_stateSync)
        {
            initialClient = _apiClient;
            expectedScope = _sessionScopeGeneration;
            expectedAuthGen = _authOperationGeneration;
            expectedServerKey = _apiClient?.BaseUri.AbsoluteUri ?? _activeBookmark?.BaseUrl ?? string.Empty;
        }

        if (initialClient is null)
        {
            return new IdentityResolutionOutcome(IdentityResolutionKind.PreservedCachedIdentity, Summary: summary);
        }

        bool IsSameActiveSession()
        {
            lock (_stateSync)
            {
                return !_disposed
                    && _sessionScopeGeneration == expectedScope
                    && _authOperationGeneration == expectedAuthGen
                    && string.Equals(
                        _apiClient?.BaseUri.AbsoluteUri ?? _activeBookmark?.BaseUrl ?? string.Empty,
                        expectedServerKey,
                        StringComparison.OrdinalIgnoreCase)
                    && _activeAuthSession is not null
                    && string.Equals(_activeAuthSession.CanonicalServerUrl, expectedCanonical, StringComparison.Ordinal)
                    && string.Equals(_activeAuthSession.AccessToken, expectedAccessToken, StringComparison.Ordinal);
            }
        }

        try
        {
            AuthMeResponse me = await initialClient
                .GetAuthMeAsync(expectedAccessToken, cancellationToken)
                .ConfigureAwait(false);
            if (!IsSameActiveSession())
            {
                return new IdentityResolutionOutcome(IdentityResolutionKind.None);
            }

            StoredAuthSession updated = session with
            {
                User = me.User,
                AccessExpiresAt = me.AccessExpiresAt,
                FamilyId = me.FamilyId,
                AuthMethod = me.AuthMethod,
            };
            _authCredentialStore?.SaveAuthSession(updated);
            ResolvedIdentitySummary updatedSummary = updated.ToRedactedSummary(
                hasStoredCredentials: _authCredentialStore is not null,
                isCredentialStoreLocked: false);

            lock (_stateSync)
            {
                if (_sessionScopeGeneration != expectedScope
                    || _authOperationGeneration != expectedAuthGen
                    || _activeAuthSession is null
                    || !string.Equals(_activeAuthSession.CanonicalServerUrl, expectedCanonical, StringComparison.Ordinal)
                    || !string.Equals(_activeAuthSession.AccessToken, expectedAccessToken, StringComparison.Ordinal))
                {
                    return new IdentityResolutionOutcome(IdentityResolutionKind.None);
                }

                _identityCache[expectedCanonical] = updatedSummary;
                _activeAuthSession = updated;
                _resolvedIdentity = updatedSummary;
                _isCredentialStoreLocked = false;
            }

            RaiseAuthIdentityPropertiesChanged();
            return new IdentityResolutionOutcome(IdentityResolutionKind.Resolved, updated, updatedSummary);
        }
        catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
        {
            if (!IsSameActiveSession())
            {
                return new IdentityResolutionOutcome(IdentityResolutionKind.None);
            }

            ResolvedIdentitySummary lockedSummary = summary.WithCredentialStoreLocked(true);
            lock (_stateSync)
            {
                _identityCache[expectedCanonical] = lockedSummary;
                _activeAuthSession = null;
                _resolvedIdentity = lockedSummary;
                _isCredentialStoreLocked = true;
            }

            RaiseAuthIdentityPropertiesChanged();
            return new IdentityResolutionOutcome(
                IdentityResolutionKind.DeferredVaultLocked,
                Summary: lockedSummary,
                ErrorMessage: AccountAuthCopy.VaultLockedToast);
        }
        catch (MumboApiException apiEx) when (apiEx.StatusCode == System.Net.HttpStatusCode.Unauthorized)
        {
            if (!IsSameActiveSession())
            {
                return new IdentityResolutionOutcome(IdentityResolutionKind.None);
            }

            return await RefreshAuthenticatedSessionForReconnectAsync(expectedCanonical, cancellationToken)
                .ConfigureAwait(false);
        }
        catch
        {
            if (!IsSameActiveSession())
            {
                return new IdentityResolutionOutcome(IdentityResolutionKind.None);
            }

            return new IdentityResolutionOutcome(IdentityResolutionKind.PreservedCachedIdentity, Summary: summary);
        }
    }

    /// <summary>
    /// Rotates the stored refresh token via <c>POST /api/v1/auth/refresh</c>.
    /// Preserves cached identity when the vault is locked and guards post-await writes against
    /// concurrent logouts or server switches so stale responses never resurrect cleared sessions.
    /// </summary>
    public async Task<IdentityResolutionOutcome> RefreshAuthenticatedSessionForReconnectAsync(
        string? serverUrl = null,
        CancellationToken cancellationToken = default)
    {
        string? targetUrl;
        lock (_stateSync)
        {
            targetUrl = serverUrl ?? _activeBookmark?.BaseUrl ?? _resolvedIdentity?.CanonicalServerUrl;
        }

        if (string.IsNullOrWhiteSpace(targetUrl))
        {
            return new IdentityResolutionOutcome(IdentityResolutionKind.None);
        }

        IdentityResolutionOutcome initial = RestoreSessionForReconnect(targetUrl);
        if (initial.Kind != IdentityResolutionKind.Resolved
            || initial.Session is not { } session
            || initial.Summary is not { } summary)
        {
            if (initial.Kind == IdentityResolutionKind.DeferredVaultLocked)
            {
                PushToast("Vault locked", AccountAuthCopy.VaultLockedToast, ToastSeverity.Info);
            }

            return initial;
        }

        MumboApiClient? client;
        ulong expectedScope;
        ulong expectedAuthGen;
        string expectedServerKey;
        string expectedCanonical = session.CanonicalServerUrl;
        string expectedRefreshToken = session.RefreshToken;
        lock (_stateSync)
        {
            client = _apiClient;
            expectedScope = _sessionScopeGeneration;
            expectedAuthGen = _authOperationGeneration;
            expectedServerKey = _apiClient?.BaseUri.AbsoluteUri ?? _activeBookmark?.BaseUrl ?? string.Empty;
        }

        if (client is null || string.IsNullOrWhiteSpace(expectedRefreshToken))
        {
            return new IdentityResolutionOutcome(IdentityResolutionKind.PreservedCachedIdentity, Summary: summary);
        }

        bool IsSameActiveRefreshSession()
        {
            lock (_stateSync)
            {
                return !_disposed
                    && _sessionScopeGeneration == expectedScope
                    && _authOperationGeneration == expectedAuthGen
                    && string.Equals(
                        _apiClient?.BaseUri.AbsoluteUri ?? _activeBookmark?.BaseUrl ?? string.Empty,
                        expectedServerKey,
                        StringComparison.OrdinalIgnoreCase)
                    && _activeAuthSession is not null
                    && string.Equals(_activeAuthSession.CanonicalServerUrl, expectedCanonical, StringComparison.Ordinal)
                    && string.Equals(_activeAuthSession.RefreshToken, expectedRefreshToken, StringComparison.Ordinal);
            }
        }

        try
        {
            AuthSessionResponse refreshed = await client
                .RefreshAuthSessionAsync(new AuthRefreshRequest(expectedRefreshToken), cancellationToken)
                .ConfigureAwait(false);
            if (!IsSameActiveRefreshSession())
            {
                return new IdentityResolutionOutcome(IdentityResolutionKind.None);
            }

            ResolvedIdentitySummary updatedSummary = SaveAuthenticatedSession(
                refreshed,
                expectedCanonical,
                session.Roles);
            StoredAuthSession? updatedSession;
            lock (_stateSync)
            {
                updatedSession = _activeAuthSession;
            }

            return updatedSession is not null
                ? new IdentityResolutionOutcome(IdentityResolutionKind.Resolved, updatedSession, updatedSummary)
                : new IdentityResolutionOutcome(IdentityResolutionKind.PreservedCachedIdentity, Summary: updatedSummary);
        }
        catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
        {
            if (!IsSameActiveRefreshSession())
            {
                return new IdentityResolutionOutcome(IdentityResolutionKind.None);
            }

            ResolvedIdentitySummary lockedSummary = summary.WithCredentialStoreLocked(true);
            lock (_stateSync)
            {
                _identityCache[expectedCanonical] = lockedSummary;
                _activeAuthSession = null;
                _resolvedIdentity = lockedSummary;
                _isCredentialStoreLocked = true;
            }

            RaiseAuthIdentityPropertiesChanged();
            PushToast("Vault locked", AccountAuthCopy.VaultLockedToast, ToastSeverity.Info);
            return new IdentityResolutionOutcome(
                IdentityResolutionKind.DeferredVaultLocked,
                Summary: lockedSummary,
                ErrorMessage: AccountAuthCopy.VaultLockedToast);
        }
        catch
        {
            if (!IsSameActiveRefreshSession())
            {
                return new IdentityResolutionOutcome(IdentityResolutionKind.None);
            }

            return new IdentityResolutionOutcome(IdentityResolutionKind.PreservedCachedIdentity, Summary: summary);
        }
    }

    /// <summary>
    /// Revokes the active session on the server (best-effort), wipes credentials from
    /// <see cref="IAuthCredentialStore"/>, clears in-memory auth state and join token identity,
    /// and either re-mints a Guest join token (only when <paramref name="keepConnectedAsGuest"/> is
    /// <see langword="true"/> on an <c>optional</c> server, disconnecting voice FIRST) or disconnects cleanly.
    /// </summary>
    public async Task LogoutAndClearCredentialsAsync(
        string? serverUrl = null,
        bool includePassphrase = true,
        bool keepConnectedAsGuest = false,
        CancellationToken cancellationToken = default)
    {
        string? rawTargetUrl;
        string? accessToken;
        string? refreshToken;
        MumboApiClient? logoutClient;
        ulong logoutAuthGen;
        ulong expectedScope;
        string? activeBookmarkUrl;
        lock (_stateSync)
        {
            rawTargetUrl = serverUrl
                ?? _activeAuthSession?.CanonicalServerUrl
                ?? _resolvedIdentity?.CanonicalServerUrl
                ?? _activeBookmark?.BaseUrl;
            accessToken = _activeAuthSession?.AccessToken;
            refreshToken = _activeAuthSession?.RefreshToken;
            logoutClient = _apiClient;
            activeBookmarkUrl = _activeBookmark?.BaseUrl;
            expectedScope = _sessionScopeGeneration;
            logoutAuthGen = ++_authOperationGeneration;
        }

        IsBusy = false;

        string? canonicalTarget = null;
        if (ServerUrlNormalizer.TryCredentialScopeKey(rawTargetUrl, out string parsedCanonical))
        {
            canonicalTarget = parsedCanonical;
        }

        bool initialTargetsActive = IsTargetingActiveServer(canonicalTarget, activeBookmarkUrl);
        if (initialTargetsActive)
        {
            lock (_stateSync)
            {
                _activeAuthSession = null;
                _directMessageRequiresAccount = false;
                _activeJoinTokenIdentity = null;
                if (canonicalTarget is not null)
                {
                    _identityCache.Remove(canonicalTarget);
                }

                _resolvedIdentity = null;
            }

            RaiseAuthIdentityPropertiesChanged();
        }

        if (logoutClient is not null && (!string.IsNullOrWhiteSpace(accessToken) || !string.IsNullOrWhiteSpace(refreshToken)))
        {
            try
            {
                await logoutClient.LogoutAuthSessionAsync(
                    accessToken,
                    string.IsNullOrWhiteSpace(refreshToken) ? null : new AuthLogoutRequest(refreshToken),
                    cancellationToken).ConfigureAwait(false);
            }
            catch
            {
                // Best-effort server revocation; local wipe still proceeds.
            }
        }

        bool wipedLocked = false;
        if (_authCredentialStore is not null && canonicalTarget is not null)
        {
            try
            {
                _authCredentialStore.DeleteAuthSession(canonicalTarget);
                if (includePassphrase)
                {
                    _authCredentialStore.DeleteServerPassphrase(canonicalTarget);
                }
            }
            catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
            {
                wipedLocked = true;
            }
            catch
            {
                // Ignore unexpected store wipe errors; in-memory credentials are already cleared.
            }

            try
            {
                // Always clear remembered account password on explicit Sign Out (even when includePassphrase == false).
                _authCredentialStore.DeleteAccountPassword(canonicalTarget);
            }
            catch (AuthCredentialStoreException ex) when (ex.IsTransientLock)
            {
                wipedLocked = true;
            }
            catch
            {
                // Ignore unexpected store wipe errors; in-memory credentials are already cleared.
            }
        }

        bool bookmarksMutated = false;
        List<ServerBookmark>? bookmarksSnapshot = null;
        if (canonicalTarget is not null)
        {
            lock (_stateSync)
            {
                _rememberedPasswordServerUrls.Remove(canonicalTarget);
                if (wipedLocked)
                {
                    _lockedServerUrls.Add(canonicalTarget);
                }
                else
                {
                    _lockedServerUrls.Remove(canonicalTarget);
                }

                for (int i = 0; i < _bookmarks.Count; i++)
                {
                    ServerBookmark bm = _bookmarks[i];
                    if (bm.RememberPassword
                        && ServerUrlNormalizer.TryCredentialScopeKey(bm.BaseUrl, out string bmCanon)
                        && string.Equals(bmCanon, canonicalTarget, StringComparison.Ordinal))
                    {
                        _bookmarks[i] = bm with { RememberPassword = false };
                        bookmarksMutated = true;
                    }
                }

                if (bookmarksMutated)
                {
                    bookmarksSnapshot = _bookmarks.ToList();
                }
            }

            if (bookmarksSnapshot is not null)
            {
                _bookmarkStore?.Save(bookmarksSnapshot);
                OnPropertyChanged(nameof(Bookmarks));
            }
        }

        bool stillSameServerAfterLogout;
        ServerBookmark? activeBookmark;
        ServerInfo? activeServerInfo;
        bool isConnected;
        string? activeChannelId;
        lock (_stateSync)
        {
            if (canonicalTarget is not null)
            {
                _identityCache.Remove(canonicalTarget);
            }

            isConnected = _isConnected;
            activeBookmark = _activeBookmark;
            activeServerInfo = _serverInfo;
            activeChannelId = _transport.ActiveChannelId;
            stillSameServerAfterLogout = !_disposed
                && _sessionScopeGeneration == expectedScope
                && _authOperationGeneration == logoutAuthGen
                && IsTargetingActiveServer(canonicalTarget, _activeBookmark?.BaseUrl);

            if (stillSameServerAfterLogout)
            {
                _activeAuthSession = null;
                _resolvedIdentity = null;
                _isCredentialStoreLocked = wipedLocked;
                _directMessageRequiresAccount = false;
                _activeJoinTokenIdentity = null;
            }
        }

        if (stillSameServerAfterLogout)
        {
            RaiseAuthIdentityPropertiesChanged();
            ClearJoinTokenAndAttachmentState(restartEventStream: false, clearFocusedDirectPeer: false);

            bool canStayAsGuest = keepConnectedAsGuest
                && !wipedLocked
                && isConnected
                && string.Equals(activeServerInfo?.NormalizedAuthMode, "optional", StringComparison.Ordinal)
                && activeBookmark is not null;

            if (canStayAsGuest && activeBookmark is not null)
            {
                if (ServerUrlNormalizer.TryCredentialScopeKey(activeBookmark.BaseUrl, out string activeCanonical))
                {
                    ResolvedIdentitySummary guest = ResolvedIdentitySummary.GuestFallback(
                        activeCanonical,
                        activeBookmark.Identity,
                        activeBookmark.DisplayName);
                    lock (_stateSync)
                    {
                        _identityCache[activeCanonical] = guest;
                        _resolvedIdentity = guest;
                    }

                    RaiseAuthIdentityPropertiesChanged();
                }

                bool channelExists = !string.IsNullOrWhiteSpace(activeChannelId)
                    && _channels.Any(c => string.Equals(c.Id, activeChannelId, StringComparison.Ordinal));
                if (channelExists && !string.IsNullOrWhiteSpace(activeChannelId))
                {
                    // Disconnect the signed-in voice session FIRST so rejoining as Guest cannot warm-switch.
                    CancelJoinTokenRefresh();
                    _audioMixCoordinator.LeaveOrResetRoom(preserveServerCapability: IsConnected);
                    await _transport.DisconnectAsync(cancellationToken).ConfigureAwait(false);
                    bool stillCurrentAfterDisconnect;
                    lock (_stateSync)
                    {
                        stillCurrentAfterDisconnect = !_disposed
                            && _sessionScopeGeneration == expectedScope
                            && _authOperationGeneration == logoutAuthGen
                            && _isConnected
                            && _activeBookmark is not null
                            && string.Equals(_activeBookmark.BaseUrl, activeBookmark.BaseUrl, StringComparison.OrdinalIgnoreCase);
                    }

                    if (stillCurrentAfterDisconnect)
                    {
                        bool rejoined;
                        try
                        {
                            rejoined = await JoinChannelCoreAsync(
                                activeChannelId,
                                forceRemint: true,
                                disconnectBeforeConnect: true,
                                bypassSpeculative: true,
                                cancellationToken: cancellationToken).ConfigureAwait(false);
                        }
                        catch
                        {
                            rejoined = false;
                        }

                        if (!rejoined)
                        {
                            CancelJoinTokenRefresh();
                            _audioMixCoordinator.LeaveOrResetRoom(preserveServerCapability: IsConnected);
                            await _transport.DisconnectAsync(CancellationToken.None).ConfigureAwait(false);
                            ClearJoinTokenAndAttachmentState(restartEventStream: true, clearFocusedDirectPeer: false);
                            _activeVoiceServerUrl = null;
                        }
                    }
                }
                else
                {
                    RestartEventStreamIfTokenChanged();
                }
            }
            else if (isConnected)
            {
                await DisconnectAsync(cancellationToken).ConfigureAwait(false);
            }
        }

        if (wipedLocked)
        {
            PushToast("Signed out", AccountAuthCopy.SignedOutPendingWipeToast, ToastSeverity.Info);
        }
    }

    private static bool IsTargetingActiveServer(string? canonicalTarget, string? activeBookmarkUrl)
    {
        if (canonicalTarget is null)
        {
            return true;
        }

        if (!ServerUrlNormalizer.TryCredentialScopeKey(activeBookmarkUrl, out string activeCanonical))
        {
            return false;
        }

        return string.Equals(activeCanonical, canonicalTarget, StringComparison.Ordinal);
    }

    public async Task RefreshChannelsAsync(CancellationToken cancellationToken = default)
    {
        SessionScopeSnapshot scope;
        lock (_stateSync)
        {
            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
        }

        MumboApiClient client = scope.Client ?? RequireClient();
        try
        {
            IReadOnlyList<Channel> channels = await client.ListChannelsAsync(scope.JoinToken, cancellationToken)
                .ConfigureAwait(false);
            IReadOnlyList<PresenceParticipant>? presence = await TryListPresenceAsync(client, cancellationToken)
                .ConfigureAwait(false);
            bool stillCurrent;
            lock (_stateSync)
            {
                stillCurrent = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: false);
                if (stillCurrent)
                {
                    ApplyChannelUnreadCountsUnderLock(channels, scope.EventSequence);
                }
            }

            if (!stillCurrent)
            {
                return;
            }

            ApplyChannels(channels);
            if (presence is not null)
            {
                ApplyServerParticipants(presence);
            }

            OnPropertyChanged("ReadReceipts");
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            PushToast("Refresh failed", ChannelSwitchStatus.SanitizeError(ex.Message), ToastSeverity.Error);
            throw;
        }
    }

    public async Task<Channel> CreateChannelAsync(
        CreateChannelRequest request,
        CancellationToken cancellationToken = default)
    {
        MumboApiClient client = RequireClient();
        IsBusy = true;
        try
        {
            Channel created = await client.CreateChannelAsync(request, cancellationToken).ConfigureAwait(false);
            await RefreshChannelsAsync(cancellationToken).ConfigureAwait(false);
            SelectedChannelId = created.Id;
            PushToast("Channel created", $"Created \"{created.Name}\".", ToastSeverity.Success);
            return created;
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            PushToast("Create failed", ex.Message, ToastSeverity.Error);
            throw;
        }
        finally
        {
            IsBusy = false;
        }
    }

    public async Task DeleteChannelAsync(string channelId, CancellationToken cancellationToken = default)
    {
        MumboApiClient client = RequireClient();
        IsBusy = true;
        try
        {
            await client.DeleteChannelAsync(channelId, cancellationToken).ConfigureAwait(false);
            if (ActiveChannelId == channelId || SwitchingChannelId == channelId)
            {
                CancelActiveSwitch();
                CancelJoinTokenRefresh();
                _audioMixCoordinator.LeaveOrResetRoom(preserveServerCapability: IsConnected);
                WipeEphemeralWhipSession();
                ResetLiveStageLocalState(clearChannelStreams: false);
                ClearJoinTokenAndAttachmentState();
                _activeVoiceServerUrl = null;
                await _transport.DisconnectAsync(cancellationToken).ConfigureAwait(false);
            }

            await RefreshChannelsAsync(cancellationToken).ConfigureAwait(false);
            PushToast("Channel deleted", $"Deleted channel {channelId}.", ToastSeverity.Info);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            PushToast("Delete failed", ex.Message, ToastSeverity.Error);
            throw;
        }
        finally
        {
            IsBusy = false;
        }
    }

    /// <summary>Clears any failed channel switch status capsule while preserving the monotonic generation.</summary>
    public void DismissChannelSwitchError()
    {
        ChannelSwitchStatus? next = null;
        lock (_stateSync)
        {
            if (_channelSwitchStatus.IsFailed)
            {
                next = ChannelSwitchStatus.Idle with
                {
                    SwitchGeneration = _switchGeneration,
                    UpdatedAtMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                };
                _channelSwitchStatus = next;
            }
        }

        if (next is not null)
        {
            NotifyChannelSwitchStatusChanged();
        }
    }

    /// <summary>Retries the most recent failed channel switch target, if one is recorded.</summary>
    public Task RetryLastChannelSwitchAsync(CancellationToken cancellationToken = default)
    {
        string? targetChannelId;
        lock (_stateSync)
        {
            targetChannelId = _channelSwitchStatus.IsFailed ? _channelSwitchStatus.TargetChannelId : null;
        }

        return string.IsNullOrWhiteSpace(targetChannelId)
            ? Task.CompletedTask
            : JoinChannelAsync(targetChannelId, cancellationToken);
    }

    public Task JoinChannelAsync(string channelId, CancellationToken cancellationToken = default) =>
        JoinChannelCoreAsync(
            channelId,
            forceRemint: false,
            disconnectBeforeConnect: false,
            bypassSpeculative: false,
            cancellationToken: cancellationToken);

    private async Task<bool> JoinChannelCoreAsync(
        string channelId,
        bool forceRemint,
        bool disconnectBeforeConnect,
        bool bypassSpeculative,
        CancellationToken cancellationToken = default)
    {
        MumboApiClient client = RequireClient();
        ServerBookmark bookmark = ActiveBookmark
            ?? throw new InvalidOperationException("No active server bookmark.");

        if (!forceRemint
            && _transport.ConnectionState == VoiceConnectionState.Connected
            && string.Equals(_transport.ActiveChannelId, channelId, StringComparison.Ordinal)
            && !IsChannelSwitching)
        {
            SelectedChannelId = channelId;
            return true;
        }

        string? bearerAccessToken;
        string requestIdentity;
        string requestDisplayName;
        bool vaultLocked;
        lock (_stateSync)
        {
            vaultLocked = _isCredentialStoreLocked;
            bearerAccessToken = GetActiveServerAccessTokenUnderLock();
            requestIdentity = GetEffectiveLocalIdentityUnderLock() ?? bookmark.Identity;
            requestDisplayName = GetEffectiveLocalDisplayNameUnderLock()
                ?? (string.IsNullOrWhiteSpace(bookmark.DisplayName) ? requestIdentity : bookmark.DisplayName);
        }

        if (vaultLocked)
        {
            PushToast("Vault locked", AccountAuthCopy.VaultLockedToast, ToastSeverity.Warning);
            return false;
        }

        Channel? targetChannel = _channels.FirstOrDefault(c => string.Equals(c.Id, channelId, StringComparison.Ordinal));
        string targetDisplayName = targetChannel?.Name ?? channelId;
        string targetRoomName = targetChannel?.RoomName ?? channelId;
        string? targetServerUrl = _serverInfo?.LiveKitUrl;

        ulong generation;
        CancellationTokenSource linkedCts;
        CancellationTokenSource? previousCts;
        CancellationTokenSource? previousMicCts;
        CancellationTokenSource? previousPostJoinCts;
        double? serverConnectMs;
        bool hasActiveConnection = _transport.ConnectionState != VoiceConnectionState.Disconnected;
        string? currentVoiceOrigin = _activeVoiceServerUrl ?? _transport.ActiveVoiceServerUrl;
        bool sameServerHint = hasActiveConnection
            && !string.IsNullOrWhiteSpace(targetServerUrl)
            && !string.IsNullOrWhiteSpace(currentVoiceOrigin)
            && ChannelSwitchStatus.IsSameServerOrigin(currentVoiceOrigin, targetServerUrl);

        lock (_stateSync)
        {
            previousCts = _switchCts;
            previousMicCts = _micPublishCts;
            _micPublishCts = null;
            previousPostJoinCts = _postJoinRefreshCts;
            _postJoinRefreshCts = null;
            _postJoinRefreshGeneration++;
            serverConnectMs = _lastServerConnectMs;
            generation = ++_switchGeneration;
            linkedCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            _switchCts = linkedCts;
            _channelSwitchStatus = new ChannelSwitchStatus(
                Phase: ChannelSwitchPhase.RequestingToken,
                SwitchGeneration: generation,
                Progress: ChannelSwitchPhase.RequestingToken.GetDefaultProgress(),
                TargetChannelId: channelId,
                TargetRoomName: targetRoomName,
                WarmAudioRetained: false,
                SameServer: sameServerHint,
                Error: null,
                UpdatedAtMs: (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                TargetDisplayName: targetDisplayName);
        }

        TryCancel(previousCts);
        TryCancel(previousMicCts);
        TryCancel(previousPostJoinCts);
        NotifyChannelSwitchStatusChanged();

        ulong transportGen = 0UL;
        CancellationToken switchToken = linkedCts.Token;
        var joinStopwatch = Stopwatch.StartNew();
        Task<double>? audioPrepTask = null;
        double? audioPrepMs = null;
        double? tokenMintMs = null;
        double? mediaConnectMs = null;
        ServerTimingMetrics serverTiming = ServerTimingMetrics.Empty;
        PendingSpeculativeJoinToken? pendingSpeculative = bypassSpeculative
            ? null
            : ConsumeMatchingSpeculativeJoinToken(channelId);
        try
        {
            // Overlap audio device enumeration/restore with BeginChannelSwitchAsync + token fetch.
            // Never starts mic capture or preview while entering a room.
            if (!_audioPreferencesRestored && _audioDevicePreferenceStore is not null)
            {
                audioPrepTask = MeasureAudioPrepAsync(switchToken);
            }

            transportGen = await _transport.BeginChannelSwitchAsync(
                channelId,
                targetRoomName,
                targetServerUrl,
                switchToken).ConfigureAwait(false);
            if (!IsCurrentSwitchGeneration(generation, switchToken))
            {
                if (transportGen != 0UL)
                {
                    await CancelChannelSwitchSafeAsync(transportGen).ConfigureAwait(false);
                }

                return false;
            }

            JoinTokenResponse? token = null;
            if (pendingSpeculative is not null)
            {
                try
                {
                    SpeculativeTokenResult? specResult = await pendingSpeculative.Task
                        .WaitAsync(switchToken)
                        .ConfigureAwait(false);
                    if (specResult is not null)
                    {
                        token = specResult.Token;
                        serverTiming = specResult.ServerTiming;
                        tokenMintMs = specResult.ElapsedMs;
                    }
                }
                finally
                {
                    pendingSpeculative.Cts.Dispose();
                    pendingSpeculative = null;
                }
            }

            if (token is null)
            {
                // Stage 2 red line: dynamically read latest user preference and ALWAYS pass explicit mode.
                DownlinkAudioMode explicitPreferredMode = PreferredDownlinkAudioMode;
                var tokenRequest = new JoinTokenRequest(
                    Identity: requestIdentity,
                    DisplayName: requestDisplayName,
                    PreferredAudioMixMode: explicitPreferredMode.ToWireName());

                var tokenSw = Stopwatch.StartNew();
                (token, serverTiming) = await client
                    .RequestJoinTokenWithTimingAsync(channelId, tokenRequest, switchToken, bearerAccessToken)
                    .ConfigureAwait(false);
                tokenSw.Stop();
                tokenMintMs = tokenSw.Elapsed.TotalMilliseconds;
            }

            if (!IsCurrentSwitchGeneration(generation, switchToken))
            {
                if (transportGen != 0UL)
                {
                    await CancelChannelSwitchSafeAsync(transportGen).ConfigureAwait(false);
                }

                return false;
            }

            AdvanceChannelSwitchProgress(
                generation,
                ChannelSwitchPhase.RequestingToken,
                ChannelSwitchPhaseExtensions.TokenReceivedProgress);

            if (audioPrepTask is not null)
            {
                audioPrepMs = await audioPrepTask.ConfigureAwait(false);
                if (!IsCurrentSwitchGeneration(generation, switchToken))
                {
                    if (transportGen != 0UL)
                    {
                        await CancelChannelSwitchSafeAsync(transportGen).ConfigureAwait(false);
                    }

                    return false;
                }
            }

            AdvanceChannelSwitchProgress(
                generation,
                ChannelSwitchPhase.RequestingToken,
                ChannelSwitchPhaseExtensions.AudioPreparedProgress);

            string? activeOrigin = _activeVoiceServerUrl ?? _transport.ActiveVoiceServerUrl;
            bool isSameServerOrigin = hasActiveConnection
                && ChannelSwitchStatus.IsSameServerOrigin(activeOrigin, token.Url);
            UpdateChannelSwitchPhase(
                generation,
                ChannelSwitchPhase.ConnectingMedia,
                targetChannelId: token.ChannelId,
                targetRoomName: token.RoomName,
                targetDisplayName: targetDisplayName,
                sameServer: isSameServerOrigin);
            _ = GlideConnectingProgressAsync(generation, switchToken);

            await StopLoopbackAsync(switchToken).ConfigureAwait(false);
            if (!IsCurrentSwitchGeneration(generation, switchToken))
            {
                if (transportGen != 0UL)
                {
                    await CancelChannelSwitchSafeAsync(transportGen).ConfigureAwait(false);
                }

                return false;
            }

            if (_transport.IsLocalMicPreviewActive)
            {
                await _transport.StopLocalMicPreviewAsync(switchToken).ConfigureAwait(false);
                if (!IsCurrentSwitchGeneration(generation, switchToken))
                {
                    if (transportGen != 0UL)
                    {
                        await CancelChannelSwitchSafeAsync(transportGen).ConfigureAwait(false);
                    }

                    return false;
                }
            }

            bool warmSwitchAllowed = !disconnectBeforeConnect
                && hasActiveConnection
                && transportGen > 0UL
                && isSameServerOrigin;
            bool shouldTeardownOldSplit = ShouldTeardownSplitStreamOnSwitch(isSameServerOrigin, token);
            if (shouldTeardownOldSplit)
            {
                await TeardownSplitStreamRoomAsync(clearRoutingMetadata: true, switchToken)
                    .ConfigureAwait(false);
                if (!IsCurrentSwitchGeneration(generation, switchToken))
                {
                    if (transportGen != 0UL)
                    {
                        await CancelChannelSwitchSafeAsync(transportGen).ConfigureAwait(false);
                    }

                    return false;
                }
            }

            // Build hydrated per-speaker preferences once so both warm switch and cold switch
            // (which disconnects first and clears transport initial speakers) pre-configure the
            // native router right before media connect.
            Dictionary<string, SpeakerMixPreference> initialAudioMixSpeakers =
                _audioMixCoordinator.BuildInitialSpeakerMap(token.Identity, token.AudioMix?.ResolvedMixerIdentity);

            var mediaSw = Stopwatch.StartNew();
            if (warmSwitchAllowed)
            {
                _transport.SetMixTrackPlayoutMuted(false);
                _transport.SetInitialAudioMixSpeakers(initialAudioMixSpeakers);
                bool committed = await _transport.ConnectChannelSwitchAsync(transportGen, token, switchToken)
                    .ConfigureAwait(false);
                mediaSw.Stop();
                mediaConnectMs = mediaSw.Elapsed.TotalMilliseconds;
                if (!committed || !IsCurrentSwitchGeneration(generation, switchToken))
                {
                    return false;
                }
            }
            else
            {
                if (_transport.ConnectionState != VoiceConnectionState.Disconnected)
                {
                    WipeEphemeralWhipSession();
                    ResetLiveStageLocalState(clearChannelStreams: false);
                    ClearJoinTokenAndAttachmentState(clearFocusedDirectPeer: !forceRemint);
                    await _transport.DisconnectAsync(switchToken).ConfigureAwait(false);
                    if (!IsCurrentSwitchGeneration(generation, switchToken))
                    {
                        if (transportGen != 0UL)
                        {
                            await CancelChannelSwitchSafeAsync(transportGen).ConfigureAwait(false);
                        }

                        return false;
                    }
                }

                // Re-apply AFTER DisconnectAsync (which resets transport state) and strictly BEFORE ConnectAsync.
                _transport.SetMixTrackPlayoutMuted(false);
                _transport.SetInitialAudioMixSpeakers(initialAudioMixSpeakers);

                mediaSw.Restart();
                await _transport.ConnectAsync(token, switchToken).ConfigureAwait(false);
                mediaSw.Stop();
                mediaConnectMs = mediaSw.Elapsed.TotalMilliseconds;
                if (!IsCurrentSwitchGeneration(generation, switchToken))
                {
                    if (transportGen != 0UL)
                    {
                        await CancelChannelSwitchSafeAsync(transportGen).ConfigureAwait(false);
                    }

                    return false;
                }
            }

            UpdateChannelSwitchPhase(
                generation,
                ChannelSwitchPhase.Finalizing,
                targetChannelId: token.ChannelId,
                targetRoomName: token.RoomName,
                targetDisplayName: targetDisplayName,
                sameServer: isSameServerOrigin,
                warmAudioRetained: warmSwitchAllowed);

            // Atomically swap join token and clear prior room's attachment cache to prevent cross-room leakage.
            CancelJoinTokenRefresh();
            WipeEphemeralWhipSession();
            ResetLiveStageLocalState(clearChannelStreams: false);
            ClearJoinTokenAndAttachmentState(clearFocusedDirectPeer: false);
            SetActiveJoinToken(token.Token, channelId, token.Identity);
            _activeVoiceServerUrl = token.Url;
            ApplyActiveChannelNodeMetadata(token);
            SelectedChannelId = channelId;

            await _audioMixCoordinator.EnterRoomAsync(
                channelId,
                token,
                ActiveChannel,
                ServerSupportsAudioMix,
                client,
                () => GetActiveJoinToken(),
                switchToken).ConfigureAwait(false);
            ScheduleJoinTokenRefresh(channelId, token);

            string displayChannelName = ActiveChannel?.Name ?? targetDisplayName;
            double timeToEnterMs = joinStopwatch.Elapsed.TotalMilliseconds;
            bool shouldEnableMicAsync = _transmitMode == TransmitMode.VoiceActivity
                && !_transport.IsMuted
                && !_transport.IsDeafened;

            if (!shouldEnableMicAsync && _transport.IsTransmitting)
            {
                await TrySetTransmittingAsync(
                    false,
                    switchToken,
                    isCurrentGuard: () => IsCurrentSwitchGeneration(generation, switchToken)).ConfigureAwait(false);
                if (!IsCurrentSwitchGeneration(generation, switchToken))
                {
                    return false;
                }
            }

            var diagnostics = new JoinTimingDiagnostics(
                ServerConnectMs: JoinTimingDiagnostics.NormalizeDurationMs(serverConnectMs),
                TokenMintMs: JoinTimingDiagnostics.NormalizeDurationMs(tokenMintMs),
                ServerAclMs: JoinTimingDiagnostics.NormalizeDurationMs(serverTiming.AclMs),
                ServerConflictMs: JoinTimingDiagnostics.NormalizeDurationMs(serverTiming.ConflictMs),
                ServerMintMs: JoinTimingDiagnostics.NormalizeDurationMs(serverTiming.MintMs),
                AudioPrepMs: JoinTimingDiagnostics.NormalizeDurationMs(audioPrepMs),
                MediaConnectMs: JoinTimingDiagnostics.NormalizeDurationMs(mediaConnectMs),
                MicPublishMs: null,
                TimeToEnterMs: JoinTimingDiagnostics.NormalizeDurationMs(timeToEnterMs),
                TotalReadyMs: shouldEnableMicAsync ? null : JoinTimingDiagnostics.NormalizeDurationMs(timeToEnterMs));

            SetJoinTimingDiagnostics(diagnostics, generation);
            AppendSystemChatMessage(channelId, $"Joined #{displayChannelName}.");
            PushToast("Joined channel", $"Joined {displayChannelName}.", ToastSeverity.Success);
            (ulong postJoinGeneration, CancellationToken postJoinToken) = CompleteChannelSwitch(generation, diagnostics);

            if (shouldEnableMicAsync)
            {
                // Run mic publish without blocking Ready transition or JoinChannelAsync completion.
                // Synchronous prefix executes immediately for fast/mock transports while async hardware
                // activation completes under the switch generation guard.
                _ = EnableTransmittingInBackgroundAsync(generation, displayChannelName, joinStopwatch, diagnostics);
            }

            // Keep active channel history mount immediate; defer non-critical post-join refreshes.
            _ = LoadChannelHistorySilentAsync(channelId);
            if (postJoinGeneration != 0)
            {
                _ = RefreshChannelsSilentAsync(client, generation, postJoinGeneration, postJoinToken);
                _ = RefreshChannelLiveStreamsSilentAsync(channelId, generation, postJoinGeneration, postJoinToken);
                _ = RefreshChannelReadCursorsPostJoinAsync(channelId, generation, postJoinGeneration, postJoinToken);
            }
            if (token.StreamSplit)
            {
                ScheduleSplitStreamRoomConnect(channelId, token.Token, LiveStreamTokenRole.Viewer, generation);
            }

            return true;
        }
        catch (OperationCanceledException)
        {
            _transport.SetMixTrackPlayoutMuted(false);
            if (_transport.ConnectionState == VoiceConnectionState.Disconnected)
            {
                CancelJoinTokenRefresh();
                _audioMixCoordinator.LeaveOrResetRoom(preserveServerCapability: IsConnected);
            }

            if (pendingSpeculative is not null)
            {
                TryCancel(pendingSpeculative.Cts);
                pendingSpeculative.Cts.Dispose();
                pendingSpeculative = null;
            }

            if (transportGen != 0UL)
            {
                await CancelChannelSwitchSafeAsync(transportGen).ConfigureAwait(false);
            }

            ResetChannelSwitchIfCurrent(generation);
            return false;
        }
        catch (Exception ex)
        {
            _transport.SetMixTrackPlayoutMuted(false);
            if (pendingSpeculative is not null)
            {
                TryCancel(pendingSpeculative.Cts);
                pendingSpeculative.Cts.Dispose();
                pendingSpeculative = null;
            }

            if (!IsCurrentSwitchGeneration(generation, CancellationToken.None))
            {
                return false;
            }

            string safeError = ChannelSwitchStatus.SanitizeError(ex.Message);
            if (_transport.ConnectionState == VoiceConnectionState.Disconnected)
            {
                CancelJoinTokenRefresh();
                _audioMixCoordinator.LeaveOrResetRoom(preserveServerCapability: IsConnected);
                ClearJoinTokenAndAttachmentState(clearFocusedDirectPeer: !forceRemint);
                _activeVoiceServerUrl = null;
            }

            FailChannelSwitch(generation, targetDisplayName, safeError);
            PushToast("Join failed", safeError, ToastSeverity.Error);
            throw;
        }
        finally
        {
            if (pendingSpeculative is not null)
            {
                TryCancel(pendingSpeculative.Cts);
                pendingSpeculative.Cts.Dispose();
            }

            bool disposeCts = false;
            lock (_stateSync)
            {
                if (ReferenceEquals(_switchCts, linkedCts))
                {
                    _switchCts = null;
                }

                disposeCts = true;
            }

            if (disposeCts)
            {
                linkedCts.Dispose();
            }
        }
    }

    private async Task<double> MeasureAudioPrepAsync(CancellationToken cancellationToken)
    {
        var sw = Stopwatch.StartNew();
        await RestoreAudioDevicePreferencesAsync(cancellationToken).ConfigureAwait(false);
        sw.Stop();
        return sw.Elapsed.TotalMilliseconds;
    }

    private async Task EnableTransmittingInBackgroundAsync(
        ulong generation,
        string displayChannelName,
        Stopwatch joinStopwatch,
        JoinTimingDiagnostics baseDiagnostics)
    {
        var micCts = new CancellationTokenSource();
        lock (_stateSync)
        {
            if (_disposed || _switchGeneration != generation)
            {
                micCts.Dispose();
                return;
            }

            _micPublishCts = micCts;
        }

        try
        {
            CancellationToken micToken = micCts.Token;
            if (!IsCurrentSwitchGeneration(generation, micToken))
            {
                return;
            }

            var micSw = Stopwatch.StartNew();
            await TrySetTransmittingAsync(
                true,
                micToken,
                context: $"Joined {displayChannelName}.",
                isCurrentGuard: () => IsCurrentSwitchGeneration(generation, micToken)).ConfigureAwait(false);
            micSw.Stop();

            if (!IsCurrentSwitchGeneration(generation, micToken))
            {
                return;
            }

            JoinTimingDiagnostics updated = baseDiagnostics with
            {
                MicPublishMs = JoinTimingDiagnostics.NormalizeDurationMs(micSw.Elapsed.TotalMilliseconds),
                TotalReadyMs = JoinTimingDiagnostics.NormalizeDurationMs(joinStopwatch.Elapsed.TotalMilliseconds),
            };
            SetJoinTimingDiagnostics(updated, generation);
        }
        catch (OperationCanceledException)
        {
            // Cancelled by a newer switch, leave, disconnect, or dispose.
        }
        finally
        {
            lock (_stateSync)
            {
                if (ReferenceEquals(_micPublishCts, micCts))
                {
                    _micPublishCts = null;
                }
            }

            micCts.Dispose();
        }
    }

    private void SetJoinTimingDiagnostics(JoinTimingDiagnostics diagnostics, ulong? expectedSwitchGeneration = null)
    {
        bool updated = false;
        lock (_stateSync)
        {
            if (_disposed)
            {
                return;
            }

            if (expectedSwitchGeneration.HasValue && _switchGeneration != expectedSwitchGeneration.Value)
            {
                return;
            }

            _lastJoinTimingDiagnostics = diagnostics;
            if (_channelSwitchStatus.SwitchGeneration == expectedSwitchGeneration)
            {
                _channelSwitchStatus = _channelSwitchStatus with { TimingDiagnostics = diagnostics };
            }

            updated = true;
        }

        if (updated)
        {
            OnPropertyChanged(nameof(LastJoinTimingDiagnostics));
        }
    }

    public async Task LeaveChannelAsync(CancellationToken cancellationToken = default)
    {
        CancelActiveSwitch();
        CancelJoinTokenRefresh();
        _audioMixCoordinator.LeaveOrResetRoom(preserveServerCapability: IsConnected);
        CancelAndClearSpeculativeJoinToken();
        WipeEphemeralWhipSession();
        ResetLiveStageLocalState(clearChannelStreams: false);
        await TeardownSplitStreamRoomAsync(clearRoutingMetadata: true, cancellationToken).ConfigureAwait(false);
        ClearJoinTokenAndAttachmentState();
        ClearModeratorSession();
        _activeVoiceServerUrl = null;
        await StopLoopbackAsync(cancellationToken).ConfigureAwait(false);
        string? previousChannelId = ActiveChannelId;
        string? previousName = ActiveChannel?.Name;
        IsScreenShareEnabled = false;
        IsCameraEnabled = false;
        _isLocalPttActive = false;
        ResetLocalCaptureVad();
        SetLocalAudioLevel(0f);
        await _transport.DisconnectAsync(cancellationToken).ConfigureAwait(false);
        if (!string.IsNullOrWhiteSpace(previousChannelId))
        {
            AppendSystemChatMessage(previousChannelId, $"Left #{previousName ?? previousChannelId}.");
        }
    }

    public async Task SetTransmitModeAsync(TransmitMode mode, CancellationToken cancellationToken = default)
    {
        if (SetProperty(ref _transmitMode, mode))
        {
            if (mode != TransmitMode.PushToTalk)
            {
                _isLocalPttActive = false;
            }
            else if (!IsEffectivePttActive())
            {
                ResetLocalCaptureVad();
            }

            await SyncTransmitModeAsync(mode, cancellationToken).ConfigureAwait(false);
        }
    }

    public async Task StartLocalMicPreviewAsync(CancellationToken cancellationToken = default)
    {
        await _transport.StartLocalMicPreviewAsync(cancellationToken).ConfigureAwait(false);
        OnPropertyChanged(nameof(IsLocalMicPreviewActive));
        OnPropertyChanged(nameof(LocalMicPreviewLevel));
    }

    public async Task StopLocalMicPreviewAsync(CancellationToken cancellationToken = default)
    {
        await _transport.StopLocalMicPreviewAsync(cancellationToken).ConfigureAwait(false);
        OnPropertyChanged(nameof(IsLocalMicPreviewActive));
        OnPropertyChanged(nameof(LocalMicPreviewLevel));
    }

    public async Task ToggleMuteAsync(CancellationToken cancellationToken = default)
    {
        if (_transport.IsDeafened || IsLocalServerMuted || IsLocalServerDeafened)
        {
            return;
        }

        bool targetMuted = !_transport.IsMuted;
        if (targetMuted)
        {
            ResetLocalCaptureVad();
        }

        await _transport.SetMutedAsync(targetMuted, cancellationToken).ConfigureAwait(false);
        if (!targetMuted
            && !_transport.IsDeafened
            && _transmitMode == TransmitMode.VoiceActivity
            && _transport.ConnectionState == VoiceConnectionState.Connected)
        {
            await TrySetTransmittingAsync(true, cancellationToken).ConfigureAwait(false);
        }
    }

    public async Task ToggleDeafenAsync(CancellationToken cancellationToken = default)
    {
        if (IsLocalServerDeafened)
        {
            return;
        }

        bool targetDeafened = !_transport.IsDeafened;
        if (targetDeafened)
        {
            ResetLocalCaptureVad();
        }

        await _transport.SetDeafenedAsync(targetDeafened, cancellationToken).ConfigureAwait(false);
    }

    public async Task SetPushToTalkActiveAsync(bool active, CancellationToken cancellationToken = default)
    {
        if (_transport.ConnectionState != VoiceConnectionState.Connected)
        {
            return;
        }

        if (active && (_transport.IsMuted || _transport.IsDeafened || IsLocalServerMuted || IsLocalServerDeafened))
        {
            _isLocalPttActive = false;
            ResetLocalCaptureVad();
            return;
        }

        _isLocalPttActive = active;
        if (!active)
        {
            ResetLocalCaptureVad();
        }

        await TrySetTransmittingAsync(active, cancellationToken).ConfigureAwait(false);
    }

    public async Task SetLoopbackModeAsync(LoopbackMode mode, CancellationToken cancellationToken = default)
    {
        if (mode == LoopbackMode.Off)
        {
            await StopLoopbackAsync(cancellationToken).ConfigureAwait(false);
            return;
        }

        if (mode == LoopbackMode.Server)
        {
            string? disabledReason = LoopbackServerDisabledReason;
            if (disabledReason is not null)
            {
                _loopbackError = disabledReason;
                OnPropertyChanged(nameof(LoopbackError));
                PushToast("Server loopback unavailable", disabledReason, ToastSeverity.Warning);
                return;
            }
        }

        long gen = Interlocked.Increment(ref _loopbackGeneration);
        await StopLoopbackInternalAsync(bumpGeneration: false, cancellationToken).ConfigureAwait(false);
        _loopbackError = null;
        OnPropertyChanged(nameof(LoopbackError));

        if (mode == LoopbackMode.Local)
        {
            try
            {
                await _transport.SetLoopbackLocalAsync(true, cancellationToken).ConfigureAwait(false);
                _loopbackMode = LoopbackMode.Local;
                _isLoopbackUplinkPaused = true;
                _loopbackTelemetry = null;
                ResetLocalCaptureVad();
                NotifyLoopbackChanged();
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                _loopbackError = ex.Message;
                _loopbackMode = LoopbackMode.Off;
                _isLoopbackUplinkPaused = false;
                NotifyLoopbackChanged();
                PushToast("Loopback error", ex.Message, ToastSeverity.Error);
            }

            return;
        }

        MumboApiClient? client = _apiClient;
        ServerBookmark? bookmark = ActiveBookmark;
        if (client is null || bookmark is null)
        {
            _loopbackError = "Connect to a Mumbo server to enable Server loopback.";
            NotifyLoopbackChanged();
            return;
        }

        string? createdSessionId = null;
        try
        {
            LoopbackSessionResponse session = await client.CreateLoopbackSessionAsync(
                new CreateLoopbackSessionRequest(
                    Identity: bookmark.Identity,
                    DisplayName: string.IsNullOrWhiteSpace(bookmark.DisplayName) ? bookmark.Identity : bookmark.DisplayName,
                    ChannelId: ActiveChannelId ?? SelectedChannelId),
                cancellationToken).ConfigureAwait(false);
            createdSessionId = session.SessionId;

            if (Volatile.Read(ref _loopbackGeneration) != gen || IsDisposed())
            {
                await TryDeleteLoopbackSessionAsync(client, createdSessionId).ConfigureAwait(false);
                return;
            }

            await _transport.StartServerLoopbackAsync(session, cancellationToken).ConfigureAwait(false);
            _activeLoopbackSessionId = createdSessionId;
            _loopbackMode = LoopbackMode.Server;
            _isLoopbackUplinkPaused = true;
            _loopbackTelemetry = _transport.LoopbackTelemetry ?? new LoopbackTelemetry(
                AudioCodec: "opus",
                AudioProfile: session.AudioProfile);
            ResetLocalCaptureVad();
            NotifyLoopbackChanged();
        }
        catch (OperationCanceledException)
        {
            if (createdSessionId is not null)
            {
                await TryDeleteLoopbackSessionAsync(client, createdSessionId).ConfigureAwait(false);
            }

            _activeLoopbackSessionId = null;
            _loopbackMode = LoopbackMode.Off;
            _isLoopbackUplinkPaused = false;
            _loopbackTelemetry = null;
            NotifyLoopbackChanged();
            throw;
        }
        catch (Exception ex)
        {
            if (createdSessionId is not null)
            {
                await TryDeleteLoopbackSessionAsync(client, createdSessionId).ConfigureAwait(false);
            }

            _activeLoopbackSessionId = null;
            _loopbackMode = LoopbackMode.Off;
            _isLoopbackUplinkPaused = false;
            _loopbackTelemetry = null;
            _loopbackError = ex.Message;
            NotifyLoopbackChanged();
            PushToast("Server loopback failed", ex.Message, ToastSeverity.Error);
        }
    }

    public async Task SetLoopbackGainAsync(double gain, CancellationToken cancellationToken = default)
    {
        double clamped = LoopbackDefaults.ClampGain(gain);
        _loopbackGain = clamped;
        OnPropertyChanged(nameof(LoopbackGain));
        try
        {
            await _transport.SetLoopbackGainAsync(clamped, cancellationToken).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            _loopbackError = ex.Message;
            OnPropertyChanged(nameof(LoopbackError));
        }
    }

    public Task StopLoopbackAsync(CancellationToken cancellationToken = default) =>
        StopLoopbackInternalAsync(bumpGeneration: true, cancellationToken);

    private async Task StopLoopbackInternalAsync(bool bumpGeneration, CancellationToken cancellationToken)
    {
        if (bumpGeneration)
        {
            Interlocked.Increment(ref _loopbackGeneration);
        }

        string? sessionId = _activeLoopbackSessionId;
        MumboApiClient? client = _apiClient;
        _activeLoopbackSessionId = null;
        _loopbackMode = LoopbackMode.Off;
        _isLoopbackUplinkPaused = false;
        _loopbackAudioLevel = 0f;
        _loopbackTelemetry = null;

        try
        {
            await _transport.StopLoopbackAsync(cancellationToken).ConfigureAwait(false);
        }
        catch
        {
            // Ignore transport teardown errors while ensuring server session cleanup still runs.
        }

        if (!string.IsNullOrWhiteSpace(sessionId) && client is not null)
        {
            await TryDeleteLoopbackSessionAsync(client, sessionId).ConfigureAwait(false);
        }

        NotifyLoopbackChanged();
    }

    private static async Task TryDeleteLoopbackSessionAsync(MumboApiClient client, string sessionId)
    {
        try
        {
            await client.DeleteLoopbackSessionAsync(sessionId, CancellationToken.None).ConfigureAwait(false);
        }
        catch
        {
            // Best-effort idempotent teardown.
        }
    }

    private void NotifyLoopbackChanged()
    {
        LoopbackMode mode = _loopbackMode;
        double gain = _loopbackGain;
        bool uplinkPaused = _isLoopbackUplinkPaused;
        float audioLevel = LoopbackAudioLevel;
        LoopbackTelemetry? telemetry = _loopbackTelemetry;
        string? disabledReason = LoopbackServerDisabledReason;
        bool serverAvailable = IsServerLoopbackAvailable;
        string? error = _loopbackError;

        if (_lastReportedLoopbackMode != mode)
        {
            _lastReportedLoopbackMode = mode;
            OnPropertyChanged(nameof(LoopbackMode));
        }

        if (Math.Abs(_lastReportedLoopbackGain - gain) > 0.0005)
        {
            _lastReportedLoopbackGain = gain;
            OnPropertyChanged(nameof(LoopbackGain));
        }

        if (_lastReportedLoopbackUplinkPaused != uplinkPaused)
        {
            _lastReportedLoopbackUplinkPaused = uplinkPaused;
            OnPropertyChanged(nameof(IsLoopbackUplinkPaused));
        }

        if (!AudioLevelsEqual(_lastReportedLoopbackAudioLevel, audioLevel))
        {
            _lastReportedLoopbackAudioLevel = audioLevel;
            OnPropertyChanged(nameof(LoopbackAudioLevel));
        }

        if (_lastReportedLoopbackTelemetry != telemetry)
        {
            _lastReportedLoopbackTelemetry = telemetry;
            OnPropertyChanged(nameof(LoopbackTelemetry));
        }

        if (!string.Equals(_lastReportedLoopbackServerDisabledReason, disabledReason, StringComparison.Ordinal))
        {
            _lastReportedLoopbackServerDisabledReason = disabledReason;
            OnPropertyChanged(nameof(LoopbackServerDisabledReason));
        }

        if (_lastReportedServerLoopbackAvailable != serverAvailable)
        {
            _lastReportedServerLoopbackAvailable = serverAvailable;
            OnPropertyChanged(nameof(IsServerLoopbackAvailable));
        }

        if (!string.Equals(_lastReportedLoopbackError, error, StringComparison.Ordinal))
        {
            _lastReportedLoopbackError = error;
            OnPropertyChanged(nameof(LoopbackError));
        }
    }

    public void DismissToast() => LatestToast = null;

    public void Dispose()
    {
        string? loopbackSessionId = _activeLoopbackSessionId;
        MumboApiClient? loopbackClient = _apiClient;
        _activeLoopbackSessionId = null;
        Interlocked.Increment(ref _loopbackGeneration);
        if (!string.IsNullOrWhiteSpace(loopbackSessionId) && loopbackClient is not null)
        {
            _ = TryDeleteLoopbackSessionAsync(loopbackClient, loopbackSessionId);
        }
        try
        {
            _ = _transport.StopLoopbackAsync(CancellationToken.None);
        }
        catch
        {
            // Ignore errors during disposal.
        }

        CancellationTokenSource? pollCts;
        Task? pollTask;
        CancellationTokenSource? latencyPollCts;
        Task? latencyPollTask;
        CancellationTokenSource? switchCts;
        CancellationTokenSource? micCts;
        CancellationTokenSource? postJoinCts;
        CancellationTokenSource? prewarmCts;
        CancellationTokenSource? audioRefreshCts;
        CancellationTokenSource? splitStreamCts;
        PendingSpeculativeJoinToken? speculative;
        lock (_stateSync)
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            pollCts = _presencePollCts;
            pollTask = _presencePollTask;
            _presencePollCts = null;
            _presencePollTask = null;
            latencyPollCts = _serverLatencyPollCts;
            latencyPollTask = _serverLatencyPollTask;
            _serverLatencyPollCts = null;
            _serverLatencyPollTask = null;
            _serverLatencyPollGeneration++;
            switchCts = _switchCts;
            _switchCts = null;
            micCts = _micPublishCts;
            _micPublishCts = null;
            postJoinCts = _postJoinRefreshCts;
            _postJoinRefreshCts = null;
            _postJoinRefreshGeneration++;
            prewarmCts = _prewarmCts;
            _prewarmCts = null;
            splitStreamCts = _splitStreamCts;
            _splitStreamCts = null;
            _splitStreamGeneration++;
            speculative = _speculativeJoinToken;
            _speculativeJoinToken = null;
            _switchGeneration++;
            _channelSwitchStatus = ChannelSwitchStatus.Idle;
            _hasNotifiedChannelSwitchStatus = false;
            _lastNotifiedSwitchPhase = ChannelSwitchPhase.Idle;
            _lastNotifiedIsChannelSwitching = false;
            _lastNotifiedSwitchingChannelId = null;
            _lastNotifiedSwitchProgress = 0f;
            _lastNotifiedSwitchTargetChannelId = null;
            _lastNotifiedSwitchError = null;
            _activeVoiceServerUrl = null;
            _activeVoiceNodeId = null;
            _activeVoiceNodeRegion = null;
            _activeStreamNodeId = null;
            _activeStreamNodeRegion = null;
            _isActiveChannelStreamSplit = false;
            _activeLiveRoomName = null;
            _activeLiveTokenRole = null;
            _splitStreamStatus = StreamRoomStatusSnapshot.Disconnected;
            _splitStreamError = null;
            _adminMediaNodes = [];
            _serverParticipants = [];
            _participantsByChannel = new Dictionary<string, IReadOnlyList<ParticipantState>>(StringComparer.Ordinal);
            _chatSessionEpoch++;
            _chatMessagesByChannel.Clear();
            _chatHistoryCursorByChannel.Clear();
            _chatHistoryHasMoreByChannel.Clear();
            _isLoadingChatHistoryByChannel.Clear();
            _chatHistoryGenerationByChannel.Clear();
            _attachmentMetadataById.Clear();
            _attachmentUploadTargetsById.Clear();
            _activeJoinToken = null;
            _activeJoinTokenChannelId = null;
            _sessionScopeGeneration++;
            _channelReadCursorsByChannel.Clear();
            _channelUnreadCountsByChannel.Clear();
            _channelSelfCursorsByChannel.Clear();
            _directSelfCursorsByPeer.Clear();
            _directPeerReceiptsByPeer.Clear();
            _directUnreadCountsByPeer.Clear();
            _directMessagesByPeer.Clear();
            _directConversations.Clear();
            _directConversationsMutationGeneration++;
            _focusedDirectPeerIdentity = null;
            _channelMentionUnreadByChannel.Clear();
            _lastSentChannelCursorByChannel.Clear();
            _lastSentDirectCursorByPeer.Clear();
            _userAvatarCacheByKey.Clear();
            _userAvatarCacheLru.Clear();
            _userProfilesById.Clear();
            _typingTracker.ClearAll();
            CancelTypingExpiryLocked();
            CancelAndClearDebounceCtsLocked(_channelCursorDebounceCts);
            CancelAndClearDebounceCtsLocked(_directCursorDebounceCts);
            _participantAudioPreferences.Clear();
            _ephemeralWhipSession?.Wipe();
            _ephemeralWhipSession = null;
            _liveStreamsByChannel.Clear();
            _liveConfigByChannel.Clear();
            _subscribedStreamIds.Clear();
            _streamAudioOverrides.Clear();
            _liveTracksSnapshot = LiveTracksSnapshot.Empty;
        }
        lock (_audioRefreshSync)
        {
            audioRefreshCts = _audioRefreshCts;
            _audioRefreshCts = null;
        }

        TryCancel(micCts);
        TryCancel(postJoinCts);
        TryCancel(prewarmCts);
        TryCancel(audioRefreshCts);
        TryCancel(splitStreamCts);
        if (speculative is not null)
        {
            TryCancel(speculative.Cts);
            speculative.Cts.Dispose();
        }
        prewarmCts?.Dispose();
        splitStreamCts?.Dispose();
        try
        {
            _ = _transport.DisconnectStreamRoomAsync(CancellationToken.None);
        }
        catch
        {
            // Ignore teardown errors during disposal.
        }

        Interlocked.Increment(ref _attachmentSessionEpoch);
        _attachmentCache.Clear();

        TryCancel(switchCts);
        CancelJoinTokenRefresh();
        _audioMixCoordinator.StatusChanged -= OnAudioMixCoordinatorStatusChanged;
        _audioMixCoordinator.Dispose();
        CancelAndDisposeWhenDone(pollCts, pollTask);
        CancelAndDisposeWhenDone(latencyPollCts, latencyPollTask);
        _transport.StateChanged -= OnTransportStateChanged;
        if (_audioDeviceEnumerator is not null)
        {
            _audioDeviceEnumerator.DevicesChanged -= OnAudioDevicesChanged;
        }
        CancellationTokenSource? cts = Interlocked.Exchange(ref _eventStreamCts, null);
        if (cts is not null)
        {
            try
            {
                cts.Cancel();
            }
            catch (ObjectDisposedException)
            {
                // Already disposed by owning stream task.
            }
        }
    }

    private void StartEventStream(MumboApiClient client)
    {
        string? token;
        lock (_stateSync)
        {
            token = _activeJoinToken;
            _activeEventStreamToken = token;
        }

        var cts = new CancellationTokenSource();
        CancellationToken streamToken = cts.Token;
        CancellationTokenSource? previous = Interlocked.Exchange(ref _eventStreamCts, cts);
        if (previous is not null)
        {
            try
            {
                previous.Cancel();
            }
            catch (ObjectDisposedException)
            {
                // Already disposed by previous stream task.
            }
        }

        SynchronizationContext? uiContext = SynchronizationContext.Current;
        _eventStreamTask = Task.Run(async () =>
        {
            try
            {
                await RunEventStreamLoopAsync(client, uiContext, streamToken).ConfigureAwait(false);
            }
            finally
            {
                Interlocked.CompareExchange(ref _eventStreamCts, null, cts);
                cts.Dispose();
            }
        });
    }

    private void RestartEventStreamIfTokenChanged()
    {
        MumboApiClient? client;
        bool shouldRestart;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null)
            {
                _activeEventStreamToken = null;
                return;
            }

            if (string.Equals(_activeEventStreamToken, _activeJoinToken, StringComparison.Ordinal))
            {
                return;
            }

            client = _apiClient;
            shouldRestart = true;
        }

        if (shouldRestart && client is not null)
        {
            StartEventStream(client);
        }
    }

    private async Task StopEventStreamAsync()
    {
        CancellationTokenSource? cts = Interlocked.Exchange(ref _eventStreamCts, null);
        Task? task = Interlocked.Exchange(ref _eventStreamTask, null);
        if (cts is not null)
        {
            try
            {
                cts.Cancel();
            }
            catch (ObjectDisposedException)
            {
                // Ignore if already disposed.
            }
        }

        if (task is not null)
        {
            try
            {
                await task.ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                // Expected on disconnect/shutdown.
            }
        }
    }

    private async Task RunEventStreamLoopAsync(
        MumboApiClient client,
        SynchronizationContext? uiContext,
        CancellationToken cancellationToken)
    {
        int attempt = 0;
        bool needsFallbackRefresh = false;

        while (!cancellationToken.IsCancellationRequested)
        {
            try
            {
                if (needsFallbackRefresh)
                {
                    await RefreshSilentlyAsync(client, uiContext, cancellationToken).ConfigureAwait(false);
                    needsFallbackRefresh = false;
                }

                string? bearerToken;
                lock (_stateSync)
                {
                    bearerToken = _activeJoinToken;
                }

                await foreach (ServerEvent ev in client.StreamEventsAsync(_lastEventId, bearerToken, cancellationToken)
                    .ConfigureAwait(false))
                {
                    attempt = 0;
                    // Never overwrite _lastEventId when an SSE frame omits id: or is an ephemeral event.
                    if (ShouldAdvanceLastEventId(ev))
                    {
                        _lastEventId = ev.Id!.Value.ToString(System.Globalization.CultureInfo.InvariantCulture);
                    }

                    if (string.Equals(ev.Type, "lag", StringComparison.Ordinal))
                    {
                        await RefreshSilentlyAsync(client, uiContext, cancellationToken).ConfigureAwait(false);
                        continue;
                    }

                    await HandleServerEventAsync(ev, uiContext, cancellationToken).ConfigureAwait(false);
                }

                needsFallbackRefresh = true;
            }
            catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
            {
                return;
            }
            catch (MumboApiException ex) when (ex.StatusCode == System.Net.HttpStatusCode.NotFound)
            {
                // Server does not expose /api/v1/events (older version). Stop retrying SSE cleanly.
                return;
            }
            catch (Exception)
            {
                needsFallbackRefresh = true;
            }

            if (cancellationToken.IsCancellationRequested || !_eventReconnectPolicy.ShouldRetry(attempt))
            {
                return;
            }

            TimeSpan delay = _eventReconnectPolicy.GetDelay(attempt);
            attempt++;
            try
            {
                await Task.Delay(delay, cancellationToken).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return;
            }
        }
    }

    private async Task RefreshSilentlyAsync(
        MumboApiClient client,
        SynchronizationContext? uiContext,
        CancellationToken cancellationToken)
    {
        try
        {
            SessionScopeSnapshot scope;
            lock (_stateSync)
            {
                if (_disposed || !ReferenceEquals(_apiClient, client))
                {
                    return;
                }

                scope = CaptureSessionScopeUnderLock(_activeJoinToken);
            }

            IReadOnlyList<Channel> channels = await client.ListChannelsAsync(scope.JoinToken, cancellationToken)
                .ConfigureAwait(false);
            IReadOnlyList<PresenceParticipant>? presence = await TryListPresenceAsync(client, cancellationToken)
                .ConfigureAwait(false);
            bool stillCurrent;
            lock (_stateSync)
            {
                stillCurrent = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: false);
                if (stillCurrent)
                {
                    ApplyChannelUnreadCountsUnderLock(channels, scope.EventSequence);
                }
            }

            if (!stillCurrent)
            {
                return;
            }

            DispatchStateUpdate(uiContext, () =>
            {
                if (!ReferenceEquals(_apiClient, client))
                {
                    return;
                }

                ApplyChannels(channels);
                if (presence is not null)
                {
                    ApplyServerParticipants(presence);
                }

                OnPropertyChanged("ReadReceipts");
            });

            bool shouldLoadHistory;
            lock (_stateSync)
            {
                shouldLoadHistory = !_disposed
                    && !cancellationToken.IsCancellationRequested
                    && ReferenceEquals(_apiClient, client);
            }

            if (!shouldLoadHistory)
            {
                return;
            }

            string? selectedId = SelectedChannelId;
            string? activeId = ActiveChannelId;
            if (!string.IsNullOrWhiteSpace(selectedId))
            {
                _ = LoadChannelHistoryCoreAsync(
                    selectedId,
                    loadMore: false,
                    limit: 50,
                    uiContext: uiContext,
                    cancellationToken: cancellationToken);
            }

            if (!string.IsNullOrWhiteSpace(activeId)
                && !string.Equals(activeId, selectedId, StringComparison.Ordinal))
            {
                _ = LoadChannelHistoryCoreAsync(
                    activeId,
                    loadMore: false,
                    limit: 50,
                    uiContext: uiContext,
                    cancellationToken: cancellationToken);
            }
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception)
        {
            // Keep existing state and retry on next loop iteration.
        }
    }

    internal async Task HandleServerEventAsync(
        ServerEvent ev,
        SynchronizationContext? uiContext,
        CancellationToken cancellationToken)
    {
        switch (ev.Type)
        {
            case "channel_created":
            case "channel_updated":
                if (ev.Channel is { } channel)
                {
                    lock (_stateSync) { _eventSequenceApplied++; }
                    DispatchStateUpdate(uiContext, () => UpsertChannel(channel));
                }

                break;

            case "channel_deleted":
                if (!string.IsNullOrWhiteSpace(ev.ChannelId))
                {
                    lock (_stateSync) { _eventSequenceApplied++; }
                    string deletedId = ev.ChannelId;
                    DispatchStateUpdate(uiContext, () => RemoveChannel(deletedId));
                    if (ActiveChannelId == deletedId || SwitchingChannelId == deletedId)
                    {
                        CancelActiveSwitch();
                        CancelJoinTokenRefresh();
                        _audioMixCoordinator.LeaveOrResetRoom(preserveServerCapability: IsConnected);
                        WipeEphemeralWhipSession();
                        ResetLiveStageLocalState(clearChannelStreams: false);
                        await TeardownSplitStreamRoomAsync(clearRoutingMetadata: true, cancellationToken)
                            .ConfigureAwait(false);
                        ClearJoinTokenAndAttachmentState();
                        _activeVoiceServerUrl = null;
                        await _transport.DisconnectAsync(cancellationToken).ConfigureAwait(false);
                    }
                }

                break;

            case "presence_updated":
                if (ev.Participants is { } participants)
                {
                    lock (_stateSync) { _eventSequenceApplied++; }
                    DispatchStateUpdate(uiContext, () => ApplyServerParticipants(participants));
                }

                break;

            case "message_created":
                if (ev.Message is { } msgDto && IsPublicChannelMessage(msgDto))
                {
                    string targetChannelId = !string.IsNullOrWhiteSpace(msgDto.ChannelId)
                        ? msgDto.ChannelId.Trim()
                        : (ev.ChannelId?.Trim() ?? string.Empty);
                    if (!string.IsNullOrWhiteSpace(targetChannelId))
                    {
                        ChatMessage incoming = MapMessageDtoToChatMessage(msgDto, targetChannelId);
                        long expectedEpoch = ReadChatSessionEpoch();
                        ulong expectedScopeGen = SessionScopeGeneration;
                        DispatchStateUpdate(uiContext, () =>
                        {
                            bool changed = false;
                            bool unreadChanged = false;
                            bool typingCleared = false;
                            bool shouldNotifyMention = false;
                            string notifyChannelName = targetChannelId;
                            MessageAlert? alert = null;
                            lock (_stateSync)
                            {
                                if (!_disposed
                                    && _chatSessionEpoch == expectedEpoch
                                    && _sessionScopeGeneration == expectedScopeGen)
                                {
                                    _eventSequenceApplied++;
                                    typingCleared = _typingTracker.ClearSenderForChannel(targetChannelId, incoming.SenderIdentity);
                                    if (typingCleared)
                                    {
                                        ScheduleTypingExpiryLocked(uiContext);
                                    }

                                    bool isNew = !IsKnownMessage(
                                        _chatMessagesByChannel.GetValueOrDefault(targetChannelId),
                                        incoming);
                                    changed = UpsertChatMessageUnderLock(incoming);
                                    if (changed)
                                    {
                                        string? localId = GetEffectiveLocalIdentityUnderLock();
                                        bool isSelf = !string.IsNullOrWhiteSpace(localId)
                                            && string.Equals(incoming.SenderIdentity, localId, StringComparison.Ordinal);
                                        bool isIgnored = IsIdentityIgnoredForTypingLocked(incoming.SenderIdentity);
                                        bool isViewingChannel = string.IsNullOrWhiteSpace(_focusedDirectPeerIdentity)
                                            && string.Equals(_selectedChannelId, targetChannelId, StringComparison.Ordinal)
                                            && string.Equals(_transport.ActiveChannelId, targetChannelId, StringComparison.Ordinal);
                                        if (!isSelf && !isViewingChannel && !isIgnored)
                                        {
                                            int currentUnread = _channelUnreadCountsByChannel.GetValueOrDefault(targetChannelId, 0);
                                            _channelUnreadCountsByChannel[targetChannelId] = currentUnread + 1;
                                            unreadChanged = true;
                                        }

                                        bool isMentioned = MentionMatcher.IsMentioningUser(incoming, localId, isDirectMessage: false);
                                        alert = CreateMessageAlertUnderLock(
                                            incoming,
                                            isDirectMessage: false,
                                            targetChannelId,
                                            new MessageAlertContext(
                                                NotificationsEnabled: _notifyChatMention,
                                                IsMentionOrDirectMessage: isMentioned,
                                                IsNewMessage: isNew,
                                                IsOwnMessage: isSelf,
                                                IsSenderIgnored: isIgnored,
                                                IsConversationOpen: isViewingChannel,
                                                IsWindowActive: _isMainWindowActive));

                                        if (!isIgnored && isMentioned)
                                        {
                                            if (!isViewingChannel)
                                            {
                                                int currentMentions = _channelMentionUnreadByChannel.GetValueOrDefault(targetChannelId, 0);
                                                _channelMentionUnreadByChannel[targetChannelId] = currentMentions + 1;
                                                unreadChanged = true;
                                            }

                                            if (_notifyChatMention)
                                            {
                                                shouldNotifyMention = true;
                                                notifyChannelName = _channels.FirstOrDefault(c =>
                                                    string.Equals(c.Id, targetChannelId, StringComparison.Ordinal))?.Name ?? targetChannelId;
                                            }
                                        }
                                    }
                                }
                            }

                            if (changed)
                            {
                                OnPropertyChanged("ChatMessages");
                            }

                            if (typingCleared)
                            {
                                OnPropertyChanged("TypingIndicators");
                            }

                            if (unreadChanged)
                            {
                                OnPropertyChanged("ReadReceipts");
                            }

                            if (shouldNotifyMention)
                            {
                                RaiseMentionNotification(isDirectMessage: false, channelId: targetChannelId, channelName: notifyChannelName);
                            }

                            if (alert is not null)
                            {
                                MessageAlertRaised?.Invoke(this, alert);
                            }
                        });
                    }
                }

                break;

            case "message_updated":
            case "message_edited":
            case "message_deleted":
                if (ev.Message is { } updatedMsgDto && IsPublicChannelMessage(updatedMsgDto))
                {
                    string targetChannelId = !string.IsNullOrWhiteSpace(updatedMsgDto.ChannelId)
                        ? updatedMsgDto.ChannelId.Trim()
                        : (ev.ChannelId?.Trim() ?? string.Empty);
                    if (!string.IsNullOrWhiteSpace(targetChannelId))
                    {
                        ChatMessage incoming = MapMessageDtoToChatMessage(updatedMsgDto, targetChannelId);
                        long expectedEpoch = ReadChatSessionEpoch();
                        ulong expectedScopeGen = SessionScopeGeneration;
                        DispatchStateUpdate(uiContext, () =>
                        {
                            bool changed = false;
                            lock (_stateSync)
                            {
                                if (!_disposed
                                    && _chatSessionEpoch == expectedEpoch
                                    && _sessionScopeGeneration == expectedScopeGen)
                                {
                                    _eventSequenceApplied++;
                                    changed = UpsertChatMessageUnderLock(incoming);
                                }
                            }

                            if (changed)
                            {
                                OnPropertyChanged("ChatMessages");
                            }
                        });
                    }
                }

                break;

            case "direct_message_updated":
            case "direct_message_edited":
            case "direct_message_deleted":
                if (ev.Message is { } updatedDmDto)
                {
                    long expectedEpoch = ReadChatSessionEpoch();
                    ulong expectedScopeGen = SessionScopeGeneration;
                    DispatchStateUpdate(uiContext, () =>
                    {
                        bool dmChanged = false;
                        bool summaryChanged = false;
                        lock (_stateSync)
                        {
                            if (!_disposed
                                && _chatSessionEpoch == expectedEpoch
                                && _sessionScopeGeneration == expectedScopeGen)
                            {
                                string? localId = GetEffectiveLocalIdentityUnderLock();
                                if (ReadReceiptPolicy.IsAuthorizedDirectMessageEvent(updatedDmDto, localId))
                                {
                                    string local = localId!.Trim();
                                    string sender = updatedDmDto.SenderIdentity.Trim();
                                    string recipient = updatedDmDto.RecipientIdentity!.Trim();
                                    bool isSelf = string.Equals(sender, local, StringComparison.Ordinal);
                                    string peerId = isSelf ? recipient : sender;

                                    ChatMessage mapped = MapMessageDtoToChatMessage(updatedDmDto, peerId) with
                                    {
                                        MentionAll = false,
                                        IsDirectMessage = true,
                                    };

                                    _eventSequenceApplied++;
                                    dmChanged = UpsertDirectMessageUnderLock(peerId, mapped);
                                    if (dmChanged)
                                    {
                                        summaryChanged = UpdateDirectConversationPreviewIfLatestUnderLock(peerId, mapped);
                                    }
                                }
                            }
                        }

                        if (summaryChanged)
                        {
                            OnPropertyChanged("DirectConversations");
                        }

                        if (dmChanged)
                        {
                            OnPropertyChanged("ChatMessages");
                        }
                    });
                }

                break;

            case "message_reactions_updated":
                if (ev.Reaction is { } reactionPayload && !string.IsNullOrWhiteSpace(reactionPayload.MessageId))
                {
                    long expectedEpoch = ReadChatSessionEpoch();
                    ulong expectedScopeGen = SessionScopeGeneration;
                    string fallbackChannelId = ev.ChannelId?.Trim() ?? string.Empty;
                    DispatchStateUpdate(uiContext, () =>
                    {
                        bool changed = false;
                        lock (_stateSync)
                        {
                            if (!_disposed
                                && _chatSessionEpoch == expectedEpoch
                                && _sessionScopeGeneration == expectedScopeGen)
                            {
                                string? localId = GetEffectiveLocalIdentityUnderLock();
                                string messageId = reactionPayload.MessageId.Trim();
                                if (string.Equals(reactionPayload.Scope?.Trim(), "direct", StringComparison.OrdinalIgnoreCase))
                                {
                                    if (!string.IsNullOrWhiteSpace(localId)
                                        && !string.IsNullOrWhiteSpace(reactionPayload.Actor)
                                        && !string.IsNullOrWhiteSpace(reactionPayload.PeerIdentity))
                                    {
                                        string local = localId.Trim();
                                        string actor = reactionPayload.Actor.Trim();
                                        string peerField = reactionPayload.PeerIdentity.Trim();
                                        string? resolvedPeer = string.Equals(actor, local, StringComparison.Ordinal)
                                            ? peerField
                                            : (string.Equals(peerField, local, StringComparison.Ordinal) ? actor : null);

                                        if (!string.IsNullOrWhiteSpace(resolvedPeer)
                                            && _directMessagesByPeer.TryGetValue(resolvedPeer, out List<ChatMessage>? dmList))
                                        {
                                            int idx = dmList.FindIndex(m => string.Equals(m.Id, messageId, StringComparison.Ordinal));
                                            if (idx >= 0)
                                            {
                                                IReadOnlyList<MessageReactionSummary> next =
                                                    MessageReactionPolicy.ApplyServerReactionUpdate(dmList[idx].Reactions, reactionPayload, local);
                                                if (!MessageReactionPolicy.AreEqual(dmList[idx].Reactions, next))
                                                {
                                                    dmList[idx] = dmList[idx] with { Reactions = next.Count > 0 ? next : null };
                                                    _chatMessagesRevision++;
                                                    _eventSequenceApplied++;
                                                    changed = true;
                                                }
                                            }
                                        }
                                    }
                                }
                                else
                                {
                                    string targetChannelId = !string.IsNullOrWhiteSpace(reactionPayload.ChannelId)
                                        ? reactionPayload.ChannelId.Trim()
                                        : fallbackChannelId;
                                    if (!string.IsNullOrWhiteSpace(targetChannelId)
                                        && _chatMessagesByChannel.TryGetValue(targetChannelId, out List<ChatMessage>? chList))
                                    {
                                        int idx = chList.FindIndex(m => string.Equals(m.Id, messageId, StringComparison.Ordinal));
                                        if (idx >= 0)
                                        {
                                            IReadOnlyList<MessageReactionSummary> next =
                                                MessageReactionPolicy.ApplyServerReactionUpdate(chList[idx].Reactions, reactionPayload, localId);
                                            if (!MessageReactionPolicy.AreEqual(chList[idx].Reactions, next))
                                            {
                                                chList[idx] = chList[idx] with { Reactions = next.Count > 0 ? next : null };
                                                _chatMessagesRevision++;
                                                _eventSequenceApplied++;
                                                changed = true;
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        if (changed)
                        {
                            OnPropertyChanged("ChatMessages");
                        }
                    });
                }

                break;

            case "direct_message_created":
                if (ev.Message is { } dmDto)
                {
                    long expectedEpoch = ReadChatSessionEpoch();
                    ulong expectedScopeGen = SessionScopeGeneration;
                    DispatchStateUpdate(uiContext, () =>
                    {
                        bool dmChanged = false;
                        bool unreadChanged = false;
                        bool typingCleared = false;
                        bool shouldNotifyDm = false;
                        MessageAlert? alert = null;
                        lock (_stateSync)
                        {
                            if (!_disposed
                                && _chatSessionEpoch == expectedEpoch
                                && _sessionScopeGeneration == expectedScopeGen)
                            {
                                string? localId = GetEffectiveLocalIdentityUnderLock();
                                if (ReadReceiptPolicy.IsAuthorizedDirectMessageEvent(dmDto, localId))
                                {
                                    string local = localId!.Trim();
                                    string sender = dmDto.SenderIdentity.Trim();
                                    string recipient = dmDto.RecipientIdentity!.Trim();
                                    bool isSelf = string.Equals(sender, local, StringComparison.Ordinal);
                                    string peerId = isSelf ? recipient : sender;
                                    bool isIgnored = !isSelf && IsIdentityIgnoredForTypingLocked(peerId);
                                    bool isFocused = string.Equals(_focusedDirectPeerIdentity, peerId, StringComparison.Ordinal);

                                    ChatMessage mapped = MapMessageDtoToChatMessage(dmDto, peerId) with
                                    {
                                        MentionAll = false,
                                        IsDirectMessage = true,
                                    };

                                    _eventSequenceApplied++;
                                    if (!isSelf)
                                    {
                                        typingCleared = _typingTracker.ClearSenderForDirect(peerId, sender);
                                        if (typingCleared)
                                        {
                                            ScheduleTypingExpiryLocked(uiContext);
                                        }
                                    }

                                    bool isNew = !IsKnownMessage(_directMessagesByPeer.GetValueOrDefault(peerId), mapped);
                                    dmChanged = UpsertDirectMessageUnderLock(peerId, mapped);
                                    if (dmChanged)
                                    {
                                        _directConversationsMutationGeneration++;
                                        alert = CreateMessageAlertUnderLock(
                                            mapped,
                                            isDirectMessage: true,
                                            peerId,
                                            new MessageAlertContext(
                                                NotificationsEnabled: _notifyChatMention,
                                                IsMentionOrDirectMessage: true,
                                                IsNewMessage: isNew,
                                                IsOwnMessage: isSelf,
                                                IsSenderIgnored: isIgnored,
                                                IsConversationOpen: isFocused,
                                                IsWindowActive: _isMainWindowActive));
                                        if (!isSelf && !isIgnored && !isFocused)
                                        {
                                            int prevUnread = _directUnreadCountsByPeer.GetValueOrDefault(peerId, 0);
                                            _directUnreadCountsByPeer[peerId] = prevUnread + 1;
                                            unreadChanged = true;
                                            if (_notifyChatMention)
                                            {
                                                shouldNotifyDm = true;
                                            }
                                        }

                                        string? peerDisplayName = isSelf ? null : dmDto.SenderDisplayName;
                                        UpsertDirectConversationSummaryFromMessageUnderLock(
                                            peerId,
                                            mapped,
                                            peerDisplayName,
                                            _directUnreadCountsByPeer.GetValueOrDefault(peerId, 0));
                                    }
                                }
                            }
                        }

                        if (dmChanged)
                        {
                            OnPropertyChanged("DirectConversations");
                            OnPropertyChanged("ChatMessages");
                        }

                        if (typingCleared)
                        {
                            OnPropertyChanged("TypingIndicators");
                        }

                        if (unreadChanged)
                        {
                            OnPropertyChanged("ReadReceipts");
                        }

                        if (shouldNotifyDm)
                        {
                            RaiseMentionNotification(isDirectMessage: true, channelId: null, channelName: null);
                        }

                        if (alert is not null)
                        {
                            MessageAlertRaised?.Invoke(this, alert);
                        }
                    });
                }

                break;

            case "read_cursor_updated":
            {
                long expectedEpoch = ReadChatSessionEpoch();
                ulong expectedScopeGen = SessionScopeGeneration;
                DispatchStateUpdate(uiContext, () =>
                {
                    bool changed = false;
                    lock (_stateSync)
                    {
                        if (!_disposed
                            && _chatSessionEpoch == expectedEpoch
                            && _sessionScopeGeneration == expectedScopeGen)
                        {
                            _eventSequenceApplied++;
                            changed = ApplyReadCursorUpdatedEventUnderLock(ev);
                        }
                    }

                    if (changed)
                    {
                        OnPropertyChanged("ReadReceipts");
                    }
                });
                break;
            }

            case "typing_updated":
            {
                if (ev.Typing is { } typingPayload)
                {
                    long expectedEpoch = ReadChatSessionEpoch();
                    ulong expectedScopeGen = SessionScopeGeneration;
                    DispatchStateUpdate(uiContext, () =>
                    {
                        bool changed = false;
                        lock (_stateSync)
                        {
                            if (!_disposed
                                && _chatSessionEpoch == expectedEpoch
                                && _sessionScopeGeneration == expectedScopeGen)
                            {
                                changed = _typingTracker.ApplyEvent(
                                    typingPayload,
                                    GetEffectiveLocalIdentityUnderLock(),
                                    IsIdentityIgnoredForTypingLocked);
                                if (changed)
                                {
                                    ScheduleTypingExpiryLocked(uiContext);
                                }
                            }
                        }

                        if (changed)
                        {
                            OnPropertyChanged("TypingIndicators");
                        }
                    });
                }

                break;
            }

            case "live_stream_started":
            case "live_stream_updated":
                if (ev.LiveStream is { } updatedStream)
                {
                    DispatchStateUpdate(uiContext, () => UpsertLiveStream(updatedStream));
                    if (ev.Type == "live_stream_started"
                        && _autoWatchLive
                        && updatedStream.HasVideo
                        && updatedStream.IsActive
                        && string.Equals(ActiveChannelId, updatedStream.ChannelId, StringComparison.Ordinal)
                        && SubscribedStreamIds.Count < GetEffectiveMaxConcurrentStreams())
                    {
                        await WatchStreamAsync(updatedStream.EffectiveKey, cancellationToken).ConfigureAwait(false);
                    }
                }

                break;

            case "live_stream_ended":
                if (ev.LiveStream is { } endedStream)
                {
                    // Remove synchronously under _stateSync so removedKey is always resolved even
                    // when uiContext.Post executes asynchronously on the WinUI DispatcherQueue.
                    string? removedKey = RemoveLiveStream(endedStream, out bool listChanged);
                    if (listChanged)
                    {
                        DispatchStateUpdate(uiContext, () => OnPropertyChanged(nameof(LiveStreamsByChannel)));
                    }

                    if (!string.IsNullOrEmpty(removedKey))
                    {
                        bool wasWatched;
                        lock (_stateSync)
                        {
                            wasWatched = _subscribedStreamIds.Exists(id => string.Equals(id, removedKey, StringComparison.Ordinal))
                                || _subscribedStreamIds.Exists(id => string.Equals(id, endedStream.StreamId, StringComparison.Ordinal));
                        }

                        if (wasWatched)
                        {
                            await StopWatchingStreamAsync(removedKey, cancellationToken).ConfigureAwait(false);
                        }
                    }
                }

                break;
        }
    }

    private void UpsertChannel(Channel updated)
    {
        var next = new List<Channel>(_channels.Count + 1);
        bool replaced = false;
        foreach (Channel existing in _channels)
        {
            if (existing.Id == updated.Id)
            {
                next.Add(updated);
                replaced = true;
            }
            else
            {
                next.Add(existing);
            }
        }

        if (!replaced)
        {
            next.Add(updated);
        }

        ApplyChannels(next);
    }

    private void RemoveChannel(string channelId)
    {
        var next = _channels.Where(c => c.Id != channelId).ToList();
        if (next.Count != _channels.Count)
        {
            lock (_stateSync)
            {
                _chatMessagesByChannel.Remove(channelId);
                _chatHistoryCursorByChannel.Remove(channelId);
                _chatHistoryHasMoreByChannel.Remove(channelId);
                _isLoadingChatHistoryByChannel.Remove(channelId);
                _chatHistoryGenerationByChannel.TryGetValue(channelId, out long gen);
                _chatHistoryGenerationByChannel[channelId] = gen + 1;
            }

            ApplyChannels(next);
            if (SelectedChannelId == channelId)
            {
                SelectedChannelId = ServerInfo?.RootChannelId;
            }

            OnPropertyChanged("ChatMessages");
        }
    }

    private static void DispatchStateUpdate(SynchronizationContext? uiContext, Action action)
    {
        if (uiContext is not null)
        {
            uiContext.Post(_ => action(), null);
        }
        else
        {
            action();
        }
    }

    public async Task RefreshPresenceAsync(CancellationToken cancellationToken = default)
    {
        MumboApiClient client = RequireClient();
        IReadOnlyList<PresenceParticipant>? presence = await TryListPresenceAsync(client, cancellationToken)
            .ConfigureAwait(false);
        if (presence is not null && ReferenceEquals(_apiClient, client))
        {
            ApplyServerParticipants(presence);
        }
    }

    /// <summary>
    /// Merges server-wide channel presence with live active-room participant state,
    /// matching <c>clients/apple/Sources/MumboCore/MumboSessionStore.swift</c>.
    /// </summary>
    internal static IReadOnlyDictionary<string, IReadOnlyList<ParticipantState>> MergeParticipantsByChannel(
        IReadOnlyList<PresenceParticipant> serverParticipants,
        IReadOnlyList<ParticipantState> liveParticipants,
        VoiceConnectionState voiceState,
        string? activeChannelId,
        string? localIdentity) =>
        MergeParticipantsByChannel(
            serverParticipants,
            liveParticipants,
            voiceState,
            activeChannelId,
            localIdentity,
            audioPreferences: null);

    internal static IReadOnlyDictionary<string, IReadOnlyList<ParticipantState>> MergeParticipantsByChannel(
        IReadOnlyList<PresenceParticipant> serverParticipants,
        IReadOnlyList<ParticipantState> liveParticipants,
        VoiceConnectionState voiceState,
        string? activeChannelId,
        string? localIdentity,
        IReadOnlyDictionary<string, ParticipantAudioPreference>? audioPreferences,
        bool isLoopbackActive = false,
        bool isLoopbackUplinkPaused = false,
        bool isTransmitting = false,
        TransmitMode transmitMode = TransmitMode.VoiceActivity,
        bool isPttActive = false,
        bool localCaptureVadOpen = false)
    {
        ArgumentNullException.ThrowIfNull(serverParticipants);
        ArgumentNullException.ThrowIfNull(liveParticipants);

        bool hasLiveRoom = voiceState == VoiceConnectionState.Connected
            && !string.IsNullOrWhiteSpace(activeChannelId);

        var grouped = new Dictionary<string, Dictionary<string, ParticipantState>>(StringComparer.Ordinal);

        foreach (PresenceParticipant participant in serverParticipants)
        {
            if (string.IsNullOrWhiteSpace(participant.ChannelId)
                || string.IsNullOrWhiteSpace(participant.Identity)
                || AudioMixConstants.IsMixerIdentity(participant.Identity))
            {
                continue;
            }

            if (hasLiveRoom && string.Equals(participant.ChannelId, activeChannelId, StringComparison.Ordinal))
            {
                continue;
            }

            if (!grouped.TryGetValue(participant.ChannelId, out Dictionary<string, ParticipantState>? bucket))
            {
                bucket = new Dictionary<string, ParticipantState>(StringComparer.Ordinal);
                grouped[participant.ChannelId] = bucket;
            }

            bool isLocal = !string.IsNullOrWhiteSpace(localIdentity)
                && string.Equals(participant.Identity, localIdentity, StringComparison.Ordinal);
            ParticipantAudioPreference? pref = audioPreferences is not null
                && audioPreferences.TryGetValue(participant.Identity, out ParticipantAudioPreference? foundPref)
                ? foundPref
                : null;
            bucket[participant.Identity] = new ParticipantState(
                Identity: participant.Identity,
                DisplayName: string.IsNullOrWhiteSpace(participant.DisplayName)
                    ? participant.Identity
                    : participant.DisplayName,
                IsSpeaking: false,
                IsMuted: participant.IsMuted,
                IsDeafened: false,
                IsLocal: isLocal,
                IsServerMuted: participant.ServerMuted || participant.ServerDeafened,
                IsServerDeafened: participant.ServerDeafened,
                LocalVolume: isLocal ? ParticipantAudioPreference.DefaultVolume : (pref?.Volume ?? ParticipantAudioPreference.DefaultVolume),
                IsLocalMuted: !isLocal && (pref?.IsLocalMuted ?? false));
        }

        if (hasLiveRoom && activeChannelId is not null)
        {
            var serverFlagsByIdentity = new Dictionary<string, (bool ServerMuted, bool ServerDeafened)>(StringComparer.Ordinal);
            foreach (PresenceParticipant sp in serverParticipants)
            {
                if (string.Equals(sp.ChannelId, activeChannelId, StringComparison.Ordinal)
                    && !string.IsNullOrWhiteSpace(sp.Identity))
                {
                    serverFlagsByIdentity[sp.Identity] = (sp.ServerMuted || sp.ServerDeafened, sp.ServerDeafened);
                }
            }

            var bucket = new Dictionary<string, ParticipantState>(StringComparer.Ordinal);
            foreach (ParticipantState participant in liveParticipants)
            {
                if (string.IsNullOrWhiteSpace(participant.Identity)
                    || AudioMixConstants.IsMixerIdentity(participant.Identity))
                {
                    continue;
                }

                bool isLocal = participant.IsLocal
                    || (!string.IsNullOrWhiteSpace(localIdentity)
                        && string.Equals(participant.Identity, localIdentity, StringComparison.Ordinal));
                (bool serverMuted, bool serverDeafened) = serverFlagsByIdentity.TryGetValue(
                    participant.Identity,
                    out (bool ServerMuted, bool ServerDeafened) flags)
                    ? flags
                    : (participant.IsServerMuted, participant.IsServerDeafened);
                ParticipantAudioPreference? pref = audioPreferences is not null
                    && audioPreferences.TryGetValue(participant.Identity, out ParticipantAudioPreference? foundPref)
                    ? foundPref
                    : null;
                bool effectivePostVadGateOpen = participant.IsSpeaking || localCaptureVadOpen;
                bool resolvedSpeaking = isLocal
                    ? LocalSpeakingResolver.Resolve(
                        connectionState: voiceState,
                        isMuted: participant.IsMuted,
                        isDeafened: participant.IsDeafened,
                        isLoopbackActive: isLoopbackActive,
                        isTransmitting: isTransmitting,
                        isPostVadGateOpen: effectivePostVadGateOpen,
                        isLoopbackUplinkPaused: isLoopbackUplinkPaused,
                        isServerMuted: participant.IsServerMuted || serverMuted,
                        isServerDeafened: participant.IsServerDeafened || serverDeafened,
                        transmitMode: transmitMode,
                        isPttActive: isPttActive)
                    : participant.IsSpeaking;
                bucket[participant.Identity] = participant with
                {
                    DisplayName = string.IsNullOrWhiteSpace(participant.DisplayName)
                        ? participant.Identity
                        : participant.DisplayName,
                    IsSpeaking = resolvedSpeaking,
                    IsLocal = isLocal,
                    IsServerMuted = participant.IsServerMuted || serverMuted,
                    IsServerDeafened = participant.IsServerDeafened || serverDeafened,
                    LocalVolume = isLocal ? ParticipantAudioPreference.DefaultVolume : (pref?.Volume ?? participant.LocalVolume),
                    IsLocalMuted = !isLocal && (pref?.IsLocalMuted ?? participant.IsLocalMuted),
                };
            }

            grouped[activeChannelId] = bucket;
        }

        var result = new Dictionary<string, IReadOnlyList<ParticipantState>>(grouped.Count, StringComparer.Ordinal);
        foreach ((string channelId, Dictionary<string, ParticipantState> bucket) in grouped)
        {
            result[channelId] = bucket.Values
                .OrderBy(p => p.DisplayName, StringComparer.OrdinalIgnoreCase)
                .ThenBy(p => p.Identity, StringComparer.Ordinal)
                .ToArray();
        }

        return result;
    }

    private void ApplyChannels(IReadOnlyList<Channel> channels)
    {
        bool channelsChanged;
        lock (_stateSync)
        {
            if (_disposed)
            {
                return;
            }

            channelsChanged = !ChannelListsEqual(_channels, channels);
        }

        if (!channelsChanged)
        {
            return;
        }

        Channels = channels;
        RebuildFilteredTree();
        OnPropertyChanged(nameof(SelectedChannel));
        OnPropertyChanged(nameof(ActiveChannel));
    }

    private void RebuildFilteredTree()
    {
        if (_channels.Count == 0)
        {
            ChannelTree = [];
            FlatChannels = [];
            return;
        }

        IReadOnlyList<Channel> filtered = FilterChannels(_channels, _searchQuery);
        (IReadOnlyList<ChannelNode> tree, IReadOnlyList<FlatChannelEntry> flat) = BuildAndFlattenChannels(
            filtered,
            MumboCoreNative.BuildChannelTree,
            MumboCoreNative.FlattenChannelTree);
        ChannelTree = tree;
        FlatChannels = flat;
    }

    internal static (IReadOnlyList<ChannelNode> Tree, IReadOnlyList<FlatChannelEntry> Flat) BuildAndFlattenChannels(
        IReadOnlyList<Channel> channels,
        Func<IReadOnlyList<Channel>, IReadOnlyList<ChannelNode>> buildNative,
        Func<IReadOnlyList<Channel>, IReadOnlyList<FlatChannelEntry>> flattenNative)
    {
        ArgumentNullException.ThrowIfNull(channels);
        ArgumentNullException.ThrowIfNull(buildNative);
        ArgumentNullException.ThrowIfNull(flattenNative);

        try
        {
            IReadOnlyList<ChannelNode> nativeTree = buildNative(channels);
            IReadOnlyList<FlatChannelEntry> nativeFlat = flattenNative(channels);
            return (nativeTree, nativeFlat);
        }
        catch (Exception ex) when (ex is DllNotFoundException or BadImageFormatException)
        {
            IReadOnlyList<ChannelNode> fallbackTree = BuildChannelTreeManaged(channels);
            IReadOnlyList<FlatChannelEntry> fallbackFlat = FlattenChannelTreeManaged(fallbackTree);
            return (fallbackTree, fallbackFlat);
        }
    }

    /// <summary>
    /// Managed fallback matching <c>mumbo-core</c> <c>build_channel_tree</c>:
    /// orphans become roots, siblings sort by <c>(position, lower(name), name, id)</c>,
    /// and cycles are broken via a per-path visiting set.
    /// </summary>
    internal static IReadOnlyList<ChannelNode> BuildChannelTreeManaged(IReadOnlyList<Channel> channels)
    {
        ArgumentNullException.ThrowIfNull(channels);
        var knownIds = new HashSet<string>(channels.Select(c => c.Id), StringComparer.Ordinal);
        var roots = new List<Channel>();
        var byParent = new Dictionary<string, List<Channel>>(StringComparer.Ordinal);

        foreach (Channel channel in channels)
        {
            if (channel.ParentId is { } parentId && knownIds.Contains(parentId))
            {
                if (!byParent.TryGetValue(parentId, out List<Channel>? list))
                {
                    list = [];
                    byParent[parentId] = list;
                }

                list.Add(channel);
            }
            else
            {
                roots.Add(channel);
            }
        }

        var placed = new HashSet<string>(StringComparer.Ordinal);
        List<ChannelNode> tree = BuildChildren(roots, byParent, placed);

        var remaining = channels.Where(c => !placed.Contains(c.Id)).ToList();
        remaining.Sort(CompareChannels);
        foreach (Channel channel in remaining)
        {
            ChannelNode? node = BuildSubtree(channel, byParent, placed);
            if (node is not null)
            {
                tree.Add(node);
            }
        }

        return tree;
    }

    /// <summary>
    /// Managed fallback matching <c>mumbo-core</c> <c>flatten_channel_tree</c>
    /// pre-order traversal with depth information.
    /// </summary>
    internal static IReadOnlyList<FlatChannelEntry> FlattenChannelTreeManaged(IReadOnlyList<ChannelNode> nodes)
    {
        ArgumentNullException.ThrowIfNull(nodes);
        var output = new List<FlatChannelEntry>();
        Walk(nodes, depth: 0, output);
        return output;

        static void Walk(IReadOnlyList<ChannelNode> current, int depth, List<FlatChannelEntry> output)
        {
            foreach (ChannelNode node in current)
            {
                output.Add(new FlatChannelEntry(node.Channel, depth));
                Walk(node.Children, depth + 1, output);
            }
        }
    }

    private static ChannelNode? BuildSubtree(
        Channel channel,
        Dictionary<string, List<Channel>> byParent,
        HashSet<string> placed)
    {
        if (!placed.Add(channel.Id))
        {
            return null;
        }

        IReadOnlyList<ChannelNode> children = byParent.TryGetValue(channel.Id, out List<Channel>? childItems)
            ? BuildChildren(childItems, byParent, placed)
            : [];
        return new ChannelNode(channel, children);
    }

    private static List<ChannelNode> BuildChildren(
        List<Channel> items,
        Dictionary<string, List<Channel>> byParent,
        HashSet<string> placed)
    {
        var sorted = new List<Channel>(items);
        sorted.Sort(CompareChannels);

        var nodes = new List<ChannelNode>(sorted.Count);
        foreach (Channel channel in sorted)
        {
            ChannelNode? node = BuildSubtree(channel, byParent, placed);
            if (node is not null)
            {
                nodes.Add(node);
            }
        }

        return nodes;
    }

    private static int CompareChannels(Channel a, Channel b)
    {
        int byPosition = a.Position.CompareTo(b.Position);
        if (byPosition != 0)
        {
            return byPosition;
        }

        int byLowerName = string.CompareOrdinal(a.Name.ToLowerInvariant(), b.Name.ToLowerInvariant());
        if (byLowerName != 0)
        {
            return byLowerName;
        }

        return string.CompareOrdinal(a.Id, b.Id);
    }

    private static IReadOnlyList<Channel> FilterChannels(IReadOnlyList<Channel> channels, string query)
    {
        if (string.IsNullOrWhiteSpace(query))
        {
            return channels;
        }

        string trimmed = query.Trim();
        var byId = channels.ToDictionary(c => c.Id, StringComparer.Ordinal);
        var keep = new HashSet<string>(StringComparer.Ordinal);

        foreach (Channel channel in channels)
        {
            if (channel.Name.Contains(trimmed, StringComparison.OrdinalIgnoreCase)
                || channel.Description.Contains(trimmed, StringComparison.OrdinalIgnoreCase))
            {
                string? currentId = channel.Id;
                while (currentId is not null && keep.Add(currentId))
                {
                    currentId = byId.TryGetValue(currentId, out Channel? current)
                        ? current.ParentId
                        : null;
                }
            }
        }

        return channels.Where(c => keep.Contains(c.Id)).ToList();
    }

    private MumboApiClient RequireClient() =>
        _apiClient ?? throw new InvalidOperationException("Not connected to a Mumbo server.");

    private string? GetActiveJoinToken()
    {
        lock (_stateSync)
        {
            if (string.IsNullOrEmpty(_activeJoinToken) || string.IsNullOrEmpty(_activeJoinTokenChannelId))
            {
                return null;
            }

            return _activeJoinToken;
        }
    }

    private string RequireJoinToken()
    {
        string? token = GetActiveJoinToken();
        if (string.IsNullOrEmpty(token))
        {
            throw new InvalidOperationException("Join a channel to authenticate image attachment requests.");
        }

        return token;
    }

    private void SetActiveJoinToken(string? token, string channelId, string? identity = null)
    {
        bool identityChanged;
        lock (_stateSync)
        {
            string? previousIdentity = _activeJoinTokenIdentity;
            if (_disposed || string.IsNullOrWhiteSpace(token))
            {
                _activeJoinToken = null;
                _activeJoinTokenChannelId = null;
                _activeJoinTokenIdentity = null;
            }
            else
            {
                string trimmedToken = token.Trim();
                bool tokenChanged = !string.Equals(_activeJoinToken, trimmedToken, StringComparison.Ordinal);
                _activeJoinToken = trimmedToken;
                _activeJoinTokenChannelId = channelId;
                if (identity is not null)
                {
                    string trimmedIdentity = identity.Trim();
                    _activeJoinTokenIdentity = trimmedIdentity.Length == 0 ? null : trimmedIdentity;
                }
                else if (tokenChanged)
                {
                    _activeJoinTokenIdentity = null;
                }
            }

            identityChanged = !string.Equals(previousIdentity, _activeJoinTokenIdentity, StringComparison.Ordinal);
        }

        RestartEventStreamIfTokenChanged();
        if (identityChanged)
        {
            OnPropertyChanged(nameof(ActiveJoinTokenIdentity));
            OnPropertyChanged(nameof(EffectiveLocalIdentity));
            OnPropertyChanged(nameof(EffectiveLocalDisplayName));
        }
    }

    private string? GetActiveJoinTokenChannelId()
    {
        lock (_stateSync)
        {
            return _activeJoinTokenChannelId;
        }
    }

    private void ClearJoinTokenAndAttachmentState(bool restartEventStream = true, bool clearFocusedDirectPeer = true)
    {
        Interlocked.Increment(ref _attachmentSessionEpoch);
        lock (_stateSync)
        {
            _activeJoinToken = null;
            _activeJoinTokenChannelId = null;
            _activeJoinTokenIdentity = null;
            _attachmentMetadataById.Clear();
            _attachmentUploadTargetsById.Clear();
            _directSelfCursorsByPeer.Clear();
            _directPeerReceiptsByPeer.Clear();
            _directUnreadCountsByPeer.Clear();
            _directMessagesByPeer.Clear();
            _directConversations.Clear();
            _directConversationsMutationGeneration++;
            if (clearFocusedDirectPeer)
            {
                _focusedDirectPeerIdentity = null;
            }
            _lastSentDirectCursorByPeer.Clear();
            _userAvatarCacheByKey.Clear();
            _userAvatarCacheLru.Clear();
            _userProfilesById.Clear();
            _typingTracker.ClearAll();
            CancelTypingExpiryLocked();
            CancelAndClearDebounceCtsLocked(_directCursorDebounceCts);
        }

        _attachmentCache.Clear();
        if (restartEventStream)
        {
            RestartEventStreamIfTokenChanged();
        }
    }

    private async Task SyncTransmitModeSafeAsync(TransmitMode mode)
    {
        try
        {
            await SyncTransmitModeAsync(mode, CancellationToken.None).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            // Ignore cancellation triggered by unawaited mode switch.
        }
    }

    private async Task SyncTransmitModeAsync(TransmitMode mode, CancellationToken cancellationToken)
    {
        _transport.SetTransmitMode(mode);
        if (_transmitMode != mode || _transport.ConnectionState != VoiceConnectionState.Connected)
        {
            return;
        }

        bool shouldTransmit = mode == TransmitMode.VoiceActivity
            && !_transport.IsMuted
            && !_transport.IsDeafened;
        if (!shouldTransmit)
        {
            ResetLocalCaptureVad();
        }

        await TrySetTransmittingAsync(shouldTransmit, cancellationToken).ConfigureAwait(false);
    }

    private async Task<bool> TrySetTransmittingAsync(
        bool transmitting,
        CancellationToken cancellationToken = default,
        string? context = null,
        Func<bool>? isCurrentGuard = null)
    {
        try
        {
            await _transport.SetTransmittingAsync(transmitting, cancellationToken).ConfigureAwait(false);
            return true;
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            if (isCurrentGuard is not null && !isCurrentGuard())
            {
                return false;
            }

            string action = transmitting ? "start microphone transmission" : "stop microphone transmission";
            string message = string.IsNullOrWhiteSpace(context)
                ? $"Failed to {action}: {ex.Message}"
                : $"{context} Failed to {action}: {ex.Message}";
            PushToast("Microphone error", message, ToastSeverity.Error);
            return false;
        }
    }

    private void PushToast(
        string title,
        string message,
        ToastSeverity severity,
        ToastAction action = ToastAction.None,
        string? actionLabel = null) =>
        LatestToast = new ToastMessage(title, message, severity, action, actionLabel);

    private bool IsCurrentSwitchGeneration(ulong generation, CancellationToken token)
    {
        if (token.IsCancellationRequested)
        {
            return false;
        }

        lock (_stateSync)
        {
            return !_disposed && _switchGeneration == generation;
        }
    }

    private void CancelActiveSwitch()
    {
        CancellationTokenSource? ctsToCancel;
        CancellationTokenSource? micCtsToCancel;
        CancellationTokenSource? postJoinCtsToCancel;
        bool hadStatus;
        lock (_stateSync)
        {
            ctsToCancel = _switchCts;
            _switchCts = null;
            micCtsToCancel = _micPublishCts;
            _micPublishCts = null;
            postJoinCtsToCancel = _postJoinRefreshCts;
            _postJoinRefreshCts = null;
            _postJoinRefreshGeneration++;
            _switchGeneration++;
            hadStatus = !_channelSwitchStatus.IsIdle;
            _channelSwitchStatus = ChannelSwitchStatus.Idle with
            {
                SwitchGeneration = _switchGeneration,
                UpdatedAtMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            };
        }

        TryCancel(ctsToCancel);
        TryCancel(micCtsToCancel);
        TryCancel(postJoinCtsToCancel);
        if (hadStatus || _transport.ChannelSwitchStatus.IsInFlight)
        {
            _ = CancelChannelSwitchSafeAsync(0UL);
        }

        if (hadStatus)
        {
            NotifyChannelSwitchStatusChanged();
        }
    }

    private async Task CancelChannelSwitchSafeAsync(ulong transportGen)
    {
        try
        {
            await _transport.CancelChannelSwitchAsync(transportGen, CancellationToken.None).ConfigureAwait(false);
        }
        catch
        {
            // Safe best-effort cancel on stale/teardown paths.
        }
    }

    private void UpdateChannelSwitchPhase(
        ulong generation,
        ChannelSwitchPhase phase,
        string? targetChannelId,
        string? targetRoomName,
        string? targetDisplayName,
        bool sameServer,
        bool warmAudioRetained = false)
    {
        bool changed = false;
        lock (_stateSync)
        {
            if (_disposed || _switchGeneration != generation)
            {
                return;
            }

            float phaseProgress = phase switch
            {
                ChannelSwitchPhase.ConnectingMedia => ChannelSwitchPhaseExtensions.ConnectingStartedProgress,
                ChannelSwitchPhase.Finalizing => ChannelSwitchPhaseExtensions.FinalizingProgress,
                _ => phase.GetDefaultProgress(),
            };
            float progress = Math.Max(_channelSwitchStatus.Progress, phaseProgress);
            string? nextChannelId = targetChannelId ?? _channelSwitchStatus.TargetChannelId;
            string? nextRoomName = targetRoomName ?? _channelSwitchStatus.TargetRoomName;
            string? nextDisplayName = targetDisplayName ?? _channelSwitchStatus.TargetDisplayName;
            if (_channelSwitchStatus.Phase == phase
                && Math.Abs(_channelSwitchStatus.Progress - progress) < 0.0001f
                && string.Equals(_channelSwitchStatus.TargetChannelId, nextChannelId, StringComparison.Ordinal)
                && string.Equals(_channelSwitchStatus.TargetRoomName, nextRoomName, StringComparison.Ordinal)
                && string.Equals(_channelSwitchStatus.TargetDisplayName, nextDisplayName, StringComparison.Ordinal)
                && _channelSwitchStatus.SameServer == sameServer
                && _channelSwitchStatus.WarmAudioRetained == warmAudioRetained
                && _channelSwitchStatus.Error is null)
            {
                return;
            }

            _channelSwitchStatus = _channelSwitchStatus with
            {
                Phase = phase,
                SwitchGeneration = generation,
                Progress = progress,
                TargetChannelId = nextChannelId,
                TargetRoomName = nextRoomName,
                TargetDisplayName = nextDisplayName,
                SameServer = sameServer,
                WarmAudioRetained = warmAudioRetained,
                Error = null,
                UpdatedAtMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            };
            changed = true;
        }

        if (changed)
        {
            NotifyChannelSwitchStatusChanged();
        }
    }

    /// <summary>
    /// Raises the progress of the current switch without changing its phase. Returns <see langword="false"/>
    /// when the switch was superseded or already left <paramref name="phase"/>.
    /// </summary>
    private bool AdvanceChannelSwitchProgress(ulong generation, ChannelSwitchPhase phase, float progress)
    {
        lock (_stateSync)
        {
            if (_disposed || _switchGeneration != generation || _channelSwitchStatus.Phase != phase)
            {
                return false;
            }

            float clamped = ChannelSwitchStatus.ClampProgress(progress);
            float current = ChannelSwitchStatus.ClampProgress(_channelSwitchStatus.Progress);
            if (clamped <= current
                || (int)Math.Round(clamped * 100.0) <= (int)Math.Round(current * 100.0))
            {
                return true;
            }

            _channelSwitchStatus = _channelSwitchStatus with
            {
                Progress = clamped,
                UpdatedAtMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            };
        }

        // Progress-only updates emit ChannelSwitchStatus alone (SwitchTransitionLeafOnly).
        NotifyChannelSwitchStatusChanged();
        return true;
    }

    private async Task GlideConnectingProgressAsync(ulong generation, CancellationToken cancellationToken)
    {
        try
        {
            foreach (float milestone in ChannelSwitchPhaseExtensions.ConnectingMilestones)
            {
                await Task.Delay(ChannelSwitchPhaseExtensions.ConnectingMilestoneInterval, cancellationToken)
                    .ConfigureAwait(false);
                if (!AdvanceChannelSwitchProgress(generation, ChannelSwitchPhase.ConnectingMedia, milestone))
                {
                    return;
                }
            }
        }
        catch (Exception ex) when (ex is OperationCanceledException or ObjectDisposedException)
        {
            // The switch finished, failed or was superseded.
        }
    }

    private (ulong PostJoinGeneration, CancellationToken PostJoinToken) CompleteChannelSwitch(
        ulong generation,
        JoinTimingDiagnostics? timingDiagnostics = null)
    {
        bool changed = false;
        CancellationTokenSource? previousPostJoinCts = null;
        ulong postJoinGeneration = 0;
        CancellationToken postJoinToken = CancellationToken.None;
        lock (_stateSync)
        {
            if (_disposed || _switchGeneration != generation)
            {
                return (0, CancellationToken.None);
            }

            previousPostJoinCts = _postJoinRefreshCts;
            var nextPostJoinCts = new CancellationTokenSource();
            _postJoinRefreshCts = nextPostJoinCts;
            postJoinGeneration = ++_postJoinRefreshGeneration;
            postJoinToken = nextPostJoinCts.Token;

            _channelSwitchStatus = ChannelSwitchStatus.Idle with
            {
                SwitchGeneration = generation,
                Progress = 1.0f,
                UpdatedAtMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                TimingDiagnostics = timingDiagnostics ?? _lastJoinTimingDiagnostics,
            };
            changed = true;
        }

        TryCancel(previousPostJoinCts);
        if (changed)
        {
            NotifyChannelSwitchStatusChanged();
        }

        return (postJoinGeneration, postJoinToken);
    }

    private void FailChannelSwitch(ulong generation, string targetDisplayName, string safeError)
    {
        bool changed = false;
        lock (_stateSync)
        {
            if (_disposed || _switchGeneration != generation)
            {
                return;
            }

            _channelSwitchStatus = _channelSwitchStatus with
            {
                Phase = ChannelSwitchPhase.Failed,
                SwitchGeneration = generation,
                TargetDisplayName = targetDisplayName,
                WarmAudioRetained = false,
                Error = ChannelSwitchStatus.SanitizeError(safeError),
                UpdatedAtMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            };
            changed = true;
        }

        if (changed)
        {
            NotifyChannelSwitchStatusChanged();
        }
    }

    private void ResetChannelSwitchIfCurrent(ulong generation)
    {
        bool changed = false;
        lock (_stateSync)
        {
            if (_disposed || _switchGeneration != generation)
            {
                return;
            }

            if (!_channelSwitchStatus.IsIdle)
            {
                _channelSwitchStatus = ChannelSwitchStatus.Idle with
                {
                    SwitchGeneration = generation,
                    UpdatedAtMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                };
                changed = true;
            }
        }

        if (changed)
        {
            NotifyChannelSwitchStatusChanged();
        }
    }

    private void NotifyChannelSwitchStatusChanged()
    {
        bool emitStatus;
        bool emitPhase;
        bool emitSwitching;
        bool emitTarget;
        lock (_stateSync)
        {
            if (_disposed)
            {
                return;
            }

            ChannelSwitchStatus status = _channelSwitchStatus;
            bool isSwitching = status.IsInFlight;
            string? switchingId = isSwitching ? status.TargetChannelId : null;
            float clampedProgress = ChannelSwitchStatus.ClampProgress(status.Progress);
            string? targetChannelId = status.TargetChannelId;
            string? error = status.Error;

            if (!_hasNotifiedChannelSwitchStatus)
            {
                _hasNotifiedChannelSwitchStatus = true;
                emitStatus = true;
                emitPhase = status.Phase != _lastNotifiedSwitchPhase;
                emitSwitching = isSwitching != _lastNotifiedIsChannelSwitching;
                emitTarget = !string.Equals(switchingId, _lastNotifiedSwitchingChannelId, StringComparison.Ordinal);
            }
            else
            {
                emitPhase = status.Phase != _lastNotifiedSwitchPhase;
                emitSwitching = isSwitching != _lastNotifiedIsChannelSwitching;
                emitTarget = !string.Equals(switchingId, _lastNotifiedSwitchingChannelId, StringComparison.Ordinal);
                bool progressChanged = Math.Abs(clampedProgress - _lastNotifiedSwitchProgress) >= 0.0001f;
                bool targetChanged = !string.Equals(targetChannelId, _lastNotifiedSwitchTargetChannelId, StringComparison.Ordinal);
                bool errorChanged = !string.Equals(error, _lastNotifiedSwitchError, StringComparison.Ordinal);
                emitStatus = emitPhase || emitSwitching || emitTarget || progressChanged || targetChanged || errorChanged;
            }

            _lastNotifiedSwitchPhase = status.Phase;
            _lastNotifiedIsChannelSwitching = isSwitching;
            _lastNotifiedSwitchingChannelId = switchingId;
            _lastNotifiedSwitchProgress = clampedProgress;
            _lastNotifiedSwitchTargetChannelId = targetChannelId;
            _lastNotifiedSwitchError = error;
        }

        if (emitStatus)
        {
            OnPropertyChanged(nameof(ChannelSwitchStatus));
        }

        if (emitSwitching)
        {
            OnPropertyChanged(nameof(IsChannelSwitching));
        }

        if (emitTarget)
        {
            OnPropertyChanged(nameof(SwitchingChannelId));
        }

        if (emitPhase)
        {
            OnPropertyChanged(nameof(SwitchPhase));
        }
    }

    private bool IsCurrentPostJoinGeneration(
        ulong expectedSwitchGeneration,
        ulong expectedPostJoinGeneration,
        CancellationToken cancellationToken)
    {
        if (cancellationToken.IsCancellationRequested)
        {
            return false;
        }

        lock (_stateSync)
        {
            return !_disposed
                && _switchGeneration == expectedSwitchGeneration
                && _postJoinRefreshGeneration == expectedPostJoinGeneration;
        }
    }

    private async Task<bool> WaitForPostJoinDeferralAsync(
        ulong expectedSwitchGeneration,
        ulong expectedPostJoinGeneration,
        CancellationToken cancellationToken)
    {
        if (!IsCurrentPostJoinGeneration(expectedSwitchGeneration, expectedPostJoinGeneration, cancellationToken))
        {
            return false;
        }

        if (_postJoinRefreshDelay > TimeSpan.Zero)
        {
            try
            {
                await _postJoinRefreshDelayScheduler(_postJoinRefreshDelay, cancellationToken)
                    .ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is OperationCanceledException or ObjectDisposedException)
            {
                return false;
            }
        }

        return IsCurrentPostJoinGeneration(expectedSwitchGeneration, expectedPostJoinGeneration, cancellationToken);
    }

    /// <summary>
    /// Schedules a non-critical direct-conversation inbox refresh after the post-join deferral window,
    /// guarded by the active switch/post-join generation and cancelled on superseded switch, disconnect, or disposal.
    /// Returns <see langword="false"/> if cancelled, superseded, disconnected, or disposed before completing.
    /// </summary>
    public async Task<bool> SchedulePostJoinDirectConversationsRefreshAsync(
        CancellationToken cancellationToken = default)
    {
        ulong capturedSwitchGen;
        ulong capturedPostJoinGen;
        CancellationToken postJoinToken;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                return false;
            }

            if (_postJoinRefreshCts is null || _postJoinRefreshCts.IsCancellationRequested)
            {
                _postJoinRefreshCts = new CancellationTokenSource();
                _postJoinRefreshGeneration++;
            }

            capturedSwitchGen = _switchGeneration;
            capturedPostJoinGen = _postJoinRefreshGeneration;
            postJoinToken = _postJoinRefreshCts.Token;
        }

        CancellationTokenSource? linkedCts = null;
        CancellationToken effectiveToken = postJoinToken;
        try
        {
            if (cancellationToken.CanBeCanceled)
            {
                linkedCts = CancellationTokenSource.CreateLinkedTokenSource(postJoinToken, cancellationToken);
                effectiveToken = linkedCts.Token;
            }

            if (!await WaitForPostJoinDeferralAsync(capturedSwitchGen, capturedPostJoinGen, effectiveToken)
                    .ConfigureAwait(false))
            {
                return false;
            }

            await LoadDirectConversationsAsync(cancellationToken: effectiveToken).ConfigureAwait(false);
            return IsCurrentPostJoinGeneration(capturedSwitchGen, capturedPostJoinGen, effectiveToken);
        }
        catch (Exception ex) when (ex is OperationCanceledException or ObjectDisposedException)
        {
            return false;
        }
        finally
        {
            linkedCts?.Dispose();
        }
    }

    private async Task RefreshChannelsSilentAsync(
        MumboApiClient client,
        ulong expectedGeneration,
        ulong postJoinGeneration,
        CancellationToken cancellationToken)
    {
        try
        {
            if (!await WaitForPostJoinDeferralAsync(expectedGeneration, postJoinGeneration, cancellationToken)
                    .ConfigureAwait(false))
            {
                return;
            }

            SessionScopeSnapshot scope;
            lock (_stateSync)
            {
                if (_disposed || !ReferenceEquals(_apiClient, client))
                {
                    return;
                }

                scope = CaptureSessionScopeUnderLock(_activeJoinToken);
            }

            IReadOnlyList<Channel> channels = await client.ListChannelsAsync(scope.JoinToken, cancellationToken)
                .ConfigureAwait(false);
            IReadOnlyList<PresenceParticipant>? presence = await TryListPresenceAsync(client, cancellationToken)
                .ConfigureAwait(false);
            bool unreadChanged = false;
            bool accepted;
            lock (_stateSync)
            {
                accepted = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: false)
                    && !_disposed
                    && !cancellationToken.IsCancellationRequested
                    && _switchGeneration == expectedGeneration
                    && _postJoinRefreshGeneration == postJoinGeneration;
                if (accepted)
                {
                    unreadChanged = ApplyChannelUnreadCountsUnderLock(channels, scope.EventSequence);
                }
            }

            if (!accepted)
            {
                return;
            }

            ApplyChannels(channels);
            if (presence is not null)
            {
                ApplyServerParticipants(presence);
            }

            if (unreadChanged)
            {
                OnPropertyChanged("ReadReceipts");
            }
        }
        catch
        {
            // Background silent refresh never surfaces error toasts or blocks UI.
        }
    }

    private void OnTransportStateChanged(object? sender, EventArgs e)
    {
        VoiceConnectionState voiceState = _transport.ConnectionState;
        if (voiceState == VoiceConnectionState.Disconnected)
        {
            bool preserveDuringWarmSwitch;
            lock (_stateSync)
            {
                preserveDuringWarmSwitch = _channelSwitchStatus.IsInFlight && _channelSwitchStatus.SameServer;
            }

            if (!preserveDuringWarmSwitch)
            {
                CancelJoinTokenRefresh();
                _audioMixCoordinator.LeaveOrResetRoom(preserveServerCapability: IsConnected);
                WipeEphemeralWhipSession();
                ResetLiveStageLocalState(clearChannelStreams: false);
                bool hasTransportStream = _transport.ActiveStreamServerUrl is not null
                    || _transport.StreamRoomStatus.Phase != StreamRoomConnectionPhase.Disconnected;
                ResetSplitStreamState(clearRoutingMetadata: true, cancelInFlight: true);
                if (hasTransportStream)
                {
                    try
                    {
                        _ = _transport.DisconnectStreamRoomAsync(CancellationToken.None);
                    }
                    catch
                    {
                        // Best-effort secondary stream teardown on disconnect.
                    }
                }

                ClearJoinTokenAndAttachmentState(clearFocusedDirectPeer: false);
                _activeVoiceServerUrl = null;
                IsScreenShareEnabled = false;
                IsCameraEnabled = false;
                ResetLocalCaptureVad(rebuild: false);
                SetLocalAudioLevel(0f);
            }
        }
        else if (voiceState == VoiceConnectionState.Reconnecting)
        {
            // Wipe one-time WHIP stream keys on same-server reconnect as well.
            WipeEphemeralWhipSession();
            ResetLocalCaptureVad(rebuild: false);
        }
        else if (voiceState != VoiceConnectionState.Connected
            || _transport.IsMuted
            || _transport.IsDeafened
            || !_transport.IsTransmitting
            || _loopbackMode != LoopbackMode.Off
            || _transport.LoopbackMode != LoopbackMode.Off
            || _isLoopbackUplinkPaused
            || _transport.IsLoopbackUplinkPaused
            || (_transmitMode == TransmitMode.PushToTalk && !IsEffectivePttActive()))
        {
            ResetLocalCaptureVad(rebuild: false);
        }

        RebuildParticipantsByChannel();
        if (_transport.LoopbackMode == _loopbackMode)
        {
            _loopbackAudioLevel = _transport.LoopbackAudioLevel;
            _loopbackTelemetry = _transport.LoopbackTelemetry;
        }

        string? activeChannelId = _transport.ActiveChannelId;
        bool isMuted = _transport.IsMuted;
        bool isDeafened = _transport.IsDeafened;
        bool isTransmitting = _transport.IsTransmitting;
        bool isLocalServerMuted = IsLocalServerMuted;
        bool isLocalServerDeafened = IsLocalServerDeafened;
        bool isLocalSpeaking = IsLocalSpeaking;
        bool localMicPreviewActive = _transport.IsLocalMicPreviewActive;
        float localMicPreviewLevel = _transport.LocalMicPreviewLevel;
        float localAudioLevel = LocalAudioLevel;
        float localInputMonitorLevel = LocalInputMonitorLevel;
        float localInputMonitorDbfs = LocalInputMonitorDbfs;
        IReadOnlyList<ParticipantState> participants = _transport.Participants;
        if (voiceState == VoiceConnectionState.Connected)
        {
            _audioMixCoordinator.OnRemoteParticipantsObserved(participants);
            _audioMixCoordinator.SyncFromTransportStatus();
        }
        RefreshAudioRoleStatusFromTransport();

        if (_lastVoiceState != voiceState)
        {
            _lastVoiceState = voiceState;
            OnPropertyChanged(nameof(VoiceState));
        }

        if (!string.Equals(_lastActiveChannelId, activeChannelId, StringComparison.Ordinal))
        {
            _lastActiveChannelId = activeChannelId;
            OnPropertyChanged(nameof(ActiveChannelId));
            OnPropertyChanged(nameof(ActiveChannel));
        }

        if (_lastIsMuted != isMuted)
        {
            _lastIsMuted = isMuted;
            OnPropertyChanged(nameof(IsMuted));
        }

        if (_lastIsDeafened != isDeafened)
        {
            _lastIsDeafened = isDeafened;
            OnPropertyChanged(nameof(IsDeafened));
        }

        if (_lastIsTransmitting != isTransmitting)
        {
            _lastIsTransmitting = isTransmitting;
            OnPropertyChanged(nameof(IsTransmitting));
        }

        if (_lastIsLocalServerMuted != isLocalServerMuted)
        {
            _lastIsLocalServerMuted = isLocalServerMuted;
            OnPropertyChanged(nameof(IsLocalServerMuted));
        }

        if (_lastIsLocalServerDeafened != isLocalServerDeafened)
        {
            _lastIsLocalServerDeafened = isLocalServerDeafened;
            OnPropertyChanged(nameof(IsLocalServerDeafened));
        }

        if (_lastIsLocalSpeaking != isLocalSpeaking)
        {
            _lastIsLocalSpeaking = isLocalSpeaking;
            OnPropertyChanged(nameof(IsLocalSpeaking));
        }

        if (_lastReportedLocalMicPreviewActive != localMicPreviewActive)
        {
            _lastReportedLocalMicPreviewActive = localMicPreviewActive;
            OnPropertyChanged(nameof(IsLocalMicPreviewActive));
        }

        if (!AudioLevelsEqual(Volatile.Read(ref _lastReportedLocalMicPreviewLevel), localMicPreviewLevel))
        {
            Volatile.Write(ref _lastReportedLocalMicPreviewLevel, localMicPreviewLevel);
            OnPropertyChanged(nameof(LocalMicPreviewLevel));
        }

        if (!AudioLevelsEqual(Volatile.Read(ref _lastReportedLocalAudioLevel), localAudioLevel))
        {
            Volatile.Write(ref _lastReportedLocalAudioLevel, localAudioLevel);
            OnPropertyChanged(nameof(LocalAudioLevel));
        }

        if (!AudioLevelsEqual(Volatile.Read(ref _lastReportedLocalInputMonitorLevel), localInputMonitorLevel))
        {
            Volatile.Write(ref _lastReportedLocalInputMonitorLevel, localInputMonitorLevel);
            OnPropertyChanged(nameof(LocalInputMonitorLevel));
        }

        if (Math.Abs(Volatile.Read(ref _lastReportedLocalInputMonitorDbfs) - localInputMonitorDbfs) > 0.05f)
        {
            Volatile.Write(ref _lastReportedLocalInputMonitorDbfs, localInputMonitorDbfs);
            OnPropertyChanged(nameof(LocalInputMonitorDbfs));
        }

        if (!ParticipantListsEqual(_lastParticipantsSnapshot, participants))
        {
            if (!SessionPropertyRouter.ParticipantListsStructurallyEqual(_lastParticipantsSnapshot, participants))
            {
                Interlocked.Increment(ref _participantsStructuralRevision);
            }

            _lastParticipantsSnapshot = participants.ToArray();
            OnPropertyChanged(nameof(Participants));
        }

        NotifyLoopbackChanged();
    }

    private static bool AudioLevelsEqual(float left, float right)
    {
        if (left == 0f || right == 0f)
        {
            return left == right;
        }

        return MathF.Abs(left - right) <= 0.0005f;
    }

    private static bool ParticipantStatesEqualIgnoringLevel(ParticipantState a, ParticipantState b) =>
        string.Equals(a.Identity, b.Identity, StringComparison.Ordinal)
        && string.Equals(a.DisplayName, b.DisplayName, StringComparison.Ordinal)
        && a.IsSpeaking == b.IsSpeaking
        && a.IsMuted == b.IsMuted
        && a.IsDeafened == b.IsDeafened
        && a.IsLocal == b.IsLocal
        && a.IsServerMuted == b.IsServerMuted
        && a.IsServerDeafened == b.IsServerDeafened
        && Math.Abs(a.LocalVolume - b.LocalVolume) <= 0.0005
        && a.IsLocalMuted == b.IsLocalMuted;

    private static bool ParticipantListsEqual(
        IReadOnlyList<ParticipantState> left,
        IReadOnlyList<ParticipantState> right)
    {
        if (left.Count != right.Count)
        {
            return false;
        }

        for (int i = 0; i < left.Count; i++)
        {
            if (!ParticipantStatesEqualIgnoringLevel(left[i], right[i]))
            {
                return false;
            }
        }

        return true;
    }

    private bool ResolveLocalSpeaking(ParticipantState? localParticipant)
    {
        bool pttActive = IsEffectivePttActive();
        bool effectivePostVadGateOpen = (localParticipant?.IsSpeaking ?? false)
            || Volatile.Read(ref _localCaptureVadOpen);
        return LocalSpeakingResolver.Resolve(
            connectionState: _transport.ConnectionState,
            isMuted: _transport.IsMuted || (localParticipant?.IsMuted ?? false),
            isDeafened: _transport.IsDeafened || (localParticipant?.IsDeafened ?? false),
            isLoopbackActive: _loopbackMode != LoopbackMode.Off || _transport.LoopbackMode != LoopbackMode.Off,
            isTransmitting: _transport.IsTransmitting,
            isPostVadGateOpen: effectivePostVadGateOpen,
            isServerMuted: localParticipant?.IsServerMuted ?? false,
            isServerDeafened: localParticipant?.IsServerDeafened ?? false,
            isLoopbackUplinkPaused: _isLoopbackUplinkPaused || _transport.IsLoopbackUplinkPaused,
            transmitMode: _transmitMode,
            isPttActive: pttActive);
    }

    private ParticipantState? GetLocalParticipant()
    {
        string? activeChannelId = ActiveChannelId;
        if (!string.IsNullOrWhiteSpace(activeChannelId))
        {
            IReadOnlyList<ParticipantState> activeParticipants = GetParticipantsForChannel(activeChannelId);
            ParticipantState? localInActive = activeParticipants.FirstOrDefault(p => p.IsLocal);
            if (localInActive is not null)
            {
                return localInActive;
            }
        }

        return _transport.Participants.FirstOrDefault(p => p.IsLocal);
    }

    private long ReadChatSessionEpoch()
    {
        lock (_stateSync)
        {
            return _chatSessionEpoch;
        }
    }

    private void ResetChatHistoryTracking()
    {
        lock (_stateSync)
        {
            _chatSessionEpoch++;
            _chatHistoryCursorByChannel.Clear();
            _chatHistoryHasMoreByChannel.Clear();
            _isLoadingChatHistoryByChannel.Clear();
            _chatHistoryGenerationByChannel.Clear();
        }
    }

    private static bool IsPublicChannelMessage(MessageDto? dto)
    {
        if (dto is null)
        {
            return false;
        }

        if (string.Equals(dto.Scope?.Trim(), "direct", StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        if (!string.IsNullOrWhiteSpace(dto.RecipientIdentity))
        {
            return false;
        }

        return true;
    }

    private static ChatMessage MapMessageDtoToChatMessage(
        MessageDto dto,
        string fallbackChannelId,
        string? fallbackIdentity = null,
        string? fallbackDisplayName = null,
        string? fallbackBody = null,
        IReadOnlyList<string>? fallbackAttachmentIds = null,
        string? fallbackClientMsgId = null)
    {
        DateTimeOffset sentAt = DateTimeOffset.TryParse(
            dto.CreatedAt,
            System.Globalization.CultureInfo.InvariantCulture,
            System.Globalization.DateTimeStyles.RoundtripKind,
            out DateTimeOffset parsed)
            ? parsed
            : DateTimeOffset.UtcNow;

        string channelId = string.IsNullOrWhiteSpace(dto.ChannelId)
            ? fallbackChannelId
            : dto.ChannelId.Trim();
        string senderIdentity = string.IsNullOrWhiteSpace(dto.SenderIdentity)
            ? (string.IsNullOrWhiteSpace(fallbackIdentity) ? "unknown" : fallbackIdentity.Trim())
            : dto.SenderIdentity.Trim();
        string senderDisplayName = string.IsNullOrWhiteSpace(dto.SenderDisplayName)
            ? (string.IsNullOrWhiteSpace(fallbackDisplayName) ? senderIdentity : fallbackDisplayName.Trim())
            : dto.SenderDisplayName.Trim();
        string? clientMsgId = !string.IsNullOrWhiteSpace(dto.ClientMsgId)
            ? dto.ClientMsgId.Trim()
            : (string.IsNullOrWhiteSpace(fallbackClientMsgId) ? null : fallbackClientMsgId.Trim());
        string id = !string.IsNullOrWhiteSpace(dto.Id)
            ? dto.Id.Trim()
            : (!string.IsNullOrWhiteSpace(clientMsgId) ? clientMsgId : Guid.NewGuid().ToString("N"));
        long? seq = dto.Seq > 0 ? dto.Seq : null;

        IReadOnlyList<string>? rawAttachments = dto.AttachmentIds is { Count: > 0 }
            ? dto.AttachmentIds
            : fallbackAttachmentIds;
        IReadOnlyList<string>? attachmentIds = rawAttachments is { Count: > 0 }
            ? rawAttachments.Where(AttachmentUploadLimits.IsValidAttachmentId).ToArray()
            : null;
        if (attachmentIds is { Count: 0 })
        {
            attachmentIds = null;
        }

        bool isDirect = string.Equals(dto.Scope?.Trim(), "direct", StringComparison.OrdinalIgnoreCase)
            || !string.IsNullOrWhiteSpace(dto.RecipientIdentity);
        IReadOnlyList<string>? mentionIdentities = MentionTokenizer.NormalizeMentionIdentities(dto.MentionIdentities);
        bool mentionAll = !isDirect && dto.MentionAll;

        DateTimeOffset? editedAt = DateTimeOffset.TryParse(
            dto.EditedAt,
            System.Globalization.CultureInfo.InvariantCulture,
            System.Globalization.DateTimeStyles.RoundtripKind,
            out DateTimeOffset parsedEdited)
            ? parsedEdited
            : null;
        DateTimeOffset? deletedAt = DateTimeOffset.TryParse(
            dto.DeletedAt,
            System.Globalization.CultureInfo.InvariantCulture,
            System.Globalization.DateTimeStyles.RoundtripKind,
            out DateTimeOffset parsedDeleted)
            ? parsedDeleted
            : null;

        IReadOnlyList<MessageReactionSummary>? reactions = dto.Reactions is { Count: > 0 } rawReactions
            ? rawReactions.Where(r => !string.IsNullOrWhiteSpace(r.Emoji) && r.Count > 0).ToArray()
            : null;
        if (reactions is { Count: 0 })
        {
            reactions = null;
        }

        return new ChatMessage(
            Id: id,
            ChannelId: channelId,
            SenderIdentity: senderIdentity,
            SenderDisplayName: senderDisplayName,
            Body: deletedAt is not null ? string.Empty : (dto.Body ?? fallbackBody ?? string.Empty),
            SentAt: sentAt,
            IsSystem: false,
            AttachmentIds: deletedAt is not null ? null : attachmentIds,
            ClientMsgId: clientMsgId,
            Seq: seq,
            MentionIdentities: deletedAt is not null ? null : mentionIdentities,
            MentionAll: deletedAt is null && mentionAll,
            IsDirectMessage: isDirect,
            EditedAt: deletedAt is not null ? null : editedAt,
            DeletedAt: deletedAt,
            ReplyToId: ReadReceiptPolicy.NonEmptyTrimmed(dto.ReplyToId),
            Reactions: deletedAt is not null ? null : reactions);
    }

    private bool IsChatSessionCurrentUnderLock(
        string channelId,
        long expectedEpoch,
        long expectedChannelGeneration,
        MumboApiClient expectedClient)
    {
        _chatHistoryGenerationByChannel.TryGetValue(channelId, out long currentChannelGeneration);
        return !_disposed
            && _chatSessionEpoch == expectedEpoch
            && currentChannelGeneration == expectedChannelGeneration
            && ReferenceEquals(_apiClient, expectedClient);
    }

    private bool RemoveUnconfirmedOptimisticMessageLocked(
        string channelId,
        string clientMsgId,
        long expectedEpoch,
        long expectedChannelGeneration,
        MumboApiClient expectedClient)
    {
        lock (_stateSync)
        {
            if (!IsChatSessionCurrentUnderLock(channelId, expectedEpoch, expectedChannelGeneration, expectedClient))
            {
                return false;
            }

            return RemoveUnconfirmedOptimisticMessageUnderLock(channelId, clientMsgId);
        }
    }

    private bool RemoveUnconfirmedOptimisticMessageUnderLock(string channelId, string clientMsgId)
    {
        if (_disposed || !_chatMessagesByChannel.TryGetValue(channelId, out List<ChatMessage>? list))
        {
            return false;
        }

        int removed = list.RemoveAll(m =>
            !m.IsSystem
            && m.Seq is null or <= 0
            && string.Equals(m.ClientMsgId, clientMsgId, StringComparison.OrdinalIgnoreCase));
        if (removed > 0 && list.Count == 0)
        {
            _chatMessagesByChannel.Remove(channelId);
        }

        return removed > 0;
    }

    private bool UpsertChatMessageLocked(ChatMessage message)
    {
        lock (_stateSync)
        {
            return UpsertChatMessageUnderLock(message);
        }
    }

    private bool UpsertChatMessageUnderLock(ChatMessage message)
    {
        if (_disposed || string.IsNullOrWhiteSpace(message.ChannelId))
        {
            return false;
        }

        if (!_chatMessagesByChannel.TryGetValue(message.ChannelId, out List<ChatMessage>? list))
        {
            list = [];
            _chatMessagesByChannel[message.ChannelId] = list;
        }

        int existingIndex = -1;
        if (!string.IsNullOrWhiteSpace(message.Id))
        {
            existingIndex = list.FindIndex(m =>
                string.Equals(m.Id, message.Id, StringComparison.Ordinal));
        }

        if (existingIndex < 0 && !string.IsNullOrWhiteSpace(message.ClientMsgId))
        {
            existingIndex = list.FindIndex(m =>
                !string.IsNullOrWhiteSpace(m.ClientMsgId)
                && string.Equals(m.ClientMsgId, message.ClientMsgId, StringComparison.OrdinalIgnoreCase));
        }

        bool changed;
        if (existingIndex >= 0)
        {
            ChatMessage existing = list[existingIndex];
            ChatMessage merged = MergeChatMessage(existing, message);
            if (ChatMessagesEqual(existing, merged))
            {
                return false;
            }

            list[existingIndex] = merged;
            changed = true;
        }
        else
        {
            list.Add(message);
            changed = true;
        }

        SortChatMessagesChronologically(list);
        if (list.Count > MaxChatMessagesPerChannel)
        {
            list.RemoveRange(0, list.Count - MaxChatMessagesPerChannel);
        }

        if (changed)
        {
            _chatMessagesRevision++;
        }

        return changed;
    }

    private static ChatMessage MergeChatMessage(ChatMessage existing, ChatMessage incoming)
    {
        bool existingHasSeq = existing.Seq is > 0;
        bool incomingHasSeq = incoming.Seq is > 0;

        // Never downgrade a server-confirmed message back to an unsequenced optimistic entry.
        if (existingHasSeq && !incomingHasSeq)
        {
            return existing with
            {
                ClientMsgId = string.IsNullOrWhiteSpace(existing.ClientMsgId) ? incoming.ClientMsgId : existing.ClientMsgId,
                AttachmentIds = existing.AttachmentIds is { Count: > 0 } ? existing.AttachmentIds : incoming.AttachmentIds,
            };
        }

        if (incoming.DeletedAt is not null)
        {
            return incoming with
            {
                ClientMsgId = !string.IsNullOrWhiteSpace(incoming.ClientMsgId) ? incoming.ClientMsgId : existing.ClientMsgId,
                Seq = incomingHasSeq ? incoming.Seq : existing.Seq,
                Body = string.Empty,
                AttachmentIds = null,
                MentionIdentities = null,
                MentionAll = false,
                EditedAt = null,
                Reactions = null,
                ReplyToId = incoming.ReplyToId ?? existing.ReplyToId,
            };
        }

        return incoming with
        {
            ClientMsgId = !string.IsNullOrWhiteSpace(incoming.ClientMsgId) ? incoming.ClientMsgId : existing.ClientMsgId,
            Seq = incomingHasSeq ? incoming.Seq : existing.Seq,
            AttachmentIds = incoming.AttachmentIds is { Count: > 0 } ? incoming.AttachmentIds : existing.AttachmentIds,
            ReplyToId = incoming.ReplyToId ?? existing.ReplyToId,
            Reactions = incoming.Reactions ?? existing.Reactions,
        };
    }

    private static bool ChatMessagesEqual(ChatMessage a, ChatMessage b)
    {
        if (!string.Equals(a.Id, b.Id, StringComparison.Ordinal)
            || !string.Equals(a.ChannelId, b.ChannelId, StringComparison.Ordinal)
            || !string.Equals(a.SenderIdentity, b.SenderIdentity, StringComparison.Ordinal)
            || !string.Equals(a.SenderDisplayName, b.SenderDisplayName, StringComparison.Ordinal)
            || !string.Equals(a.Body, b.Body, StringComparison.Ordinal)
            || a.SentAt != b.SentAt
            || a.IsSystem != b.IsSystem
            || !string.Equals(a.ClientMsgId, b.ClientMsgId, StringComparison.OrdinalIgnoreCase)
            || a.Seq != b.Seq
            || a.MentionAll != b.MentionAll
            || a.IsDirectMessage != b.IsDirectMessage
            || a.EditedAt != b.EditedAt
            || a.DeletedAt != b.DeletedAt
            || !string.Equals(a.ReplyToId, b.ReplyToId, StringComparison.Ordinal)
            || !MessageReactionPolicy.AreEqual(a.Reactions, b.Reactions))
        {
            return false;
        }

        IReadOnlyList<string> leftAtt = a.AttachmentIds ?? [];
        IReadOnlyList<string> rightAtt = b.AttachmentIds ?? [];
        if (leftAtt.Count != rightAtt.Count)
        {
            return false;
        }

        for (int i = 0; i < leftAtt.Count; i++)
        {
            if (!string.Equals(leftAtt[i], rightAtt[i], StringComparison.Ordinal))
            {
                return false;
            }
        }

        IReadOnlyList<string> leftMentions = a.MentionIdentities ?? [];
        IReadOnlyList<string> rightMentions = b.MentionIdentities ?? [];
        if (leftMentions.Count != rightMentions.Count)
        {
            return false;
        }

        for (int i = 0; i < leftMentions.Count; i++)
        {
            if (!string.Equals(leftMentions[i], rightMentions[i], StringComparison.Ordinal))
            {
                return false;
            }
        }

        return true;
    }

    /// <summary>
    /// Sorts messages deterministically with a strictly transitive total-order key projection:
    /// server-sequenced messages strictly preserve ascending <see cref="ChatMessage.Seq"/> order
    /// (with monotonic anchor timestamps so clock skew can never invert sequence order), while
    /// system and optimistic/offline messages interleave chronologically by <see cref="ChatMessage.SentAt"/>.
    /// </summary>
    private static void SortChatMessagesChronologically(List<ChatMessage> list)
    {
        if (list.Count <= 1)
        {
            return;
        }

        var keyed = new List<(long AnchorTicks, int SeqRank, long Seq, int SystemRank, string Id, ChatMessage Message)>(list.Count);
        var sequenced = list
            .Where(static m => !m.IsSystem && m.Seq is > 0)
            .OrderBy(static m => m.Seq!.Value)
            .ThenBy(static m => m.SentAt.UtcTicks)
            .ThenBy(static m => m.Id, StringComparer.Ordinal)
            .ToList();

        long maxAnchorTicks = long.MinValue;
        foreach (ChatMessage msg in sequenced)
        {
            long ticks = msg.SentAt.UtcTicks;
            if (ticks > maxAnchorTicks)
            {
                maxAnchorTicks = ticks;
            }

            keyed.Add((maxAnchorTicks, 0, msg.Seq!.Value, 1, msg.Id, msg));
        }

        foreach (ChatMessage msg in list)
        {
            if (!msg.IsSystem && msg.Seq is > 0)
            {
                continue;
            }

            keyed.Add((msg.SentAt.UtcTicks, 1, long.MaxValue, msg.IsSystem ? 0 : 1, msg.Id, msg));
        }

        keyed.Sort(static (left, right) =>
        {
            int cmp = left.AnchorTicks.CompareTo(right.AnchorTicks);
            if (cmp != 0)
            {
                return cmp;
            }

            cmp = left.SeqRank.CompareTo(right.SeqRank);
            if (cmp != 0)
            {
                return cmp;
            }

            cmp = left.Seq.CompareTo(right.Seq);
            if (cmp != 0)
            {
                return cmp;
            }

            cmp = left.SystemRank.CompareTo(right.SystemRank);
            if (cmp != 0)
            {
                return cmp;
            }

            return string.CompareOrdinal(left.Id, right.Id);
        });

        for (int i = 0; i < keyed.Count; i++)
        {
            list[i] = keyed[i].Message;
        }
    }

    private void ApplyServerParticipants(IReadOnlyList<PresenceParticipant> participants)
    {
        bool serverChanged;
        lock (_stateSync)
        {
            if (_disposed)
            {
                return;
            }

            serverChanged = !PresenceListsEqual(_serverParticipants, participants);
            if (serverChanged)
            {
                _serverParticipants = participants.ToArray();
            }
        }

        if (serverChanged)
        {
            OnPropertyChanged(nameof(ServerParticipants));
        }

        RebuildParticipantsByChannel();
    }

    private void RebuildParticipantsByChannel()
    {
        IReadOnlyList<PresenceParticipant> serverSnapshot;
        IReadOnlyDictionary<string, ParticipantAudioPreference> audioPrefsSnapshot;
        string? localIdentity;
        lock (_stateSync)
        {
            if (_disposed)
            {
                return;
            }

            serverSnapshot = _serverParticipants;
            audioPrefsSnapshot = new Dictionary<string, ParticipantAudioPreference>(_participantAudioPreferences, StringComparer.Ordinal);
            localIdentity = GetEffectiveLocalIdentityUnderLock();
        }

        IReadOnlyDictionary<string, IReadOnlyList<ParticipantState>> merged = MergeParticipantsByChannel(
            serverSnapshot,
            _transport.Participants,
            _transport.ConnectionState,
            _transport.ActiveChannelId,
            localIdentity,
            audioPrefsSnapshot,
            isLoopbackActive: _loopbackMode != LoopbackMode.Off || _transport.LoopbackMode != LoopbackMode.Off,
            isLoopbackUplinkPaused: _isLoopbackUplinkPaused || _transport.IsLoopbackUplinkPaused,
            isTransmitting: _transport.IsTransmitting,
            transmitMode: _transmitMode,
            isPttActive: IsEffectivePttActive(),
            localCaptureVadOpen: Volatile.Read(ref _localCaptureVadOpen));

        bool changed;
        bool structuralChanged = false;
        lock (_stateSync)
        {
            if (_disposed)
            {
                return;
            }

            changed = !ParticipantDictionariesEqual(_participantsByChannel, merged);
            if (changed)
            {
                structuralChanged = !SessionPropertyRouter.ParticipantDictionariesStructurallyEqual(
                    _participantsByChannel,
                    merged);
                _participantsByChannel = merged;
            }
        }

        if (changed)
        {
            if (structuralChanged)
            {
                Interlocked.Increment(ref _participantsByChannelStructuralRevision);
            }

            OnPropertyChanged(nameof(ParticipantsByChannel));
        }
    }

    private void StartServerLatencyPolling(MumboApiClient client, bool delayFirst)
    {
        CancellationTokenSource? previousCts;
        Task? previousTask;
        lock (_stateSync)
        {
            if (_disposed || !_isConnected || !_isForegroundActive || !ReferenceEquals(_apiClient, client))
            {
                return;
            }

            previousCts = _serverLatencyPollCts;
            previousTask = _serverLatencyPollTask;
            ulong generation = ++_serverLatencyPollGeneration;
            var cts = new CancellationTokenSource();
            CancellationToken token = cts.Token;
            _serverLatencyPollCts = cts;
            _serverLatencyPollTask = Task.Run(
                () => PollServerLatencyLoopAsync(client, generation, delayFirst, token),
                CancellationToken.None);
        }

        CancelAndDisposeWhenDone(previousCts, previousTask);
    }

    private async Task StopServerLatencyPollingAsync()
    {
        CancellationTokenSource? cts;
        Task? task;
        lock (_stateSync)
        {
            _serverLatencyPollGeneration++;
            cts = _serverLatencyPollCts;
            task = _serverLatencyPollTask;
            _serverLatencyPollCts = null;
            _serverLatencyPollTask = null;
        }

        TryCancel(cts);
        if (task is not null)
        {
            try
            {
                await task.ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
            }
            catch (ObjectDisposedException)
            {
            }
        }

        if (task is null || task.IsCompleted)
        {
            cts?.Dispose();
        }
        else if (cts is not null)
        {
            _ = task.ContinueWith(
                static (_, state) => ((CancellationTokenSource)state!).Dispose(),
                cts,
                CancellationToken.None,
                TaskContinuationOptions.ExecuteSynchronously,
                TaskScheduler.Default);
        }
    }

    private async Task PollServerLatencyLoopAsync(
        MumboApiClient client,
        ulong generation,
        bool delayFirst,
        CancellationToken cancellationToken)
    {
        try
        {
            bool skipFirstDelay = !delayFirst;
            while (!cancellationToken.IsCancellationRequested)
            {
                if (!skipFirstDelay)
                {
                    await _serverLatencyDelay(_serverLatencyPollInterval, cancellationToken)
                        .ConfigureAwait(false);
                }

                skipFirstDelay = false;
                if (!IsServerLatencyPollCurrent(client, generation, cancellationToken))
                {
                    break;
                }

                using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
                timeoutCts.CancelAfter(_serverLatencyProbeTimeout);
                long? measuredMs = null;
                try
                {
                    measuredMs = await _serverLatencyProbe(client, timeoutCts.Token).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
                {
                    break;
                }
                catch (Exception)
                {
                    measuredMs = null;
                }

                if (!IsServerLatencyPollCurrent(client, generation, cancellationToken))
                {
                    break;
                }

                LatencyMs = measuredMs;
            }
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            // Expected on deactivation, disconnect, server switch, or Dispose.
        }
        catch (ObjectDisposedException)
        {
            // Expected if disposed concurrently.
        }
    }

    private bool IsServerLatencyPollCurrent(
        MumboApiClient client,
        ulong generation,
        CancellationToken cancellationToken)
    {
        if (cancellationToken.IsCancellationRequested)
        {
            return false;
        }

        lock (_stateSync)
        {
            return !_disposed
                && _isConnected
                && _isForegroundActive
                && _serverLatencyPollGeneration == generation
                && ReferenceEquals(_apiClient, client);
        }
    }

    private static Task<long> DefaultServerLatencyProbeAsync(
        MumboApiClient client,
        CancellationToken cancellationToken) =>
        MeasureHealthAsync(client, cancellationToken);

    private void StartPresencePolling(MumboApiClient client)
    {
        CancellationTokenSource? previousCts;
        Task? previousTask;
        lock (_stateSync)
        {
            if (_disposed)
            {
                return;
            }

            previousCts = _presencePollCts;
            previousTask = _presencePollTask;
            var cts = new CancellationTokenSource();
            CancellationToken token = cts.Token;
            _presencePollCts = cts;
            _presencePollTask = Task.Run(() => PollPresenceLoopAsync(client, token), CancellationToken.None);
        }

        CancelAndDisposeWhenDone(previousCts, previousTask);
    }

    private async Task StopPresencePollingAsync()
    {
        CancellationTokenSource? cts;
        Task? task;
        lock (_stateSync)
        {
            cts = _presencePollCts;
            task = _presencePollTask;
            _presencePollCts = null;
            _presencePollTask = null;
        }

        TryCancel(cts);
        if (task is not null && !InPresencePoll.Value)
        {
            try
            {
                await task.ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
            }
            catch (ObjectDisposedException)
            {
            }
        }

        if (task is null || task.IsCompleted)
        {
            cts?.Dispose();
        }
        else if (cts is not null)
        {
            _ = task.ContinueWith(
                static (_, state) => ((CancellationTokenSource)state!).Dispose(),
                cts,
                CancellationToken.None,
                TaskContinuationOptions.ExecuteSynchronously,
                TaskScheduler.Default);
        }
    }

    private async Task PollPresenceLoopAsync(MumboApiClient client, CancellationToken cancellationToken)
    {
        try
        {
            using var timer = new PeriodicTimer(_presencePollInterval);
            while (await timer.WaitForNextTickAsync(cancellationToken).ConfigureAwait(false))
            {
                if (cancellationToken.IsCancellationRequested || IsDisposed() || !ReferenceEquals(_apiClient, client))
                {
                    break;
                }

                IReadOnlyList<PresenceParticipant>? presence = await TryListPresenceAsync(client, cancellationToken)
                    .ConfigureAwait(false);
                if (presence is null
                    || cancellationToken.IsCancellationRequested
                    || IsDisposed()
                    || !ReferenceEquals(_apiClient, client))
                {
                    continue;
                }

                bool previous = InPresencePoll.Value;
                InPresencePoll.Value = true;
                try
                {
                    ApplyServerParticipants(presence);
                }
                finally
                {
                    InPresencePoll.Value = previous;
                }
            }
        }
        catch (OperationCanceledException)
        {
            // Expected on disconnect or Dispose.
        }
        catch (ObjectDisposedException)
        {
            // Expected if disposed concurrently.
        }
    }

    private static async Task<IReadOnlyList<PresenceParticipant>?> TryListPresenceAsync(
        MumboApiClient client,
        CancellationToken cancellationToken)
    {
        try
        {
            return await client.GetPresenceAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is MumboApiException or HttpRequestException or JsonException or InvalidOperationException or NotSupportedException)
        {
            return null;
        }
    }

    private bool IsDisposed()
    {
        lock (_stateSync)
        {
            return _disposed;
        }
    }

    private static void CancelAndDisposeWhenDone(CancellationTokenSource? cts, Task? task)
    {
        if (cts is null && task is null)
        {
            return;
        }

        TryCancel(cts);
        if (task is null || task.IsCompleted)
        {
            cts?.Dispose();
            return;
        }

        if (cts is not null)
        {
            _ = task.ContinueWith(
                static (_, state) => ((CancellationTokenSource)state!).Dispose(),
                cts,
                CancellationToken.None,
                TaskContinuationOptions.ExecuteSynchronously,
                TaskScheduler.Default);
        }
    }

    private static void TryCancel(CancellationTokenSource? cts)
    {
        if (cts is null)
        {
            return;
        }

        try
        {
            cts.Cancel();
        }
        catch (ObjectDisposedException)
        {
        }
    }

    private static bool ChannelListsEqual(IReadOnlyList<Channel> left, IReadOnlyList<Channel> right)
    {
        if (ReferenceEquals(left, right))
        {
            return true;
        }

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

    private static bool LiveStreamListsEqual(IReadOnlyList<LiveStream> left, IReadOnlyList<LiveStream> right)
    {
        if (ReferenceEquals(left, right))
        {
            return true;
        }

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

    private static bool ChannelLiveResponsesEqual(ChannelLiveResponse left, ChannelLiveResponse right)
    {
        if (ReferenceEquals(left, right))
        {
            return true;
        }

        return string.Equals(left.ChannelId, right.ChannelId, StringComparison.Ordinal)
            && string.Equals(left.RoomName, right.RoomName, StringComparison.Ordinal)
            && left.E2eeEnabled == right.E2eeEnabled
            && left.WhipAvailable == right.WhipAvailable
            && left.MaxConcurrentStreams == right.MaxConcurrentStreams
            && left.ActiveCount == right.ActiveCount
            && string.Equals(left.VoiceNodeId, right.VoiceNodeId, StringComparison.Ordinal)
            && string.Equals(left.StreamNodeId, right.StreamNodeId, StringComparison.Ordinal)
            && string.Equals(left.StreamNodeRegion, right.StreamNodeRegion, StringComparison.Ordinal)
            && left.StreamSplit == right.StreamSplit
            && LiveStreamListsEqual(left.Streams ?? [], right.Streams ?? []);
    }

    private static bool PresenceListsEqual(
        IReadOnlyList<PresenceParticipant> left,
        IReadOnlyList<PresenceParticipant> right)
    {
        if (left.Count != right.Count)
        {
            return false;
        }

        for (int i = 0; i < left.Count; i++)
        {
            if (left[i].Identity != right[i].Identity
                || left[i].DisplayName != right[i].DisplayName
                || left[i].ChannelId != right[i].ChannelId
                || left[i].RoomName != right[i].RoomName
                || left[i].IsMuted != right[i].IsMuted
                || left[i].ServerMuted != right[i].ServerMuted
                || left[i].ServerDeafened != right[i].ServerDeafened
                || left[i].JoinedAt != right[i].JoinedAt)
            {
                return false;
            }
        }

        return true;
    }

    private static bool ParticipantDictionariesEqual(
        IReadOnlyDictionary<string, IReadOnlyList<ParticipantState>> left,
        IReadOnlyDictionary<string, IReadOnlyList<ParticipantState>> right)
    {
        if (left.Count != right.Count)
        {
            return false;
        }

        foreach ((string key, IReadOnlyList<ParticipantState> leftItems) in left)
        {
            if (!right.TryGetValue(key, out IReadOnlyList<ParticipantState>? rightItems)
                || leftItems.Count != rightItems.Count)
            {
                return false;
            }

            for (int i = 0; i < leftItems.Count; i++)
            {
                if (!ParticipantStatesEqualIgnoringLevel(leftItems[i], rightItems[i]))
                {
                    return false;
                }
            }
        }

        return true;
    }

    private bool SetProperty<T>(ref T field, T value, [CallerMemberName] string? propertyName = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value))
        {
            return false;
        }

        field = value;
        OnPropertyChanged(propertyName);
        return true;
    }

    private void OnPropertyChanged([CallerMemberName] string? propertyName = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));

    // =========================================================================
    // Read Receipts, Unread Badges, Direct-Message Privacy Isolation & Prefetch
    // =========================================================================

    private SessionScopeSnapshot CaptureSessionScopeUnderLock(string? joinTokenOverride)
    {
        string serverKey = _apiClient?.BaseUri.AbsoluteUri ?? _activeBookmark?.BaseUrl ?? string.Empty;
        string identity = GetEffectiveLocalIdentityUnderLock() ?? string.Empty;
        return new SessionScopeSnapshot(
            ScopeGeneration: _sessionScopeGeneration,
            ServerKey: serverKey,
            Identity: identity,
            JoinToken: joinTokenOverride,
            Client: _apiClient,
            EventSequence: _eventSequenceApplied);
    }

    private bool IsSessionScopeCurrentUnderLock(SessionScopeSnapshot expected, bool requireTokenMatch)
    {
        if (_disposed || _sessionScopeGeneration != expected.ScopeGeneration)
        {
            return false;
        }

        if (!ReferenceEquals(_apiClient, expected.Client))
        {
            return false;
        }

        string currentServer = _apiClient?.BaseUri.AbsoluteUri ?? _activeBookmark?.BaseUrl ?? string.Empty;
        if (!string.Equals(currentServer, expected.ServerKey, StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        string currentIdentity = GetEffectiveLocalIdentityUnderLock() ?? string.Empty;
        if (!string.Equals(currentIdentity, expected.Identity, StringComparison.Ordinal))
        {
            return false;
        }

        if (requireTokenMatch
            && !string.Equals(_activeJoinToken, expected.JoinToken, StringComparison.Ordinal))
        {
            return false;
        }

        return true;
    }

    private void ClearReadReceiptAndDirectState(bool bumpScopeGeneration, bool clearFocusedDirectPeer = true)
    {
        lock (_stateSync)
        {
            if (bumpScopeGeneration)
            {
                _sessionScopeGeneration++;
            }

            _channelReadCursorsByChannel.Clear();
            _channelUnreadCountsByChannel.Clear();
            _channelSelfCursorsByChannel.Clear();
            _directSelfCursorsByPeer.Clear();
            _directPeerReceiptsByPeer.Clear();
            _directUnreadCountsByPeer.Clear();
            _directMessagesByPeer.Clear();
            _directConversations.Clear();
            _directConversationsMutationGeneration++;
            if (clearFocusedDirectPeer)
            {
                _focusedDirectPeerIdentity = null;
            }
            _channelMentionUnreadByChannel.Clear();
            _lastSentChannelCursorByChannel.Clear();
            _lastSentDirectCursorByPeer.Clear();
            _userAvatarCacheByKey.Clear();
            _userAvatarCacheLru.Clear();
            _userProfilesById.Clear();
            _typingTracker.ClearAll();
            CancelTypingExpiryLocked();
            CancelAndClearDebounceCtsLocked(_channelCursorDebounceCts);
            CancelAndClearDebounceCtsLocked(_directCursorDebounceCts);
        }
    }

    private void CancelTypingExpiryLocked()
    {
        CancellationTokenSource? prev = _typingExpiryCts;
        _typingExpiryCts = null;
        if (prev is null)
        {
            return;
        }

        try
        {
            prev.Cancel();
        }
        catch (ObjectDisposedException)
        {
        }
    }

    private void ScheduleTypingExpiryLocked(SynchronizationContext? uiContext)
    {
        CancelTypingExpiryLocked();
        DateTimeOffset? nextExpiry = _typingTracker.GetNextExpiryUtc();
        if (nextExpiry is null || _disposed)
        {
            return;
        }

        TimeSpan delay = nextExpiry.Value - DateTimeOffset.UtcNow;
        if (delay < TimeSpan.FromMilliseconds(50))
        {
            delay = TimeSpan.FromMilliseconds(50);
        }

        var cts = new CancellationTokenSource();
        _typingExpiryCts = cts;
        CancellationToken token = cts.Token;
        long expectedEpoch = _chatSessionEpoch;
        ulong expectedScopeGen = _sessionScopeGeneration;

        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(delay, token).ConfigureAwait(false);
                DispatchStateUpdate(uiContext, () =>
                {
                    bool pruned = false;
                    lock (_stateSync)
                    {
                        if (!_disposed
                            && ReferenceEquals(_typingExpiryCts, cts)
                            && _chatSessionEpoch == expectedEpoch
                            && _sessionScopeGeneration == expectedScopeGen)
                        {
                            pruned = _typingTracker.PruneExpired();
                            ScheduleTypingExpiryLocked(uiContext);
                        }
                    }

                    if (pruned)
                    {
                        OnPropertyChanged("TypingIndicators");
                    }
                });
            }
            catch (OperationCanceledException)
            {
            }
            finally
            {
                lock (_stateSync)
                {
                    if (ReferenceEquals(_typingExpiryCts, cts))
                    {
                        _typingExpiryCts = null;
                    }
                }

                cts.Dispose();
            }
        });
    }

    internal static bool ShouldAdvanceLastEventId(ServerEvent ev)
    {
        if (!ev.HasWireEventId || ev.Id is not { } eventId || eventId == 0)
        {
            return false;
        }

        bool isDirectCursor = string.Equals(ev.Type, "read_cursor_updated", StringComparison.Ordinal)
            && string.Equals(ev.ReadCursor?.Scope, "direct", StringComparison.Ordinal);
        bool isDirectMessageEvent = string.Equals(ev.Type, "direct_message_created", StringComparison.Ordinal)
            || string.Equals(ev.Type, "direct_message_updated", StringComparison.Ordinal)
            || string.Equals(ev.Type, "direct_message_edited", StringComparison.Ordinal)
            || string.Equals(ev.Type, "direct_message_deleted", StringComparison.Ordinal)
            || (string.Equals(ev.Type, "message_reactions_updated", StringComparison.Ordinal)
                && string.Equals(ev.Reaction?.Scope, "direct", StringComparison.OrdinalIgnoreCase));
        bool isTypingUpdated = string.Equals(ev.Type, "typing_updated", StringComparison.Ordinal);
        return !isDirectCursor && !isDirectMessageEvent && !isTypingUpdated;
    }

    private bool IsIdentityIgnoredForTypingLocked(string identity)
    {
        if (string.IsNullOrWhiteSpace(identity))
        {
            return true;
        }

        string trimmed = identity.Trim();
        return _ignoredIdentities.Contains(trimmed) || _socialLists.IsIgnored(trimmed);
    }

    private string? ResolvePresenceDisplayNameUnderLock(string identity)
    {
        foreach (PresenceParticipant p in _serverParticipants)
        {
            if (string.Equals(p.Identity, identity, StringComparison.Ordinal)
                && !string.IsNullOrWhiteSpace(p.DisplayName))
            {
                return p.DisplayName.Trim();
            }
        }

        return null;
    }

    private string? ResolveHistoryDisplayNameUnderLock(string identity, string? channelId, string? directPeerIdentity)
    {
        if (!string.IsNullOrWhiteSpace(directPeerIdentity))
        {
            if (_directMessagesByPeer.TryGetValue(directPeerIdentity.Trim(), out List<ChatMessage>? dmList))
            {
                for (int i = dmList.Count - 1; i >= 0; i--)
                {
                    if (string.Equals(dmList[i].SenderIdentity, identity, StringComparison.Ordinal)
                        && !string.IsNullOrWhiteSpace(dmList[i].SenderDisplayName))
                    {
                        return dmList[i].SenderDisplayName.Trim();
                    }
                }
            }

            return null;
        }

        if (!string.IsNullOrWhiteSpace(channelId)
            && _chatMessagesByChannel.TryGetValue(channelId.Trim(), out List<ChatMessage>? chList))
        {
            for (int i = chList.Count - 1; i >= 0; i--)
            {
                if (string.Equals(chList[i].SenderIdentity, identity, StringComparison.Ordinal)
                    && !string.IsNullOrWhiteSpace(chList[i].SenderDisplayName))
                {
                    return chList[i].SenderDisplayName.Trim();
                }
            }
        }

        return null;
    }

    /// <summary>
    /// Returns active typing participants for either the specified channel or 1:1 DM peer.
    /// Applies ignored-user filtering and fallback display-name resolution
    /// (local alias -&gt; payload display_name -&gt; live presence -&gt; history -&gt; identity).
    /// </summary>
    public IReadOnlyList<TypingParticipant> GetActiveTypingEntries(
        string? channelId,
        string? directPeerIdentity)
    {
        Func<string, string?>? aliasProvider;
        IReadOnlyList<TypingParticipant> raw;
        lock (_stateSync)
        {
            if (_disposed)
            {
                return Array.Empty<TypingParticipant>();
            }

            aliasProvider = _socialAliasProvider;
            if (!string.IsNullOrWhiteSpace(directPeerIdentity))
            {
                string peer = directPeerIdentity.Trim();
                raw = _typingTracker.GetActiveDirectTypers(
                    peer,
                    IsIdentityIgnoredForTypingLocked,
                    aliasProvider: null,
                    presenceNameProvider: ResolvePresenceDisplayNameUnderLock,
                    historyNameProvider: id => ResolveHistoryDisplayNameUnderLock(id, channelId: null, peer));
            }
            else if (!string.IsNullOrWhiteSpace(channelId))
            {
                string ch = channelId.Trim();
                raw = _typingTracker.GetActiveChannelTypers(
                    ch,
                    IsIdentityIgnoredForTypingLocked,
                    aliasProvider: null,
                    presenceNameProvider: ResolvePresenceDisplayNameUnderLock,
                    historyNameProvider: id => ResolveHistoryDisplayNameUnderLock(id, ch, directPeerIdentity: null));
            }
            else
            {
                return Array.Empty<TypingParticipant>();
            }
        }

        if (raw.Count == 0)
        {
            return raw;
        }

        // Apply social list / external alias overrides outside _stateSync to prevent lock inversion.
        var result = new List<TypingParticipant>(raw.Count);
        foreach (TypingParticipant entry in raw)
        {
            string? socialAlias = null;
            if (aliasProvider is not null)
            {
                string? candidate = aliasProvider(entry.Identity);
                if (!string.IsNullOrWhiteSpace(candidate))
                {
                    socialAlias = candidate.Trim();
                }
            }

            if (socialAlias is null)
            {
                lock (_stateSync)
                {
                    string resolved = _socialLists.ResolveDisplayName(entry.Identity, string.Empty);
                    if (!string.IsNullOrWhiteSpace(resolved)
                        && !string.Equals(resolved, entry.Identity, StringComparison.Ordinal))
                    {
                        socialAlias = resolved.Trim();
                    }
                }
            }

            result.Add(socialAlias is not null ? entry with { DisplayName = socialAlias } : entry);
        }

        if (result.Count > 1)
        {
            result.Sort((a, b) =>
            {
                int updatedCmp = b.UpdatedAtUtc.CompareTo(a.UpdatedAtUtc);
                if (updatedCmp != 0)
                {
                    return updatedCmp;
                }

                int nameCmp = string.Compare(a.DisplayName, b.DisplayName, StringComparison.OrdinalIgnoreCase);
                if (nameCmp != 0)
                {
                    return nameCmp;
                }

                return string.Compare(a.Identity, b.Identity, StringComparison.Ordinal);
            });
        }

        return result;
    }

    /// <summary>
    /// Sends an ephemeral typing indicator update for the active channel or 1:1 DM peer.
    /// Enforces 4-field session scope guards and never logs DM peer identities or typing state.
    /// </summary>
    public async Task SendTypingAsync(
        bool isTyping,
        string? channelId,
        string? directPeerIdentity,
        CancellationToken cancellationToken = default)
    {
        SessionScopeSnapshot scope;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                return;
            }

            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
        }

        if (scope.Client is null || string.IsNullOrEmpty(scope.JoinToken))
        {
            return;
        }

        try
        {
            if (!string.IsNullOrWhiteSpace(directPeerIdentity))
            {
                string peer = directPeerIdentity.Trim();
                if (!string.IsNullOrWhiteSpace(scope.Identity)
                    && string.Equals(peer, scope.Identity, StringComparison.Ordinal))
                {
                    return;
                }

                lock (_stateSync)
                {
                    if (!IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true))
                    {
                        return;
                    }
                }

                await scope.Client.SetDirectTypingAsync(peer, isTyping, scope.JoinToken, cancellationToken)
                    .ConfigureAwait(false);
            }
            else if (!string.IsNullOrWhiteSpace(channelId))
            {
                string ch = channelId.Trim();
                lock (_stateSync)
                {
                    if (!IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true))
                    {
                        return;
                    }
                }

                await scope.Client.SetChannelTypingAsync(ch, isTyping, scope.JoinToken, cancellationToken)
                    .ConfigureAwait(false);
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception)
        {
            // Ephemeral typing updates fail silently and never log DM peer identities or state.
        }
    }

    private static void CancelAndClearDebounceCtsLocked(Dictionary<string, CancellationTokenSource> map)
    {
        // Only cancel and clear here; each owning debounce task disposes its own CTS in finally
        // to avoid ObjectDisposedException races when reading cts.Token concurrently.
        foreach (CancellationTokenSource cts in map.Values)
        {
            try
            {
                cts.Cancel();
            }
            catch (ObjectDisposedException)
            {
            }
        }

        map.Clear();
    }

    private bool ApplyChannelUnreadCountsUnderLock(IReadOnlyList<Channel> channels, ulong capturedEventSeq)
    {
        // Guard against stale HTTP responses racing ahead of newer SSE mutations.
        if (_eventSequenceApplied != capturedEventSeq)
        {
            return false;
        }

        bool changed = false;
        foreach (Channel ch in channels)
        {
            if (ch.UnreadCount is int count && count >= 0)
            {
                if (!_channelUnreadCountsByChannel.TryGetValue(ch.Id, out int existing) || existing != count)
                {
                    _channelUnreadCountsByChannel[ch.Id] = count;
                    changed = true;
                }
            }
        }

        return changed;
    }

    private bool ApplySelfChannelCursorUnreadUnderLock(string channelId, ReadCursor cursor, ulong capturedEventSeq)
    {
        if (_eventSequenceApplied != capturedEventSeq)
        {
            return false;
        }

        if (_channelSelfCursorsByChannel.TryGetValue(channelId, out ReadCursor? existing))
        {
            bool advances = ReadReceiptPolicy.ShouldAdvance(
                existing.LastReadMessageId,
                existing.LastReadSeq,
                cursor.LastReadMessageId,
                cursor.LastReadSeq);
            bool sameCursor = string.Equals(existing.LastReadMessageId, cursor.LastReadMessageId, StringComparison.Ordinal);
            if (!advances && !sameCursor)
            {
                return false;
            }

            if (sameCursor && existing.LastReadSeq is not null && cursor.LastReadSeq is null)
            {
                // Preserve known sequence metadata instead of overwriting with null seq.
                cursor = cursor with { LastReadSeq = existing.LastReadSeq };
            }
        }

        _channelSelfCursorsByChannel[channelId] = cursor;
        int clamped = Math.Max(0, cursor.UnreadCount);
        if (_channelUnreadCountsByChannel.TryGetValue(channelId, out int prev) && prev == clamped)
        {
            return false;
        }

        _channelUnreadCountsByChannel[channelId] = clamped;
        return true;
    }

    private bool MergeChannelReadCursorsUnderLock(string channelId, IEnumerable<ReadCursor> incoming)
    {
        if (!_channelReadCursorsByChannel.TryGetValue(channelId, out List<ReadCursor>? existingList))
        {
            existingList = [];
            _channelReadCursorsByChannel[channelId] = existingList;
        }

        var map = new Dictionary<string, ReadCursor>(StringComparer.Ordinal);
        foreach (ReadCursor cur in existingList)
        {
            string existingKey = cur.Identity?.Trim() ?? string.Empty;
            if (existingKey.Length > 0)
            {
                map[existingKey] = cur;
            }
        }

        bool changed = false;
        foreach (ReadCursor candidate in incoming)
        {
            string reader = candidate.Identity?.Trim() ?? string.Empty;
            if (reader.Length == 0 || string.IsNullOrWhiteSpace(candidate.LastReadMessageId))
            {
                continue;
            }

            if (map.TryGetValue(reader, out ReadCursor? current))
            {
                MergedReaderMetadata mergedMeta = ReadReceiptPolicy.MergeReaderMetadata(
                    existingDisplayName: current.DisplayName,
                    existingHasAvatar: current.HasAvatar,
                    existingAvatarETag: current.AvatarETag,
                    incomingDisplayName: candidate.DisplayName,
                    incomingHasAvatar: candidate.HasAvatar,
                    incomingAvatarETag: candidate.AvatarETag);
                bool advances = ReadReceiptPolicy.ShouldAdvance(
                    current.LastReadMessageId,
                    current.LastReadSeq,
                    candidate.LastReadMessageId,
                    candidate.LastReadSeq);
                string mergedUpdatedAt = ReadReceiptPolicy.IsNewerTimestamp(candidate.UpdatedAt, current.UpdatedAt)
                    ? candidate.UpdatedAt
                    : current.UpdatedAt;

                if (advances)
                {
                    var merged = candidate with
                    {
                        Identity = reader,
                        LastReadSeq = candidate.LastReadSeq ?? current.LastReadSeq,
                        UpdatedAt = mergedUpdatedAt,
                        DisplayName = mergedMeta.DisplayName,
                        HasAvatar = mergedMeta.HasAvatar,
                        AvatarETag = mergedMeta.AvatarETag,
                    };
                    if (merged != current)
                    {
                        map[reader] = merged;
                        changed = true;
                    }
                }
                else if (string.Equals(candidate.LastReadMessageId.Trim(), current.LastReadMessageId.Trim(), StringComparison.Ordinal))
                {
                    ulong? mergedSeq = (current.LastReadSeq, candidate.LastReadSeq) switch
                    {
                        (ulong l, ulong r) => Math.Max(l, r),
                        (ulong l, null) => l,
                        (null, ulong r) => r,
                        _ => null,
                    };
                    var merged = current with
                    {
                        LastReadSeq = mergedSeq,
                        UnreadCount = candidate.UnreadCount,
                        UpdatedAt = mergedUpdatedAt,
                        DisplayName = mergedMeta.DisplayName,
                        HasAvatar = mergedMeta.HasAvatar,
                        AvatarETag = mergedMeta.AvatarETag,
                    };
                    if (merged != current)
                    {
                        map[reader] = merged;
                        changed = true;
                    }
                }
                else
                {
                    // Never regress cursor position, but still absorb non-regressive metadata enrichment.
                    var metaOnly = current with
                    {
                        DisplayName = mergedMeta.DisplayName,
                        HasAvatar = mergedMeta.HasAvatar,
                        AvatarETag = mergedMeta.AvatarETag,
                    };
                    if (metaOnly != current)
                    {
                        map[reader] = metaOnly;
                        changed = true;
                    }
                }
            }
            else
            {
                map[reader] = candidate with
                {
                    Identity = reader,
                    DisplayName = ReadReceiptPolicy.NonEmptyTrimmed(candidate.DisplayName),
                    AvatarETag = candidate.HasAvatar == false
                        ? null
                        : ReadReceiptPolicy.NonEmptyTrimmed(candidate.AvatarETag),
                };
                changed = true;
            }
        }

        if (changed)
        {
            var sorted = map.Values.ToList();
            sorted.Sort(static (lhs, rhs) =>
            {
                if (ReadReceiptPolicy.IsNewerTimestamp(lhs.UpdatedAt, rhs.UpdatedAt))
                {
                    return -1;
                }

                if (ReadReceiptPolicy.IsNewerTimestamp(rhs.UpdatedAt, lhs.UpdatedAt))
                {
                    return 1;
                }

                return string.Compare(lhs.Identity, rhs.Identity, StringComparison.Ordinal);
            });
            _channelReadCursorsByChannel[channelId] = sorted;
        }

        return changed;
    }

    private bool ApplyReadCursorUpdatedEventUnderLock(ServerEvent ev)
    {
        ReadCursorUpdatedPayload? payload = ev.ReadCursor;
        if (payload is null || string.IsNullOrWhiteSpace(payload.LastReadMessageId))
        {
            return false;
        }

        if (string.Equals(payload.Scope, "channel", StringComparison.Ordinal))
        {
            string channelId = !string.IsNullOrWhiteSpace(payload.ChannelId)
                ? payload.ChannelId.Trim()
                : (ev.ChannelId?.Trim() ?? string.Empty);
            string reader = payload.Identity?.Trim() ?? string.Empty;
            if (channelId.Length == 0 || reader.Length == 0)
            {
                return false;
            }

            int existingUnread = _channelUnreadCountsByChannel.GetValueOrDefault(channelId, 0);
            var cursor = new ReadCursor(
                Identity: reader,
                ChannelId: channelId,
                LastReadMessageId: payload.LastReadMessageId.Trim(),
                UnreadCount: existingUnread,
                UpdatedAt: payload.UpdatedAt,
                LastReadSeq: payload.LastReadSeq,
                DisplayName: ReadReceiptPolicy.NonEmptyTrimmed(payload.DisplayName),
                HasAvatar: payload.HasAvatar,
                AvatarETag: payload.HasAvatar == false ? null : ReadReceiptPolicy.NonEmptyTrimmed(payload.AvatarETag));
            return MergeChannelReadCursorsUnderLock(channelId, [cursor]);
        }

        if (string.Equals(payload.Scope, "direct", StringComparison.Ordinal))
        {
            // Fail closed: reject any DM read-cursor event unless localIdentity is a participant.
            string? localIdentity = GetEffectiveLocalIdentityUnderLock();
            if (!ReadReceiptPolicy.IsAuthorizedDirectEvent(payload, localIdentity))
            {
                return false;
            }

            string local = localIdentity!.Trim();
            string reader = payload.Identity.Trim();
            string peerField = payload.PeerIdentity!.Trim();
            if (string.Equals(reader, local, StringComparison.Ordinal))
            {
                DirectReadCursor? existingSelf = _directSelfCursorsByPeer.GetValueOrDefault(peerField);
                if (existingSelf is not null
                    && !ReadReceiptPolicy.ShouldAdvance(
                        existingSelf.LastReadMessageId,
                        existingSelf.LastReadSeq,
                        payload.LastReadMessageId,
                        payload.LastReadSeq))
                {
                    return false;
                }

                _directSelfCursorsByPeer[peerField] = new DirectReadCursor(
                    Identity: local,
                    PeerIdentity: peerField,
                    LastReadMessageId: payload.LastReadMessageId.Trim(),
                    UnreadCount: existingSelf?.UnreadCount ?? 0,
                    LastReadSeq: payload.LastReadSeq,
                    UpdatedAt: payload.UpdatedAt);
                return true;
            }

            var incomingReceipt = new PeerReadReceipt(
                Identity: reader,
                LastReadMessageId: payload.LastReadMessageId.Trim(),
                LastReadSeq: payload.LastReadSeq,
                UpdatedAt: payload.UpdatedAt,
                DisplayName: ReadReceiptPolicy.NonEmptyTrimmed(payload.DisplayName),
                HasAvatar: payload.HasAvatar,
                AvatarETag: payload.HasAvatar == false ? null : ReadReceiptPolicy.NonEmptyTrimmed(payload.AvatarETag));
            return MergePeerReadReceiptUnderLock(reader, incomingReceipt);
        }

        return false;
    }

    private bool MergePeerReadReceiptUnderLock(string peerIdentity, PeerReadReceipt incoming)
    {
        if (string.IsNullOrWhiteSpace(incoming.LastReadMessageId))
        {
            return false;
        }

        if (_directPeerReceiptsByPeer.TryGetValue(peerIdentity, out PeerReadReceipt? existing))
        {
            MergedReaderMetadata mergedMeta = ReadReceiptPolicy.MergeReaderMetadata(
                existingDisplayName: existing.DisplayName,
                existingHasAvatar: existing.HasAvatar,
                existingAvatarETag: existing.AvatarETag,
                incomingDisplayName: incoming.DisplayName,
                incomingHasAvatar: incoming.HasAvatar,
                incomingAvatarETag: incoming.AvatarETag);
            bool advances = ReadReceiptPolicy.ShouldAdvance(
                existing.LastReadMessageId,
                existing.LastReadSeq,
                incoming.LastReadMessageId,
                incoming.LastReadSeq);
            string? mergedUpdatedAt = ReadReceiptPolicy.IsNewerTimestamp(incoming.UpdatedAt, existing.UpdatedAt)
                ? incoming.UpdatedAt
                : existing.UpdatedAt;

            if (advances)
            {
                var merged = new PeerReadReceipt(
                    Identity: incoming.Identity,
                    LastReadMessageId: incoming.LastReadMessageId.Trim(),
                    LastReadSeq: incoming.LastReadSeq ?? existing.LastReadSeq,
                    UpdatedAt: mergedUpdatedAt,
                    DisplayName: mergedMeta.DisplayName,
                    HasAvatar: mergedMeta.HasAvatar,
                    AvatarETag: mergedMeta.AvatarETag);
                if (merged != existing)
                {
                    _directPeerReceiptsByPeer[peerIdentity] = merged;
                    return true;
                }

                return false;
            }

            if (string.Equals(incoming.LastReadMessageId.Trim(), existing.LastReadMessageId.Trim(), StringComparison.Ordinal))
            {
                ulong? mergedSeq = (existing.LastReadSeq, incoming.LastReadSeq) switch
                {
                    (ulong l, ulong r) => Math.Max(l, r),
                    (ulong l, null) => l,
                    (null, ulong r) => r,
                    _ => null,
                };
                var merged = existing with
                {
                    LastReadSeq = mergedSeq,
                    UpdatedAt = mergedUpdatedAt,
                    DisplayName = mergedMeta.DisplayName,
                    HasAvatar = mergedMeta.HasAvatar,
                    AvatarETag = mergedMeta.AvatarETag,
                };
                if (merged != existing)
                {
                    _directPeerReceiptsByPeer[peerIdentity] = merged;
                    return true;
                }

                return false;
            }

            // Never regress cursor position, but still absorb non-regressive metadata enrichment.
            var metaOnly = existing with
            {
                DisplayName = mergedMeta.DisplayName,
                HasAvatar = mergedMeta.HasAvatar,
                AvatarETag = mergedMeta.AvatarETag,
            };
            if (metaOnly != existing)
            {
                _directPeerReceiptsByPeer[peerIdentity] = metaOnly;
                return true;
            }

            return false;
        }

        _directPeerReceiptsByPeer[peerIdentity] = incoming with
        {
            LastReadMessageId = incoming.LastReadMessageId.Trim(),
            DisplayName = ReadReceiptPolicy.NonEmptyTrimmed(incoming.DisplayName),
            AvatarETag = incoming.HasAvatar == false
                ? null
                : ReadReceiptPolicy.NonEmptyTrimmed(incoming.AvatarETag),
        };
        return true;
    }

    private bool ApplyDirectCursorUpdateUnderLock(
        string peerIdentity,
        DirectReadCursor? selfCursor,
        PeerReadReceipt? peerCursor,
        ulong capturedEventSeq)
    {
        bool changed = false;
        if (selfCursor is not null)
        {
            DirectReadCursor? existing = _directSelfCursorsByPeer.GetValueOrDefault(peerIdentity);
            bool advances = existing is null
                || ReadReceiptPolicy.ShouldAdvance(
                    existing.LastReadMessageId,
                    existing.LastReadSeq,
                    selfCursor.LastReadMessageId,
                    selfCursor.LastReadSeq);
            bool same = existing is not null
                && string.Equals(existing.LastReadMessageId, selfCursor.LastReadMessageId, StringComparison.Ordinal);

            if (advances)
            {
                _directSelfCursorsByPeer[peerIdentity] = selfCursor;
                changed = true;
            }

            if ((advances || same) && _eventSequenceApplied == capturedEventSeq)
            {
                int clamped = Math.Max(0, selfCursor.UnreadCount);
                if (!_directUnreadCountsByPeer.TryGetValue(peerIdentity, out int prev) || prev != clamped)
                {
                    _directUnreadCountsByPeer[peerIdentity] = clamped;
                    changed = true;
                }
            }
        }

        if (peerCursor is not null && MergePeerReadReceiptUnderLock(peerIdentity, peerCursor))
        {
            changed = true;
        }

        return changed;
    }

    /// <summary>Returns the current unread count badge value for a channel.</summary>
    public int GetChannelUnreadCount(string channelId)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            return 0;
        }

        lock (_stateSync)
        {
            return _channelUnreadCountsByChannel.GetValueOrDefault(channelId.Trim(), 0);
        }
    }

    /// <summary>Returns a snapshot copy of all channel unread counts for sidebar badge rendering.</summary>
    public IReadOnlyDictionary<string, int> GetChannelUnreadCountsSnapshot()
    {
        lock (_stateSync)
        {
            return new Dictionary<string, int>(_channelUnreadCountsByChannel, StringComparer.Ordinal);
        }
    }

    /// <summary>Returns the caller's own unread count for a DM conversation (never peer unread count).</summary>
    public int GetDirectUnreadCount(string peerIdentity)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity))
        {
            return 0;
        }

        lock (_stateSync)
        {
            return _directUnreadCountsByPeer.GetValueOrDefault(peerIdentity.Trim(), 0);
        }
    }

    /// <summary>Returns persisted read cursors for a channel.</summary>
    public IReadOnlyList<ReadCursor> GetChannelReadCursors(string channelId)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            return [];
        }

        lock (_stateSync)
        {
            return _channelReadCursorsByChannel.TryGetValue(channelId.Trim(), out List<ReadCursor>? list)
                ? list.ToArray()
                : [];
        }
    }

    /// <summary>Counts distinct non-self readers whose cursor covers the given channel message.</summary>
    public int GetChannelReadReceiptCount(string channelId, string messageId, long? messageSeq = null)
    {
        if (string.IsNullOrWhiteSpace(channelId) || string.IsNullOrWhiteSpace(messageId))
        {
            return 0;
        }

        ulong? seq = messageSeq is > 0 ? (ulong)messageSeq.Value : null;
        lock (_stateSync)
        {
            if (!_channelReadCursorsByChannel.TryGetValue(channelId.Trim(), out List<ReadCursor>? list))
            {
                return 0;
            }

            return ReadReceiptPolicy.ChannelReaderCount(list, messageId, seq, GetEffectiveLocalIdentityUnderLock());
        }
    }

    /// <summary>Returns the peer's DM read receipt (never includes peer <c>unread_count</c>).</summary>
    public PeerReadReceipt? GetDirectPeerReceipt(string peerIdentity)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity))
        {
            return null;
        }

        lock (_stateSync)
        {
            return _directPeerReceiptsByPeer.GetValueOrDefault(peerIdentity.Trim());
        }
    }

    /// <summary>Returns whether the DM peer's read receipt covers the specified outgoing DM message.</summary>
    public bool IsDirectMessageReadByPeer(string peerIdentity, string messageId, long? messageSeq = null)
    {
        PeerReadReceipt? receipt = GetDirectPeerReceipt(peerIdentity);
        ulong? seq = messageSeq is > 0 ? (ulong)messageSeq.Value : null;
        return ReadReceiptPolicy.IsMessageReadByPeer(receipt, messageId, seq);
    }

    private IReadOnlyDictionary<string, string>? BuildSocialAliasSnapshot(IEnumerable<string> identities)
    {
        Func<string, string?>? provider;
        SocialListPreferences socialSnapshot;
        lock (_stateSync)
        {
            provider = _socialAliasProvider;
            socialSnapshot = _socialLists.Clone();
        }

        Dictionary<string, string>? aliases = null;
        foreach (string id in identities)
        {
            string? trimmed = ReadReceiptPolicy.NonEmptyTrimmed(id);
            if (trimmed is null)
            {
                continue;
            }

            string? alias = provider is not null
                ? ReadReceiptPolicy.NonEmptyTrimmed(provider(trimmed))
                : null;
            alias ??= socialSnapshot.GetAlias(trimmed);
            if (alias is null)
            {
                continue;
            }

            aliases ??= new Dictionary<string, string>(StringComparer.Ordinal);
            aliases[trimmed] = alias;
        }

        return aliases;
    }

    /// <summary>
    /// Returns distinct resolved readers covering <paramref name="messageId"/> / <paramref name="messageSeq"/>,
    /// sorted deterministically (<c>updated_at DESC -&gt; display_name ASC -&gt; identity ASC</c>).
    /// </summary>
    public IReadOnlyList<MessageReader> GetChannelReadersForMessage(
        string channelId,
        string messageId,
        long? messageSeq = null,
        string? excludingIdentity = null)
    {
        if (string.IsNullOrWhiteSpace(channelId) || string.IsNullOrWhiteSpace(messageId))
        {
            return [];
        }

        string trimmedChannel = channelId.Trim();
        ulong? seq = messageSeq is > 0 ? (ulong)messageSeq.Value : null;
        ReadCursor[] cursors;
        PresenceParticipant[] presence;
        IReadOnlyList<ParticipantState> participants;
        Dictionary<string, string> historyNames;
        string? defaultExclude;

        lock (_stateSync)
        {
            if (!_channelReadCursorsByChannel.TryGetValue(trimmedChannel, out List<ReadCursor>? list) || list.Count == 0)
            {
                return [];
            }

            cursors = list.ToArray();
            presence = _serverParticipants.ToArray();
            participants = _participantsByChannel.TryGetValue(trimmedChannel, out IReadOnlyList<ParticipantState>? pList)
                ? pList
                : [];
            historyNames = _chatMessagesByChannel.TryGetValue(trimmedChannel, out List<ChatMessage>? msgs)
                ? ReadReceiptPolicy.BuildHistorySenderNames(msgs)
                : new Dictionary<string, string>(StringComparer.Ordinal);
            defaultExclude = excludingIdentity ?? GetEffectiveLocalIdentityUnderLock();
        }

        IReadOnlyDictionary<string, string>? aliases = BuildSocialAliasSnapshot(cursors.Select(c => c.Identity));
        return ReadReceiptPolicy.ReadersForMessage(
            cursors: cursors,
            messageId: messageId,
            messageSeq: seq,
            excludingIdentity: defaultExclude,
            socialAliases: aliases,
            presenceParticipants: presence,
            channelParticipants: participants,
            historySenderNames: historyNames);
    }

    /// <summary>
    /// Computes per-message watermark reader stacks for a channel timeline (keyed by message ID).
    /// Each non-local reader lands on the latest visible non-system message they did not author.
    /// </summary>
    public IReadOnlyDictionary<string, IReadOnlyList<MessageReader>> GetWatermarkReadersByMessage(
        string channelId,
        IReadOnlyList<ChatMessage> messages)
    {
        if (string.IsNullOrWhiteSpace(channelId) || messages is null || messages.Count == 0)
        {
            return new Dictionary<string, IReadOnlyList<MessageReader>>(StringComparer.Ordinal);
        }

        string trimmedChannel = channelId.Trim();
        ReadCursor[] cursors;
        PresenceParticipant[] presence;
        IReadOnlyList<ParticipantState> participants;
        string? localIdentity;

        lock (_stateSync)
        {
            if (!_channelReadCursorsByChannel.TryGetValue(trimmedChannel, out List<ReadCursor>? list) || list.Count == 0)
            {
                return new Dictionary<string, IReadOnlyList<MessageReader>>(StringComparer.Ordinal);
            }

            cursors = list.ToArray();
            presence = _serverParticipants.ToArray();
            participants = _participantsByChannel.TryGetValue(trimmedChannel, out IReadOnlyList<ParticipantState>? pList)
                ? pList
                : [];
            localIdentity = GetEffectiveLocalIdentityUnderLock();
        }

        IReadOnlyDictionary<string, string>? aliases = BuildSocialAliasSnapshot(cursors.Select(c => c.Identity));
        return ReadReceiptPolicy.WatermarkReadersByMessage(
            messages: messages,
            cursors: cursors,
            excludingIdentity: localIdentity,
            socialAliases: aliases,
            presenceParticipants: presence,
            channelParticipants: participants);
    }

    /// <summary>Builds a live <see cref="ReaderInspectorModel"/> snapshot for a channel or DM message.</summary>
    public ReaderInspectorModel BuildReaderInspectorModel(
        ChatMessage message,
        bool isDirectMessage = false,
        string? directPeerIdentity = null,
        string? directPeerDisplayName = null)
    {
        ArgumentNullException.ThrowIfNull(message);

        string channelId = message.ChannelId?.Trim() ?? string.Empty;
        ReadCursor[] cursors;
        PeerReadReceipt? peerReceipt = null;
        PresenceParticipant[] presence;
        IReadOnlyList<ParticipantState> participants;
        Dictionary<string, string> historyNames;
        string? localIdentity;

        lock (_stateSync)
        {
            presence = _serverParticipants.ToArray();
            localIdentity = GetEffectiveLocalIdentityUnderLock();

            if (isDirectMessage)
            {
                string? peer = ReadReceiptPolicy.NonEmptyTrimmed(directPeerIdentity);
                if (peer is not null)
                {
                    peerReceipt = _directPeerReceiptsByPeer.GetValueOrDefault(peer);
                }

                cursors = [];
                participants = [];
                historyNames = peer is not null && _directMessagesByPeer.TryGetValue(peer, out List<ChatMessage>? dmMsgs)
                    ? ReadReceiptPolicy.BuildHistorySenderNames(dmMsgs)
                    : new Dictionary<string, string>(StringComparer.Ordinal);
            }
            else
            {
                cursors = _channelReadCursorsByChannel.TryGetValue(channelId, out List<ReadCursor>? list)
                    ? list.ToArray()
                    : [];
                participants = _participantsByChannel.TryGetValue(channelId, out IReadOnlyList<ParticipantState>? pList)
                    ? pList
                    : [];
                historyNames = _chatMessagesByChannel.TryGetValue(channelId, out List<ChatMessage>? msgs)
                    ? ReadReceiptPolicy.BuildHistorySenderNames(msgs)
                    : new Dictionary<string, string>(StringComparer.Ordinal);
            }
        }

        IEnumerable<string> aliasIds = isDirectMessage
            ? (peerReceipt is not null ? [peerReceipt.Identity] : [])
            : cursors.Select(c => c.Identity).Concat(participants.Select(p => p.Identity));
        IReadOnlyDictionary<string, string>? aliases = BuildSocialAliasSnapshot(aliasIds);

        return ReaderInspectorModel.Build(
            message: message,
            isDirectMessage: isDirectMessage,
            channelReadCursors: cursors,
            directPeerReceipt: peerReceipt,
            directPeerDisplayName: directPeerDisplayName,
            channelParticipants: participants,
            presenceParticipants: presence,
            localIdentity: localIdentity,
            socialAliases: aliases,
            historySenderNames: historyNames);
    }

    private async Task RefreshChannelReadCursorsPostJoinAsync(
        string joinedChannelId,
        ulong expectedSwitchGeneration,
        ulong postJoinGeneration,
        CancellationToken cancellationToken)
    {
        try
        {
            if (!await WaitForPostJoinDeferralAsync(expectedSwitchGeneration, postJoinGeneration, cancellationToken)
                    .ConfigureAwait(false))
            {
                return;
            }

            await RefreshChannelReadCursorsAsync(joinedChannelId, expectedSwitchGeneration, cancellationToken)
                .ConfigureAwait(false);
            if (!IsCurrentPostJoinGeneration(expectedSwitchGeneration, postJoinGeneration, cancellationToken))
            {
                return;
            }

            string? selectedId;
            string? focusedPeer;
            lock (_stateSync)
            {
                selectedId = _selectedChannelId;
                focusedPeer = _focusedDirectPeerIdentity;
            }

            if (!string.IsNullOrWhiteSpace(selectedId)
                && !string.Equals(selectedId, joinedChannelId, StringComparison.Ordinal))
            {
                await RefreshChannelReadCursorsAsync(selectedId, expectedSwitchGeneration, cancellationToken)
                    .ConfigureAwait(false);
                if (!IsCurrentPostJoinGeneration(expectedSwitchGeneration, postJoinGeneration, cancellationToken))
                {
                    return;
                }
            }

            if (!string.IsNullOrWhiteSpace(focusedPeer))
            {
                await RefreshDirectReadCursorAsync(focusedPeer, expectedSwitchGeneration, cancellationToken)
                    .ConfigureAwait(false);
            }
        }
        catch
        {
            // Post-join cursor hydration is best-effort and never breaks a successful voice join.
        }
    }

    /// <summary>Refreshes all participants' read cursors for a channel with scope-generation guard.</summary>
    public async Task<bool> RefreshChannelReadCursorsAsync(
        string channelId,
        ulong? expectedSwitchGeneration = null,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            return false;
        }

        string trimmedId = channelId.Trim();
        SessionScopeSnapshot scope;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                return false;
            }

            if (expectedSwitchGeneration is ulong expectedGen && _switchGeneration != expectedGen)
            {
                return false;
            }

            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
        }

        try
        {
            ChannelReadCursorsResponse response = await scope.Client!.GetChannelReadCursorsAsync(
                trimmedId, scope.JoinToken!, cancellationToken).ConfigureAwait(false);
            bool changed = false;
            bool accepted;
            lock (_stateSync)
            {
                accepted = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true)
                    && (expectedSwitchGeneration is null || _switchGeneration == expectedSwitchGeneration.Value);
                if (accepted)
                {
                    changed = MergeChannelReadCursorsUnderLock(trimmedId, response.ReadCursors);
                }
            }

            if (accepted && changed)
            {
                OnPropertyChanged("ReadReceipts");
            }

            return accepted;
        }
        catch (OperationCanceledException)
        {
            return false;
        }
        catch (Exception)
        {
            lock (_stateSync)
            {
                _ = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
            }

            return false;
        }
    }

    /// <summary>Backward-compatible overload refreshing channel read cursors with cancellation token.</summary>
    public Task<bool> RefreshChannelReadCursorsAsync(
        string channelId,
        CancellationToken cancellationToken) =>
        RefreshChannelReadCursorsAsync(channelId, expectedSwitchGeneration: null, cancellationToken);

    /// <summary>
    /// Fetches a user's avatar bytes using the active bearer join token and a bounded
    /// session-scoped ETag cache. Cleared automatically on disconnect/token swap.
    /// </summary>
    public async Task<byte[]?> LoadUserAvatarBytesAsync(
        string userId,
        string? knownETag = null,
        CancellationToken cancellationToken = default)
    {
        string? trimmedUser = ReadReceiptPolicy.NonEmptyTrimmed(userId);
        if (trimmedUser is null)
        {
            return null;
        }

        SessionScopeSnapshot scope;
        string cacheKey;
        (byte[] Data, string? ETag)? cached = null;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                return null;
            }

            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
            cacheKey = UserProfileValidation.BuildAvatarCacheKey(scope.ServerKey, scope.Identity, trimmedUser);
            if (_userAvatarCacheByKey.TryGetValue(cacheKey, out var entry))
            {
                cached = entry;
                string? normalizedKnown = ReadReceiptPolicy.NonEmptyTrimmed(knownETag);
                if (normalizedKnown is not null
                    && string.Equals(
                        NormalizeWeakETag(entry.ETag),
                        NormalizeWeakETag(normalizedKnown),
                        StringComparison.OrdinalIgnoreCase))
                {
                    return entry.Data;
                }
            }
        }

        // Only send If-None-Match when cached bytes actually exist locally; otherwise a 304 leaves us with no bytes.
        string? ifNoneMatch = cached?.ETag;
        try
        {
            AttachmentDownloadResult? result = await scope.Client!.DownloadUserAvatarAsync(
                trimmedUser,
                scope.JoinToken!,
                ifNoneMatch: ifNoneMatch,
                cancellationToken: cancellationToken).ConfigureAwait(false);

            lock (_stateSync)
            {
                if (!IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true))
                {
                    return null;
                }

                if (result is null)
                {
                    _userAvatarCacheByKey.Remove(cacheKey);
                    _userAvatarCacheLru.Remove(cacheKey);
                    return null;
                }

                if (result.IsNotModified)
                {
                    return cached?.Data;
                }

                if (result.Data is { Length: > 0 } data)
                {
                    string? storedETag = ReadReceiptPolicy.NonEmptyTrimmed(result.ETag)
                        ?? ReadReceiptPolicy.NonEmptyTrimmed(knownETag);
                    _userAvatarCacheByKey[cacheKey] = (data, storedETag);
                    _userAvatarCacheLru.Remove(cacheKey);
                    _userAvatarCacheLru.AddLast(cacheKey);
                    while (_userAvatarCacheLru.Count > MaxCachedUserAvatars && _userAvatarCacheLru.First is { } oldest)
                    {
                        _userAvatarCacheLru.RemoveFirst();
                        _userAvatarCacheByKey.Remove(oldest.Value);
                    }

                    return data;
                }

                return null;
            }
        }
        catch (OperationCanceledException)
        {
            return null;
        }
        catch (Exception)
        {
            lock (_stateSync)
            {
                if (!IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true))
                {
                    return null;
                }
            }

            return cached?.Data;
        }
    }

    /// <summary>Snapshot of session-scoped cached user profiles keyed by user ID.</summary>
    public IReadOnlyDictionary<string, UserProfile> UserProfilesById
    {
        get
        {
            lock (_stateSync)
            {
                return new Dictionary<string, UserProfile>(_userProfilesById, StringComparer.Ordinal);
            }
        }
    }

    /// <summary>Returns the cached profile for <paramref name="userId"/> if loaded in the active scope.</summary>
    public UserProfile? GetCachedUserProfile(string? userId)
    {
        string? trimmedUser = ReadReceiptPolicy.NonEmptyTrimmed(userId);
        if (trimmedUser is null)
        {
            return null;
        }

        lock (_stateSync)
        {
            return _userProfilesById.TryGetValue(trimmedUser, out UserProfile? profile) ? profile : null;
        }
    }

    /// <summary>
    /// Fetches a user's profile via <c>GET /api/v1/users/{id}/profile</c>, caching strictly within the
    /// active <c>(serverKey, identity, joinToken)</c> scope and discarding stale cross-scope responses.
    /// </summary>
    public async Task<UserProfile?> FetchUserProfileAsync(
        string userId,
        bool forceRefresh = false,
        CancellationToken cancellationToken = default)
    {
        string validatedUser = UserProfileValidation.RequireValidUserId(userId);
        SessionScopeSnapshot scope;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                return null;
            }

            if (!forceRefresh && _userProfilesById.TryGetValue(validatedUser, out UserProfile? cached))
            {
                return cached;
            }

            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
        }

        UserProfile profile = await scope.Client!.GetUserProfileAsync(
            validatedUser,
            scope.JoinToken!,
            cancellationToken).ConfigureAwait(false);

        bool stored = false;
        lock (_stateSync)
        {
            if (IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true))
            {
                _userProfilesById[validatedUser] = profile;
                stored = true;
            }
        }

        if (stored)
        {
            OnPropertyChanged(nameof(UserProfilesById));
        }

        return profile;
    }

    /// <summary>
    /// Validates and updates the authenticated user's own profile (display name and/or bio)
    /// via <c>PATCH /api/v1/users/{id}/profile</c>.
    /// </summary>
    public async Task<UserProfile> UpdateSelfProfileAsync(
        string? displayName,
        string? bio,
        CancellationToken cancellationToken = default)
    {
        string? validatedDisplayName = null;
        if (displayName is not null)
        {
            UserProfileValidationResult nameResult = UserProfileValidation.ValidateDisplayName(displayName);
            if (!nameResult.IsValid)
            {
                throw new UserProfileValidationException(nameResult.Error, nameResult.Message ?? "Invalid display name.");
            }

            validatedDisplayName = nameResult.NormalizedValue;
        }

        string? validatedBio = null;
        if (bio is not null)
        {
            UserProfileValidationResult bioResult = UserProfileValidation.ValidateBio(bio);
            if (!bioResult.IsValid)
            {
                throw new UserProfileValidationException(bioResult.Error, bioResult.Message ?? "Invalid bio.");
            }

            validatedBio = bioResult.NormalizedValue;
        }

        SessionScopeSnapshot scope;
        string selfId;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken) || string.IsNullOrWhiteSpace(GetEffectiveLocalIdentityUnderLock()))
            {
                throw new InvalidOperationException("Join a voice channel on a connected server to edit your profile.");
            }

            selfId = UserProfileValidation.RequireValidUserId(GetEffectiveLocalIdentityUnderLock()!);
            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
        }

        UserProfile updated = await scope.Client!.UpdateUserProfileAsync(
            selfId,
            new UpdateUserProfileRequest(DisplayName: validatedDisplayName, Bio: validatedBio),
            scope.JoinToken!,
            cancellationToken).ConfigureAwait(false);

        bool stored = false;
        lock (_stateSync)
        {
            if (IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true))
            {
                _userProfilesById[selfId] = updated;
                stored = true;
            }
        }

        if (stored)
        {
            OnPropertyChanged(nameof(UserProfilesById));
        }

        return updated;
    }

    /// <summary>
    /// Validates and uploads the authenticated user's own avatar via <c>PUT /api/v1/users/{id}/avatar</c>,
    /// updating both the profile cache and session-scoped avatar byte cache on success.
    /// </summary>
    public async Task<AvatarUploadResponse> UploadSelfAvatarAsync(
        byte[] data,
        string contentType,
        CancellationToken cancellationToken = default)
    {
        UserProfileValidationResult validation = UserProfileValidation.ValidateAvatarUpload(data, contentType);
        if (!validation.IsValid)
        {
            throw new UserProfileValidationException(validation.Error, validation.Message ?? "Invalid avatar upload.");
        }

        SessionScopeSnapshot scope;
        string selfId;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken) || string.IsNullOrWhiteSpace(GetEffectiveLocalIdentityUnderLock()))
            {
                throw new InvalidOperationException("Join a voice channel on a connected server to update your avatar.");
            }

            selfId = UserProfileValidation.RequireValidUserId(GetEffectiveLocalIdentityUnderLock()!);
            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
        }

        AvatarUploadResponse uploaded = await scope.Client!.UploadUserAvatarAsync(
            selfId,
            data,
            validation.NormalizedValue,
            scope.JoinToken!,
            cancellationToken).ConfigureAwait(false);

        bool stored = false;
        lock (_stateSync)
        {
            if (IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true))
            {
                UserProfile existing = _userProfilesById.TryGetValue(selfId, out UserProfile? current)
                    ? current
                    : new UserProfile(UserId: selfId);
                _userProfilesById[selfId] = existing with
                {
                    HasAvatar = true,
                    AvatarETag = uploaded.ETag,
                    AvatarMimeType = uploaded.ContentType,
                    AvatarSizeBytes = uploaded.SizeBytes,
                    UpdatedAt = uploaded.UpdatedAt,
                };

                string cacheKey = UserProfileValidation.BuildAvatarCacheKey(scope.ServerKey, scope.Identity, selfId);
                byte[] copy = new byte[data.Length];
                Buffer.BlockCopy(data, 0, copy, 0, data.Length);
                _userAvatarCacheByKey[cacheKey] = (copy, uploaded.ETag);
                _userAvatarCacheLru.Remove(cacheKey);
                _userAvatarCacheLru.AddLast(cacheKey);
                while (_userAvatarCacheLru.Count > MaxCachedUserAvatars && _userAvatarCacheLru.First is { } oldest)
                {
                    _userAvatarCacheLru.RemoveFirst();
                    _userAvatarCacheByKey.Remove(oldest.Value);
                }

                stored = true;
            }
        }

        if (stored)
        {
            OnPropertyChanged(nameof(UserProfilesById));
        }

        return uploaded;
    }

    /// <summary>
    /// Deletes the authenticated user's own avatar via <c>DELETE /api/v1/users/{id}/avatar</c>
    /// and evicts cached avatar bytes for self.
    /// </summary>
    public async Task DeleteSelfAvatarAsync(CancellationToken cancellationToken = default)
    {
        SessionScopeSnapshot scope;
        string selfId;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken) || string.IsNullOrWhiteSpace(GetEffectiveLocalIdentityUnderLock()))
            {
                throw new InvalidOperationException("Join a voice channel on a connected server to remove your avatar.");
            }

            selfId = UserProfileValidation.RequireValidUserId(GetEffectiveLocalIdentityUnderLock()!);
            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
        }

        await scope.Client!.DeleteUserAvatarAsync(selfId, scope.JoinToken!, cancellationToken)
            .ConfigureAwait(false);

        bool stored = false;
        lock (_stateSync)
        {
            if (IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true))
            {
                if (_userProfilesById.TryGetValue(selfId, out UserProfile? existing))
                {
                    _userProfilesById[selfId] = existing with
                    {
                        HasAvatar = false,
                        AvatarETag = null,
                        AvatarMimeType = null,
                        AvatarSizeBytes = null,
                    };
                }

                string cacheKey = UserProfileValidation.BuildAvatarCacheKey(scope.ServerKey, scope.Identity, selfId);
                _userAvatarCacheByKey.Remove(cacheKey);
                _userAvatarCacheLru.Remove(cacheKey);
                stored = true;
            }
        }

        if (stored)
        {
            OnPropertyChanged(nameof(UserProfilesById));
        }
    }

    /// <summary>
    /// Resets a target user's bio via <c>DELETE /api/v1/admin/users/{id}/bio</c> using an explicit
    /// memory-only moderator/admin bearer token. Never falls back to the caller's regular join JWT.
    /// </summary>
    public async Task<AdminResetUserBioResponse> AdminResetUserBioAsync(
        string targetUserId,
        string? reason,
        string adminBearerToken,
        CancellationToken cancellationToken = default)
    {
        string validatedTarget = UserProfileValidation.RequireValidUserId(targetUserId);
        string trimmedToken = (adminBearerToken ?? string.Empty).Trim();
        if (trimmedToken.Length == 0)
        {
            throw new MumboApiException(
                System.Net.HttpStatusCode.Unauthorized,
                "unauthorized",
                "Moderator or admin bearer token is required.");
        }

        SessionScopeSnapshot scope;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null)
            {
                throw new InvalidOperationException("Connect to a server before resetting a user bio.");
            }

            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
        }

        try
        {
            AdminResetUserBioResponse response = await scope.Client!.AdminResetUserBioAsync(
                validatedTarget,
                reason,
                trimmedToken,
                cancellationToken).ConfigureAwait(false);

            bool stored = false;
            lock (_stateSync)
            {
                if (IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: false))
                {
                    _userProfilesById[validatedTarget] = response.Profile;
                    stored = true;
                }
            }

            if (stored)
            {
                OnPropertyChanged(nameof(UserProfilesById));
            }

            return response;
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            string redacted = UserProfileValidation.RedactSecrets(ex.Message, trimmedToken);
            if (ex is MumboApiException apiEx)
            {
                throw new MumboApiException(apiEx.StatusCode, apiEx.ErrorCode, redacted);
            }

            throw new InvalidOperationException(redacted);
        }
    }

    private static string? NormalizeWeakETag(string? etag)
    {
        string? trimmed = ReadReceiptPolicy.NonEmptyTrimmed(etag);
        if (trimmed is null)
        {
            return null;
        }

        if (trimmed.StartsWith("W/", StringComparison.OrdinalIgnoreCase))
        {
            trimmed = trimmed[2..].Trim();
        }

        return trimmed.Trim('"');
    }

    /// <summary>Loads DM history and optional <c>self_cursor</c>/<c>peer_cursor</c> with strict scope guard.</summary>
    public async Task<bool> LoadDirectMessagesAsync(
        string peerIdentity,
        string? before = null,
        int limit = 50,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity))
        {
            return false;
        }

        string trimmedPeer = peerIdentity.Trim();
        SessionScopeSnapshot scope;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                return false;
            }

            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
        }

        try
        {
            DirectMessageListResponse response = await scope.Client!.ListDirectMessagesAsync(
                trimmedPeer, scope.JoinToken!, before, limit, cancellationToken).ConfigureAwait(false);
            bool accepted;
            bool readChanged = false;
            bool dmChanged = false;
            lock (_stateSync)
            {
                accepted = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
                if (accepted)
                {
                    foreach (MessageDto dto in response.Messages.Reverse())
                    {
                        ChatMessage mapped = MapMessageDtoToChatMessage(dto, trimmedPeer) with
                        {
                            MentionAll = false,
                            IsDirectMessage = true,
                        };
                        if (UpsertDirectMessageUnderLock(trimmedPeer, mapped))
                        {
                            dmChanged = true;
                        }
                    }

                    readChanged = ApplyDirectCursorUpdateUnderLock(
                        trimmedPeer,
                        response.SelfCursor,
                        response.PeerCursor,
                        scope.EventSequence);
                    SyncDirectConversationUnreadUnderLock(trimmedPeer, _directUnreadCountsByPeer.GetValueOrDefault(trimmedPeer, 0));
                }
            }

            if (accepted && dmChanged)
            {
                OnPropertyChanged("ChatMessages");
            }

            if (accepted && readChanged)
            {
                OnPropertyChanged("ReadReceipts");
                OnPropertyChanged("DirectConversations");
            }

            return accepted;
        }
        catch (OperationCanceledException)
        {
            return false;
        }
        catch (Exception)
        {
            lock (_stateSync)
            {
                _ = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
            }

            return false;
        }
    }

    /// <summary>Loads the caller's DM inbox with 4-field scope guard and in-flight mutation-generation merge protection.</summary>
    public async Task<bool> LoadDirectConversationsAsync(
        int? limit = null,
        CancellationToken cancellationToken = default)
    {
        SessionScopeSnapshot scope;
        ulong capturedMutationGen;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                return false;
            }

            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
            capturedMutationGen = _directConversationsMutationGeneration;
        }

        try
        {
            DirectConversationListResponse response = await scope.Client!.ListDirectConversationsAsync(
                scope.JoinToken!, limit, cancellationToken).ConfigureAwait(false);
            bool accepted;
            bool changed = false;
            lock (_stateSync)
            {
                // Merge guard: never overwrite newer live SSE or optimistic DM state received while GET was in flight.
                accepted = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true)
                    && _directConversationsMutationGeneration == capturedMutationGen;
                if (accepted)
                {
                    _directConversations.Clear();
                    foreach (DirectConversation conv in response.Conversations)
                    {
                        string peer = conv.PeerIdentity?.Trim() ?? string.Empty;
                        if (peer.Length == 0)
                        {
                            continue;
                        }

                        int unread = Math.Max(0, conv.UnreadCount);
                        if (string.Equals(_focusedDirectPeerIdentity, peer, StringComparison.Ordinal))
                        {
                            unread = 0;
                        }

                        _directUnreadCountsByPeer[peer] = unread;
                        _directConversations.Add(conv with { PeerIdentity = peer, UnreadCount = unread });
                    }

                    SortDirectConversationsUnderLock();
                    changed = true;
                }
            }

            if (accepted && changed)
            {
                OnPropertyChanged("DirectConversations");
                OnPropertyChanged("ReadReceipts");
            }

            return accepted;
        }
        catch (OperationCanceledException)
        {
            return false;
        }
        catch (Exception)
        {
            lock (_stateSync)
            {
                _ = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
            }

            return false;
        }
    }

    /// <summary>Opens a 1:1 DM thread and clears its local unread count while keeping voice connected.</summary>
    public void OpenDirectConversation(string peerIdentity)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity))
        {
            return;
        }

        string trimmedPeer = peerIdentity.Trim();
        bool changed = false;
        lock (_stateSync)
        {
            _focusedDirectPeerIdentity = trimmedPeer;
            if (_directUnreadCountsByPeer.TryGetValue(trimmedPeer, out int prev) && prev != 0)
            {
                _directUnreadCountsByPeer[trimmedPeer] = 0;
                changed = true;
            }

            if (SyncDirectConversationUnreadUnderLock(trimmedPeer, 0))
            {
                changed = true;
            }
        }

        OnPropertyChanged("FocusedDirectPeerIdentity");
        OnPropertyChanged("ChatMessages");
        if (changed)
        {
            OnPropertyChanged("DirectConversations");
            OnPropertyChanged("ReadReceipts");
        }
    }

    /// <summary>Exits DM view back to channel chat while keeping the LiveKit voice room connected.</summary>
    public void CloseDirectConversation()
    {
        bool hadFocus;
        lock (_stateSync)
        {
            hadFocus = _focusedDirectPeerIdentity is not null;
            _focusedDirectPeerIdentity = null;
            if (!string.IsNullOrWhiteSpace(_selectedChannelId))
            {
                _channelMentionUnreadByChannel.Remove(_selectedChannelId.Trim());
            }
        }

        if (hadFocus)
        {
            OnPropertyChanged("FocusedDirectPeerIdentity");
            OnPropertyChanged("ChatMessages");
            OnPropertyChanged("ReadReceipts");
        }
    }

    /// <summary>
    /// Sends a 1:1 direct message (<c>POST /api/v1/direct-messages/{identity}</c>).
    /// Always forces <c>mention_all: false</c>, enforces 4-field scope guards, and never logs DM content or peer identity.
    /// </summary>
    public async Task<bool> SendDirectMessageAsync(
        string peerIdentity,
        string body,
        IReadOnlyList<string>? attachmentIds = null,
        IReadOnlyList<string>? mentionIdentities = null,
        CancellationToken cancellationToken = default,
        string? replyToId = null)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity))
        {
            return false;
        }

        string trimmedPeer = peerIdentity.Trim();
        string trimmedBody = (body ?? string.Empty).Trim();
        var validatedIds = new List<string>();
        if (attachmentIds is not null)
        {
            if (attachmentIds.Count > AttachmentUploadLimits.MaxAttachmentsPerMessage)
            {
                PushToast("Too many attachments", $"A message can include at most {AttachmentUploadLimits.MaxAttachmentsPerMessage} images.", ToastSeverity.Warning);
                return false;
            }

            foreach (string id in attachmentIds)
            {
                if (!AttachmentUploadLimits.IsValidAttachmentId(id))
                {
                    PushToast("Invalid attachment", "One or more attachment IDs are invalid.", ToastSeverity.Error);
                    return false;
                }

                validatedIds.Add(id);
            }
        }

        if (trimmedBody.Length == 0 && validatedIds.Count == 0)
        {
            return false;
        }

        IReadOnlyList<string>? payloadAttachments = validatedIds.Count > 0 ? validatedIds : null;
        IReadOnlyList<string>? normalizedMentions = MentionTokenizer.NormalizeMentionIdentities(mentionIdentities);
        SessionScopeSnapshot scope;
        string identity;
        string displayName;
        long expectedEpoch;
        bool dmAttachmentTargetMismatch = false;

        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                PushToast("Direct message could not be sent.", "Connect and join a channel first.", ToastSeverity.Warning);
                return false;
            }

            if (HasMismatchedAttachmentTargetUnderLock(
                    validatedIds,
                    AttachmentUploadTarget.ForDirect(trimmedPeer)))
            {
                dmAttachmentTargetMismatch = true;
            }

            expectedEpoch = _chatSessionEpoch;
            identity = GetEffectiveLocalIdentityUnderLock() ?? string.Empty;
            displayName = GetEffectiveLocalDisplayNameUnderLock() ?? identity;
            if (string.IsNullOrWhiteSpace(identity) || string.Equals(identity, trimmedPeer, StringComparison.Ordinal))
            {
                return false;
            }

            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
        }

        if (dmAttachmentTargetMismatch)
        {
            PushToast(
                "Attachment target mismatch",
                "An image was uploaded for a different conversation. Remove and re-attach it.",
                ToastSeverity.Warning);
            return false;
        }

        string clientMsgId = Guid.NewGuid().ToString("D").ToLowerInvariant();
        string? normalizedReplyToId = ReadReceiptPolicy.NonEmptyTrimmed(replyToId);
        var request = new CreateMessageRequest(
            ClientMsgId: clientMsgId,
            Body: trimmedBody,
            Format: "plain",
            SenderIdentity: identity,
            SenderDisplayName: displayName,
            ReplyToId: normalizedReplyToId,
            AttachmentIds: payloadAttachments,
            MentionIdentities: normalizedMentions,
            MentionAll: false);

        try
        {
            MessageMutationResponse response = await scope.Client!.SendDirectMessageAsync(
                trimmedPeer,
                request,
                scope.JoinToken!,
                cancellationToken).ConfigureAwait(false);

            ChatMessage persisted = MapMessageDtoToChatMessage(
                response.Message,
                trimmedPeer,
                fallbackIdentity: identity,
                fallbackDisplayName: displayName,
                fallbackBody: trimmedBody,
                fallbackAttachmentIds: payloadAttachments,
                fallbackClientMsgId: clientMsgId) with
            {
                MentionAll = false,
                IsDirectMessage = true,
            };

            bool accepted;
            lock (_stateSync)
            {
                accepted = _chatSessionEpoch == expectedEpoch
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
                if (accepted)
                {
                    _directConversationsMutationGeneration++;
                    UpsertDirectMessageUnderLock(trimmedPeer, persisted);
                    UpsertDirectConversationSummaryFromMessageUnderLock(
                        trimmedPeer,
                        persisted,
                        peerDisplayName: null,
                        unreadCount: _directUnreadCountsByPeer.GetValueOrDefault(trimmedPeer, 0));
                }
            }

            if (!accepted)
            {
                return false;
            }

            OnPropertyChanged("DirectConversations");
            OnPropertyChanged("ChatMessages");
            return true;
        }
        catch (OperationCanceledException)
        {
            return false;
        }
        catch (Exception ex)
        {
            bool stillCurrent;
            lock (_stateSync)
            {
                stillCurrent = _chatSessionEpoch == expectedEpoch
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
            }

            if (stillCurrent)
            {
                if (AccountAuthCopy.IsDirectMessageAccountRequiredError(ex))
                {
                    DirectMessageRequiresAccount = true;
                    PushToast(
                        AccountAuthCopy.DirectMessageFailureReasonSignInRequired,
                        AccountAuthCopy.DirectMessagesRequireAccount,
                        ToastSeverity.Error,
                        ToastAction.OpenAccountAuth,
                        "Sign In");
                }
                else
                {
                    PushToast("Direct message could not be sent.", "Please try again.", ToastSeverity.Error);
                }
            }

            return false;
        }
    }

    /// <summary>Returns a thread snapshot for <paramref name="peerIdentity"/> filtered of ignored senders.</summary>
    public IReadOnlyList<ChatMessage> GetDirectMessages(string? peerIdentity)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity))
        {
            return [];
        }

        string trimmedPeer = peerIdentity.Trim();
        lock (_stateSync)
        {
            if (!_directMessagesByPeer.TryGetValue(trimmedPeer, out List<ChatMessage>? list) || list.Count == 0)
            {
                return [];
            }

            string? localId = GetEffectiveLocalIdentityUnderLock();
            return list
                .Where(m =>
                    (!string.IsNullOrWhiteSpace(localId) && string.Equals(m.SenderIdentity, localId, StringComparison.Ordinal))
                    || !_ignoredIdentities.Contains(m.SenderIdentity))
                .ToArray();
        }
    }

    /// <summary>Returns a snapshot of DM conversations sorted by recency descending, peer identity ascending.</summary>
    public IReadOnlyList<DirectConversation> GetDirectConversationsSnapshot()
    {
        lock (_stateSync)
        {
            return _directConversations.ToArray();
        }
    }

    /// <summary>Returns the total unread count across non-ignored DM conversations.</summary>
    public int TotalDirectUnreadCount
    {
        get
        {
            lock (_stateSync)
            {
                int total = 0;
                foreach ((string peer, int count) in _directUnreadCountsByPeer)
                {
                    if (count > 0 && !_ignoredIdentities.Contains(peer))
                    {
                        total += count;
                    }
                }

                return total;
            }
        }
    }

    /// <summary>Returns unread <c>@</c> mention count for a channel.</summary>
    public int GetChannelMentionUnreadCount(string? channelId)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            return 0;
        }

        lock (_stateSync)
        {
            return _channelMentionUnreadByChannel.GetValueOrDefault(channelId.Trim(), 0);
        }
    }

    /// <summary>Returns a snapshot of per-channel unread <c>@</c> mention counts for sidebar badges.</summary>
    public IReadOnlyDictionary<string, int> GetChannelMentionUnreadCountsSnapshot()
    {
        lock (_stateSync)
        {
            return new Dictionary<string, int>(_channelMentionUnreadByChannel, StringComparer.Ordinal);
        }
    }

    /// <summary>Replaces the set of ignored user identities used to suppress mention badges, DM unread counts, and toasts.</summary>
    public void SetIgnoredIdentities(IEnumerable<string>? identities)
    {
        bool changed = false;
        lock (_stateSync)
        {
            _ignoredIdentities.Clear();
            if (identities is not null)
            {
                foreach (string id in identities)
                {
                    string? trimmed = ReadReceiptPolicy.NonEmptyTrimmed(id);
                    if (trimmed is not null)
                    {
                        _ignoredIdentities.Add(trimmed);
                    }
                }
            }

            changed = true;
        }

        if (changed)
        {
            OnPropertyChanged("DirectConversations");
            OnPropertyChanged("ReadReceipts");
            OnPropertyChanged("ChatMessages");
        }
    }

    /// <summary>Returns a thread-safe snapshot of currently ignored user identities.</summary>
    public IReadOnlySet<string> GetIgnoredIdentitiesSnapshot()
    {
        lock (_stateSync)
        {
            return new HashSet<string>(_ignoredIdentities, StringComparer.Ordinal);
        }
    }

    /// <summary>
    /// Returns an opaque scope key for the active `(server, identity, join token)` tuple
    /// so UI callers detect direct token swaps without exposing the raw bearer token.
    /// Returns <see langword="null"/> when no active join token is present.
    /// </summary>
    public string? GetDirectInboxScopeKey()
    {
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                return null;
            }

            string server = _apiClient.BaseUri.AbsoluteUri;
            string identity = GetEffectiveLocalIdentityUnderLock() ?? string.Empty;
            byte[] tokenHash = System.Security.Cryptography.SHA256.HashData(
                System.Text.Encoding.UTF8.GetBytes(_activeJoinToken));
            string digest = Convert.ToHexString(tokenHash.AsSpan(0, 8));
            return $"{server}|{identity}|{_sessionScopeGeneration}|{digest}";
        }
    }

    /// <summary>Returns whether <paramref name="identity"/> is currently ignored locally.</summary>
    public bool IsIdentityIgnored(string? identity)
    {
        string? trimmed = ReadReceiptPolicy.NonEmptyTrimmed(identity);
        if (trimmed is null)
        {
            return false;
        }

        lock (_stateSync)
        {
            return _ignoredIdentities.Contains(trimmed);
        }
    }

    private bool UpsertDirectMessageUnderLock(string peerIdentity, ChatMessage message)
    {
        if (!_directMessagesByPeer.TryGetValue(peerIdentity, out List<ChatMessage>? list))
        {
            list = [];
            _directMessagesByPeer[peerIdentity] = list;
        }

        for (int i = 0; i < list.Count; i++)
        {
            ChatMessage existing = list[i];
            bool sameId = !string.IsNullOrEmpty(existing.Id)
                && !string.IsNullOrEmpty(message.Id)
                && string.Equals(existing.Id, message.Id, StringComparison.Ordinal);
            bool sameClientId = !string.IsNullOrEmpty(existing.ClientMsgId)
                && !string.IsNullOrEmpty(message.ClientMsgId)
                && string.Equals(existing.ClientMsgId, message.ClientMsgId, StringComparison.OrdinalIgnoreCase);
            if (sameId || sameClientId)
            {
                ChatMessage merged = MergeChatMessage(existing, message);
                if (ChatMessagesEqual(existing, merged))
                {
                    return false;
                }

                list[i] = merged;
                _chatMessagesRevision++;
                return true;
            }
        }

        list.Add(message);
        list.Sort(static (lhs, rhs) =>
        {
            if (lhs.Seq is long ls && rhs.Seq is long rs && ls != rs)
            {
                return ls.CompareTo(rs);
            }

            int timeCmp = lhs.SentAt.CompareTo(rhs.SentAt);
            return timeCmp != 0
                ? timeCmp
                : string.Compare(lhs.Id, rhs.Id, StringComparison.Ordinal);
        });
        _chatMessagesRevision++;
        return true;
    }

    private bool UpdateDirectConversationPreviewIfLatestUnderLock(string peerIdentity, ChatMessage updatedMessage)
    {
        int idx = _directConversations.FindIndex(c => string.Equals(c.PeerIdentity, peerIdentity, StringComparison.Ordinal));
        if (idx < 0)
        {
            return false;
        }

        DirectConversation existing = _directConversations[idx];
        if (!string.Equals(existing.LastMessageId, updatedMessage.Id, StringComparison.Ordinal))
        {
            return false;
        }

        string preview = DirectMessageFormatter.BuildServerPreview(updatedMessage.Body, updatedMessage.AttachmentIds?.Count ?? 0);
        if (string.Equals(existing.LastMessagePreview, preview, StringComparison.Ordinal))
        {
            return false;
        }

        _directConversations[idx] = existing with { LastMessagePreview = preview };
        _directConversationsMutationGeneration++;
        return true;
    }

    private bool RestoreChatMessageSnapshotUnderLock(
        string channelId,
        ChatMessage optimisticSnapshot,
        ChatMessage previousSnapshot)
    {
        if (!_chatMessagesByChannel.TryGetValue(channelId, out List<ChatMessage>? list))
        {
            return false;
        }

        int idx = list.FindIndex(m => string.Equals(m.Id, previousSnapshot.Id, StringComparison.Ordinal));
        if (idx < 0 || !ChatMessagesEqual(list[idx], optimisticSnapshot))
        {
            return false;
        }

        list[idx] = previousSnapshot;
        _chatMessagesRevision++;
        return true;
    }

    private bool RestoreDirectMessageSnapshotUnderLock(
        string peerIdentity,
        ChatMessage optimisticSnapshot,
        ChatMessage previousSnapshot)
    {
        if (!_directMessagesByPeer.TryGetValue(peerIdentity, out List<ChatMessage>? list))
        {
            return false;
        }

        int idx = list.FindIndex(m => string.Equals(m.Id, previousSnapshot.Id, StringComparison.Ordinal));
        if (idx < 0 || !ChatMessagesEqual(list[idx], optimisticSnapshot))
        {
            return false;
        }

        list[idx] = previousSnapshot;
        _chatMessagesRevision++;
        return true;
    }

    private static string FormatEditErrorMessage(Exception ex, bool isDirect)
    {
        if (ex is MumboApiException apiEx)
        {
            if (apiEx.StatusCode == HttpStatusCode.Forbidden)
            {
                return "You can only edit your own messages.";
            }

            if (apiEx.StatusCode == HttpStatusCode.NotFound)
            {
                return "This message no longer exists.";
            }

            if (apiEx.StatusCode == HttpStatusCode.Conflict
                || string.Equals(apiEx.ErrorCode, "message_deleted", StringComparison.OrdinalIgnoreCase))
            {
                return "Deleted messages cannot be edited.";
            }

            if (apiEx.StatusCode == HttpStatusCode.RequestEntityTooLarge
                || string.Equals(apiEx.ErrorCode, "message_too_large", StringComparison.OrdinalIgnoreCase))
            {
                return $"Message exceeds {AttachmentUploadLimits.MaxMessageBodyBytes} UTF-8 bytes.";
            }

            if (apiEx.StatusCode == HttpStatusCode.TooManyRequests)
            {
                return "Too many edit requests. Please wait a moment and try again.";
            }
        }

        return isDirect ? "Please try again." : ex.Message;
    }

    /// <summary>
    /// Edits an existing channel message authored by the local user
    /// (<c>PATCH /api/v1/channels/{id}/messages/{messageId}</c>).
    /// Performs an optimistic update (keeping previous <c>EditedAt</c> until server confirms),
    /// skips unchanged edits with zero HTTP calls, and rolls back the exact previous snapshot on failure.
    /// </summary>
    public async Task<bool> EditChannelMessageAsync(
        string channelId,
        string messageId,
        string body,
        IReadOnlyList<string>? mentionIdentities = null,
        bool? mentionAll = null,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId) || string.IsNullOrWhiteSpace(messageId))
        {
            return false;
        }

        string trimmedChannelId = channelId.Trim();
        string trimmedMessageId = messageId.Trim();
        string trimmedBody = (body ?? string.Empty).Trim();

        if (Encoding.UTF8.GetByteCount(trimmedBody) > AttachmentUploadLimits.MaxMessageBodyBytes)
        {
            PushToast(
                "Message too large",
                $"Message exceeds {AttachmentUploadLimits.MaxMessageBodyBytes} UTF-8 bytes.",
                ToastSeverity.Error);
            return false;
        }

        IReadOnlyList<string>? requestMentions = mentionIdentities is null
            ? null
            : (MentionTokenizer.NormalizeMentionIdentities(mentionIdentities) ?? Array.Empty<string>());

        SessionScopeSnapshot scope;
        string localIdentity;
        long expectedEpoch;
        long expectedChannelGeneration;
        ChatMessage previousSnapshot;
        ChatMessage optimisticSnapshot;
        SynchronizationContext? uiContext = SynchronizationContext.Current;

        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                PushToast("Edit failed", "Connect and join a channel first.", ToastSeverity.Warning);
                return false;
            }

            localIdentity = GetEffectiveLocalIdentityUnderLock() ?? string.Empty;
            if (localIdentity.Length == 0)
            {
                return false;
            }

            if (!_chatMessagesByChannel.TryGetValue(trimmedChannelId, out List<ChatMessage>? list))
            {
                return false;
            }

            int idx = list.FindIndex(m => string.Equals(m.Id, trimmedMessageId, StringComparison.Ordinal));
            if (idx < 0)
            {
                return false;
            }

            previousSnapshot = list[idx];
            if (previousSnapshot.IsSystem
                || previousSnapshot.DeletedAt is not null
                || !ComposerQuickEditResolver.IsServerConfirmed(previousSnapshot)
                || !string.Equals(previousSnapshot.SenderIdentity?.Trim(), localIdentity, StringComparison.Ordinal))
            {
                PushToast("Edit unavailable", "You can only edit your own messages.", ToastSeverity.Warning);
                return false;
            }

            bool mentionsUnchanged = requestMentions is null
                || ComposerQuickEditResolver.MentionsEqual(previousSnapshot.MentionIdentities, requestMentions);
            bool mentionAllUnchanged = mentionAll is null || mentionAll.Value == previousSnapshot.MentionAll;
            if (ComposerQuickEditResolver.IsNoOpEdit(previousSnapshot, trimmedBody)
                && mentionsUnchanged
                && mentionAllUnchanged)
            {
                return true;
            }

            if (trimmedBody.Length == 0 && (previousSnapshot.AttachmentIds is null || previousSnapshot.AttachmentIds.Count == 0))
            {
                PushToast("Cannot save empty edit", "Message text cannot be empty unless it has attachments.", ToastSeverity.Warning);
                return false;
            }

            expectedEpoch = _chatSessionEpoch;
            _chatHistoryGenerationByChannel.TryGetValue(trimmedChannelId, out expectedChannelGeneration);
            scope = CaptureSessionScopeUnderLock(_activeJoinToken);

            IReadOnlyList<string>? nextMentions = requestMentions is null
                ? previousSnapshot.MentionIdentities
                : (requestMentions.Count == 0 ? null : requestMentions);
            bool nextMentionAll = mentionAll ?? previousSnapshot.MentionAll;
            optimisticSnapshot = previousSnapshot with
            {
                Body = trimmedBody,
                MentionIdentities = nextMentions,
                MentionAll = nextMentionAll,
            };
            list[idx] = optimisticSnapshot;
            _chatMessagesRevision++;
        }

        DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));

        try
        {
            var request = new UpdateMessageRequest(
                Body: trimmedBody,
                Format: "plain",
                MentionIdentities: requestMentions,
                MentionAll: mentionAll);

            MessageMutationResponse response = await scope.Client!.UpdateChannelMessageAsync(
                trimmedChannelId,
                trimmedMessageId,
                request,
                scope.JoinToken!,
                cancellationToken).ConfigureAwait(false);

            ChatMessage persisted = MapMessageDtoToChatMessage(
                response.Message,
                trimmedChannelId,
                fallbackIdentity: localIdentity,
                fallbackDisplayName: previousSnapshot.SenderDisplayName,
                fallbackBody: trimmedBody,
                fallbackAttachmentIds: previousSnapshot.AttachmentIds,
                fallbackClientMsgId: previousSnapshot.ClientMsgId);

            bool accepted;
            bool changed = false;
            lock (_stateSync)
            {
                accepted = IsChatSessionCurrentUnderLock(
                        trimmedChannelId, expectedEpoch, expectedChannelGeneration, scope.Client!)
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true)
                    && string.Equals(GetEffectiveLocalIdentityUnderLock(), localIdentity, StringComparison.Ordinal);
                if (accepted)
                {
                    changed = UpsertChatMessageUnderLock(persisted);
                }
            }

            if (!accepted)
            {
                return false;
            }

            if (changed)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            return true;
        }
        catch (OperationCanceledException)
        {
            bool rolledBack;
            lock (_stateSync)
            {
                rolledBack = IsChatSessionCurrentUnderLock(
                        trimmedChannelId, expectedEpoch, expectedChannelGeneration, scope.Client!)
                    && RestoreChatMessageSnapshotUnderLock(trimmedChannelId, optimisticSnapshot, previousSnapshot);
            }

            if (rolledBack)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            return false;
        }
        catch (Exception ex)
        {
            bool isCurrent;
            bool rolledBack = false;
            lock (_stateSync)
            {
                isCurrent = IsChatSessionCurrentUnderLock(
                        trimmedChannelId, expectedEpoch, expectedChannelGeneration, scope.Client!)
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
                if (isCurrent)
                {
                    rolledBack = RestoreChatMessageSnapshotUnderLock(trimmedChannelId, optimisticSnapshot, previousSnapshot);
                }
            }

            if (rolledBack)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            if (isCurrent)
            {
                PushToast("Edit failed", FormatEditErrorMessage(ex, isDirect: false), ToastSeverity.Error);
            }

            return false;
        }
    }

    /// <summary>
    /// Edits an existing 1:1 direct message authored by the local user
    /// (<c>PATCH /api/v1/direct-messages/{identity}/messages/{messageId}</c>).
    /// Never sends <c>mention_all: true</c>, skips unchanged edits with zero HTTP calls,
    /// rolls back the exact previous snapshot on failure, and never logs DM content or peer identity.
    /// </summary>
    public async Task<bool> EditDirectMessageAsync(
        string peerIdentity,
        string messageId,
        string body,
        IReadOnlyList<string>? mentionIdentities = null,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity) || string.IsNullOrWhiteSpace(messageId))
        {
            return false;
        }

        string trimmedPeer = peerIdentity.Trim();
        string trimmedMessageId = messageId.Trim();
        string trimmedBody = (body ?? string.Empty).Trim();

        if (Encoding.UTF8.GetByteCount(trimmedBody) > AttachmentUploadLimits.MaxMessageBodyBytes)
        {
            PushToast(
                "Message too large",
                $"Message exceeds {AttachmentUploadLimits.MaxMessageBodyBytes} UTF-8 bytes.",
                ToastSeverity.Error);
            return false;
        }

        IReadOnlyList<string>? requestMentions = mentionIdentities is null
            ? null
            : (MentionTokenizer.NormalizeMentionIdentities(mentionIdentities) ?? Array.Empty<string>());

        SessionScopeSnapshot scope;
        string localIdentity;
        long expectedEpoch;
        ChatMessage previousSnapshot;
        ChatMessage optimisticSnapshot;
        SynchronizationContext? uiContext = SynchronizationContext.Current;

        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                PushToast("Direct message edit failed", "Connect and join a channel first.", ToastSeverity.Warning);
                return false;
            }

            localIdentity = GetEffectiveLocalIdentityUnderLock() ?? string.Empty;
            if (localIdentity.Length == 0 || string.Equals(localIdentity, trimmedPeer, StringComparison.Ordinal))
            {
                return false;
            }

            if (!_directMessagesByPeer.TryGetValue(trimmedPeer, out List<ChatMessage>? list))
            {
                return false;
            }

            int idx = list.FindIndex(m => string.Equals(m.Id, trimmedMessageId, StringComparison.Ordinal));
            if (idx < 0)
            {
                return false;
            }

            previousSnapshot = list[idx];
            if (previousSnapshot.IsSystem
                || previousSnapshot.DeletedAt is not null
                || !ComposerQuickEditResolver.IsServerConfirmed(previousSnapshot)
                || !string.Equals(previousSnapshot.SenderIdentity?.Trim(), localIdentity, StringComparison.Ordinal))
            {
                PushToast("Edit unavailable", "You can only edit your own messages.", ToastSeverity.Warning);
                return false;
            }

            bool mentionsUnchanged = requestMentions is null
                || ComposerQuickEditResolver.MentionsEqual(previousSnapshot.MentionIdentities, requestMentions);
            if (ComposerQuickEditResolver.IsNoOpEdit(previousSnapshot, trimmedBody) && mentionsUnchanged)
            {
                return true;
            }

            if (trimmedBody.Length == 0 && (previousSnapshot.AttachmentIds is null || previousSnapshot.AttachmentIds.Count == 0))
            {
                PushToast("Cannot save empty edit", "Message text cannot be empty unless it has attachments.", ToastSeverity.Warning);
                return false;
            }

            expectedEpoch = _chatSessionEpoch;
            scope = CaptureSessionScopeUnderLock(_activeJoinToken);

            IReadOnlyList<string>? nextMentions = requestMentions is null
                ? previousSnapshot.MentionIdentities
                : (requestMentions.Count == 0 ? null : requestMentions);
            optimisticSnapshot = previousSnapshot with
            {
                Body = trimmedBody,
                MentionIdentities = nextMentions,
                MentionAll = false,
                IsDirectMessage = true,
            };
            list[idx] = optimisticSnapshot;
            _chatMessagesRevision++;
        }

        DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));

        try
        {
            var request = new UpdateMessageRequest(
                Body: trimmedBody,
                Format: "plain",
                MentionIdentities: requestMentions,
                MentionAll: null);

            MessageMutationResponse response = await scope.Client!.UpdateDirectMessageAsync(
                trimmedPeer,
                trimmedMessageId,
                request,
                scope.JoinToken!,
                cancellationToken).ConfigureAwait(false);

            ChatMessage persisted = MapMessageDtoToChatMessage(
                response.Message,
                trimmedPeer,
                fallbackIdentity: localIdentity,
                fallbackDisplayName: previousSnapshot.SenderDisplayName,
                fallbackBody: trimmedBody,
                fallbackAttachmentIds: previousSnapshot.AttachmentIds,
                fallbackClientMsgId: previousSnapshot.ClientMsgId) with
            {
                MentionAll = false,
                IsDirectMessage = true,
            };

            bool accepted;
            bool changed = false;
            bool summaryChanged = false;
            lock (_stateSync)
            {
                accepted = _chatSessionEpoch == expectedEpoch
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true)
                    && string.Equals(GetEffectiveLocalIdentityUnderLock(), localIdentity, StringComparison.Ordinal);
                if (accepted)
                {
                    changed = UpsertDirectMessageUnderLock(trimmedPeer, persisted);
                    summaryChanged = UpdateDirectConversationPreviewIfLatestUnderLock(trimmedPeer, persisted);
                }
            }

            if (!accepted)
            {
                return false;
            }

            if (summaryChanged)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("DirectConversations"));
            }

            if (changed)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            return true;
        }
        catch (OperationCanceledException)
        {
            bool rolledBack;
            lock (_stateSync)
            {
                rolledBack = _chatSessionEpoch == expectedEpoch
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true)
                    && RestoreDirectMessageSnapshotUnderLock(trimmedPeer, optimisticSnapshot, previousSnapshot);
            }

            if (rolledBack)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            return false;
        }
        catch (Exception ex)
        {
            bool isCurrent;
            bool rolledBack = false;
            lock (_stateSync)
            {
                isCurrent = _chatSessionEpoch == expectedEpoch
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
                if (isCurrent)
                {
                    rolledBack = RestoreDirectMessageSnapshotUnderLock(trimmedPeer, optimisticSnapshot, previousSnapshot);
                }
            }

            if (rolledBack)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            if (isCurrent)
            {
                PushToast("Direct message edit failed", FormatEditErrorMessage(ex, isDirect: true), ToastSeverity.Error);
            }

            return false;
        }
    }

    /// <summary>
    /// Deletes a channel message as a tombstone (<c>DELETE /api/v1/channels/{id}/messages/{messageId}</c>)
    /// with optimistic update and exact rollback on failure.
    /// </summary>
    public async Task<bool> DeleteChannelMessageAsync(
        string channelId,
        string messageId,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId) || string.IsNullOrWhiteSpace(messageId))
        {
            return false;
        }

        string trimmedChannelId = channelId.Trim();
        string trimmedMessageId = messageId.Trim();
        SessionScopeSnapshot scope;
        long expectedEpoch;
        long expectedChannelGeneration;
        ChatMessage previousSnapshot;
        ChatMessage optimisticSnapshot;
        SynchronizationContext? uiContext = SynchronizationContext.Current;

        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                PushToast("Delete failed", "Connect and join a channel first.", ToastSeverity.Warning);
                return false;
            }

            if (!_chatMessagesByChannel.TryGetValue(trimmedChannelId, out List<ChatMessage>? list))
            {
                return false;
            }

            int idx = list.FindIndex(m => string.Equals(m.Id, trimmedMessageId, StringComparison.Ordinal));
            if (idx < 0)
            {
                return false;
            }

            previousSnapshot = list[idx];
            if (previousSnapshot.IsSystem || previousSnapshot.DeletedAt is not null || !ComposerQuickEditResolver.IsServerConfirmed(previousSnapshot))
            {
                return false;
            }

            expectedEpoch = _chatSessionEpoch;
            _chatHistoryGenerationByChannel.TryGetValue(trimmedChannelId, out expectedChannelGeneration);
            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
            optimisticSnapshot = previousSnapshot with
            {
                Body = string.Empty,
                AttachmentIds = null,
                MentionIdentities = null,
                MentionAll = false,
                EditedAt = null,
                DeletedAt = DateTimeOffset.UtcNow,
                Reactions = null,
            };
            list[idx] = optimisticSnapshot;
            _chatMessagesRevision++;
        }

        DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));

        try
        {
            MessageDeleteResponse response = await scope.Client!.DeleteChannelMessageAsync(
                trimmedChannelId,
                trimmedMessageId,
                scope.JoinToken!,
                cancellationToken).ConfigureAwait(false);
            ChatMessage persisted = MapMessageDtoToChatMessage(response.Message, trimmedChannelId);

            bool accepted;
            bool changed = false;
            lock (_stateSync)
            {
                accepted = IsChatSessionCurrentUnderLock(
                        trimmedChannelId, expectedEpoch, expectedChannelGeneration, scope.Client!)
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
                if (accepted)
                {
                    changed = UpsertChatMessageUnderLock(persisted);
                }
            }

            if (accepted && changed)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            return accepted;
        }
        catch (Exception ex)
        {
            bool isCurrent;
            bool rolledBack = false;
            lock (_stateSync)
            {
                isCurrent = IsChatSessionCurrentUnderLock(
                        trimmedChannelId, expectedEpoch, expectedChannelGeneration, scope.Client!)
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
                if (isCurrent)
                {
                    rolledBack = RestoreChatMessageSnapshotUnderLock(trimmedChannelId, optimisticSnapshot, previousSnapshot);
                }
            }

            if (rolledBack)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            if (isCurrent && ex is not OperationCanceledException)
            {
                PushToast("Delete failed", ex.Message, ToastSeverity.Error);
            }

            return false;
        }
    }

    /// <summary>
    /// Deletes an author's 1:1 direct message as a tombstone (<c>DELETE /api/v1/direct-messages/{identity}/messages/{messageId}</c>)
    /// with optimistic update and exact rollback on failure.
    /// </summary>
    public async Task<bool> DeleteDirectMessageAsync(
        string peerIdentity,
        string messageId,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity) || string.IsNullOrWhiteSpace(messageId))
        {
            return false;
        }

        string trimmedPeer = peerIdentity.Trim();
        string trimmedMessageId = messageId.Trim();
        SessionScopeSnapshot scope;
        long expectedEpoch;
        ChatMessage previousSnapshot;
        ChatMessage optimisticSnapshot;
        SynchronizationContext? uiContext = SynchronizationContext.Current;

        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                PushToast("Delete failed", "Connect and join a channel first.", ToastSeverity.Warning);
                return false;
            }

            if (!_directMessagesByPeer.TryGetValue(trimmedPeer, out List<ChatMessage>? list))
            {
                return false;
            }

            int idx = list.FindIndex(m => string.Equals(m.Id, trimmedMessageId, StringComparison.Ordinal));
            if (idx < 0)
            {
                return false;
            }

            previousSnapshot = list[idx];
            if (previousSnapshot.IsSystem || previousSnapshot.DeletedAt is not null || !ComposerQuickEditResolver.IsServerConfirmed(previousSnapshot))
            {
                return false;
            }

            expectedEpoch = _chatSessionEpoch;
            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
            optimisticSnapshot = previousSnapshot with
            {
                Body = string.Empty,
                AttachmentIds = null,
                MentionIdentities = null,
                MentionAll = false,
                EditedAt = null,
                DeletedAt = DateTimeOffset.UtcNow,
                Reactions = null,
                IsDirectMessage = true,
            };
            list[idx] = optimisticSnapshot;
            _chatMessagesRevision++;
        }

        DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));

        try
        {
            MessageDeleteResponse response = await scope.Client!.DeleteDirectMessageAsync(
                trimmedPeer,
                trimmedMessageId,
                scope.JoinToken!,
                cancellationToken).ConfigureAwait(false);
            ChatMessage persisted = MapMessageDtoToChatMessage(response.Message, trimmedPeer) with
            {
                MentionAll = false,
                IsDirectMessage = true,
            };

            bool accepted;
            bool changed = false;
            bool summaryChanged = false;
            lock (_stateSync)
            {
                accepted = _chatSessionEpoch == expectedEpoch
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
                if (accepted)
                {
                    changed = UpsertDirectMessageUnderLock(trimmedPeer, persisted);
                    summaryChanged = UpdateDirectConversationPreviewIfLatestUnderLock(trimmedPeer, persisted);
                }
            }

            if (accepted && summaryChanged)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("DirectConversations"));
            }

            if (accepted && changed)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            return accepted;
        }
        catch (Exception ex)
        {
            bool isCurrent;
            bool rolledBack = false;
            lock (_stateSync)
            {
                isCurrent = _chatSessionEpoch == expectedEpoch
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
                if (isCurrent)
                {
                    rolledBack = RestoreDirectMessageSnapshotUnderLock(trimmedPeer, optimisticSnapshot, previousSnapshot);
                }
            }

            if (rolledBack)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            if (isCurrent && ex is not OperationCanceledException)
            {
                PushToast("Delete failed", ex.Message, ToastSeverity.Error);
            }

            return false;
        }
    }

    /// <summary>
    /// Optimistically toggles an emoji reaction on a channel message (<c>PUT</c>/<c>DELETE .../reactions/{emoji}</c>),
    /// reconciling with the authoritative response and rolling back cleanly on failure.
    /// </summary>
    public async Task<bool> ToggleChannelMessageReactionAsync(
        string channelId,
        string messageId,
        string emoji,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId)
            || string.IsNullOrWhiteSpace(messageId)
            || !MessageReactionPolicy.IsValidEmojiInput(emoji, out string normalizedEmoji))
        {
            return false;
        }

        string trimmedChannelId = channelId.Trim();
        string trimmedMessageId = messageId.Trim();
        SessionScopeSnapshot scope;
        long expectedEpoch;
        long expectedChannelGeneration;
        ChatMessage previousSnapshot;
        ChatMessage optimisticSnapshot;
        bool isAdd;
        SynchronizationContext? uiContext = SynchronizationContext.Current;

        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                PushToast("Reaction failed", "Connect and join a channel first.", ToastSeverity.Warning);
                return false;
            }

            if (!_chatMessagesByChannel.TryGetValue(trimmedChannelId, out List<ChatMessage>? list))
            {
                return false;
            }

            int idx = list.FindIndex(m => string.Equals(m.Id, trimmedMessageId, StringComparison.Ordinal));
            if (idx < 0)
            {
                return false;
            }

            previousSnapshot = list[idx];
            if (!MessagePermissionsPolicy.CanReactOrReply(previousSnapshot))
            {
                return false;
            }

            (IReadOnlyList<MessageReactionSummary> nextReactions, bool add, bool limitExceeded) =
                MessageReactionPolicy.ApplyOptimisticToggle(previousSnapshot.Reactions, normalizedEmoji);
            if (limitExceeded)
            {
                PushToast("Reaction limit reached", $"Messages can have at most {MessageReactionPolicy.MaxDistinctEmojis} distinct reactions.", ToastSeverity.Warning);
                return false;
            }

            isAdd = add;
            expectedEpoch = _chatSessionEpoch;
            _chatHistoryGenerationByChannel.TryGetValue(trimmedChannelId, out expectedChannelGeneration);
            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
            optimisticSnapshot = previousSnapshot with { Reactions = nextReactions.Count > 0 ? nextReactions : null };
            list[idx] = optimisticSnapshot;
            _chatMessagesRevision++;
        }

        DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));

        try
        {
            MessageReactionResponse response = isAdd
                ? await scope.Client!.AddChannelMessageReactionAsync(trimmedChannelId, trimmedMessageId, normalizedEmoji, scope.JoinToken!, cancellationToken).ConfigureAwait(false)
                : await scope.Client!.RemoveChannelMessageReactionAsync(trimmedChannelId, trimmedMessageId, normalizedEmoji, scope.JoinToken!, cancellationToken).ConfigureAwait(false);

            bool accepted = false;
            bool changed = false;
            lock (_stateSync)
            {
                accepted = IsChatSessionCurrentUnderLock(
                        trimmedChannelId, expectedEpoch, expectedChannelGeneration, scope.Client!)
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
                if (accepted && _chatMessagesByChannel.TryGetValue(trimmedChannelId, out List<ChatMessage>? list))
                {
                    int idx = list.FindIndex(m => string.Equals(m.Id, trimmedMessageId, StringComparison.Ordinal));
                    if (idx >= 0)
                    {
                        IReadOnlyList<MessageReactionSummary>? serverReactions = response.Reactions is { Count: > 0 } ? response.Reactions : null;
                        if (!MessageReactionPolicy.AreEqual(list[idx].Reactions, serverReactions))
                        {
                            list[idx] = list[idx] with { Reactions = serverReactions };
                            _chatMessagesRevision++;
                            changed = true;
                        }
                    }
                }
            }

            if (accepted && changed)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            return accepted;
        }
        catch (Exception ex)
        {
            bool isCurrent;
            bool rolledBack = false;
            lock (_stateSync)
            {
                isCurrent = IsChatSessionCurrentUnderLock(
                        trimmedChannelId, expectedEpoch, expectedChannelGeneration, scope.Client!)
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
                if (isCurrent)
                {
                    rolledBack = RestoreChatMessageSnapshotUnderLock(trimmedChannelId, optimisticSnapshot, previousSnapshot);
                }
            }

            if (rolledBack)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            if (isCurrent && ex is not OperationCanceledException)
            {
                PushToast("Reaction failed", ex.Message, ToastSeverity.Error);
            }

            return false;
        }
    }

    /// <summary>
    /// Optimistically toggles an emoji reaction on a 1:1 direct message (<c>PUT</c>/<c>DELETE .../reactions/{emoji}</c>),
    /// reconciling with the authoritative response and rolling back cleanly on failure.
    /// </summary>
    public async Task<bool> ToggleDirectMessageReactionAsync(
        string peerIdentity,
        string messageId,
        string emoji,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity)
            || string.IsNullOrWhiteSpace(messageId)
            || !MessageReactionPolicy.IsValidEmojiInput(emoji, out string normalizedEmoji))
        {
            return false;
        }

        string trimmedPeer = peerIdentity.Trim();
        string trimmedMessageId = messageId.Trim();
        SessionScopeSnapshot scope;
        long expectedEpoch;
        ChatMessage previousSnapshot;
        ChatMessage optimisticSnapshot;
        bool isAdd;
        SynchronizationContext? uiContext = SynchronizationContext.Current;

        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                PushToast("Reaction failed", "Connect and join a channel first.", ToastSeverity.Warning);
                return false;
            }

            if (!_directMessagesByPeer.TryGetValue(trimmedPeer, out List<ChatMessage>? list))
            {
                return false;
            }

            int idx = list.FindIndex(m => string.Equals(m.Id, trimmedMessageId, StringComparison.Ordinal));
            if (idx < 0)
            {
                return false;
            }

            previousSnapshot = list[idx];
            if (!MessagePermissionsPolicy.CanReactOrReply(previousSnapshot))
            {
                return false;
            }

            (IReadOnlyList<MessageReactionSummary> nextReactions, bool add, bool limitExceeded) =
                MessageReactionPolicy.ApplyOptimisticToggle(previousSnapshot.Reactions, normalizedEmoji);
            if (limitExceeded)
            {
                PushToast("Reaction limit reached", $"Messages can have at most {MessageReactionPolicy.MaxDistinctEmojis} distinct reactions.", ToastSeverity.Warning);
                return false;
            }

            isAdd = add;
            expectedEpoch = _chatSessionEpoch;
            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
            optimisticSnapshot = previousSnapshot with { Reactions = nextReactions.Count > 0 ? nextReactions : null };
            list[idx] = optimisticSnapshot;
            _chatMessagesRevision++;
        }

        DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));

        try
        {
            MessageReactionResponse response = isAdd
                ? await scope.Client!.AddDirectMessageReactionAsync(trimmedPeer, trimmedMessageId, normalizedEmoji, scope.JoinToken!, cancellationToken).ConfigureAwait(false)
                : await scope.Client!.RemoveDirectMessageReactionAsync(trimmedPeer, trimmedMessageId, normalizedEmoji, scope.JoinToken!, cancellationToken).ConfigureAwait(false);

            bool accepted = false;
            bool changed = false;
            lock (_stateSync)
            {
                accepted = _chatSessionEpoch == expectedEpoch
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
                if (accepted && _directMessagesByPeer.TryGetValue(trimmedPeer, out List<ChatMessage>? list))
                {
                    int idx = list.FindIndex(m => string.Equals(m.Id, trimmedMessageId, StringComparison.Ordinal));
                    if (idx >= 0)
                    {
                        IReadOnlyList<MessageReactionSummary>? serverReactions = response.Reactions is { Count: > 0 } ? response.Reactions : null;
                        if (!MessageReactionPolicy.AreEqual(list[idx].Reactions, serverReactions))
                        {
                            list[idx] = list[idx] with { Reactions = serverReactions };
                            _chatMessagesRevision++;
                            changed = true;
                        }
                    }
                }
            }

            if (accepted && changed)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            return accepted;
        }
        catch (Exception ex)
        {
            bool isCurrent;
            bool rolledBack = false;
            lock (_stateSync)
            {
                isCurrent = _chatSessionEpoch == expectedEpoch
                    && IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
                if (isCurrent)
                {
                    rolledBack = RestoreDirectMessageSnapshotUnderLock(trimmedPeer, optimisticSnapshot, previousSnapshot);
                }
            }

            if (rolledBack)
            {
                DispatchStateUpdate(uiContext, () => OnPropertyChanged("ChatMessages"));
            }

            if (isCurrent && ex is not OperationCanceledException)
            {
                PushToast("Reaction failed", ex.Message, ToastSeverity.Error);
            }

            return false;
        }
    }

    private void UpsertDirectConversationSummaryFromMessageUnderLock(
        string peerIdentity,
        ChatMessage message,
        string? peerDisplayName,
        int unreadCount)
    {
        int idx = _directConversations.FindIndex(c => string.Equals(c.PeerIdentity, peerIdentity, StringComparison.Ordinal));
        string preview = DirectMessageFormatter.BuildServerPreview(message.Body, message.AttachmentIds?.Count ?? 0);
        string isoTime = message.SentAt.ToUniversalTime().ToString("O", System.Globalization.CultureInfo.InvariantCulture);
        long seq = message.Seq is > 0 ? message.Seq.Value : 1;

        if (idx >= 0)
        {
            DirectConversation existing = _directConversations[idx];
            bool isNewer = seq > existing.LastMessageSeq
                || (seq == existing.LastMessageSeq && ReadReceiptPolicy.IsNewerTimestamp(isoTime, existing.LastMessageAt))
                || (existing.LastMessageSeq <= 0);
            _directConversations[idx] = existing with
            {
                PeerDisplayName = ReadReceiptPolicy.NonEmptyTrimmed(peerDisplayName) ?? existing.PeerDisplayName,
                LastMessageId = isNewer ? message.Id : existing.LastMessageId,
                LastMessageSeq = isNewer ? Math.Max(seq, existing.LastMessageSeq) : existing.LastMessageSeq,
                LastMessagePreview = isNewer ? preview : existing.LastMessagePreview,
                LastMessageSenderIdentity = isNewer ? message.SenderIdentity : existing.LastMessageSenderIdentity,
                LastMessageAt = isNewer ? isoTime : existing.LastMessageAt,
                UnreadCount = Math.Max(0, unreadCount),
            };
        }
        else
        {
            _directConversations.Add(new DirectConversation(
                PeerIdentity: peerIdentity,
                LastMessageId: message.Id,
                LastMessageSeq: seq,
                LastMessagePreview: preview,
                LastMessageSenderIdentity: message.SenderIdentity,
                LastMessageAt: isoTime,
                UnreadCount: Math.Max(0, unreadCount),
                PeerDisplayName: ReadReceiptPolicy.NonEmptyTrimmed(peerDisplayName)));
        }

        SortDirectConversationsUnderLock();
    }

    private bool SyncDirectConversationUnreadUnderLock(string peerIdentity, int unreadCount)
    {
        int idx = _directConversations.FindIndex(c => string.Equals(c.PeerIdentity, peerIdentity, StringComparison.Ordinal));
        if (idx < 0)
        {
            return false;
        }

        int clamped = Math.Max(0, unreadCount);
        DirectConversation existing = _directConversations[idx];
        if (existing.UnreadCount == clamped)
        {
            return false;
        }

        _directConversations[idx] = existing with { UnreadCount = clamped };
        return true;
    }

    private void SortDirectConversationsUnderLock()
    {
        _directConversations.Sort(static (lhs, rhs) =>
        {
            DateTimeOffset? lTime = ReadReceiptPolicy.ParseIso8601Timestamp(lhs.LastMessageAt);
            DateTimeOffset? rTime = ReadReceiptPolicy.ParseIso8601Timestamp(rhs.LastMessageAt);
            if (lTime is DateTimeOffset lt && rTime is DateTimeOffset rt && lt != rt)
            {
                return rt.CompareTo(lt);
            }

            if (lhs.LastMessageSeq != rhs.LastMessageSeq)
            {
                return rhs.LastMessageSeq.CompareTo(lhs.LastMessageSeq);
            }

            return string.Compare(lhs.PeerIdentity, rhs.PeerIdentity, StringComparison.Ordinal);
        });
    }

    private static bool IsKnownMessage(List<ChatMessage>? messages, ChatMessage message) =>
        messages is not null && messages.Exists(m =>
            (!string.IsNullOrWhiteSpace(message.Id)
                && string.Equals(m.Id, message.Id, StringComparison.Ordinal))
            || (!string.IsNullOrWhiteSpace(message.ClientMsgId)
                && string.Equals(m.ClientMsgId, message.ClientMsgId, StringComparison.OrdinalIgnoreCase)));

    private MessageAlert? CreateMessageAlertUnderLock(
        ChatMessage message,
        bool isDirectMessage,
        string conversationId,
        MessageAlertContext context)
    {
        if (!MessageAlertPolicy.ShouldAlert(context))
        {
            return null;
        }

        string senderName = string.IsNullOrWhiteSpace(message.SenderDisplayName)
            ? message.SenderIdentity
            : message.SenderDisplayName;
        string? channelName = isDirectMessage
            ? null
            : _channels.FirstOrDefault(c => string.Equals(c.Id, conversationId, StringComparison.Ordinal))?.Name;
        return new MessageAlert(
            new MessageAlertTarget(CurrentServerKeyUnderLock(), isDirectMessage, conversationId),
            MessageAlertPolicy.FormatTitle(senderName, isDirectMessage, message.MentionAll, channelName),
            MessageAlertPolicy.FormatBody(
                message.Body,
                message.AttachmentIds is { Count: > 0 },
                _showMessageTextInAlerts));
    }

    private string CurrentServerKeyUnderLock() =>
        _apiClient?.BaseUri.AbsoluteUri ?? _activeBookmark?.BaseUrl ?? string.Empty;

    /// <summary>
    /// Returns whether <paramref name="target"/> can be opened now: its server is still the connected one
    /// and, for a channel, the channel still exists.
    /// </summary>
    public bool CanOpenAlertTarget(MessageAlertTarget target)
    {
        ArgumentNullException.ThrowIfNull(target);
        lock (_stateSync)
        {
            return !_disposed
                && _apiClient is not null
                && string.Equals(CurrentServerKeyUnderLock(), target.ServerKey, StringComparison.OrdinalIgnoreCase)
                && (target.IsDirectMessage
                    || _channels.Any(c => string.Equals(c.Id, target.ConversationId, StringComparison.Ordinal)));
        }
    }

    private void RaiseMentionNotification(bool isDirectMessage, string? channelId, string? channelName)
    {
        if (isDirectMessage)
        {
            PushToast("Direct message", "New direct message received.", ToastSeverity.Info);
        }
        else
        {
            string label = string.IsNullOrWhiteSpace(channelName) ? "a channel" : $"#{channelName}";
            PushToast("Mentioned", $"You were mentioned in {label}.", ToastSeverity.Info);
        }

        MentionNotificationRaised?.Invoke(
            this,
            new MentionNotificationEventArgs(isDirectMessage, channelId, channelName));
    }

    /// <summary>Refreshes DM read cursor &amp; peer receipt with strict scope guard and zero logging.</summary>
    public async Task<bool> RefreshDirectReadCursorAsync(
        string peerIdentity,
        ulong? expectedSwitchGeneration = null,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity))
        {
            return false;
        }

        string trimmedPeer = peerIdentity.Trim();
        SessionScopeSnapshot scope;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                return false;
            }

            if (expectedSwitchGeneration is ulong expectedGen && _switchGeneration != expectedGen)
            {
                return false;
            }

            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
        }

        try
        {
            DirectReadCursorResponse response = await scope.Client!.GetDirectReadCursorAsync(
                trimmedPeer, scope.JoinToken!, cancellationToken).ConfigureAwait(false);
            bool accepted;
            bool changed = false;
            lock (_stateSync)
            {
                accepted = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true)
                    && (expectedSwitchGeneration is null || _switchGeneration == expectedSwitchGeneration.Value);
                if (accepted)
                {
                    changed = ApplyDirectCursorUpdateUnderLock(
                        trimmedPeer,
                        response.SelfCursor,
                        response.PeerCursor,
                        scope.EventSequence);
                }
            }

            if (accepted && changed)
            {
                OnPropertyChanged("ReadReceipts");
            }

            return accepted;
        }
        catch (OperationCanceledException)
        {
            return false;
        }
        catch (Exception)
        {
            lock (_stateSync)
            {
                _ = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
            }

            return false;
        }
    }

    /// <summary>Backward-compatible overload refreshing DM read cursor with cancellation token.</summary>
    public Task<bool> RefreshDirectReadCursorAsync(
        string peerIdentity,
        CancellationToken cancellationToken) =>
        RefreshDirectReadCursorAsync(peerIdentity, expectedSwitchGeneration: null, cancellationToken);

    /// <summary>
    /// Marks a channel as read up to the newest message that the server knows. Local notices such as
    /// "Joined #channel." and messages that are still being sent have no server sequence number.
    /// </summary>
    public void MarkChannelRead(string channelId)
    {
        ChatMessage? latest = GetChatMessages(channelId).LastOrDefault(m => !m.IsSystem && m.Seq is > 0);
        if (latest is not null)
        {
            MarkChannelMessageRead(channelId, latest.Id, latest.Seq);
        }
    }

    /// <summary>Schedules a debounced (350ms) monotonic channel read-cursor PUT.</summary>
    public void MarkChannelMessageRead(string channelId, string messageId, long? messageSeq = null)
    {
        if (string.IsNullOrWhiteSpace(channelId) || string.IsNullOrWhiteSpace(messageId))
        {
            return;
        }

        string trimmedChannel = channelId.Trim();
        string trimmedMsg = messageId.Trim();
        ulong? seq = messageSeq is > 0 ? (ulong)messageSeq.Value : null;
        SessionScopeSnapshot scope;
        CancellationTokenSource cts;
        TimeSpan delay;

        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                return;
            }

            if (_lastSentChannelCursorByChannel.TryGetValue(trimmedChannel, out string? lastSent)
                && string.Equals(lastSent, trimmedMsg, StringComparison.Ordinal))
            {
                return;
            }

            if (_channelSelfCursorsByChannel.TryGetValue(trimmedChannel, out ReadCursor? existing)
                && !ReadReceiptPolicy.ShouldAdvance(existing.LastReadMessageId, existing.LastReadSeq, trimmedMsg, seq))
            {
                return;
            }

            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
            delay = _readCursorDebounceDelay;

            if (_channelCursorDebounceCts.TryGetValue(trimmedChannel, out CancellationTokenSource? prevCts))
            {
                try
                {
                    prevCts.Cancel();
                }
                catch (ObjectDisposedException)
                {
                }
            }

            cts = new CancellationTokenSource();
            _channelCursorDebounceCts[trimmedChannel] = cts;
        }

        CancellationToken token = cts.Token;
        _ = Task.Run(async () =>
        {
            try
            {
                if (delay > TimeSpan.Zero)
                {
                    await Task.Delay(delay, token).ConfigureAwait(false);
                }

                await FlushChannelReadCursorAsync(trimmedChannel, trimmedMsg, seq, scope, token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
            }
            finally
            {
                lock (_stateSync)
                {
                    if (_channelCursorDebounceCts.TryGetValue(trimmedChannel, out CancellationTokenSource? cur)
                        && ReferenceEquals(cur, cts))
                    {
                        _channelCursorDebounceCts.Remove(trimmedChannel);
                    }
                }

                cts.Dispose();
            }
        });
    }

    private async Task FlushChannelReadCursorAsync(
        string channelId,
        string messageId,
        ulong? seq,
        SessionScopeSnapshot scope,
        CancellationToken cancellationToken)
    {
        lock (_stateSync)
        {
            if (!IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true))
            {
                return;
            }

            if (_lastSentChannelCursorByChannel.TryGetValue(channelId, out string? lastSent)
                && string.Equals(lastSent, messageId, StringComparison.Ordinal))
            {
                return;
            }

            if (_channelSelfCursorsByChannel.TryGetValue(channelId, out ReadCursor? existing)
                && !ReadReceiptPolicy.ShouldAdvance(existing.LastReadMessageId, existing.LastReadSeq, messageId, seq))
            {
                return;
            }
        }

        try
        {
            ReadCursor updated = await scope.Client!.PutChannelReadCursorAsync(
                channelId,
                new SetReadCursorRequest(messageId),
                scope.JoinToken!,
                cancellationToken).ConfigureAwait(false);
            bool accepted;
            bool changed = false;
            lock (_stateSync)
            {
                accepted = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
                if (accepted)
                {
                    _lastSentChannelCursorByChannel[channelId] = updated.LastReadMessageId;
                    changed = MergeChannelReadCursorsUnderLock(channelId, [updated]);
                    if (ApplySelfChannelCursorUnreadUnderLock(channelId, updated, scope.EventSequence))
                    {
                        changed = true;
                    }

                    if (_channelMentionUnreadByChannel.Remove(channelId))
                    {
                        changed = true;
                    }
                }
            }

            if (accepted && changed)
            {
                OnPropertyChanged("ReadReceipts");
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception)
        {
        }
    }

    /// <summary>Schedules a debounced (350ms) monotonic DM read-cursor PUT with zero logging.</summary>
    public void MarkDirectMessageRead(string peerIdentity, string messageId, long? messageSeq = null)
    {
        if (string.IsNullOrWhiteSpace(peerIdentity) || string.IsNullOrWhiteSpace(messageId))
        {
            return;
        }

        string trimmedPeer = peerIdentity.Trim();
        string trimmedMsg = messageId.Trim();
        ulong? seq = messageSeq is > 0 ? (ulong)messageSeq.Value : null;
        SessionScopeSnapshot scope;
        CancellationTokenSource cts;
        TimeSpan delay;

        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                return;
            }

            if (_lastSentDirectCursorByPeer.TryGetValue(trimmedPeer, out string? lastSent)
                && string.Equals(lastSent, trimmedMsg, StringComparison.Ordinal))
            {
                return;
            }

            if (_directSelfCursorsByPeer.TryGetValue(trimmedPeer, out DirectReadCursor? existing)
                && !ReadReceiptPolicy.ShouldAdvance(existing.LastReadMessageId, existing.LastReadSeq, trimmedMsg, seq))
            {
                return;
            }

            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
            delay = _readCursorDebounceDelay;

            if (_directCursorDebounceCts.TryGetValue(trimmedPeer, out CancellationTokenSource? prevCts))
            {
                try
                {
                    prevCts.Cancel();
                }
                catch (ObjectDisposedException)
                {
                }
            }

            cts = new CancellationTokenSource();
            _directCursorDebounceCts[trimmedPeer] = cts;
        }

        CancellationToken token = cts.Token;
        _ = Task.Run(async () =>
        {
            try
            {
                if (delay > TimeSpan.Zero)
                {
                    await Task.Delay(delay, token).ConfigureAwait(false);
                }

                await FlushDirectReadCursorAsync(trimmedPeer, trimmedMsg, seq, scope, token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
            }
            finally
            {
                lock (_stateSync)
                {
                    if (_directCursorDebounceCts.TryGetValue(trimmedPeer, out CancellationTokenSource? cur)
                        && ReferenceEquals(cur, cts))
                    {
                        _directCursorDebounceCts.Remove(trimmedPeer);
                    }
                }

                cts.Dispose();
            }
        });
    }

    private async Task FlushDirectReadCursorAsync(
        string peerIdentity,
        string messageId,
        ulong? seq,
        SessionScopeSnapshot scope,
        CancellationToken cancellationToken)
    {
        lock (_stateSync)
        {
            if (!IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true))
            {
                return;
            }

            if (_lastSentDirectCursorByPeer.TryGetValue(peerIdentity, out string? lastSent)
                && string.Equals(lastSent, messageId, StringComparison.Ordinal))
            {
                return;
            }

            if (_directSelfCursorsByPeer.TryGetValue(peerIdentity, out DirectReadCursor? existing)
                && !ReadReceiptPolicy.ShouldAdvance(existing.LastReadMessageId, existing.LastReadSeq, messageId, seq))
            {
                return;
            }
        }

        try
        {
            DirectReadCursorResponse response = await scope.Client!.PutDirectReadCursorAsync(
                peerIdentity,
                new SetReadCursorRequest(messageId),
                scope.JoinToken!,
                cancellationToken).ConfigureAwait(false);
            bool accepted;
            bool changed = false;
            lock (_stateSync)
            {
                accepted = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
                if (accepted)
                {
                    _lastSentDirectCursorByPeer[peerIdentity] = response.SelfCursor.LastReadMessageId;
                    changed = ApplyDirectCursorUpdateUnderLock(
                        peerIdentity,
                        response.SelfCursor,
                        response.PeerCursor,
                        scope.EventSequence);
                    if (SyncDirectConversationUnreadUnderLock(peerIdentity, _directUnreadCountsByPeer.GetValueOrDefault(peerIdentity, 0)))
                    {
                        changed = true;
                    }
                }
            }

            if (accepted && changed)
            {
                OnPropertyChanged("ReadReceipts");
                OnPropertyChanged("DirectConversations");
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception)
        {
        }
    }

    /// <summary>Prefetches and caches the original attachment bytes for zero-flash Quick Look opening.</summary>
    public Task<byte[]?> PrefetchAttachmentOriginalAsync(
        string attachmentId,
        CancellationToken cancellationToken = default)
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            return Task.FromResult<byte[]?>(null);
        }

        string serverKey;
        string identity;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                return Task.FromResult<byte[]?>(null);
            }

            serverKey = _apiClient.BaseUri.AbsoluteUri;
            identity = GetEffectiveLocalIdentityUnderLock() ?? string.Empty;
        }

        return _attachmentCache.PrefetchOriginalAsync(
            attachmentId,
            ct => LoadAttachmentBytesAsync(attachmentId, AttachmentVariant.Original, ct),
            serverUrl: serverKey,
            identity: identity,
            cancellationToken: cancellationToken);
    }

    /// <summary>Returns the current eager <c>.original</c> download state for an attachment.</summary>
    public OriginalDownloadState GetOriginalDownloadState(string attachmentId)
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            return OriginalDownloadState.Idle;
        }

        string serverKey;
        string identity;
        lock (_stateSync)
        {
            serverKey = _apiClient?.BaseUri.AbsoluteUri ?? _activeBookmark?.BaseUrl ?? string.Empty;
            identity = GetEffectiveLocalIdentityUnderLock() ?? string.Empty;
        }

        return _attachmentCache.GetOriginalDownloadState(attachmentId, serverKey, identity);
    }

    /// <summary>
    /// Enqueues bounded, deduplicated background <c>.original</c> downloads (pass IDs newest-first).
    /// Eager downloads are never canceled by unhover.
    /// </summary>
    public void EnqueueEagerOriginalDownloads(IReadOnlyList<string> attachmentIds)
    {
        ArgumentNullException.ThrowIfNull(attachmentIds);
        if (attachmentIds.Count == 0)
        {
            return;
        }

        string serverKey;
        string identity;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                return;
            }

            serverKey = _apiClient.BaseUri.AbsoluteUri;
            identity = GetEffectiveLocalIdentityUnderLock() ?? string.Empty;
        }

        _attachmentCache.EnqueueEagerOriginalDownloads(
            attachmentIds,
            (id, ct) => LoadAttachmentBytesAsync(id, AttachmentVariant.Original, ct),
            mimeTypeProvider: id => GetAttachmentMetadata(id)?.MimeType,
            serverUrl: serverKey,
            identity: identity);
    }

    /// <summary>Explicitly retries a failed or idle <c>.original</c> download at the front of the queue.</summary>
    public void RetryOriginalDownload(string attachmentId)
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            return;
        }

        string serverKey;
        string identity;
        lock (_stateSync)
        {
            if (_disposed || _apiClient is null || string.IsNullOrEmpty(_activeJoinToken))
            {
                return;
            }

            serverKey = _apiClient.BaseUri.AbsoluteUri;
            identity = GetEffectiveLocalIdentityUnderLock() ?? string.Empty;
        }

        _attachmentCache.RetryOriginalDownload(
            attachmentId,
            (id, ct) => LoadAttachmentBytesAsync(id, AttachmentVariant.Original, ct),
            mimeType: GetAttachmentMetadata(attachmentId)?.MimeType,
            serverUrl: serverKey,
            identity: identity);
    }

    /// <summary>Resolves the cached <c>.original</c> local file path synchronously if already downloaded.</summary>
    public bool TryGetCachedAttachmentOriginalPath(string attachmentId, out string? localPath)
    {
        localPath = null;
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            return false;
        }

        string serverKey;
        string identity;
        lock (_stateSync)
        {
            serverKey = _apiClient?.BaseUri.AbsoluteUri ?? _activeBookmark?.BaseUrl ?? string.Empty;
            identity = GetEffectiveLocalIdentityUnderLock() ?? string.Empty;
        }

        string? resolved = _attachmentCache.GetCachedOriginalFilePath(attachmentId, serverKey, identity);
        if (!string.IsNullOrEmpty(resolved))
        {
            localPath = resolved;
            return true;
        }

        return false;
    }

    /// <summary>Resolves cached original attachment bytes synchronously if already prefetched.</summary>
    public bool TryGetCachedAttachmentOriginal(string attachmentId, out byte[]? data)
    {
        data = null;
        string serverKey;
        string identity;
        lock (_stateSync)
        {
            serverKey = _apiClient?.BaseUri.AbsoluteUri ?? _activeBookmark?.BaseUrl ?? string.Empty;
            identity = GetEffectiveLocalIdentityUnderLock() ?? string.Empty;
        }

        if (_attachmentCache.TryGet(attachmentId, AttachmentVariant.Original, out CachedAttachmentEntry? entry, serverKey, identity))
        {
            data = entry.Data;
            return true;
        }

        return false;
    }

    /// <summary>Resolves known pixel dimensions for an attachment before opening Quick Look.</summary>
    public (int Width, int Height)? ResolveAttachmentDimensions(string attachmentId)
    {
        AttachmentResponse? meta = GetAttachmentMetadata(attachmentId);
        if (meta is { Width: > 0, Height: > 0 })
        {
            return (meta.Width, meta.Height);
        }

        string serverKey;
        string identity;
        lock (_stateSync)
        {
            serverKey = _apiClient?.BaseUri.AbsoluteUri ?? _activeBookmark?.BaseUrl ?? string.Empty;
            identity = GetEffectiveLocalIdentityUnderLock() ?? string.Empty;
        }

        if (_attachmentCache.TryGetDimensions(attachmentId, AttachmentVariant.Original, out int w, out int h, serverKey, identity))
        {
            return (w, h);
        }

        return null;
    }

    // =========================================================================
    // Participant Move (ACL Endpoint + Moderator Fallback, NeoMumble v3 / #536)
    // =========================================================================

    /// <summary>Whether the active session holds moderator privileges for participant moves.</summary>
    public bool CanModerateParticipants
    {
        get
        {
            lock (_stateSync)
            {
                return _canModerateParticipants;
            }
        }
    }

    /// <summary>Configures or clears moderator credentials used for fallback participant moves.</summary>
    public void SetModeratorSession(string? adminBearerToken, string? csrfToken = null, bool canModerate = true)
    {
        lock (_stateSync)
        {
            _adminBearerToken = string.IsNullOrWhiteSpace(adminBearerToken) ? null : adminBearerToken.Trim();
            _adminCsrfToken = string.IsNullOrWhiteSpace(csrfToken) ? null : csrfToken.Trim();
            _canModerateParticipants = canModerate && (_adminBearerToken is not null || _adminCsrfToken is not null);
        }

        OnPropertyChanged(nameof(CanModerateParticipants));
        OnPropertyChanged(nameof(IsAdminAuthenticated));
    }

    /// <summary>Clears any cached moderator credentials.</summary>
    public void ClearModeratorSession()
    {
        bool hadNodes;
        lock (_stateSync)
        {
            _adminBearerToken = null;
            _adminCsrfToken = null;
            _canModerateParticipants = false;
            hadNodes = _adminMediaNodes.Count > 0;
            _adminMediaNodes = [];
        }

        OnPropertyChanged(nameof(CanModerateParticipants));
        OnPropertyChanged(nameof(IsAdminAuthenticated));
        if (hadNodes)
        {
            OnPropertyChanged(nameof(AdminMediaNodes));
        }
    }

    /// <summary>
    /// Refreshes the cached read-only distributed media node list from <c>GET /api/v1/admin/nodes</c>.
    /// Returns an empty list cleanly when no admin bearer token is configured.
    /// </summary>
    public async Task<IReadOnlyList<MediaNode>> RefreshMediaNodesAsync(CancellationToken cancellationToken = default)
    {
        SessionScopeSnapshot scope;
        string? adminBearer;
        lock (_stateSync)
        {
            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
            adminBearer = _adminBearerToken;
        }

        if (scope.Client is null || string.IsNullOrWhiteSpace(adminBearer))
        {
            bool changed;
            lock (_stateSync)
            {
                changed = _adminMediaNodes.Count > 0;
                _adminMediaNodes = [];
            }

            if (changed)
            {
                OnPropertyChanged(nameof(AdminMediaNodes));
            }

            return [];
        }

        MediaNodeListResponse response = await scope.Client
            .AdminListMediaNodesAsync(adminBearer, cancellationToken)
            .ConfigureAwait(false);
        IReadOnlyList<MediaNode> items = response.Items ?? [];
        bool applied = false;
        lock (_stateSync)
        {
            if (IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: false))
            {
                _adminMediaNodes = items;
                applied = true;
            }
        }

        if (applied)
        {
            OnPropertyChanged(nameof(AdminMediaNodes));
        }

        return items;
    }

    /// <summary>
    /// Updates a channel via <c>PATCH /api/v1/admin/channels/{id}</c> (when admin session is active)
    /// or <c>PATCH /api/v1/channels/{id}</c>, refreshing the local channel cache on success.
    /// </summary>
    public async Task<Channel> UpdateChannelAsync(
        string channelId,
        UpdateChannelRequest request,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(channelId))
        {
            throw new ArgumentException("Channel ID must not be empty.", nameof(channelId));
        }

        ArgumentNullException.ThrowIfNull(request);
        SessionScopeSnapshot scope;
        string? adminBearer;
        string? adminCsrf;
        lock (_stateSync)
        {
            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
            adminBearer = _adminBearerToken;
            adminCsrf = _adminCsrfToken;
        }

        MumboApiClient client = scope.Client ?? RequireClient();
        Channel updated = !string.IsNullOrWhiteSpace(adminBearer)
            ? await client.AdminUpdateChannelAsync(channelId, request, adminBearer, adminCsrf, cancellationToken)
                .ConfigureAwait(false)
            : await client.UpdateChannelAsync(channelId, request, scope.JoinToken, cancellationToken)
                .ConfigureAwait(false);

        bool stillCurrent;
        lock (_stateSync)
        {
            stillCurrent = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: false);
        }

        if (stillCurrent)
        {
            UpsertChannel(updated);
        }

        return updated;
    }

    /// <summary>Retries connecting the secondary Live-Stream room on Node B without disturbing primary Voice.</summary>
    public async Task RetrySplitStreamConnectionAsync(CancellationToken cancellationToken = default)
    {
        string? channelId = ActiveChannelId;
        string? voiceToken = GetActiveJoinToken();
        if (!IsActiveChannelStreamSplit || string.IsNullOrWhiteSpace(channelId) || string.IsNullOrWhiteSpace(voiceToken))
        {
            return;
        }

        LiveStreamTokenRole role = ActiveLiveTokenRole ?? LiveStreamTokenRole.Viewer;
        ulong switchGen = Volatile.Read(ref _switchGeneration);
        ClearSplitStreamError();
        _ = await ConnectSplitStreamRoomNowAsync(
            channelId,
            voiceToken,
            role,
            switchGen,
            cancellationToken: cancellationToken).ConfigureAwait(false);
    }

    private void ApplyActiveChannelNodeMetadata(JoinTokenResponse token)
    {
        lock (_stateSync)
        {
            _activeVoiceNodeId = NormalizeOptionalToken(token.VoiceNodeId);
            _activeVoiceNodeRegion = NormalizeOptionalToken(token.VoiceNodeRegion);
            _activeStreamNodeId = NormalizeOptionalToken(token.StreamNodeId);
            _activeStreamNodeRegion = NormalizeOptionalToken(token.StreamNodeRegion);
            _isActiveChannelStreamSplit = token.StreamSplit;
            _activeLiveRoomName = token.StreamSplit ? NormalizeOptionalToken(token.LiveRoomName) : null;
            _activeLiveTokenRole = null;
            _splitStreamError = null;
            if (!token.StreamSplit)
            {
                _splitStreamStatus = StreamRoomStatusSnapshot.Disconnected;
            }
        }

        RaiseSplitStreamPropertiesChanged();
    }

    private bool ShouldTeardownSplitStreamOnSwitch(bool sameServer, JoinTokenResponse nextToken)
    {
        if (!sameServer || !nextToken.StreamSplit)
        {
            return true;
        }

        lock (_stateSync)
        {
            if (!_isActiveChannelStreamSplit && !_splitStreamStatus.IsConnected && _transport.ActiveStreamServerUrl is null)
            {
                return false;
            }

            if (!string.Equals(
                    NormalizeOptionalToken(nextToken.StreamNodeId),
                    _activeStreamNodeId,
                    StringComparison.Ordinal))
            {
                return true;
            }

            if (!string.Equals(
                    NormalizeOptionalToken(nextToken.LiveRoomName),
                    _activeLiveRoomName,
                    StringComparison.Ordinal))
            {
                return true;
            }

            return false;
        }
    }

    private void ScheduleSplitStreamRoomConnect(
        string channelId,
        string voiceToken,
        LiveStreamTokenRole role,
        ulong expectedSwitchGeneration)
    {
        CancellationTokenSource? previousCts;
        var nextCts = new CancellationTokenSource();
        ulong splitGen;
        lock (_stateSync)
        {
            if (_disposed)
            {
                nextCts.Dispose();
                return;
            }

            previousCts = _splitStreamCts;
            _splitStreamCts = nextCts;
            splitGen = ++_splitStreamGeneration;
            _splitStreamError = null;
            _splitStreamStatus = new StreamRoomStatusSnapshot(
                Phase: StreamRoomConnectionPhase.Connecting,
                StreamSplit: true,
                StreamNodeId: _activeStreamNodeId,
                StreamNodeRegion: _activeStreamNodeRegion,
                RoomName: _activeLiveRoomName,
                LastError: null);
        }

        TryCancel(previousCts);
        previousCts?.Dispose();
        RaiseSplitStreamPropertiesChanged();

        _ = Task.Run(async () =>
        {
            try
            {
                _ = await ConnectSplitStreamRoomNowAsync(
                    channelId,
                    voiceToken,
                    role,
                    expectedSwitchGeneration,
                    splitGen,
                    nextCts.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                // Superseded by switch, leave, disconnect, or dispose.
            }
            finally
            {
                bool shouldDispose = false;
                lock (_stateSync)
                {
                    if (ReferenceEquals(_splitStreamCts, nextCts))
                    {
                        _splitStreamCts = null;
                        shouldDispose = true;
                    }
                }

                if (shouldDispose)
                {
                    nextCts.Dispose();
                }
            }
        });
    }

    private async Task<bool> ConnectSplitStreamRoomNowAsync(
        string channelId,
        string voiceToken,
        LiveStreamTokenRole role,
        ulong expectedSwitchGeneration,
        ulong? expectedSplitGeneration = null,
        CancellationToken cancellationToken = default)
    {
        MumboApiClient? client = _apiClient;
        if (client is null || IsDisposed())
        {
            return false;
        }

        ulong splitGen;
        lock (_stateSync)
        {
            splitGen = expectedSplitGeneration ?? ++_splitStreamGeneration;
            _splitStreamStatus = new StreamRoomStatusSnapshot(
                Phase: StreamRoomConnectionPhase.Connecting,
                StreamSplit: true,
                StreamNodeId: _activeStreamNodeId,
                StreamNodeRegion: _activeStreamNodeRegion,
                RoomName: _activeLiveRoomName,
                LastError: null);
        }

        OnPropertyChanged(nameof(SplitStreamStatus));

        try
        {
            LiveTokenResponse liveToken = await client
                .RequestLiveJoinTokenAsync(channelId, voiceToken, role, cancellationToken)
                .ConfigureAwait(false);

            if (cancellationToken.IsCancellationRequested
                || !IsCurrentSplitGeneration(expectedSwitchGeneration, splitGen, channelId))
            {
                return false;
            }

            StreamRoomJoinParams joinParams = StreamRoomJoinParams.FromLiveTokenResponse(liveToken);
            int code = await _transport.ConnectStreamRoomAsync(joinParams, cancellationToken)
                .ConfigureAwait(false);

            if (cancellationToken.IsCancellationRequested
                || !IsCurrentSplitGeneration(expectedSwitchGeneration, splitGen, channelId))
            {
                return false;
            }

            if (code != MumboVoiceNative.StatusOk)
            {
                StreamRoomStatusSnapshot transportSnap = _transport.GetStreamRoomStatus();
                string rawErr = transportSnap.LastError ?? $"Live-Stream node unavailable (code {code}).";
                SetSplitStreamError(ChannelSwitchStatus.SanitizeError(rawErr), StreamRoomConnectionPhase.Failed);
                return false;
            }

            StreamRoomStatusSnapshot connectedSnap = _transport.GetStreamRoomStatus();
            lock (_stateSync)
            {
                _activeStreamNodeId = NormalizeOptionalToken(liveToken.StreamNodeId) ?? _activeStreamNodeId;
                _activeStreamNodeRegion = NormalizeOptionalToken(liveToken.StreamNodeRegion) ?? _activeStreamNodeRegion;
                _activeLiveRoomName = NormalizeOptionalToken(liveToken.RoomName) ?? _activeLiveRoomName;
                _activeLiveTokenRole = liveToken.RoleKind;
                _splitStreamError = null;
                _splitStreamStatus = connectedSnap.IsConnected
                    ? connectedSnap
                    : new StreamRoomStatusSnapshot(
                        Phase: StreamRoomConnectionPhase.Connected,
                        StreamSplit: true,
                        StreamNodeId: _activeStreamNodeId,
                        StreamNodeRegion: _activeStreamNodeRegion,
                        RoomName: _activeLiveRoomName,
                        LastError: null);
            }

            RaiseSplitStreamPropertiesChanged();
            return true;
        }
        catch (MumboApiException ex) when (ex.IsStreamNotSplit)
        {
            if (IsCurrentSplitGeneration(expectedSwitchGeneration, splitGen, channelId))
            {
                await TeardownSplitStreamRoomAsync(clearRoutingMetadata: true, CancellationToken.None)
                    .ConfigureAwait(false);
            }

            return false;
        }
        catch (MumboApiException ex) when (ex.IsE2eeLiveSplitForbidden)
        {
            if (IsCurrentSplitGeneration(expectedSwitchGeneration, splitGen, channelId))
            {
                SetSplitStreamError(
                    "Split-node live streaming is disabled for end-to-end encrypted channels.",
                    StreamRoomConnectionPhase.Failed);
            }

            return false;
        }
        catch (OperationCanceledException)
        {
            return false;
        }
        catch (Exception ex)
        {
            if (IsCurrentSplitGeneration(expectedSwitchGeneration, splitGen, channelId))
            {
                // Non-destructive Node B failure isolation: keep primary Voice on Node A connected.
                SetSplitStreamError(ChannelSwitchStatus.SanitizeError(ex.Message), StreamRoomConnectionPhase.Failed);
            }

            return false;
        }
    }

    private enum BroadcasterUpgradeOutcome
    {
        Upgraded,
        NotSplit,
        Superseded,
    }

    private async Task<BroadcasterUpgradeOutcome> EnsureSplitStreamBroadcasterConnectionAsync(
        string channelId,
        string voiceToken,
        CancellationToken cancellationToken)
    {
        MumboApiClient client = RequireClient();
        CancellationTokenSource? previousCts;
        ulong splitGen;
        ulong expectedSwitchGeneration = Volatile.Read(ref _switchGeneration);
        lock (_stateSync)
        {
            previousCts = _splitStreamCts;
            _splitStreamCts = null;
            splitGen = ++_splitStreamGeneration;
        }

        TryCancel(previousCts);
        previousCts?.Dispose();

        try
        {
            LiveTokenResponse liveToken = await client
                .RequestLiveJoinTokenAsync(channelId, voiceToken, LiveStreamTokenRole.Broadcaster, cancellationToken)
                .ConfigureAwait(false);

            if (cancellationToken.IsCancellationRequested
                || !IsCurrentSplitGeneration(expectedSwitchGeneration, splitGen, channelId))
            {
                return BroadcasterUpgradeOutcome.Superseded;
            }

            StreamRoomJoinParams joinParams = StreamRoomJoinParams.FromLiveTokenResponse(liveToken);
            int code = await _transport.ConnectStreamRoomAsync(joinParams, cancellationToken)
                .ConfigureAwait(false);

            if (cancellationToken.IsCancellationRequested
                || !IsCurrentSplitGeneration(expectedSwitchGeneration, splitGen, channelId))
            {
                return BroadcasterUpgradeOutcome.Superseded;
            }

            if (code != MumboVoiceNative.StatusOk)
            {
                StreamRoomStatusSnapshot snap = _transport.GetStreamRoomStatus();
                string err = ChannelSwitchStatus.SanitizeError(snap.LastError ?? $"Live-Stream node unavailable (code {code}).");
                throw new InvalidOperationException(err);
            }

            lock (_stateSync)
            {
                if (_disposed
                    || _switchGeneration != expectedSwitchGeneration
                    || splitGen != _splitStreamGeneration
                    || !string.Equals(_transport.ActiveChannelId, channelId, StringComparison.Ordinal))
                {
                    return BroadcasterUpgradeOutcome.Superseded;
                }

                _activeStreamNodeId = NormalizeOptionalToken(liveToken.StreamNodeId) ?? _activeStreamNodeId;
                _activeStreamNodeRegion = NormalizeOptionalToken(liveToken.StreamNodeRegion) ?? _activeStreamNodeRegion;
                _activeLiveRoomName = NormalizeOptionalToken(liveToken.RoomName) ?? _activeLiveRoomName;
                _activeLiveTokenRole = LiveStreamTokenRole.Broadcaster;
                _splitStreamError = null;
                _splitStreamStatus = _transport.GetStreamRoomStatus();
            }

            RaiseSplitStreamPropertiesChanged();
            return BroadcasterUpgradeOutcome.Upgraded;
        }
        catch (MumboApiException ex) when (ex.IsStreamNotSplit)
        {
            return IsCurrentSplitGeneration(expectedSwitchGeneration, splitGen, channelId)
                ? BroadcasterUpgradeOutcome.NotSplit
                : BroadcasterUpgradeOutcome.Superseded;
        }
        catch (MumboApiException ex) when (ex.IsE2eeLiveSplitForbidden)
        {
            if (!IsCurrentSplitGeneration(expectedSwitchGeneration, splitGen, channelId))
            {
                return BroadcasterUpgradeOutcome.Superseded;
            }

            throw;
        }
        catch (Exception) when (!IsCurrentSplitGeneration(expectedSwitchGeneration, splitGen, channelId))
        {
            return BroadcasterUpgradeOutcome.Superseded;
        }
    }

    private async Task TeardownSplitStreamRoomIfIdleAsync(CancellationToken cancellationToken)
    {
        bool isIdle;
        lock (_stateSync)
        {
            isIdle = _isActiveChannelStreamSplit
                && _subscribedStreamIds.Count == 0
                && !_isScreenShareEnabled
                && (_splitStreamStatus.IsConnected || _transport.ActiveStreamServerUrl is not null);
        }

        if (isIdle)
        {
            await TeardownSplitStreamRoomAsync(clearRoutingMetadata: false, cancellationToken)
                .ConfigureAwait(false);
        }
    }

    private async Task TeardownSplitStreamRoomAsync(
        bool clearRoutingMetadata,
        CancellationToken cancellationToken = default)
    {
        ResetSplitStreamState(clearRoutingMetadata, cancelInFlight: true);
        try
        {
            _ = await _transport.DisconnectStreamRoomAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            // Swallow cancellation during teardown so callers always leave state clean.
        }
        catch
        {
            // Best-effort secondary stream teardown; never block primary voice lifecycle.
        }
    }

    private void ResetSplitStreamState(bool clearRoutingMetadata, bool cancelInFlight)
    {
        CancellationTokenSource? ctsToCancel = null;
        lock (_stateSync)
        {
            if (cancelInFlight)
            {
                ctsToCancel = _splitStreamCts;
                _splitStreamCts = null;
                _splitStreamGeneration++;
            }

            _activeLiveTokenRole = null;
            _splitStreamStatus = StreamRoomStatusSnapshot.Disconnected;
            if (clearRoutingMetadata)
            {
                _activeVoiceNodeId = null;
                _activeVoiceNodeRegion = null;
                _activeStreamNodeId = null;
                _activeStreamNodeRegion = null;
                _isActiveChannelStreamSplit = false;
                _activeLiveRoomName = null;
                _splitStreamError = null;
            }
        }

        if (ctsToCancel is not null)
        {
            TryCancel(ctsToCancel);
            ctsToCancel.Dispose();
        }

        RaiseSplitStreamPropertiesChanged();
    }

    private void SetSplitStreamError(string redactedError, StreamRoomConnectionPhase phase)
    {
        string safe = ChannelSwitchStatus.SanitizeError(redactedError);
        lock (_stateSync)
        {
            _splitStreamError = safe;
            _splitStreamStatus = new StreamRoomStatusSnapshot(
                Phase: phase,
                StreamSplit: true,
                StreamNodeId: _activeStreamNodeId,
                StreamNodeRegion: _activeStreamNodeRegion,
                RoomName: _activeLiveRoomName,
                LastError: safe);
        }

        RaiseSplitStreamPropertiesChanged();
    }

    private void ClearSplitStreamError()
    {
        lock (_stateSync)
        {
            _splitStreamError = null;
        }

        OnPropertyChanged(nameof(SplitStreamError));
    }

    private bool IsCurrentSplitGeneration(ulong expectedSwitchGeneration, ulong splitGen, string channelId)
    {
        lock (_stateSync)
        {
            return !_disposed
                && _switchGeneration == expectedSwitchGeneration
                && _splitStreamGeneration == splitGen
                && string.Equals(_transport.ActiveChannelId, channelId, StringComparison.Ordinal);
        }
    }

    private void RaiseSplitStreamPropertiesChanged()
    {
        OnPropertyChanged(nameof(ActiveVoiceNodeId));
        OnPropertyChanged(nameof(ActiveVoiceNodeRegion));
        OnPropertyChanged(nameof(ActiveStreamNodeId));
        OnPropertyChanged(nameof(ActiveStreamNodeRegion));
        OnPropertyChanged(nameof(IsActiveChannelStreamSplit));
        OnPropertyChanged(nameof(ActiveLiveRoomName));
        OnPropertyChanged(nameof(ActiveLiveTokenRole));
        OnPropertyChanged(nameof(SplitStreamStatus));
        OnPropertyChanged(nameof(SplitStreamError));
        OnPropertyChanged(nameof(SplitNodeBadgeLabel));
        OnPropertyChanged(nameof(ActiveVoiceNodeBadgeLabel));
        OnPropertyChanged(nameof(SplitStreamOriginMetadata));
    }

    private static string? NormalizeOptionalToken(string? raw) =>
        string.IsNullOrWhiteSpace(raw) ? null : raw.Trim();

    /// <summary>Returns whether moving <paramref name="participant"/> from <paramref name="sourceChannelId"/> is permitted.</summary>
    public bool CanMoveParticipant(
        string? sourceChannelId,
        string? targetChannelId,
        ParticipantState participant)
    {
        ArgumentNullException.ThrowIfNull(participant);
        if (string.IsNullOrWhiteSpace(sourceChannelId))
        {
            return false;
        }

        if (targetChannelId is not null && string.Equals(sourceChannelId, targetChannelId, StringComparison.Ordinal))
        {
            return false;
        }

        if (participant.IsLocal)
        {
            return targetChannelId is not null
                || _channels.Any(c => !string.Equals(c.Id, sourceChannelId, StringComparison.Ordinal));
        }

        if (CanModerateParticipants)
        {
            return targetChannelId is not null
                || _channels.Any(c => !string.Equals(c.Id, sourceChannelId, StringComparison.Ordinal));
        }

        Channel? source = _channels.FirstOrDefault(c => string.Equals(c.Id, sourceChannelId, StringComparison.Ordinal));
        if (source?.MyPermissions?.Move != true)
        {
            return false;
        }

        if (targetChannelId is not null)
        {
            Channel? target = _channels.FirstOrDefault(c => string.Equals(c.Id, targetChannelId, StringComparison.Ordinal));
            return target?.MyPermissions?.Move == true;
        }

        return _channels.Any(c =>
            !string.Equals(c.Id, sourceChannelId, StringComparison.Ordinal)
            && c.MyPermissions?.Move == true);
    }

    /// <summary>Formats a move error into an actionable message without exposing secrets.</summary>
    public static string DescribeMoveError(Exception error) => error switch
    {
        MumboApiException apiEx => ParticipantMoveResolver.DescribeMoveError(
            (int)apiEx.StatusCode, apiEx.ErrorCode, apiEx.Message),
        _ => $"Move failed: {ChannelSwitchStatus.SanitizeError(error.Message)}",
    };

    /// <summary>
    /// Moves a participant between channels:
    /// self moves route through <see cref="JoinChannelAsync"/>; peer moves call
    /// <c>POST /api/v1/channels/{id}/participants/{identity}/move</c> with
    /// <c>Authorization: Bearer &lt;activeJoinToken&gt;</c> and fall back cleanly to
    /// <see cref="MumboApiClient.AdminMoveParticipantAsync"/> when <see cref="CanModerateParticipants"/>
    /// is true and either the join token is absent or ACL move returns <c>403 move_permission_denied</c>.
    /// Validates <c>(sessionScopeGeneration, serverKey, identity, activeJoinToken)</c> across every await.
    /// </summary>
    public async Task<ParticipantMoveResult> MoveParticipantAsync(
        string sourceChannelId,
        string targetChannelId,
        string identity,
        string? reason = null,
        string? password = null,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(sourceChannelId)
            || string.IsNullOrWhiteSpace(targetChannelId)
            || string.IsNullOrWhiteSpace(identity))
        {
            return new ParticipantMoveResult(false, ErrorCode: "invalid_request", ErrorMessage: "Invalid move parameters.");
        }

        string trimmedSource = sourceChannelId.Trim();
        string trimmedTarget = targetChannelId.Trim();
        string trimmedIdentity = identity.Trim();

        if (string.Equals(trimmedSource, trimmedTarget, StringComparison.Ordinal))
        {
            return new ParticipantMoveResult(false, ErrorCode: "same_channel", ErrorMessage: "Participant is already in that channel.");
        }

        bool isSelf = string.Equals(trimmedIdentity, EffectiveLocalIdentity, StringComparison.Ordinal)
            || (ParticipantsByChannel.TryGetValue(trimmedSource, out IReadOnlyList<ParticipantState>? sourceList)
                && sourceList.Any(p => p.IsLocal && string.Equals(p.Identity, trimmedIdentity, StringComparison.Ordinal)));

        if (isSelf)
        {
            await JoinChannelAsync(trimmedTarget, cancellationToken).ConfigureAwait(false);
            bool joined = string.Equals(ActiveChannelId, trimmedTarget, StringComparison.Ordinal);
            return new ParticipantMoveResult(Succeeded: joined);
        }

        SessionScopeSnapshot scope;
        bool canModerate;
        string? adminBearer;
        string? adminCsrf;
        lock (_stateSync)
        {
            scope = CaptureSessionScopeUnderLock(_activeJoinToken);
            canModerate = _canModerateParticipants;
            adminBearer = _adminBearerToken;
            adminCsrf = _adminCsrfToken;
        }

        if (scope.Client is null)
        {
            const string msg = "Not connected to a server.";
            PushToast("Move failed", msg, ToastSeverity.Error);
            return new ParticipantMoveResult(false, ErrorCode: "not_connected", ErrorMessage: msg);
        }

        string targetName = _channels.FirstOrDefault(c => string.Equals(c.Id, trimmedTarget, StringComparison.Ordinal))?.Name ?? trimmedTarget;
        string participantName = ParticipantsByChannel.TryGetValue(trimmedSource, out IReadOnlyList<ParticipantState>? parts)
            ? (parts.FirstOrDefault(p => string.Equals(p.Identity, trimmedIdentity, StringComparison.Ordinal))?.DisplayName ?? trimmedIdentity)
            : trimmedIdentity;

        string? normalizedReason = string.IsNullOrWhiteSpace(reason) ? null : reason.Trim();
        string? token = scope.JoinToken?.Trim();
        if (string.IsNullOrEmpty(token))
        {
            if (canModerate)
            {
                return await AdminMoveParticipantInternalAsync(
                    scope, trimmedSource, trimmedTarget, trimmedIdentity,
                    participantName, targetName, normalizedReason,
                    adminBearer, adminCsrf, cancellationToken).ConfigureAwait(false);
            }

            const string msg = "Join a voice channel before moving participants.";
            PushToast("Move failed", msg, ToastSeverity.Error);
            return new ParticipantMoveResult(false, ErrorCode: "unauthorized", ErrorMessage: msg);
        }

        try
        {
            var req = new MoveChannelParticipantRequest(
                TargetChannelId: trimmedTarget,
                Reason: normalizedReason,
                Password: string.IsNullOrEmpty(password) ? null : password);

            MoveChannelParticipantResponse response = await scope.Client.MoveChannelParticipantAsync(
                trimmedSource, trimmedIdentity, req, token, cancellationToken).ConfigureAwait(false);

            bool stillCurrent;
            lock (_stateSync)
            {
                stillCurrent = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
            }

            if (!stillCurrent)
            {
                return new ParticipantMoveResult(false, ErrorCode: "stale_scope");
            }

            try
            {
                await RefreshChannelsAsync(cancellationToken).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                // Best-effort refresh; check scope before reporting success.
            }

            lock (_stateSync)
            {
                stillCurrent = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
            }

            if (!stillCurrent)
            {
                return new ParticipantMoveResult(false, ErrorCode: "stale_scope");
            }

            PushToast("Participant moved", $"Moved {participantName} to {targetName}.", ToastSeverity.Success);
            return new ParticipantMoveResult(Succeeded: true, MoveMode: response.MoveMode);
        }
        catch (MumboApiException ex)
        {
            bool stillCurrent;
            lock (_stateSync)
            {
                stillCurrent = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
            }

            if (!stillCurrent)
            {
                return new ParticipantMoveResult(false, ErrorCode: "stale_scope");
            }

            int status = (int)ex.StatusCode;
            if (status == 403 && string.Equals(ex.ErrorCode, "move_permission_denied", StringComparison.Ordinal) && canModerate)
            {
                return await AdminMoveParticipantInternalAsync(
                    scope, trimmedSource, trimmedTarget, trimmedIdentity,
                    participantName, targetName, normalizedReason,
                    adminBearer, adminCsrf, cancellationToken).ConfigureAwait(false);
            }

            if (status == 403 && (string.Equals(ex.ErrorCode, "channel_password_required", StringComparison.Ordinal)
                || string.Equals(ex.ErrorCode, "invalid_channel_password", StringComparison.Ordinal)))
            {
                bool isInvalid = string.Equals(ex.ErrorCode, "invalid_channel_password", StringComparison.Ordinal);
                string promptMessage = isInvalid
                    ? "Incorrect target channel password. Please try again."
                    : "Target channel requires a password.";
                return new ParticipantMoveResult(
                    Succeeded: false,
                    RequiresPassword: true,
                    IsInvalidPassword: isInvalid,
                    ErrorCode: ex.ErrorCode,
                    ErrorMessage: promptMessage);
            }

            string userMessage = ParticipantMoveResolver.DescribeMoveError(status, ex.ErrorCode, ex.Message);
            PushToast("Move failed", userMessage, ToastSeverity.Error);
            return new ParticipantMoveResult(false, ErrorCode: ex.ErrorCode, ErrorMessage: userMessage);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            bool stillCurrent;
            lock (_stateSync)
            {
                stillCurrent = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
            }

            if (!stillCurrent)
            {
                return new ParticipantMoveResult(false, ErrorCode: "stale_scope");
            }

            string userMessage = DescribeMoveError(ex);
            PushToast("Move failed", userMessage, ToastSeverity.Error);
            return new ParticipantMoveResult(false, ErrorCode: "move_failed", ErrorMessage: userMessage);
        }
    }

    private async Task<ParticipantMoveResult> AdminMoveParticipantInternalAsync(
        SessionScopeSnapshot scope,
        string sourceChannelId,
        string targetChannelId,
        string identity,
        string participantName,
        string targetName,
        string? reason,
        string? adminBearerToken,
        string? adminCsrfToken,
        CancellationToken cancellationToken)
    {
        string? roomName = _channels
            .FirstOrDefault(c => string.Equals(c.Id, sourceChannelId, StringComparison.Ordinal))
            ?.RoomName;
        if (string.IsNullOrWhiteSpace(roomName))
        {
            const string msg = "Unable to resolve participant's current room.";
            PushToast("Move failed", msg, ToastSeverity.Error);
            return new ParticipantMoveResult(false, ErrorCode: "channel_not_found", ErrorMessage: msg, UsedAdminFallback: true);
        }

        try
        {
            var req = new AdminMoveRequest(targetChannelId, reason);
            MoveChannelParticipantResponse response = await scope.Client!.AdminMoveParticipantAsync(
                roomName, identity, req, adminBearerToken, adminCsrfToken, cancellationToken).ConfigureAwait(false);

            bool stillCurrent;
            lock (_stateSync)
            {
                stillCurrent = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
            }

            if (!stillCurrent)
            {
                return new ParticipantMoveResult(false, ErrorCode: "stale_scope", UsedAdminFallback: true);
            }

            try
            {
                await RefreshChannelsAsync(cancellationToken).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                // Best-effort refresh; check scope before reporting success.
            }

            lock (_stateSync)
            {
                stillCurrent = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
            }

            if (!stillCurrent)
            {
                return new ParticipantMoveResult(false, ErrorCode: "stale_scope", UsedAdminFallback: true);
            }

            PushToast("Participant moved", $"Moved {participantName} to {targetName}.", ToastSeverity.Success);
            return new ParticipantMoveResult(Succeeded: true, MoveMode: response.MoveMode, UsedAdminFallback: true);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            bool stillCurrent;
            lock (_stateSync)
            {
                stillCurrent = IsSessionScopeCurrentUnderLock(scope, requireTokenMatch: true);
            }

            if (!stillCurrent)
            {
                return new ParticipantMoveResult(false, ErrorCode: "stale_scope", UsedAdminFallback: true);
            }

            string userMessage = DescribeMoveError(ex);
            PushToast("Move failed", userMessage, ToastSeverity.Error);
            return new ParticipantMoveResult(false, ErrorCode: "move_failed", ErrorMessage: userMessage, UsedAdminFallback: true);
        }
    }

    /// <summary>
    /// Redacted snapshot of the active SFrame E2EE configuration combined with active channel policy.
    /// Never exposes raw key bytes or passphrases.
    /// </summary>
    public E2eeStatusSnapshot E2eeStatus
    {
        get
        {
            E2eeStatusSnapshot status = _transport.E2eeStatus;
            bool requires = ActiveChannel?.E2eeEnabled == true;
            return status.RequiresE2ee == requires
                ? status
                : status with { RequiresE2ee = requires };
        }
    }

    /// <summary>
    /// Configures SFrame E2EE key material on the voice transport.
    /// Deterministically zeroizes <paramref name="keyBytes"/> before returning and never logs secrets.
    /// </summary>
    public async Task<E2eeStatusSnapshot> ConfigureE2eeAsync(
        byte[] keyBytes,
        E2eeMode mode,
        E2eeKeyInputMode inputMode,
        int keyIndex = 0,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(keyBytes);
        try
        {
            if (mode == E2eeMode.None)
            {
                return await ClearE2eeKeysAsync(cancellationToken).ConfigureAwait(false);
            }

            int clampedIndex = E2eeKeyValidator.ClampKeyIndex(keyIndex);
            int code = await _transport.SetE2eeKeyAsync(
                keyBytes,
                mode,
                inputMode,
                clampedIndex,
                cancellationToken).ConfigureAwait(false);
            E2eeStatusSnapshot snapshot = E2eeStatus;
            OnPropertyChanged(nameof(E2eeStatus));

            if (code == MumboVoiceNative.StatusOk)
            {
                _audioMixCoordinator.NotifyE2eeActivated();
                PushToast("E2EE configured", $"{mode.ToDisplayName()} enabled (slot {clampedIndex}).", ToastSeverity.Success);
            }
            else
            {
                PushToast("E2EE configuration failed", E2eeKeyValidator.FormatNativeResultError(code), ToastSeverity.Error);
            }

            return snapshot;
        }
        finally
        {
            System.Security.Cryptography.CryptographicOperations.ZeroMemory(keyBytes);
        }
    }

    /// <summary>
    /// Rotates SFrame E2EE key material on the voice transport.
    /// Deterministically zeroizes <paramref name="keyBytes"/> before returning and never logs secrets.
    /// </summary>
    public async Task<E2eeStatusSnapshot> RotateE2eeKeyAsync(
        byte[] keyBytes,
        E2eeKeyInputMode inputMode = E2eeKeyInputMode.Passphrase,
        int keyIndex = -1,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(keyBytes);
        try
        {
            int code = await _transport.RotateE2eeKeyAsync(
                keyBytes,
                inputMode,
                keyIndex,
                cancellationToken).ConfigureAwait(false);
            E2eeStatusSnapshot snapshot = E2eeStatus;
            OnPropertyChanged(nameof(E2eeStatus));

            if (code == MumboVoiceNative.StatusOk)
            {
                PushToast("E2EE key rotated", $"Rotated to epoch {snapshot.Epoch} (slot {snapshot.KeyIndex}).", ToastSeverity.Success);
            }
            else
            {
                PushToast("E2EE rotation failed", E2eeKeyValidator.FormatNativeResultError(code), ToastSeverity.Error);
            }

            return snapshot;
        }
        finally
        {
            System.Security.Cryptography.CryptographicOperations.ZeroMemory(keyBytes);
        }
    }

    /// <summary>Advances the SFrame key ratchet on the configured slot (RAM-only HKDF step).</summary>
    public async Task<E2eeStatusSnapshot> RatchetE2eeKeyAsync(
        int keyIndex = -1,
        CancellationToken cancellationToken = default)
    {
        int code = await _transport.RatchetE2eeKeyAsync(keyIndex, cancellationToken).ConfigureAwait(false);
        E2eeStatusSnapshot snapshot = E2eeStatus;
        OnPropertyChanged(nameof(E2eeStatus));

        if (code == MumboVoiceNative.StatusOk)
        {
            PushToast("E2EE key ratcheted", $"Advanced to epoch {snapshot.Epoch} (slot {snapshot.KeyIndex}).", ToastSeverity.Success);
        }
        else
        {
            PushToast("E2EE ratchet failed", E2eeKeyValidator.FormatNativeResultError(code), ToastSeverity.Error);
        }

        return snapshot;
    }

    /// <summary>Clears and zeroizes all in-memory SFrame E2EE key material.</summary>
    public async Task<E2eeStatusSnapshot> ClearE2eeKeysAsync(CancellationToken cancellationToken = default)
    {
        _ = await _transport.ClearE2eeKeysAsync(cancellationToken).ConfigureAwait(false);
        E2eeStatusSnapshot snapshot = E2eeStatus;
        OnPropertyChanged(nameof(E2eeStatus));
        PushToast("E2EE keys cleared", "All in-memory SFrame keys have been wiped.", ToastSeverity.Info);
        return snapshot;
    }
}

/// <summary>
/// Redacted notification payload raised when an incoming <c>@mention</c> or DM triggers a user alert.
/// Never carries DM body, preview, peer identity, or bearer tokens.
/// </summary>
public sealed class MentionNotificationEventArgs(
    bool isDirectMessage,
    string? channelId,
    string? channelName) : EventArgs
{
    public bool IsDirectMessage { get; } = isDirectMessage;
    public string? ChannelId { get; } = channelId;
    public string? ChannelName { get; } = channelName;
}
