using Mumbo.Core.Models;

namespace Mumbo.Core.Services;

/// <summary>
/// Abstraction decoupling WinUI 3 UI and session logic from the live LiveKit transport.
/// Mirrors <c>VoiceTransport</c> in <c>clients/apple</c> so unit tests run offline and fast.
/// </summary>
public interface IVoiceTransport
{
    VoiceConnectionState ConnectionState { get; }

    string? ActiveChannelId { get; }

    string? ActiveRoomName { get; }

    bool IsMuted { get; }

    bool IsDeafened { get; }

    bool IsTransmitting { get; }

    IReadOnlyList<ParticipantState> Participants { get; }

    event EventHandler? StateChanged;

    /// <summary>Redacted snapshot of the latest client-initiated warm channel switch transition.</summary>
    ChannelSwitchStatus ChannelSwitchStatus => ChannelSwitchStatus.Idle;

    /// <summary>Raised whenever <see cref="ChannelSwitchStatus"/> transitions to a new phase or state.</summary>
    event EventHandler<ChannelSwitchStatus>? SwitchStatusChanged
    {
        add { }
        remove { }
    }

    /// <summary>
    /// Starts or supersedes a warm channel switch transition (latest-wins).
    /// Returns a monotonic <c>switch_generation</c> (&gt;= 1), or <c>0</c> if warm switching is unavailable.
    /// </summary>
    Task<ulong> BeginChannelSwitchAsync(
        string targetChannelId,
        string targetRoomName,
        string? targetServerUrl,
        CancellationToken cancellationToken = default) =>
        Task.FromResult(0UL);

    /// <summary>
    /// Commits a generation-fenced warm channel switch without an unconditional pre-disconnect.
    /// Returns <see langword="false"/> if the generation was superseded or cancelled (safe no-op).
    /// </summary>
    async Task<bool> ConnectChannelSwitchAsync(
        ulong generation,
        JoinTokenResponse token,
        CancellationToken cancellationToken = default)
    {
        await ConnectAsync(token, cancellationToken).ConfigureAwait(false);
        return true;
    }

    /// <summary>Cancels the active in-flight channel switch matching <paramref name="generation"/> (<c>0</c> for any).</summary>
    Task CancelChannelSwitchAsync(ulong generation = 0, CancellationToken cancellationToken = default) =>
        Task.CompletedTask;

    Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default);

    Task DisconnectAsync(CancellationToken cancellationToken = default);

    Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default);

    Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default);

    Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default);

    string? SelectedInputDeviceId => null;

    string? SelectedOutputDeviceId => null;

    AudioDeviceList ListAudioDevices() => AudioDeviceList.Empty;

    Task SetInputDeviceAsync(string? deviceId, CancellationToken cancellationToken = default) =>
        Task.CompletedTask;

    Task SetOutputDeviceAsync(string? deviceId, CancellationToken cancellationToken = default) =>
        Task.CompletedTask;

    AudioQualityProfile AudioQualityProfile =>
        AudioQualityDefaults.InferProfile(AudioBitrateBps, HiResAudioEnabled);

    uint AudioBitrateBps => AudioQualityDefaults.DefaultBitrateBps;

    bool HiResAudioEnabled => false;

    bool AutoGainControlEnabled => true;

    Task SetAudioQualityAsync(
        uint targetBitrateBps,
        bool hiResAudio,
        bool postVadAgcEnabled,
        CancellationToken cancellationToken = default) =>
        Task.CompletedTask;

    AudioRole AudioRole => AudioRole.NonDuckingMedia;

    AudioRoleStatus AudioRoleStatus => AudioRoleStatus.CreateDefault(AudioRole);

    Task SetAudioRoleAsync(AudioRole role, CancellationToken cancellationToken = default) =>
        Task.CompletedTask;

    LoopbackMode LoopbackMode => LoopbackMode.Off;

    double LoopbackGain => LoopbackDefaults.DefaultGain;

    bool IsLoopbackUplinkPaused => false;

    float LoopbackAudioLevel => 0f;

    LoopbackTelemetry? LoopbackTelemetry => null;

    Task SetLoopbackLocalAsync(bool enabled, CancellationToken cancellationToken = default) =>
        Task.CompletedTask;

    Task StartServerLoopbackAsync(LoopbackSessionResponse session, CancellationToken cancellationToken = default) =>
        Task.CompletedTask;

    Task StopLoopbackAsync(CancellationToken cancellationToken = default) =>
        Task.CompletedTask;

    Task SetLoopbackGainAsync(double gain, CancellationToken cancellationToken = default) =>
        Task.CompletedTask;

    bool IsLocalMicPreviewActive => false;

    float LocalMicPreviewLevel => 0f;

    /// <summary>
    /// Pre-mute normalized local input monitor level in [0.0, 1.0].
    /// Live while muted or deafened; strictly 0.0 when disconnected.
    /// </summary>
    float LocalInputMonitorLevel => 0f;

    /// <summary>
    /// Pre-mute calibrated local input monitor level in dBFS ([-60.0, 0.0]).
    /// Strictly -60.0 when silent or disconnected.
    /// </summary>
    float LocalInputMonitorDbfs => Interop.MumboVoiceNative.MinMonitorDbfs;

    Task StartLocalMicPreviewAsync(CancellationToken cancellationToken = default) =>
        Task.CompletedTask;

    Task StopLocalMicPreviewAsync(CancellationToken cancellationToken = default) =>
        Task.CompletedTask;

    void SetTransmitMode(TransmitMode mode) { }

    /// <summary>Returns the latest redacted <see cref="LiveTracksSnapshot"/> from the transport, or <see langword="null"/> if unavailable.</summary>
    LiveTracksSnapshot? GetLiveTracksSnapshot() => null;

    /// <summary>
    /// Explicitly subscribes or unsubscribes a remote video track (on-demand LiveStage viewing).
    /// Returns <c>0</c> on success, <c>-8</c> (<c>MUMBO_VOICE_ERR_LIMIT</c>) when exceeding max concurrent streams,
    /// or another negative error code on failure.
    /// </summary>
    Task<int> SetVideoTrackSubscribedAsync(
        string trackSid,
        bool subscribed,
        CancellationToken cancellationToken = default) =>
        Task.FromResult(0);

    /// <summary>
    /// Polls the latest decoded RGBA8888 frame for a subscribed remote video track into <paramref name="destination"/>.
    /// On <see cref="VideoFramePollStatus.BufferTooSmall"/>, <paramref name="metadata"/> carries required dimensions and stride.
    /// </summary>
    VideoFramePollStatus TryPollVideoFrameRgba(
        string trackSid,
        Span<byte> destination,
        out VideoFrameMetadata metadata)
    {
        metadata = default;
        return VideoFramePollStatus.NoFrame;
    }

    /// <summary>
    /// Sets independent playback volume in <c>[0.0, 1.0]</c> for a screen_share_audio / WHIP audio track
    /// (pass <see langword="null"/> or empty <paramref name="trackSid"/> to update the default volume).
    /// </summary>
    Task<int> SetScreenAudioVolumeAsync(
        string? trackSid,
        float volume,
        CancellationToken cancellationToken = default) =>
        Task.FromResult(0);

    /// <summary>Enables or disables local screen-share video publishing (track 1).</summary>
    Task<int> SetScreenShareEnabledAsync(
        bool enabled,
        ScreenSharePresetOptions? options = null,
        CancellationToken cancellationToken = default) =>
        Task.FromResult(0);

    /// <summary>Active primary voice LiveKit server URL, if connected.</summary>
    string? ActiveVoiceServerUrl => null;

    /// <summary>Active secondary Live-Stream LiveKit server URL on Node B, if connected.</summary>
    string? ActiveStreamServerUrl => null;

    /// <summary>Strictly redacted status snapshot for the secondary Live-Stream room.</summary>
    StreamRoomStatusSnapshot StreamRoomStatus => StreamRoomStatusSnapshot.Disconnected;

    /// <summary>
    /// Connects an independent secondary Live-Stream room on a split media node.
    /// Must never enable microphone capture or disturb the active primary voice session on failure.
    /// </summary>
    Task<int> ConnectStreamRoomAsync(
        StreamRoomJoinParams joinParams,
        CancellationToken cancellationToken = default) =>
        Task.FromResult(Interop.MumboVoiceNative.StatusOk);

    /// <summary>Disconnects the secondary Live-Stream room without disturbing primary voice.</summary>
    Task<int> DisconnectStreamRoomAsync(CancellationToken cancellationToken = default) =>
        Task.FromResult(Interop.MumboVoiceNative.StatusOk);

    /// <summary>Refreshes and returns the latest redacted <see cref="StreamRoomStatusSnapshot"/>.</summary>
    StreamRoomStatusSnapshot GetStreamRoomStatus() => StreamRoomStatus;

    /// <summary>Redacted snapshot of the active SFrame E2EE configuration and state.</summary>
    E2eeStatusSnapshot E2eeStatus => E2eeStatusSnapshot.Disabled;

    /// <summary>Installs SFrame E2EE key material on the shared slot (never persists or logs key bytes).</summary>
    Task<int> SetE2eeKeyAsync(
        ReadOnlyMemory<byte> keyBytes,
        E2eeMode mode,
        E2eeKeyInputMode inputMode,
        int keyIndex = 0,
        CancellationToken cancellationToken = default) =>
        Task.FromResult(Interop.MumboVoiceNative.ErrInvalidArg);

    /// <summary>Rotates SFrame E2EE key material (pass <paramref name="keyIndex"/> &lt; 0 to auto-advance).</summary>
    Task<int> RotateE2eeKeyAsync(
        ReadOnlyMemory<byte> keyBytes,
        E2eeKeyInputMode inputMode = E2eeKeyInputMode.Passphrase,
        int keyIndex = -1,
        CancellationToken cancellationToken = default) =>
        Task.FromResult(Interop.MumboVoiceNative.ErrInvalidArg);

    /// <summary>Advances the SFrame key ratchet on the configured slot (<paramref name="keyIndex"/> &lt; 0 for current).</summary>
    Task<int> RatchetE2eeKeyAsync(
        int keyIndex = -1,
        CancellationToken cancellationToken = default) =>
        Task.FromResult(Interop.MumboVoiceNative.ErrInvalidArg);

    /// <summary>Clears and zeroizes all in-memory SFrame E2EE key material.</summary>
    Task<int> ClearE2eeKeysAsync(CancellationToken cancellationToken = default) =>
        Task.FromResult(Interop.MumboVoiceNative.StatusOk);

    /// <summary>Latest redacted downlink audio-mix router status.</summary>
    AudioMixNativeStatus AudioMixStatus => AudioMixNativeStatus.Default;

    /// <summary>Whether the transport supports the ADR-0009 audio-mix router/coordinator.</summary>
    bool SupportsAudioMixRouter => false;

    /// <summary>Whether the local listener's <c>mumbo-mix:&lt;self&gt;</c> track is currently subscribed.</summary>
    bool IsMixTrackSubscribed => false;

    /// <summary>Whether mix-track playout is temporarily muted during a <c>Direct -&gt; Mixed</c> crossover.</summary>
    bool IsMixTrackPlayoutMuted => false;

    /// <summary>Identities whose raw microphone tracks are currently subscribed locally.</summary>
    IReadOnlySet<string> SubscribedDirectAudioIdentities => EmptyAudioMixIdentitySet;

    /// <summary>Raised when the audio-mix coordinator emits side-effect actions to execute on the host.</summary>
    event EventHandler<IReadOnlyList<AudioMixNativeAction>>? AudioMixActionsAvailable
    {
        add { }
        remove { }
    }

    /// <summary>
    /// Supplies initial persisted per-speaker preferences (<c>volume</c>, <c>muted</c>, <c>split</c>)
    /// to embed inside <c>mumbo_voice_connect</c> / <c>mumbo_voice_switch_connect</c> pre-connect.
    /// </summary>
    void SetInitialAudioMixSpeakers(IReadOnlyDictionary<string, SpeakerMixPreference>? speakers) { }

    /// <summary>Configures the native/managed audio-mix router for the active session.</summary>
    Task<int> ConfigureAudioMixAsync(
        AudioMixSessionConfigPayload config,
        CancellationToken cancellationToken = default) =>
        Task.FromResult(Interop.MumboVoiceNative.StatusOk);

    /// <summary>Feeds a single event into the audio-mix router/coordinator.</summary>
    Task<int> PushAudioMixEventAsync(
        AudioMixNativeEventPayload audioMixEvent,
        CancellationToken cancellationToken = default) =>
        Task.FromResult(Interop.MumboVoiceNative.StatusOk);

    /// <summary>Drains pending side-effect actions emitted by the audio-mix coordinator.</summary>
    IReadOnlyList<AudioMixNativeAction> PollAudioMixActions() => [];

    /// <summary>Refreshes and returns the latest redacted <see cref="AudioMixNativeStatus"/>.</summary>
    AudioMixNativeStatus GetAudioMixStatus() => AudioMixStatus;

    /// <summary>
    /// Applies local playback gain for a direct or split-out speaker.
    /// Must be a no-op for non-split speakers while in <see cref="DownlinkAudioMode.Mixed"/> mode.
    /// </summary>
    void SetLocalParticipantGain(string identity, float linearGain) { }

    /// <summary>
    /// Temporarily mutes or unmutes mix-track playout during a <c>Direct -&gt; Mixed</c> crossover
    /// to prevent double audio. Always reset to <see langword="false"/> on completion, failure, or room change.
    /// </summary>
    void SetMixTrackPlayoutMuted(bool muted) { }

    /// <summary>
    /// Evaluates identity-first subscription routing (Ruling #1861) for a remote audio publication.
    /// </summary>
    AudioMixRouteDecision EvaluateAudioTrackRoute(RemoteAudioPublicationDescriptor publication) =>
        new AudioMixRoutePolicy(
            EffectiveMode: AudioMixStatus.EffectiveMode,
            OwnIdentity: Participants.FirstOrDefault(p => p.IsLocal)?.Identity ?? string.Empty,
            MixerIdentity: AudioMixConstants.DefaultMixerIdentity,
            MixTrackName: string.Empty,
            SplitIdentities: new HashSet<string>(AudioMixStatus.SplitIdentities, StringComparer.Ordinal),
            E2eeActive: E2eeStatus.Enabled,
            HasE2eeKey: E2eeStatus.Enabled,
            MixerPresent: AudioMixStatus.EffectiveMode == DownlinkAudioMode.Mixed).Decide(publication);

    private static readonly IReadOnlySet<string> EmptyAudioMixIdentitySet =
        new HashSet<string>(StringComparer.Ordinal);
}

/// <summary>
/// Offline in-memory <see cref="IVoiceTransport"/> used for unit testing and UI previews
/// until the LiveKit Rust voice adapter (<c>core/mumbo-voice</c>) is linked.
/// </summary>
public sealed class MockVoiceTransport : IVoiceTransport
{
    private readonly List<ParticipantState> _participants = [];
    private readonly HashSet<string> _subscribedVideoTrackSids = new(StringComparer.Ordinal);
    private readonly Dictionary<string, float> _screenAudioVolumes = new(StringComparer.Ordinal);
    private readonly Dictionary<string, LiveVideoTrackSnapshot> _videoTracks = new(StringComparer.Ordinal);
    private float _defaultScreenAudioVolume = LiveStageConstants.DefaultScreenAudioVolume;
    private LocalScreenShareSnapshot _localScreenShare = LocalScreenShareSnapshot.Default;
    private List<AudioDeviceInfo> _inputDevices =
    [
        new AudioDeviceInfo(
            Id: "mock-input-default",
            Name: "Default Microphone",
            Kind: "input",
            Index: 0,
            IsDefault: true),
    ];
    private List<AudioDeviceInfo> _outputDevices =
    [
        new AudioDeviceInfo(
            Id: "mock-output-default",
            Name: "Default Speakers",
            Kind: "output",
            Index: 0,
            IsDefault: true),
    ];

    public VoiceConnectionState ConnectionState { get; private set; } = VoiceConnectionState.Disconnected;

    public string? ActiveChannelId { get; private set; }

    public string? ActiveRoomName { get; private set; }

    public bool IsMuted { get; private set; }

    public bool IsDeafened { get; private set; }

    public bool IsTransmitting { get; private set; }

    public string? SelectedInputDeviceId { get; private set; }

    public string? SelectedOutputDeviceId { get; private set; }

    public AudioQualityProfile AudioQualityProfile { get; private set; } = AudioQualityProfile.Voice;

    public uint AudioBitrateBps { get; private set; } = AudioQualityDefaults.DefaultBitrateBps;

    public bool HiResAudioEnabled { get; private set; }

    public bool AutoGainControlEnabled { get; private set; } = true;

    public AudioRole AudioRole { get; private set; } = AudioRole.NonDuckingMedia;

    public AudioRoleStatus AudioRoleStatus => BuildAudioRoleStatus();

    public LoopbackMode LoopbackMode { get; private set; } = LoopbackMode.Off;

    public double LoopbackGain { get; private set; } = LoopbackDefaults.DefaultGain;

    public bool IsLoopbackUplinkPaused { get; private set; }

    public float LoopbackAudioLevel => IsDeafened || LoopbackMode == LoopbackMode.Off ? 0f : _loopbackAudioLevel;

    public LoopbackTelemetry? LoopbackTelemetry { get; private set; }

    public bool IsLocalMicPreviewActive => _localMicPreviewLeaseCount > 0;

    public float LocalMicPreviewLevel => IsLocalMicPreviewActive ? _localMicPreviewLevel : 0f;

    public float LocalInputMonitorLevel => ConnectionState == VoiceConnectionState.Disconnected ? 0f : _localInputMonitorLevel;

    public float LocalInputMonitorDbfs => ConnectionState == VoiceConnectionState.Disconnected
        ? Interop.MumboVoiceNative.MinMonitorDbfs
        : _localInputMonitorDbfs;

    public bool IsPostVadGateOpen { get; private set; }

    public bool IsPttActive { get; private set; }

    public TransmitMode LocalTransmitMode { get; private set; } = TransmitMode.VoiceActivity;

    private float _loopbackAudioLevel;
    private int _localMicPreviewLeaseCount;
    private float _localMicPreviewLevel;
    private float _localInputMonitorLevel;
    private float _localInputMonitorDbfs = Interop.MumboVoiceNative.MinMonitorDbfs;
    private ulong _nextSwitchGeneration;
    private ulong _activeSwitchGeneration;
    private string? _activeServerUrl;
    private string? _activeStreamServerUrl;
    private StreamRoomStatusSnapshot _streamRoomStatus = StreamRoomStatusSnapshot.Disconnected;

    public string? ActiveVoiceServerUrl => _activeServerUrl;

    public string? ActiveStreamServerUrl => _activeStreamServerUrl;

    public StreamRoomStatusSnapshot StreamRoomStatus => _streamRoomStatus;

    /// <summary>Number of secondary Live-Stream room connect attempts recorded by this mock.</summary>
    public int StreamRoomConnectCount { get; private set; }

    /// <summary>Number of secondary Live-Stream room disconnects recorded by this mock.</summary>
    public int StreamRoomDisconnectCount { get; private set; }

    /// <summary>Always <see langword="false"/> — enforces zero microphone capture on the secondary stream room.</summary>
    public bool StreamRoomMicrophoneCaptured { get; private set; }

    /// <summary>Last parameters passed to <see cref="ConnectStreamRoomAsync"/> (never log raw tokens).</summary>
    public StreamRoomJoinParams? LastStreamRoomJoinParams { get; private set; }

    /// <summary>When <see langword="true"/>, <see cref="ConnectStreamRoomAsync"/> simulates a Node B failure without affecting Voice.</summary>
    public bool SimulateStreamRoomFailure { get; set; }

    /// <summary>Optional raw error string used when <see cref="SimulateStreamRoomFailure"/> is enabled (sanitized before surfacing).</summary>
    public string? StreamRoomFailureMessage { get; set; }

    /// <summary>Counts cold <see cref="DisconnectAsync"/> calls for cross-origin switch assertions.</summary>
    public int DisconnectCount { get; private set; }

    public ChannelSwitchStatus ChannelSwitchStatus { get; private set; } = ChannelSwitchStatus.Idle;

    public IReadOnlyList<ParticipantState> Participants => _participants.AsReadOnly();

    public event EventHandler? StateChanged;

    public event EventHandler<ChannelSwitchStatus>? SwitchStatusChanged;

    public event EventHandler<IReadOnlyList<AudioMixNativeAction>>? AudioMixActionsAvailable;

    private AudioMixNativeStatus _audioMixStatus = AudioMixNativeStatus.Default;
    private string _audioMixOwnIdentity = string.Empty;
    private string _audioMixMixerIdentity = AudioMixConstants.DefaultMixerIdentity;
    private string _audioMixTrackName = string.Empty;
    private string? _audioMixTrackSid;
    private bool _audioMixMixerPresent;
    private bool _audioMixTrackSubscribed;
    private bool _isMixTrackPlayoutMuted;
    private bool _audioMixE2eeLocked;
    private bool _audioMixServerSupported;
    private ulong _audioMixRevision;
    private ulong _audioMixAppliedRevision;
    private ulong? _pendingModeSwitchRevision;
    private bool _pendingModeSwitchAcked;
    private bool _pendingModeSwitchMixSubscribed;
    private readonly Dictionary<string, SpeakerMixPreference> _audioMixSpeakers = new(StringComparer.Ordinal);
    private readonly Dictionary<string, ulong> _pendingSplitRevisions = new(StringComparer.Ordinal);
    private readonly HashSet<string> _confirmedSplitIdentities = new(StringComparer.Ordinal);
    private readonly HashSet<string> _subscribedDirectIdentities = new(StringComparer.Ordinal);
    private readonly Dictionary<string, float> _appliedLocalGains = new(StringComparer.Ordinal);
    private readonly List<AudioMixNativeAction> _pendingAudioMixActions = [];
    private readonly List<string> _recordedAudioMixOperations = [];
    private Dictionary<string, SpeakerMixPreference>? _initialAudioMixSpeakers;

    public bool SupportsAudioMixRouter => true;

    public AudioMixNativeStatus AudioMixStatus => _audioMixStatus;

    public bool IsMixTrackSubscribed => _audioMixTrackSubscribed;

    public bool IsMixTrackPlayoutMuted => _isMixTrackPlayoutMuted;

    public IReadOnlySet<string> SubscribedDirectAudioIdentities =>
        new HashSet<string>(_subscribedDirectIdentities, StringComparer.Ordinal);

    /// <summary>Snapshot of local gains applied directly to raw speaker tracks (for offline tests).</summary>
    public IReadOnlyDictionary<string, float> AppliedLocalGains =>
        new Dictionary<string, float>(_appliedLocalGains, StringComparer.Ordinal);

    /// <summary>Ordered log of subscription/mute/gain operations for anti-double-audio ordering assertions.</summary>
    public IReadOnlyList<string> RecordedAudioMixOperations => _recordedAudioMixOperations.AsReadOnly();

    /// <summary>Published mix track SID currently tracked by the mock router (for SID race testing).</summary>
    public string? ActiveMixTrackSid => _audioMixTrackSid;

    /// <summary>Snapshot of initial <c>audio_mix_speakers</c> observed during the most recent connect (for cold-switch tests).</summary>
    public IReadOnlyDictionary<string, SpeakerMixPreference>? LastConnectedInitialAudioMixSpeakers { get; private set; }

    /// <summary>
    /// When <see langword="true"/> (default), emitting <see cref="AudioMixNativeActionKind.SubscribeMix"/>
    /// while a published mix track SID is known immediately marks the mix track as subscribed,
    /// simulating a healthy LiveKit SFU. Set to <see langword="false"/> to test grace timeouts and
    /// delayed subscribe/unsubscribe SID races deterministically.
    /// </summary>
    public bool AutoSubscribeMixTrackOnRequest { get; set; } = true;

    /// <summary>Clears <see cref="RecordedAudioMixOperations"/> for clean test phase assertions.</summary>
    public void ClearRecordedAudioMixOperations() => _recordedAudioMixOperations.Clear();

    public void SetInitialAudioMixSpeakers(IReadOnlyDictionary<string, SpeakerMixPreference>? speakers)
    {
        if (speakers is null || speakers.Count == 0)
        {
            _initialAudioMixSpeakers = null;
            return;
        }

        _initialAudioMixSpeakers = new Dictionary<string, SpeakerMixPreference>(speakers.Count, StringComparer.Ordinal);
        foreach ((string id, SpeakerMixPreference pref) in speakers)
        {
            if (AudioMixConstants.IsValidSpeakerIdentity(id, _audioMixMixerIdentity))
            {
                _initialAudioMixSpeakers[id] = pref.Clamped();
            }
        }
    }

    public Task<int> ConfigureAudioMixAsync(
        AudioMixSessionConfigPayload config,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(config);
        cancellationToken.ThrowIfCancellationRequested();
        if (config.Speakers is not null
            && !AudioMixConstants.TryValidateSpeakerPreferences(config.Speakers, out _, config.MixerIdentity))
        {
            return Task.FromResult(Interop.MumboVoiceNative.ErrInvalidArg);
        }

        List<AudioMixNativeAction> actions = ApplyAudioMixConfigure(config);
        QueueAndNotifyAudioMixActions(actions);
        RaiseStateChanged();
        return Task.FromResult(Interop.MumboVoiceNative.StatusOk);
    }

    public Task<int> PushAudioMixEventAsync(
        AudioMixNativeEventPayload audioMixEvent,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(audioMixEvent);
        cancellationToken.ThrowIfCancellationRequested();
        if (audioMixEvent.Speakers is not null
            && !AudioMixConstants.TryValidateSpeakerPreferences(audioMixEvent.Speakers, out _, _audioMixMixerIdentity))
        {
            return Task.FromResult(Interop.MumboVoiceNative.ErrInvalidArg);
        }

        List<AudioMixNativeAction> actions = ApplyAudioMixEvent(audioMixEvent);
        QueueAndNotifyAudioMixActions(actions);
        RaiseStateChanged();
        return Task.FromResult(Interop.MumboVoiceNative.StatusOk);
    }

    public IReadOnlyList<AudioMixNativeAction> PollAudioMixActions()
    {
        if (_pendingAudioMixActions.Count == 0)
        {
            return [];
        }

        AudioMixNativeAction[] drained = _pendingAudioMixActions.ToArray();
        _pendingAudioMixActions.Clear();
        return drained;
    }

    public AudioMixNativeStatus GetAudioMixStatus() => _audioMixStatus;

    public void SetLocalParticipantGain(string identity, float linearGain)
    {
        if (string.IsNullOrWhiteSpace(identity)
            || AudioMixConstants.IsMixerIdentity(identity, _audioMixMixerIdentity))
        {
            return;
        }

        // Non-split speakers in Mixed mode MUST NOT write local track gain on unsubscribed tracks.
        if (_audioMixStatus.EffectiveMode == DownlinkAudioMode.Mixed
            && !_confirmedSplitIdentities.Contains(identity)
            && !_subscribedDirectIdentities.Contains(identity))
        {
            return;
        }

        float clamped = (float)AudioMixConstants.ClampSpeakerVolume(linearGain);
        _appliedLocalGains[identity] = clamped;
        _recordedAudioMixOperations.Add($"local_gain:{identity}:{clamped:0.###}");
    }

    public void SetMixTrackPlayoutMuted(bool muted)
    {
        if (_isMixTrackPlayoutMuted != muted)
        {
            _isMixTrackPlayoutMuted = muted;
            _recordedAudioMixOperations.Add(muted ? "mix_playout_mute:true" : "mix_playout_mute:false");
        }
    }

    public AudioMixRouteDecision EvaluateAudioTrackRoute(RemoteAudioPublicationDescriptor publication)
    {
        var policy = new AudioMixRoutePolicy(
            EffectiveMode: _audioMixStatus.EffectiveMode,
            OwnIdentity: _audioMixOwnIdentity,
            MixerIdentity: _audioMixMixerIdentity,
            MixTrackName: _audioMixTrackName,
            SplitIdentities: new HashSet<string>(_confirmedSplitIdentities, StringComparer.Ordinal),
            E2eeActive: _audioMixE2eeLocked || _e2eeStatus.Enabled,
            HasE2eeKey: _audioMixE2eeLocked || _e2eeStatus.Enabled,
            MixerPresent: _audioMixStatus.EffectiveMode == DownlinkAudioMode.Mixed || _audioMixMixerPresent);
        return policy.Decide(publication);
    }

    /// <summary>
    /// Simulates a LiveKit <c>TrackSubscribed</c> event gated by the same identity-first policy (Ruling #1861)
    /// to verify race double-audio prevention offline.
    /// </summary>
    public AudioMixRouteDecision SimulateRemoteTrackSubscribed(RemoteAudioPublicationDescriptor publication)
    {
        AudioMixRouteDecision decision = EvaluateAudioTrackRoute(publication);
        if (AudioMixConstants.IsMixerIdentity(publication.ParticipantIdentity, _audioMixMixerIdentity))
        {
            if (decision.Decision == AudioMixSubscriptionDecision.Subscribe)
            {
                if (!string.IsNullOrWhiteSpace(publication.TrackSid))
                {
                    _audioMixTrackSid = publication.TrackSid;
                }

                _ = ApplyAudioMixEvent(AudioMixNativeEventPayload.MixTrackSubscribed());
            }
            else
            {
                _recordedAudioMixOperations.Add($"gate_reject_subscribed:{publication.ParticipantIdentity}:{publication.TrackName}");
            }
        }
        else if (publication.Source == RemoteAudioTrackSourceKind.Microphone)
        {
            if (decision.Decision == AudioMixSubscriptionDecision.Subscribe)
            {
                _subscribedDirectIdentities.Add(publication.ParticipantIdentity);
                _recordedAudioMixOperations.Add($"direct_subscribed:{publication.ParticipantIdentity}");
            }
            else
            {
                _subscribedDirectIdentities.Remove(publication.ParticipantIdentity);
                _recordedAudioMixOperations.Add($"gate_reject_subscribed:{publication.ParticipantIdentity}:{publication.TrackName}");
            }
        }

        return decision;
    }

    /// <summary>Adds or updates a remote participant in the mock room (strictly filtering <c>mumbo-mixer</c>).</summary>
    public void SimulateRemoteParticipantJoined(
        string identity,
        string? displayName = null,
        bool isSpeaking = false,
        bool isMuted = false,
        float audioLevel = 0f)
    {
        if (string.IsNullOrWhiteSpace(identity))
        {
            return;
        }

        if (AudioMixConstants.IsMixerIdentity(identity, _audioMixMixerIdentity))
        {
            List<AudioMixNativeAction> mixerActions = ApplyAudioMixEvent(AudioMixNativeEventPayload.MixerPresence(true));
            QueueAndNotifyAudioMixActions(mixerActions);
            RaiseStateChanged();
            return;
        }

        int existingIdx = _participants.FindIndex(p => string.Equals(p.Identity, identity, StringComparison.Ordinal));
        var state = new ParticipantState(
            Identity: identity,
            DisplayName: string.IsNullOrWhiteSpace(displayName) ? identity : displayName,
            IsSpeaking: isSpeaking,
            IsMuted: isMuted,
            IsDeafened: false,
            IsLocal: false,
            AudioLevel: audioLevel);
        if (existingIdx >= 0)
        {
            _participants[existingIdx] = state;
        }
        else
        {
            _participants.Add(state);
        }

        List<AudioMixNativeAction> actions = ApplyAudioMixEvent(AudioMixNativeEventPayload.RemoteParticipantJoined(identity));
        QueueAndNotifyAudioMixActions(actions);
        RaiseStateChanged();
    }

    /// <summary>Updates SFU active-speaker status for a remote participant without requiring a raw audio track.</summary>
    public void SimulateRemoteParticipantSpeaking(string identity, bool isSpeaking, float audioLevel = 0f)
    {
        if (string.IsNullOrWhiteSpace(identity)
            || AudioMixConstants.IsMixerIdentity(identity, _audioMixMixerIdentity))
        {
            return;
        }

        int idx = _participants.FindIndex(p => string.Equals(p.Identity, identity, StringComparison.Ordinal));
        if (idx >= 0)
        {
            _participants[idx] = _participants[idx] with
            {
                IsSpeaking = isSpeaking,
                AudioLevel = audioLevel,
            };
            RaiseStateChanged();
        }
    }

    /// <summary>Removes a remote participant from the mock room (handling hidden <c>mumbo-mixer</c> disconnect).</summary>
    public void SimulateRemoteParticipantLeft(string identity)
    {
        if (string.IsNullOrWhiteSpace(identity))
        {
            return;
        }

        if (AudioMixConstants.IsMixerIdentity(identity, _audioMixMixerIdentity))
        {
            List<AudioMixNativeAction> mixerActions = ApplyAudioMixEvent(AudioMixNativeEventPayload.MixerPresence(false));
            QueueAndNotifyAudioMixActions(mixerActions);
            RaiseStateChanged();
            return;
        }

        _participants.RemoveAll(p => string.Equals(p.Identity, identity, StringComparison.Ordinal));
        List<AudioMixNativeAction> actions = ApplyAudioMixEvent(AudioMixNativeEventPayload.RemoteParticipantLeft(identity));
        QueueAndNotifyAudioMixActions(actions);
        RaiseStateChanged();
    }

    private List<AudioMixNativeAction> ApplyAudioMixConfigure(AudioMixSessionConfigPayload config)
    {
        if (!string.IsNullOrWhiteSpace(config.OwnIdentity))
        {
            _audioMixOwnIdentity = config.OwnIdentity.Trim();
        }

        _audioMixMixerIdentity = string.IsNullOrWhiteSpace(config.MixerIdentity)
            ? AudioMixConstants.DefaultMixerIdentity
            : config.MixerIdentity.Trim();
        _audioMixTrackName = !string.IsNullOrWhiteSpace(config.MixTrackName)
            ? config.MixTrackName
            : AudioMixConstants.MixTrackNameFor(_audioMixOwnIdentity);

        DownlinkAudioMode tokenMode = DownlinkAudioModeExtensions.ParseOrDirect(config.Mode);
        AudioMixReason tokenReason = AudioMixReasonExtensions.Parse(config.Reason);
        bool e2eeNow = config.E2eeActive || config.HasE2eeKey || tokenReason == AudioMixReason.E2ee;
        _audioMixE2eeLocked = e2eeNow;
        _audioMixServerSupported = !e2eeNow && (config.ServerAudioMixSupported ?? (tokenReason != AudioMixReason.MixerUnavailable));
        _pendingModeSwitchRevision = null;
        _pendingModeSwitchAcked = false;
        _pendingModeSwitchMixSubscribed = false;
        _pendingSplitRevisions.Clear();
        _confirmedSplitIdentities.Clear();
        _isMixTrackPlayoutMuted = false;

        if (config.Speakers is not null)
        {
            _audioMixSpeakers.Clear();
            foreach ((string id, SpeakerMixPreference pref) in config.Speakers)
            {
                if (AudioMixConstants.IsValidSpeakerIdentity(id, _audioMixMixerIdentity)
                    && !string.Equals(id, _audioMixOwnIdentity, StringComparison.Ordinal))
                {
                    _audioMixSpeakers[id] = pref.Clamped();
                }
            }
        }

        var actions = new List<AudioMixNativeAction>();
        if (_audioMixE2eeLocked || tokenMode == DownlinkAudioMode.Direct)
        {
            AudioMixReason effectiveReason = _audioMixE2eeLocked ? AudioMixReason.E2ee : tokenReason;
            string rawReason = _audioMixE2eeLocked ? "e2ee" : (string.IsNullOrWhiteSpace(config.Reason) ? effectiveReason.ToWireName() : config.Reason);
            _audioMixTrackSubscribed = false;
            actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.FallbackToDirect, Reason: effectiveReason, RawReason: rawReason));
            foreach (ParticipantState p in _participants)
            {
                if (!p.IsLocal && _subscribedDirectIdentities.Add(p.Identity))
                {
                    actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.SubscribeDirect, Identity: p.Identity));
                    _recordedAudioMixOperations.Add($"subscribe_direct:{p.Identity}");
                }
            }

            actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.UnsubscribeMix));
            _recordedAudioMixOperations.Add("unsubscribe_mix");
            UpdateAudioMixStatus(DownlinkAudioMode.Direct, DownlinkAudioMode.Direct, effectiveReason, rawReason);
            return actions;
        }

        // Mixed mode active.
        UpdateAudioMixStatus(DownlinkAudioMode.Mixed, DownlinkAudioMode.Mixed, AudioMixReason.Default, "default");
        if (_audioMixMixerPresent && !string.IsNullOrEmpty(_audioMixTrackSid) && !_audioMixTrackSubscribed)
        {
            actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.SubscribeMix));
            _recordedAudioMixOperations.Add("subscribe_mix");
            if (AutoSubscribeMixTrackOnRequest)
            {
                _audioMixTrackSubscribed = true;
            }
        }

        if (_audioMixSpeakers.Count > 0)
        {
            ulong rev = AllocAudioMixRevision();
            foreach ((string id, SpeakerMixPreference pref) in _audioMixSpeakers)
            {
                if (pref.Split && _participants.Any(p => !p.IsLocal && string.Equals(p.Identity, id, StringComparison.Ordinal)))
                {
                    _pendingSplitRevisions[id] = rev;
                }
            }

            actions.Add(new AudioMixNativeAction(
                AudioMixNativeActionKind.PushPreferences,
                Revision: rev,
                Mode: DownlinkAudioMode.Mixed,
                Speakers: new Dictionary<string, SpeakerMixPreference>(_audioMixSpeakers, StringComparer.Ordinal)));
            UpdateAudioMixStatus(DownlinkAudioMode.Mixed, DownlinkAudioMode.Mixed, AudioMixReason.Default, "default");
        }

        return actions;
    }

    private List<AudioMixNativeAction> ApplyAudioMixEvent(AudioMixNativeEventPayload ev)
    {
        var actions = new List<AudioMixNativeAction>();
        switch (ev.Type)
        {
            case "hydrate_speaker_preferences":
            {
                _audioMixSpeakers.Clear();
                if (ev.Speakers is not null)
                {
                    foreach ((string id, SpeakerMixPreference pref) in ev.Speakers)
                    {
                        if (AudioMixConstants.IsValidSpeakerIdentity(id, _audioMixMixerIdentity)
                            && !string.Equals(id, _audioMixOwnIdentity, StringComparison.Ordinal))
                        {
                            _audioMixSpeakers[id] = pref.Clamped();
                        }
                    }
                }

                UpdateAudioMixStatus(_audioMixStatus.RequestedMode, _audioMixStatus.EffectiveMode, _audioMixStatus.Reason, _audioMixStatus.RawReason);
                break;
            }
            case "set_mode":
            {
                DownlinkAudioMode target = DownlinkAudioModeExtensions.ParseOrDirect(ev.Mode);
                if (target == DownlinkAudioMode.Direct)
                {
                    bool wasMixed = _audioMixStatus.EffectiveMode == DownlinkAudioMode.Mixed
                        || _audioMixTrackSubscribed
                        || _pendingModeSwitchRevision is not null;
                    _pendingModeSwitchRevision = null;
                    _pendingModeSwitchAcked = false;
                    _pendingModeSwitchMixSubscribed = false;
                    _pendingSplitRevisions.Clear();
                    _isMixTrackPlayoutMuted = false;

                    AudioMixReason reason = _audioMixE2eeLocked ? AudioMixReason.E2ee : AudioMixReason.ClientOverride;
                    if (wasMixed)
                    {
                        _audioMixTrackSubscribed = false;
                        actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.UnsubscribeMix));
                        _recordedAudioMixOperations.Add("unsubscribe_mix");
                    }

                    foreach (ParticipantState p in _participants)
                    {
                        if (!p.IsLocal && !_subscribedDirectIdentities.Contains(p.Identity))
                        {
                            _subscribedDirectIdentities.Add(p.Identity);
                            float gain = _audioMixSpeakers.TryGetValue(p.Identity, out SpeakerMixPreference? sp)
                                ? sp.EffectiveGain
                                : 1.0f;
                            actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.SubscribeDirect, Identity: p.Identity));
                            actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.ApplyLocalGain, Identity: p.Identity, Gain: gain));
                            _recordedAudioMixOperations.Add($"subscribe_direct:{p.Identity}");
                        }
                    }

                    ulong rev = AllocAudioMixRevision();
                    actions.Add(new AudioMixNativeAction(
                        AudioMixNativeActionKind.PushPreferences,
                        Revision: rev,
                        Mode: DownlinkAudioMode.Direct,
                        Speakers: new Dictionary<string, SpeakerMixPreference>(_audioMixSpeakers, StringComparer.Ordinal)));
                    UpdateAudioMixStatus(DownlinkAudioMode.Direct, DownlinkAudioMode.Direct, reason, reason.ToWireName());
                }
                else
                {
                    if (_audioMixE2eeLocked || !_audioMixServerSupported)
                    {
                        break;
                    }

                    if (_audioMixStatus.EffectiveMode == DownlinkAudioMode.Mixed || _pendingModeSwitchRevision is not null)
                    {
                        break;
                    }

                    ulong rev = AllocAudioMixRevision();
                    _pendingModeSwitchRevision = rev;
                    _pendingModeSwitchAcked = false;
                    _pendingModeSwitchMixSubscribed = _audioMixTrackSubscribed;
                    actions.Add(new AudioMixNativeAction(
                        AudioMixNativeActionKind.PushPreferences,
                        Revision: rev,
                        Mode: DownlinkAudioMode.Mixed,
                        Speakers: new Dictionary<string, SpeakerMixPreference>(_audioMixSpeakers, StringComparer.Ordinal)));
                    if (!string.IsNullOrEmpty(_audioMixTrackSid) && !_audioMixTrackSubscribed)
                    {
                        actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.SubscribeMix));
                        _recordedAudioMixOperations.Add("subscribe_mix");
                        if (AutoSubscribeMixTrackOnRequest)
                        {
                            _audioMixTrackSubscribed = true;
                            _pendingModeSwitchMixSubscribed = true;
                        }
                    }

                    UpdateAudioMixStatus(DownlinkAudioMode.Mixed, _audioMixStatus.EffectiveMode, _audioMixStatus.Reason, _audioMixStatus.RawReason);
                }

                break;
            }
            case "mixer_presence":
            {
                bool present = ev.Present == true;
                _audioMixMixerPresent = present;
                if (present)
                {
                    if ((_audioMixStatus.EffectiveMode == DownlinkAudioMode.Mixed || _pendingModeSwitchRevision is not null)
                        && !string.IsNullOrEmpty(_audioMixTrackSid)
                        && !_audioMixTrackSubscribed)
                    {
                        actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.SubscribeMix));
                        _recordedAudioMixOperations.Add("subscribe_mix");
                        if (AutoSubscribeMixTrackOnRequest)
                        {
                            _audioMixTrackSubscribed = true;
                            if (_pendingModeSwitchRevision is not null)
                            {
                                _pendingModeSwitchMixSubscribed = true;
                            }
                        }
                    }
                }
                else
                {
                    _audioMixTrackSid = null;
                    if (_audioMixStatus.EffectiveMode == DownlinkAudioMode.Mixed)
                    {
                        _audioMixTrackSubscribed = false;
                        _pendingModeSwitchRevision = null;
                        _pendingSplitRevisions.Clear();
                        _isMixTrackPlayoutMuted = false;
                        actions.Add(new AudioMixNativeAction(
                            AudioMixNativeActionKind.FallbackToDirect,
                            Reason: AudioMixReason.MixerUnavailable,
                            RawReason: "mixer_unavailable"));
                        foreach (ParticipantState p in _participants)
                        {
                            if (!p.IsLocal && _subscribedDirectIdentities.Add(p.Identity))
                            {
                                actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.SubscribeDirect, Identity: p.Identity));
                                _recordedAudioMixOperations.Add($"subscribe_direct:{p.Identity}");
                            }
                        }

                        actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.UnsubscribeMix));
                        _recordedAudioMixOperations.Add("unsubscribe_mix");
                        UpdateAudioMixStatus(_audioMixStatus.RequestedMode, DownlinkAudioMode.Direct, AudioMixReason.MixerUnavailable, "mixer_unavailable");
                    }
                }

                break;
            }
            case "mix_track_published":
            {
                string sid = ev.Sid ?? string.Empty;
                _audioMixMixerPresent = true;
                if (!string.IsNullOrEmpty(_audioMixTrackSid)
                    && !string.IsNullOrEmpty(sid)
                    && !string.Equals(_audioMixTrackSid, sid, StringComparison.Ordinal))
                {
                    _audioMixTrackSubscribed = false;
                    _pendingModeSwitchMixSubscribed = false;
                }

                _audioMixTrackSid = sid;
                if ((_audioMixStatus.EffectiveMode == DownlinkAudioMode.Mixed || _pendingModeSwitchRevision is not null)
                    && !_audioMixTrackSubscribed)
                {
                    actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.SubscribeMix));
                    _recordedAudioMixOperations.Add("subscribe_mix");
                    if (AutoSubscribeMixTrackOnRequest && !string.IsNullOrEmpty(sid))
                    {
                        _audioMixTrackSubscribed = true;
                        if (_pendingModeSwitchRevision is not null)
                        {
                            _pendingModeSwitchMixSubscribed = true;
                            if (_pendingModeSwitchAcked)
                            {
                                CompleteMockTransitionToMixed(actions);
                            }
                        }
                    }
                }

                break;
            }
            case "mix_track_subscribed":
            {
                _audioMixMixerPresent = true;
                _audioMixTrackSubscribed = true;
                if (_pendingModeSwitchRevision is not null)
                {
                    _pendingModeSwitchMixSubscribed = true;
                    if (_pendingModeSwitchAcked)
                    {
                        CompleteMockTransitionToMixed(actions);
                    }
                }
                else if (_audioMixStatus.EffectiveMode == DownlinkAudioMode.Direct)
                {
                    _audioMixTrackSubscribed = false;
                    actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.UnsubscribeMix));
                    _recordedAudioMixOperations.Add("unsubscribe_mix");
                }

                break;
            }
            case "mix_track_unsubscribed":
            {
                // Ignore stale SID from an older mix track publication (Stage 2 red line).
                if (IsStaleMixSid(ev.Sid))
                {
                    break;
                }

                // Local unsubscribe keeps _audioMixTrackSid intact so rapid Mixed->Direct->Mixed can re-subscribe.
                _audioMixTrackSubscribed = false;
                _pendingModeSwitchMixSubscribed = false;
                break;
            }
            case "mix_track_unpublished":
            {
                if (IsStaleMixSid(ev.Sid))
                {
                    break;
                }

                _audioMixTrackSubscribed = false;
                _audioMixTrackSid = null;
                _pendingModeSwitchMixSubscribed = false;
                break;
            }
            case "request_split":
            {
                string id = ev.Identity ?? string.Empty;
                if (!AudioMixConstants.IsValidSpeakerIdentity(id, _audioMixMixerIdentity)
                    || string.Equals(id, _audioMixOwnIdentity, StringComparison.Ordinal))
                {
                    break;
                }

                SpeakerMixPreference current = _audioMixSpeakers.TryGetValue(id, out SpeakerMixPreference? existing)
                    ? existing
                    : new SpeakerMixPreference();
                _audioMixSpeakers[id] = current with { Split = true };
                if (_audioMixStatus.EffectiveMode == DownlinkAudioMode.Mixed
                    && !_confirmedSplitIdentities.Contains(id))
                {
                    ulong rev = AllocAudioMixRevision();
                    _pendingSplitRevisions[id] = rev;
                    actions.Add(new AudioMixNativeAction(
                        AudioMixNativeActionKind.PushPreferences,
                        Revision: rev,
                        Mode: _audioMixStatus.RequestedMode,
                        Speakers: new Dictionary<string, SpeakerMixPreference>(_audioMixSpeakers, StringComparer.Ordinal)));
                    UpdateAudioMixStatus(_audioMixStatus.RequestedMode, _audioMixStatus.EffectiveMode, _audioMixStatus.Reason, _audioMixStatus.RawReason);
                }

                break;
            }
            case "request_refold":
            {
                string id = ev.Identity ?? string.Empty;
                if (!AudioMixConstants.IsValidSpeakerIdentity(id, _audioMixMixerIdentity))
                {
                    break;
                }

                if (_audioMixSpeakers.TryGetValue(id, out SpeakerMixPreference? existing))
                {
                    _audioMixSpeakers[id] = existing with { Split = false };
                }

                _pendingSplitRevisions.Remove(id);
                bool wasSplit = _confirmedSplitIdentities.Remove(id);
                if (_audioMixStatus.EffectiveMode == DownlinkAudioMode.Mixed)
                {
                    if (wasSplit || _subscribedDirectIdentities.Contains(id))
                    {
                        _subscribedDirectIdentities.Remove(id);
                        actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.UnsubscribeDirect, Identity: id));
                        _recordedAudioMixOperations.Add($"unsubscribe_direct:{id}");
                    }

                    ulong rev = AllocAudioMixRevision();
                    actions.Add(new AudioMixNativeAction(
                        AudioMixNativeActionKind.PushPreferences,
                        Revision: rev,
                        Mode: _audioMixStatus.RequestedMode,
                        Speakers: new Dictionary<string, SpeakerMixPreference>(_audioMixSpeakers, StringComparer.Ordinal)));
                    UpdateAudioMixStatus(_audioMixStatus.RequestedMode, _audioMixStatus.EffectiveMode, _audioMixStatus.Reason, _audioMixStatus.RawReason);
                }

                break;
            }
            case "preferences_acked":
            {
                ulong applied = ev.AppliedRevision ?? 0;
                if (applied <= _audioMixAppliedRevision)
                {
                    break;
                }

                _audioMixAppliedRevision = applied;
                List<string> ready = _pendingSplitRevisions
                    .Where(kv => applied >= kv.Value)
                    .Select(kv => kv.Key)
                    .ToList();
                foreach (string id in ready)
                {
                    _pendingSplitRevisions.Remove(id);
                    _confirmedSplitIdentities.Add(id);
                    if (_subscribedDirectIdentities.Add(id))
                    {
                        actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.SubscribeDirect, Identity: id));
                        _recordedAudioMixOperations.Add($"subscribe_direct:{id}");
                        float gain = _audioMixSpeakers.TryGetValue(id, out SpeakerMixPreference? sp)
                            ? sp.EffectiveGain
                            : 1.0f;
                        actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.ApplyLocalGain, Identity: id, Gain: gain));
                    }
                }

                if (_pendingModeSwitchRevision is ulong pendingRev && applied >= pendingRev)
                {
                    _pendingModeSwitchAcked = true;
                    if (_pendingModeSwitchMixSubscribed)
                    {
                        CompleteMockTransitionToMixed(actions);
                    }
                }

                UpdateAudioMixStatus(_audioMixStatus.RequestedMode, _audioMixStatus.EffectiveMode, _audioMixStatus.Reason, _audioMixStatus.RawReason);
                break;
            }
            case "remote_participant_joined":
            {
                string id = ev.Identity ?? string.Empty;
                if (_audioMixStatus.EffectiveMode == DownlinkAudioMode.Mixed
                    && _audioMixSpeakers.TryGetValue(id, out SpeakerMixPreference? sp)
                    && sp.Split
                    && !_confirmedSplitIdentities.Contains(id)
                    && !_pendingSplitRevisions.ContainsKey(id))
                {
                    ulong rev = AllocAudioMixRevision();
                    _pendingSplitRevisions[id] = rev;
                    actions.Add(new AudioMixNativeAction(
                        AudioMixNativeActionKind.PushPreferences,
                        Revision: rev,
                        Mode: _audioMixStatus.RequestedMode,
                        Speakers: new Dictionary<string, SpeakerMixPreference>(_audioMixSpeakers, StringComparer.Ordinal)));
                    UpdateAudioMixStatus(_audioMixStatus.RequestedMode, _audioMixStatus.EffectiveMode, _audioMixStatus.Reason, _audioMixStatus.RawReason);
                }

                break;
            }
            case "remote_participant_left":
            {
                string id = ev.Identity ?? string.Empty;
                _pendingSplitRevisions.Remove(id);
                _confirmedSplitIdentities.Remove(id);
                _subscribedDirectIdentities.Remove(id);
                UpdateAudioMixStatus(_audioMixStatus.RequestedMode, _audioMixStatus.EffectiveMode, _audioMixStatus.Reason, _audioMixStatus.RawReason);
                break;
            }
        }

        return actions;
    }

    private void CompleteMockTransitionToMixed(List<AudioMixNativeAction> actions)
    {
        _pendingModeSwitchRevision = null;
        _pendingModeSwitchAcked = false;
        _pendingModeSwitchMixSubscribed = false;

        foreach ((string id, SpeakerMixPreference pref) in _audioMixSpeakers)
        {
            if (pref.Split && _participants.Any(p => !p.IsLocal && string.Equals(p.Identity, id, StringComparison.Ordinal)))
            {
                _confirmedSplitIdentities.Add(id);
            }
        }

        actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.ReturnToMixed));
        foreach (ParticipantState p in _participants)
        {
            if (!p.IsLocal
                && !_confirmedSplitIdentities.Contains(p.Identity)
                && _subscribedDirectIdentities.Remove(p.Identity))
            {
                actions.Add(new AudioMixNativeAction(AudioMixNativeActionKind.UnsubscribeDirect, Identity: p.Identity));
                _recordedAudioMixOperations.Add($"unsubscribe_direct:{p.Identity}");
            }
        }

        _isMixTrackPlayoutMuted = false;
        _recordedAudioMixOperations.Add("mix_playout_mute:false");
        UpdateAudioMixStatus(DownlinkAudioMode.Mixed, DownlinkAudioMode.Mixed, AudioMixReason.Default, "default");
    }

    private bool IsStaleMixSid(string? incomingSid) =>
        !string.IsNullOrEmpty(incomingSid)
        && !string.IsNullOrEmpty(_audioMixTrackSid)
        && !string.Equals(incomingSid, _audioMixTrackSid, StringComparison.Ordinal);

    private ulong AllocAudioMixRevision()
    {
        _audioMixRevision = Math.Max(_audioMixRevision, _audioMixAppliedRevision) + 1;
        return _audioMixRevision;
    }

    private void UpdateAudioMixStatus(
        DownlinkAudioMode requested,
        DownlinkAudioMode effective,
        AudioMixReason reason,
        string rawReason)
    {
        List<string> splits = effective == DownlinkAudioMode.Mixed
            ? _confirmedSplitIdentities.OrderBy(s => s, StringComparer.Ordinal).ToList()
            : _audioMixSpeakers.Where(kv => kv.Value.Split).Select(kv => kv.Key).OrderBy(s => s, StringComparer.Ordinal).ToList();
        ulong? pendingRev = _audioMixRevision > _audioMixAppliedRevision ? _audioMixRevision : null;
        _audioMixStatus = new AudioMixNativeStatus(
            RequestedMode: requested,
            EffectiveMode: effective,
            Reason: reason,
            RawReason: rawReason,
            SplitIdentities: splits,
            PendingRevision: pendingRev,
            AppliedRevision: _audioMixAppliedRevision);
    }

    private void QueueAndNotifyAudioMixActions(List<AudioMixNativeAction> actions)
    {
        if (actions.Count == 0)
        {
            return;
        }

        _pendingAudioMixActions.AddRange(actions);
        AudioMixActionsAvailable?.Invoke(this, actions.AsReadOnly());
    }

    private void ResetAudioMixState()
    {
        _audioMixStatus = AudioMixNativeStatus.Default;
        _audioMixOwnIdentity = string.Empty;
        _audioMixMixerIdentity = AudioMixConstants.DefaultMixerIdentity;
        _audioMixTrackName = string.Empty;
        _audioMixTrackSid = null;
        _audioMixMixerPresent = false;
        _audioMixTrackSubscribed = false;
        _isMixTrackPlayoutMuted = false;
        _audioMixE2eeLocked = false;
        _audioMixServerSupported = false;
        _audioMixRevision = 0;
        _audioMixAppliedRevision = 0;
        _pendingModeSwitchRevision = null;
        _pendingModeSwitchAcked = false;
        _pendingModeSwitchMixSubscribed = false;
        _audioMixSpeakers.Clear();
        _pendingSplitRevisions.Clear();
        _confirmedSplitIdentities.Clear();
        _subscribedDirectIdentities.Clear();
        _pendingAudioMixActions.Clear();
    }

    public Task<ulong> BeginChannelSwitchAsync(
        string targetChannelId,
        string targetRoomName,
        string? targetServerUrl,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (string.IsNullOrWhiteSpace(targetChannelId) || string.IsNullOrWhiteSpace(targetRoomName))
        {
            return Task.FromResult(0UL);
        }

        ulong gen = ++_nextSwitchGeneration;
        _activeSwitchGeneration = gen;
        bool sameServer = ConnectionState != VoiceConnectionState.Disconnected
            && ChannelSwitchStatus.IsSameServerOrigin(_activeServerUrl, targetServerUrl);
        ChannelSwitchStatus = new ChannelSwitchStatus(
            Phase: ChannelSwitchPhase.RequestingToken,
            SwitchGeneration: gen,
            Progress: ChannelSwitchPhase.RequestingToken.GetDefaultProgress(),
            TargetChannelId: targetChannelId,
            TargetRoomName: targetRoomName,
            WarmAudioRetained: false,
            SameServer: sameServer,
            Error: null,
            UpdatedAtMs: (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        RaiseSwitchStatusChanged(ChannelSwitchStatus);
        return Task.FromResult(gen);
    }

    public Task<bool> ConnectChannelSwitchAsync(
        ulong generation,
        JoinTokenResponse token,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(token);
        cancellationToken.ThrowIfCancellationRequested();

        if (generation == 0 || generation != _activeSwitchGeneration || !ChannelSwitchStatus.IsInFlight)
        {
            return Task.FromResult(false);
        }

        bool sameServer = ConnectionState != VoiceConnectionState.Disconnected
            && ChannelSwitchStatus.IsSameServerOrigin(_activeServerUrl, token.Url);
        if (!sameServer)
        {
            // Enforce cold teardown when switching across distinct LiveKit origins.
            ResetStreamRoomState(countDisconnect: _streamRoomStatus.IsConnected || _activeStreamServerUrl is not null);
            DisconnectCount++;
            ConnectionState = VoiceConnectionState.Disconnected;
            _activeServerUrl = null;
        }
        else if (!token.StreamSplit
            || !string.Equals(token.StreamNodeId, _streamRoomStatus.StreamNodeId, StringComparison.Ordinal)
            || !string.Equals(token.LiveRoomName, _streamRoomStatus.RoomName, StringComparison.Ordinal))
        {
            ResetStreamRoomState(countDisconnect: _streamRoomStatus.IsConnected || _activeStreamServerUrl is not null);
        }

        ChannelSwitchStatus = ChannelSwitchStatus with
        {
            Phase = ChannelSwitchPhase.ConnectingMedia,
            Progress = Math.Max(ChannelSwitchStatus.Progress, ChannelSwitchPhase.ConnectingMedia.GetDefaultProgress()),
            TargetChannelId = token.ChannelId,
            TargetRoomName = token.RoomName,
            SameServer = sameServer,
            Error = null,
            UpdatedAtMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
        };
        RaiseSwitchStatusChanged(ChannelSwitchStatus);

        // Warm swap without invoking DisconnectAsync on the active same-origin room.
        ApplyConnectedState(token);
        _activeSwitchGeneration = 0;
        ChannelSwitchStatus = ChannelSwitchStatus with
        {
            Phase = ChannelSwitchPhase.Ready,
            Progress = 1.0f,
            WarmAudioRetained = sameServer,
            SameServer = sameServer,
            Error = null,
            UpdatedAtMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
        };
        RaiseSwitchStatusChanged(ChannelSwitchStatus);
        RaiseStateChanged();
        return Task.FromResult(true);
    }

    public Task CancelChannelSwitchAsync(ulong generation = 0, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (_activeSwitchGeneration != 0
            && ChannelSwitchStatus.IsInFlight
            && (generation == 0 || generation == _activeSwitchGeneration))
        {
            _activeSwitchGeneration = 0;
            ChannelSwitchStatus = ChannelSwitchStatus.Idle with
            {
                SwitchGeneration = _nextSwitchGeneration,
                UpdatedAtMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            };
            RaiseSwitchStatusChanged(ChannelSwitchStatus);
        }

        return Task.CompletedTask;
    }

    /// <summary>Replaces the simulated audio input and output device lists for testing.</summary>
    public void SetAvailableAudioDevices(
        IEnumerable<AudioDeviceInfo> inputs,
        IEnumerable<AudioDeviceInfo> outputs)
    {
        ArgumentNullException.ThrowIfNull(inputs);
        ArgumentNullException.ThrowIfNull(outputs);
        _inputDevices = [.. inputs];
        _outputDevices = [.. outputs];
    }

    public AudioDeviceList ListAudioDevices() =>
        new(
            Inputs: _inputDevices.AsReadOnly(),
            Outputs: _outputDevices.AsReadOnly(),
            SelectedInputId: SelectedInputDeviceId,
            SelectedOutputId: SelectedOutputDeviceId);

    public Task SetInputDeviceAsync(string? deviceId, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        string? normalized = AudioDeviceInfo.IsSystemDefaultSelection(deviceId) ? null : deviceId!.Trim();
        if (normalized is not null && !_inputDevices.Any(d => string.Equals(d.Id, normalized, StringComparison.Ordinal)))
        {
            throw new InvalidOperationException($"Input device not found: {normalized}");
        }

        SelectedInputDeviceId = normalized;
        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task SetOutputDeviceAsync(string? deviceId, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        string? normalized = AudioDeviceInfo.IsSystemDefaultSelection(deviceId) ? null : deviceId!.Trim();
        if (normalized is not null && !_outputDevices.Any(d => string.Equals(d.Id, normalized, StringComparison.Ordinal)))
        {
            throw new InvalidOperationException($"Output device not found: {normalized}");
        }

        SelectedOutputDeviceId = normalized;
        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task SetAudioQualityAsync(
        uint targetBitrateBps,
        bool hiResAudio,
        bool postVadAgcEnabled,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        AudioBitrateBps = targetBitrateBps == 0
            ? AudioQualityDefaults.DefaultBitrateBps
            : AudioQualityDefaults.ClampBitrateBps(targetBitrateBps);
        HiResAudioEnabled = hiResAudio;
        AutoGainControlEnabled = postVadAgcEnabled;
        AudioQualityProfile = AudioQualityDefaults.InferProfile(AudioBitrateBps, HiResAudioEnabled);
        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task SetAudioRoleAsync(AudioRole role, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        AudioRole = role;
        RaiseStateChanged();
        return Task.CompletedTask;
    }

    private AudioRoleStatus BuildAudioRoleStatus()
    {
        bool effectiveEc = !HiResAudioEnabled;
        ActiveAecMode aecMode = ConnectionState == VoiceConnectionState.Disconnected
            ? ActiveAecMode.None
            : AudioRoleDefaults.ResolveActiveAecMode(effectiveEc, hardwareAecAvailable: false);
        bool pinned = AudioRoleDefaults.IsWasapiEndpointId(SelectedInputDeviceId)
            || AudioRoleDefaults.IsWasapiEndpointId(SelectedOutputDeviceId);
        string mechanism = AudioRole == AudioRole.SystemCallMode
            ? "system_call_mode"
            : (pinned ? "wasapi_endpoint_pinned" : "wasapi_default_unpinned");
        return new AudioRoleStatus(
            AudioRole: AudioRole,
            AppliedMechanism: mechanism,
            LinuxPreAdmEnvApplied: false,
            WindowsEndpointPinned: pinned,
            ActiveAecMode: aecMode,
            EffectiveEchoCancellation: effectiveEc);
    }

    public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(token);
        cancellationToken.ThrowIfCancellationRequested();

        if (_streamRoomStatus.IsConnected || _activeStreamServerUrl is not null)
        {
            ResetStreamRoomState(countDisconnect: true);
        }

        ApplyConnectedState(token);
        RaiseStateChanged();
        return Task.CompletedTask;
    }

    private void ApplyConnectedState(JoinTokenResponse token)
    {
        // Always stop any active loopback and local mic preview before joining a normal channel.
        LoopbackMode = LoopbackMode.Off;
        IsLoopbackUplinkPaused = false;
        _loopbackAudioLevel = 0f;
        LoopbackTelemetry = null;
        _localMicPreviewLeaseCount = 0;
        _localMicPreviewLevel = 0f;

        ConnectionState = VoiceConnectionState.Connected;
        ActiveChannelId = token.ChannelId;
        ActiveRoomName = token.RoomName;
        _activeServerUrl = token.Url;
        _isMixTrackPlayoutMuted = false;
        // Never leak a previous E2EE room's key status into a non-E2EE room.
        bool targetIsE2ee = token.E2eeEnabled
            || (!string.IsNullOrWhiteSpace(token.E2eeMode)
                && !string.Equals(token.E2eeMode.Trim(), "none", StringComparison.OrdinalIgnoreCase))
            || token.AudioMix?.ParsedReason == AudioMixReason.E2ee;
        if (!targetIsE2ee)
        {
            _e2eeStatus = E2eeStatusSnapshot.Disabled;
        }

        ResetAudioMixState();
        _audioMixOwnIdentity = token.Identity ?? string.Empty;
        LastConnectedInitialAudioMixSpeakers = _initialAudioMixSpeakers is not null
            ? new Dictionary<string, SpeakerMixPreference>(_initialAudioMixSpeakers, StringComparer.Ordinal)
            : null;
        if (token.AudioMix is { } mixCfg)
        {
            _ = ApplyAudioMixConfigure(new AudioMixSessionConfigPayload(
                Mode: mixCfg.Mode,
                Reason: mixCfg.Reason,
                MixerIdentity: mixCfg.ResolvedMixerIdentity,
                MixTrackName: mixCfg.ResolveMixTrackName(token.Identity),
                SampleRateHz: mixCfg.SampleRateHz,
                Channels: mixCfg.Channels,
                E2eeActive: targetIsE2ee,
                HasE2eeKey: _e2eeStatus.Enabled,
                OwnIdentity: token.Identity,
                ServerAudioMixSupported: mixCfg.ParsedReason != AudioMixReason.MixerUnavailable,
                Speakers: _initialAudioMixSpeakers is not null
                    ? new Dictionary<string, SpeakerMixPreference>(_initialAudioMixSpeakers, StringComparer.Ordinal)
                    : null));
        }

        _participants.Clear();
        _participants.Add(new ParticipantState(
            Identity: token.Identity ?? string.Empty,
            DisplayName: string.IsNullOrWhiteSpace(token.DisplayName) ? (token.Identity ?? string.Empty) : token.DisplayName,
            IsSpeaking: ResolveLocalSpeaking(),
            IsMuted: IsMuted,
            IsDeafened: IsDeafened,
            IsLocal: true));
    }

    public Task DisconnectAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();

        DisconnectCount++;
        ResetStreamRoomState(countDisconnect: true);

        bool hadActiveSwitch = _activeSwitchGeneration != 0 || !ChannelSwitchStatus.IsIdle;
        _activeSwitchGeneration = 0;
        ChannelSwitchStatus = ChannelSwitchStatus.Idle with
        {
            SwitchGeneration = _nextSwitchGeneration,
            UpdatedAtMs = (ulong)DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
        };

        ConnectionState = VoiceConnectionState.Disconnected;
        ActiveChannelId = null;
        ActiveRoomName = null;
        _activeServerUrl = null;
        IsTransmitting = false;
        IsPostVadGateOpen = false;
        IsPttActive = false;
        LoopbackMode = LoopbackMode.Off;
        IsLoopbackUplinkPaused = false;
        _loopbackAudioLevel = 0f;
        LoopbackTelemetry = null;
        _localMicPreviewLeaseCount = 0;
        _localMicPreviewLevel = 0f;
        _localInputMonitorLevel = 0f;
        _localInputMonitorDbfs = Interop.MumboVoiceNative.MinMonitorDbfs;
        _subscribedVideoTrackSids.Clear();
        _screenAudioVolumes.Clear();
        _videoTracks.Clear();
        _localScreenShare = LocalScreenShareSnapshot.Default;
        _participants.Clear();
        _e2eeStatus = E2eeStatusSnapshot.Disabled;
        _initialAudioMixSpeakers = null;
        ResetAudioMixState();

        if (hadActiveSwitch)
        {
            RaiseSwitchStatusChanged(ChannelSwitchStatus);
        }

        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        IsMuted = muted;
        if (muted)
        {
            IsTransmitting = false;
        }

        UpdateLocalParticipant();
        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        IsDeafened = deafened;
        if (deafened)
        {
            IsMuted = true;
            IsTransmitting = false;
        }

        UpdateLocalParticipant();
        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        IsTransmitting = transmitting && !IsMuted && !IsDeafened && !IsLoopbackUplinkPaused;
        UpdateLocalParticipant();
        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task SetLoopbackLocalAsync(bool enabled, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (enabled)
        {
            LoopbackMode = LoopbackMode.Local;
            IsLoopbackUplinkPaused = true;
            IsTransmitting = false;
            LoopbackTelemetry = null;
            UpdateLocalParticipant();
        }
        else if (LoopbackMode == LoopbackMode.Local)
        {
            LoopbackMode = LoopbackMode.Off;
            IsLoopbackUplinkPaused = false;
            _loopbackAudioLevel = 0f;
            LoopbackTelemetry = null;
        }

        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task StartServerLoopbackAsync(LoopbackSessionResponse session, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(session);
        cancellationToken.ThrowIfCancellationRequested();
        if (string.IsNullOrWhiteSpace(session.SessionId)
            || string.IsNullOrWhiteSpace(session.Url)
            || string.IsNullOrWhiteSpace(session.PublisherToken)
            || string.IsNullOrWhiteSpace(session.SubscriberToken))
        {
            throw new ArgumentException("Loopback session parameters are incomplete.", nameof(session));
        }

        LoopbackMode = LoopbackMode.Server;
        IsLoopbackUplinkPaused = true;
        IsTransmitting = false;
        LoopbackTelemetry = new LoopbackTelemetry(
            AudioCodec: "opus",
            AudioProfile: session.AudioProfile);
        UpdateLocalParticipant();
        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task StopLoopbackAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        LoopbackMode = LoopbackMode.Off;
        IsLoopbackUplinkPaused = false;
        _loopbackAudioLevel = 0f;
        LoopbackTelemetry = null;
        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task SetLoopbackGainAsync(double gain, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        LoopbackGain = LoopbackDefaults.ClampGain(gain);
        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task StartLocalMicPreviewAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        _localMicPreviewLeaseCount++;
        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task StopLocalMicPreviewAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (_localMicPreviewLeaseCount > 0)
        {
            _localMicPreviewLeaseCount--;
            if (_localMicPreviewLeaseCount == 0)
            {
                _localMicPreviewLevel = 0f;
            }
        }

        RaiseStateChanged();
        return Task.CompletedTask;
    }

    /// <summary>Updates the simulated local mic preview level for offline testing.</summary>
    public void SetSimulatedLocalMicPreviewLevel(float level)
    {
        _localMicPreviewLevel = float.IsFinite(level) ? Math.Clamp(level, 0f, 1f) : 0f;
        RaiseStateChanged();
    }

    /// <summary>Updates the simulated pre-mute local input monitor level and dBFS for offline testing.</summary>
    public void SetSimulatedLocalInputMonitorLevel(float level, float? dbfs = null)
    {
        _localInputMonitorLevel = float.IsFinite(level) ? Math.Clamp(level, 0f, 1f) : 0f;
        float computedDbfs = dbfs ?? (Interop.MumboVoiceNative.MinMonitorDbfs + (_localInputMonitorLevel * -Interop.MumboVoiceNative.MinMonitorDbfs));
        _localInputMonitorDbfs = float.IsFinite(computedDbfs)
            ? Math.Clamp(computedDbfs, Interop.MumboVoiceNative.MinMonitorDbfs, 0f)
            : Interop.MumboVoiceNative.MinMonitorDbfs;
        RaiseStateChanged();
    }

    /// <summary>Updates the simulated post-VAD gate state for offline testing.</summary>
    public void SetPostVadGateOpen(bool open)
    {
        IsPostVadGateOpen = open;
        UpdateLocalParticipant();
        RaiseStateChanged();
    }

    /// <summary>Updates the simulated PTT active state and transmit mode for offline testing.</summary>
    public void SetLocalGateState(TransmitMode mode, bool isPttActive, bool isPostVadGateOpen)
    {
        LocalTransmitMode = mode;
        IsPttActive = isPttActive;
        IsPostVadGateOpen = isPostVadGateOpen;
        UpdateLocalParticipant();
        RaiseStateChanged();
    }

    private bool ResolveLocalSpeaking() =>
        LocalSpeakingResolver.Resolve(
            connectionState: ConnectionState,
            isMuted: IsMuted,
            isDeafened: IsDeafened,
            isLoopbackActive: LoopbackMode != LoopbackMode.Off,
            isTransmitting: IsTransmitting,
            isPostVadGateOpen: IsPostVadGateOpen,
            isLoopbackUplinkPaused: IsLoopbackUplinkPaused,
            transmitMode: LocalTransmitMode,
            isPttActive: IsPttActive);

    private void UpdateLocalParticipant()
    {
        bool isSpeaking = ResolveLocalSpeaking();
        for (int i = 0; i < _participants.Count; i++)
        {
            if (_participants[i].IsLocal)
            {
                ParticipantState local = _participants[i];
                _participants[i] = local with
                {
                    IsMuted = IsMuted,
                    IsDeafened = IsDeafened,
                    IsSpeaking = isSpeaking,
                };
            }
        }
    }

    public LiveTracksSnapshot? GetLiveTracksSnapshot() =>
        new(
            MaxConcurrentStreams: LiveStageConstants.MaxConcurrentStreams,
            SubscribedVideoCount: _subscribedVideoTrackSids.Count,
            DefaultScreenAudioVolume: _defaultScreenAudioVolume,
            LocalScreenShare: _localScreenShare,
            VideoTracks: _videoTracks.Values
                .Select(t => t with { Subscribed = _subscribedVideoTrackSids.Contains(t.TrackSid) })
                .ToList(),
            ScreenAudioTracks: _screenAudioVolumes
                .Select(kv => new LiveScreenAudioTrackSnapshot(
                    TrackSid: kv.Key,
                    ParticipantIdentity: string.Empty,
                    Source: "screen_share_audio",
                    Volume: kv.Value,
                    Muted: LiveStageConstants.IsScreenAudioHardMuted(kv.Value),
                    EffectiveEnabled: !IsDeafened && !LiveStageConstants.IsScreenAudioHardMuted(kv.Value),
                    VolumeBackend: LiveStageConstants.HardMuteAndSoftwareGainPendingBackend))
                .ToList());

    public Task<int> SetVideoTrackSubscribedAsync(
        string trackSid,
        bool subscribed,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (string.IsNullOrWhiteSpace(trackSid))
        {
            return Task.FromResult(Interop.MumboVoiceNative.ErrInvalidArg);
        }

        string trimmed = trackSid.Trim();
        if (subscribed)
        {
            if (!_subscribedVideoTrackSids.Contains(trimmed)
                && _subscribedVideoTrackSids.Count >= LiveStageConstants.MaxConcurrentStreams)
            {
                return Task.FromResult(Interop.MumboVoiceNative.ErrLimit);
            }

            _subscribedVideoTrackSids.Add(trimmed);
        }
        else
        {
            _subscribedVideoTrackSids.Remove(trimmed);
        }

        RaiseStateChanged();
        return Task.FromResult(Interop.MumboVoiceNative.StatusOk);
    }

    public Task<int> SetScreenAudioVolumeAsync(
        string? trackSid,
        float volume,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        float clamped = LiveStageConstants.ClampScreenAudioVolume(volume);
        if (string.IsNullOrWhiteSpace(trackSid))
        {
            _defaultScreenAudioVolume = clamped;
            foreach (string key in _screenAudioVolumes.Keys.ToList())
            {
                _screenAudioVolumes[key] = clamped;
            }
        }
        else
        {
            _screenAudioVolumes[trackSid.Trim()] = clamped;
        }

        RaiseStateChanged();
        return Task.FromResult(Interop.MumboVoiceNative.StatusOk);
    }

    public Task<int> SetScreenShareEnabledAsync(
        bool enabled,
        ScreenSharePresetOptions? options = null,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        string preset = options?.Preset ?? _localScreenShare.Preset;
        if (!LiveStageConstants.IsValidScreenSharePreset(preset))
        {
            return Task.FromResult(Interop.MumboVoiceNative.ErrInvalidArg);
        }

        bool is1080 = string.Equals(preset, LiveStageConstants.Preset1080p60, StringComparison.Ordinal);
        _localScreenShare = new LocalScreenShareSnapshot(
            Enabled: enabled,
            Preset: preset,
            Width: is1080 ? 1920u : 1280u,
            Height: is1080 ? 1080u : 720u,
            Fps: is1080 ? 60u : 30u,
            MaxBitrateBps: is1080 ? 6_000_000UL : 2_500_000UL,
            TrackSid: enabled ? "TR_MOCK_SCREEN" : null,
            LastError: null);
        RaiseStateChanged();
        return Task.FromResult(Interop.MumboVoiceNative.StatusOk);
    }

    private E2eeStatusSnapshot _e2eeStatus = E2eeStatusSnapshot.Disabled;

    public E2eeStatusSnapshot E2eeStatus => _e2eeStatus;

    public Task<int> SetE2eeKeyAsync(
        ReadOnlyMemory<byte> keyBytes,
        E2eeMode mode,
        E2eeKeyInputMode inputMode,
        int keyIndex = 0,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (mode == E2eeMode.None)
        {
            return ClearE2eeKeysAsync(cancellationToken);
        }

        if (keyBytes.IsEmpty || !E2eeKeyValidator.IsValidKeyIndex(keyIndex))
        {
            _e2eeStatus = new E2eeStatusSnapshot(
                Enabled: false,
                State: E2eeStatusState.Error,
                Mode: mode,
                Kdf: mode.ToKdfName(),
                KeyIndex: E2eeKeyValidator.ClampKeyIndex(keyIndex),
                Epoch: _e2eeStatus.Epoch,
                ErrorCode: "invalid_arg",
                Error: E2eeKeyValidator.FormatNativeResultError(Interop.MumboVoiceNative.ErrInvalidArg));
            RaiseStateChanged();
            return Task.FromResult(Interop.MumboVoiceNative.ErrInvalidArg);
        }

        _e2eeStatus = new E2eeStatusSnapshot(
            Enabled: true,
            State: E2eeStatusState.Active,
            Mode: mode,
            Kdf: mode.ToKdfName(),
            KeyIndex: keyIndex,
            Epoch: 0);
        if (!_audioMixE2eeLocked && ConnectionState == VoiceConnectionState.Connected)
        {
            List<AudioMixNativeAction> actions = ApplyAudioMixConfigure(new AudioMixSessionConfigPayload(
                Mode: DownlinkAudioMode.Direct.ToWireName(),
                Reason: AudioMixReason.E2ee.ToWireName(),
                MixerIdentity: _audioMixMixerIdentity,
                MixTrackName: _audioMixTrackName,
                SampleRateHz: AudioMixConstants.DefaultSampleRateHz,
                Channels: AudioMixConstants.DefaultChannels,
                E2eeActive: true,
                HasE2eeKey: true,
                OwnIdentity: _audioMixOwnIdentity,
                ServerAudioMixSupported: false));
            QueueAndNotifyAudioMixActions(actions);
        }
        RaiseStateChanged();
        return Task.FromResult(Interop.MumboVoiceNative.StatusOk);
    }

    public Task<int> RotateE2eeKeyAsync(
        ReadOnlyMemory<byte> keyBytes,
        E2eeKeyInputMode inputMode = E2eeKeyInputMode.Passphrase,
        int keyIndex = -1,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (keyBytes.IsEmpty || !_e2eeStatus.Enabled)
        {
            return Task.FromResult(Interop.MumboVoiceNative.ErrInvalidArg);
        }

        int nextKeyIndex = keyIndex >= 0
            ? E2eeKeyValidator.ClampKeyIndex(keyIndex)
            : ((_e2eeStatus.KeyIndex + 1) % (E2eeKeyValidator.MaxKeyIndex + 1));
        _e2eeStatus = _e2eeStatus with
        {
            State = E2eeStatusState.Active,
            KeyIndex = nextKeyIndex,
            Epoch = _e2eeStatus.Epoch + 1,
            ErrorCode = null,
            Error = null,
        };
        RaiseStateChanged();
        return Task.FromResult(Interop.MumboVoiceNative.StatusOk);
    }

    public Task<int> RatchetE2eeKeyAsync(
        int keyIndex = -1,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (!_e2eeStatus.Enabled)
        {
            return Task.FromResult(Interop.MumboVoiceNative.ErrInvalidArg);
        }

        int targetIndex = keyIndex >= 0
            ? E2eeKeyValidator.ClampKeyIndex(keyIndex)
            : _e2eeStatus.KeyIndex;
        _e2eeStatus = _e2eeStatus with
        {
            State = E2eeStatusState.Active,
            KeyIndex = targetIndex,
            Epoch = _e2eeStatus.Epoch + 1,
            ErrorCode = null,
            Error = null,
        };
        RaiseStateChanged();
        return Task.FromResult(Interop.MumboVoiceNative.StatusOk);
    }

    public Task<int> ClearE2eeKeysAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        _e2eeStatus = E2eeStatusSnapshot.Disabled;
        RaiseStateChanged();
        return Task.FromResult(Interop.MumboVoiceNative.StatusOk);
    }

    public Task<int> ConnectStreamRoomAsync(
        StreamRoomJoinParams joinParams,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(joinParams);
        cancellationToken.ThrowIfCancellationRequested();
        StreamRoomConnectCount++;
        LastStreamRoomJoinParams = joinParams;

        string trimmedUrl = (joinParams.Url ?? string.Empty).Trim();
        bool validScheme = trimmedUrl.StartsWith("ws://", StringComparison.OrdinalIgnoreCase)
            || trimmedUrl.StartsWith("wss://", StringComparison.OrdinalIgnoreCase);
        if (!validScheme || string.IsNullOrWhiteSpace(joinParams.RoomName) || string.IsNullOrWhiteSpace(joinParams.Token))
        {
            // Never clobber an active Connected secondary stream room on invalid rejoin parameters.
            if (!_streamRoomStatus.IsConnected)
            {
                _activeStreamServerUrl = null;
                _streamRoomStatus = new StreamRoomStatusSnapshot(
                    Phase: StreamRoomConnectionPhase.Failed,
                    StreamSplit: true,
                    StreamNodeId: joinParams.StreamNodeId,
                    StreamNodeRegion: joinParams.StreamNodeRegion,
                    RoomName: joinParams.RoomName,
                    LastError: "Invalid stream room endpoint or token.");
                RaiseStateChanged();
            }

            return Task.FromResult(Interop.MumboVoiceNative.ErrInvalidArg);
        }

        if (SimulateStreamRoomFailure)
        {
            string safeError = ChannelSwitchStatus.SanitizeError(
                StreamRoomFailureMessage ?? "Live-Stream node unavailable.");
            _activeStreamServerUrl = null;
            _streamRoomStatus = new StreamRoomStatusSnapshot(
                Phase: StreamRoomConnectionPhase.Failed,
                StreamSplit: true,
                StreamNodeId: joinParams.StreamNodeId,
                StreamNodeRegion: joinParams.StreamNodeRegion,
                RoomName: joinParams.RoomName,
                LastError: safeError);
            RaiseStateChanged();
            return Task.FromResult(Interop.MumboVoiceNative.ErrTransport);
        }

        // Enforce zero microphone capture on the secondary Live-Stream room.
        StreamRoomMicrophoneCaptured = false;
        _activeStreamServerUrl = trimmedUrl;
        _streamRoomStatus = new StreamRoomStatusSnapshot(
            Phase: StreamRoomConnectionPhase.Connected,
            StreamSplit: true,
            StreamNodeId: joinParams.StreamNodeId,
            StreamNodeRegion: joinParams.StreamNodeRegion,
            RoomName: joinParams.RoomName,
            LastError: null);
        RaiseStateChanged();
        return Task.FromResult(Interop.MumboVoiceNative.StatusOk);
    }

    public Task<int> DisconnectStreamRoomAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        bool hadState = _activeStreamServerUrl is not null
            || _streamRoomStatus != StreamRoomStatusSnapshot.Disconnected;
        ResetStreamRoomState(countDisconnect: true);
        if (hadState)
        {
            RaiseStateChanged();
        }

        return Task.FromResult(Interop.MumboVoiceNative.StatusOk);
    }

    public StreamRoomStatusSnapshot GetStreamRoomStatus() => _streamRoomStatus;

    private void ResetStreamRoomState(bool countDisconnect)
    {
        if (countDisconnect)
        {
            StreamRoomDisconnectCount++;
        }

        _activeStreamServerUrl = null;
        _streamRoomStatus = StreamRoomStatusSnapshot.Disconnected;
    }

    private void RaiseStateChanged() => StateChanged?.Invoke(this, EventArgs.Empty);

    private void RaiseSwitchStatusChanged(ChannelSwitchStatus status) => SwitchStatusChanged?.Invoke(this, status);
}
