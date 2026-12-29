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
        _participants.Clear();
        _participants.Add(new ParticipantState(
            Identity: token.Identity,
            DisplayName: string.IsNullOrWhiteSpace(token.DisplayName) ? token.Identity : token.DisplayName,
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
