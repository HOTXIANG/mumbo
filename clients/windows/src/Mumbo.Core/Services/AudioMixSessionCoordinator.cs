using Mumbo.Core.Models;

namespace Mumbo.Core.Services;

/// <summary>
/// Coordinates ADR-0009 server-side mixed downlink audio, debounced (<c>~50 ms</c>) per-speaker
/// volume/mute syncing, per-user DSP/FX auto-split &amp; auto re-fold, live in-room
/// <c>Mixed &lt;-&gt; Direct</c> hot-switching, and scoped single-speaker failure isolation.
/// </summary>
public sealed class AudioMixSessionCoordinator : IDisposable
{
    private readonly object _sync = new();
    private readonly IVoiceTransport _transport;
    private readonly Func<string, ParticipantAudioPreference> _getSpeakerPref;
    private readonly Func<IReadOnlyDictionary<string, ParticipantAudioPreference>> _getAllSpeakerPrefs;
    private readonly Func<IReadOnlyList<ParticipantState>> _getLiveParticipants;

    private bool _disposed;
    private ulong _sessionGeneration;
    private DownlinkAudioMode _preferredMode = DownlinkAudioMode.Mixed;

    private bool _inRoom;
    private string? _channelId;
    private string? _ownIdentity;
    private MumboApiClient? _apiClient;
    private Func<string?>? _joinTokenProvider;

    private DownlinkAudioMode _effectiveMode = DownlinkAudioMode.Direct;
    private AudioMixReason _reason = AudioMixReason.Default;
    private string _rawReason = "default";
    private bool _serverSupportsAudioMix;
    private bool _isE2eeChannel;
    private bool _isMixerHealthy;
    private bool _isModeSwitchInFlight;
    private string _mixerIdentity = AudioMixConstants.DefaultMixerIdentity;
    private string _mixTrackName = string.Empty;
    private uint _sampleRateHz = AudioMixConstants.DefaultSampleRateHz;
    private int _channels = AudioMixConstants.DefaultChannels;
    private ulong? _pendingRevision;
    private ulong _appliedRevision;
    private ulong _lastPushedNativeRevision;

    private readonly HashSet<string> _remoteIdentitiesWithEnabledPlugins = new(StringComparer.Ordinal);
    private readonly HashSet<string> _confirmedSplitIdentities = new(StringComparer.Ordinal);
    private readonly HashSet<string> _pendingSplitIdentities = new(StringComparer.Ordinal);
    private readonly Dictionary<string, string> _failedSplitErrors = new(StringComparer.Ordinal);
    private readonly HashSet<string> _seenRemoteIdentities = new(StringComparer.Ordinal);

    private CancellationTokenSource? _roomCts;
    private CancellationTokenSource? _debounceCts;
    private CancellationTokenSource? _modeSwitchCts;
    private bool _debouncePendingDelete;
    private int _suppressNativePushDepth;

    public AudioMixSessionCoordinator(
        IVoiceTransport transport,
        Func<string, ParticipantAudioPreference> getSpeakerPref,
        Func<IReadOnlyDictionary<string, ParticipantAudioPreference>> getAllSpeakerPrefs,
        Func<IReadOnlyList<ParticipantState>> getLiveParticipants)
    {
        _transport = transport ?? throw new ArgumentNullException(nameof(transport));
        _getSpeakerPref = getSpeakerPref ?? throw new ArgumentNullException(nameof(getSpeakerPref));
        _getAllSpeakerPrefs = getAllSpeakerPrefs ?? throw new ArgumentNullException(nameof(getAllSpeakerPrefs));
        _getLiveParticipants = getLiveParticipants ?? throw new ArgumentNullException(nameof(getLiveParticipants));
        _transport.AudioMixActionsAvailable += OnTransportAudioMixActionsAvailable;
    }

    /// <summary>Trailing debounce window for server-side per-speaker volume/mute updates (default 50 ms).</summary>
    public TimeSpan VolumeDebounceInterval { get; set; } = TimeSpan.FromMilliseconds(AudioMixConstants.DefaultVolumeDebounceMs);

    /// <summary>Bounded per-speaker split ACK wait timeout (default 1500 ms; strictly isolated to that speaker).</summary>
    public TimeSpan SpeakerAckTimeout { get; set; } = TimeSpan.FromMilliseconds(AudioMixConstants.DefaultSpeakerAckTimeoutMs);

    /// <summary>Bounded grace timeout for live <c>Direct -&gt; Mixed</c> hot-switching (default 3000 ms).</summary>
    public TimeSpan ModeSwitchGraceTimeout { get; set; } = TimeSpan.FromMilliseconds(AudioMixConstants.DefaultModeSwitchGraceMs);

    /// <summary>Interval between <c>GET /audio-mix/preferences</c> ACK polls while awaiting mixer confirmation.</summary>
    public TimeSpan AckPollInterval { get; set; } = TimeSpan.FromMilliseconds(60);

    public event EventHandler? StatusChanged;

    public DownlinkAudioMode PreferredMode
    {
        get
        {
            lock (_sync)
            {
                return _preferredMode;
            }
        }
    }

    public AudioMixDownlinkStatus Status
    {
        get
        {
            lock (_sync)
            {
                return BuildStatusSnapshotLocked();
            }
        }
    }

    /// <summary>Sets the persisted preferred mode without performing room I/O (e.g., on startup restore).</summary>
    public void RestorePreferredMode(DownlinkAudioMode mode)
    {
        bool changed;
        lock (_sync)
        {
            changed = _preferredMode != mode;
            _preferredMode = mode;
        }

        if (changed)
        {
            RaiseStatusChanged();
        }
    }

    /// <summary>Updates server capability metadata when connected to a server (even before joining a room).</summary>
    public void SetServerCapabilities(bool serverSupportsAudioMix)
    {
        bool changed;
        lock (_sync)
        {
            changed = _serverSupportsAudioMix != serverSupportsAudioMix;
            _serverSupportsAudioMix = serverSupportsAudioMix;
            if (!_inRoom)
            {
                _isMixerHealthy = serverSupportsAudioMix;
            }
        }

        if (changed)
        {
            RaiseStatusChanged();
        }
    }

    /// <summary>
    /// Builds the validated initial <c>speakers</c> map from persisted per-user preferences and active
    /// remote plugins so <c>mumbo_voice_connect</c> / <c>mumbo_voice_switch_connect</c> can pre-configure
    /// the native router before joining LiveKit.
    /// </summary>
    public Dictionary<string, SpeakerMixPreference> BuildInitialSpeakerMap(
        string? ownIdentity,
        string? mixerIdentity = null)
    {
        lock (_sync)
        {
            return BuildServerSpeakerMapLocked(ownIdentity, mixerIdentity);
        }
    }

    /// <summary>Returns whether <paramref name="identity"/> currently has at least one enabled local FX plugin.</summary>
    public bool HasEnabledRemotePlugins(string identity)
    {
        if (string.IsNullOrWhiteSpace(identity))
        {
            return false;
        }

        lock (_sync)
        {
            return _remoteIdentitiesWithEnabledPlugins.Contains(identity);
        }
    }

    /// <summary>
    /// Enters or switches into a voice room, cancelling all timers/state from any previous room,
    /// resetting any stale E2EE lock and crossover mute hold, configuring the native router,
    /// and hydrating persisted per-speaker preferences.
    /// </summary>
    public async Task EnterRoomAsync(
        string channelId,
        JoinTokenResponse token,
        Channel? channel,
        bool serverSupportsAudioMix,
        MumboApiClient? apiClient,
        Func<string?> joinTokenProvider,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(token);
        ArgumentNullException.ThrowIfNull(joinTokenProvider);

        CancellationTokenSource? prevRoomCts;
        CancellationTokenSource? prevDebounceCts;
        CancellationTokenSource? prevModeSwitchCts;
        CancellationToken roomToken;
        ulong gen;
        AudioMixSessionConfigPayload configPayload;
        Dictionary<string, SpeakerMixPreference> hydratedSpeakers;
        DownlinkAudioMode effectiveMode;
        bool isE2ee;
        bool effectiveServerSupportsMix;
        List<string> initialPresentRemotes;

        // Unconditionally clear any crossover mute hold from a previous room/switch.
        _transport.SetMixTrackPlayoutMuted(false);

        lock (_sync)
        {
            if (_disposed)
            {
                return;
            }

            gen = ++_sessionGeneration;
            prevRoomCts = _roomCts;
            prevDebounceCts = _debounceCts;
            prevModeSwitchCts = _modeSwitchCts;
            _roomCts = new CancellationTokenSource();
            _debounceCts = null;
            _modeSwitchCts = null;
            _debouncePendingDelete = false;
            roomToken = _roomCts.Token;

            _inRoom = true;
            _channelId = channelId;
            _ownIdentity = token.Identity ?? string.Empty;
            _apiClient = apiClient;
            _joinTokenProvider = joinTokenProvider;

            _confirmedSplitIdentities.Clear();
            _pendingSplitIdentities.Clear();
            _failedSplitErrors.Clear();
            _seenRemoteIdentities.Clear();
            _isModeSwitchInFlight = false;
            _pendingRevision = null;
            _appliedRevision = 0;
            _lastPushedNativeRevision = 0;

            TokenAudioMixDescriptor? desc = token.AudioMix;
            bool channelE2ee = channel?.E2eeEnabled == true
                || (!string.IsNullOrWhiteSpace(channel?.E2eeMode)
                    && !string.Equals(channel.E2eeMode.Trim(), "none", StringComparison.OrdinalIgnoreCase));
            bool tokenE2ee = token.E2eeEnabled
                || (!string.IsNullOrWhiteSpace(token.E2eeMode)
                    && !string.Equals(token.E2eeMode.Trim(), "none", StringComparison.OrdinalIgnoreCase));
            bool descriptorE2ee = desc?.ParsedReason == AudioMixReason.E2ee;
            isE2ee = channelE2ee || tokenE2ee || descriptorE2ee;

            _isE2eeChannel = isE2ee;
            _mixerIdentity = desc?.ResolvedMixerIdentity ?? AudioMixConstants.DefaultMixerIdentity;
            _mixTrackName = desc?.ResolveMixTrackName(_ownIdentity)
                ?? AudioMixConstants.MixTrackNameFor(_ownIdentity);
            _sampleRateHz = desc is { SampleRateHz: > 0 } ? desc.SampleRateHz : AudioMixConstants.DefaultSampleRateHz;
            _channels = desc is { Channels: > 0 } ? desc.Channels : AudioMixConstants.DefaultChannels;

            effectiveServerSupportsMix = !isE2ee && (serverSupportsAudioMix || (desc is not null && desc.ParsedReason != AudioMixReason.MixerUnavailable));
            _serverSupportsAudioMix = effectiveServerSupportsMix;

            if (isE2ee)
            {
                effectiveMode = DownlinkAudioMode.Direct;
                _reason = AudioMixReason.E2ee;
                _rawReason = "e2ee";
                _isMixerHealthy = false;
            }
            else if (desc is null)
            {
                // Legacy server without token.audio_mix descriptor -> fail safe to Direct.
                effectiveMode = DownlinkAudioMode.Direct;
                _reason = serverSupportsAudioMix ? AudioMixReason.MixerUnavailable : AudioMixReason.Default;
                _rawReason = _reason.ToWireName();
                _isMixerHealthy = false;
                _serverSupportsAudioMix = false;
                effectiveServerSupportsMix = false;
            }
            else
            {
                effectiveMode = desc.ParsedMode;
                _reason = desc.ParsedReason;
                _rawReason = string.IsNullOrWhiteSpace(desc.Reason) ? _reason.ToWireName() : desc.Reason;
                _isMixerHealthy = desc.ParsedReason != AudioMixReason.MixerUnavailable;
            }

            _effectiveMode = effectiveMode;

            hydratedSpeakers = BuildServerSpeakerMapLocked(_ownIdentity, _mixerIdentity);
            initialPresentRemotes = _getLiveParticipants()
                .Where(p => !p.IsLocal && !AudioMixConstants.IsMixerIdentity(p.Identity, _mixerIdentity))
                .Select(p => p.Identity)
                .Distinct(StringComparer.Ordinal)
                .ToList();
            foreach (string remoteId in initialPresentRemotes)
            {
                _seenRemoteIdentities.Add(remoteId);
            }

            if (effectiveMode == DownlinkAudioMode.Mixed)
            {
                foreach ((string id, SpeakerMixPreference sp) in hydratedSpeakers)
                {
                    if (sp.Split && _seenRemoteIdentities.Contains(id))
                    {
                        _pendingSplitIdentities.Add(id);
                    }
                }
            }

            configPayload = new AudioMixSessionConfigPayload(
                Mode: effectiveMode.ToWireName(),
                Reason: _rawReason,
                MixerIdentity: _mixerIdentity,
                MixTrackName: _mixTrackName,
                SampleRateHz: _sampleRateHz,
                Channels: _channels,
                E2eeActive: isE2ee,
                HasE2eeKey: isE2ee && _transport.E2eeStatus.Enabled,
                OwnIdentity: _ownIdentity,
                ServerAudioMixSupported: effectiveServerSupportsMix,
                Speakers: hydratedSpeakers.Count > 0 ? hydratedSpeakers : null);
        }

        CancelAndDispose(prevDebounceCts);
        CancelAndDispose(prevModeSwitchCts);
        CancelAndDispose(prevRoomCts);

        RaiseStatusChanged();

        using var linked = CancellationTokenSource.CreateLinkedTokenSource(roomToken, cancellationToken);
        try
        {
            _ = await _transport.ConfigureAudioMixAsync(configPayload, linked.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            return;
        }
        catch
        {
            // Non-fatal if native router is unavailable in offline/legacy runtime.
        }

        if (!IsCurrentGeneration(gen))
        {
            return;
        }

        if (effectiveMode == DownlinkAudioMode.Direct)
        {
            ApplyLocalGainsForParticipants(initialPresentRemotes);
            SyncFromTransportStatus();
            return;
        }

        // Mixed mode: hydrate persisted preferences (volume/mute/split + active remote FX) to server.
        // Only currently present remote participants are tracked as active split targets; absent
        // persisted split speakers remain out of _confirmedSplitIdentities until they join.
        if (hydratedSpeakers.Count > 0 && apiClient is not null)
        {
            var initialPresentSet = new HashSet<string>(initialPresentRemotes, StringComparer.Ordinal);
            List<string> splitTargets = hydratedSpeakers
                .Where(kv => kv.Value.Split && initialPresentSet.Contains(kv.Key))
                .Select(kv => kv.Key)
                .ToList();
            await SyncHydratedPreferencesAsync(
                gen,
                channelId,
                hydratedSpeakers,
                splitTargets,
                apiClient,
                joinTokenProvider,
                linked.Token).ConfigureAwait(false);
        }

        SyncFromTransportStatus();
    }

    /// <summary>
    /// Cleans up all in-room audio-mix state, cancels pending timers/debounce/switches,
    /// and resets crossover mute hold on leave, disconnect, or failed/cancelled join.
    /// </summary>
    public void LeaveOrResetRoom(bool preserveServerCapability = true)
    {
        CancellationTokenSource? prevRoomCts;
        CancellationTokenSource? prevDebounceCts;
        CancellationTokenSource? prevModeSwitchCts;

        _transport.SetMixTrackPlayoutMuted(false);

        lock (_sync)
        {
            _sessionGeneration++;
            prevRoomCts = _roomCts;
            prevDebounceCts = _debounceCts;
            prevModeSwitchCts = _modeSwitchCts;
            _roomCts = null;
            _debounceCts = null;
            _modeSwitchCts = null;
            _debouncePendingDelete = false;

            _inRoom = false;
            _channelId = null;
            _ownIdentity = null;
            _apiClient = null;
            _joinTokenProvider = null;

            _effectiveMode = DownlinkAudioMode.Direct;
            _reason = AudioMixReason.Default;
            _rawReason = "default";
            if (!preserveServerCapability)
            {
                _serverSupportsAudioMix = false;
                _isMixerHealthy = false;
            }
            else
            {
                _isMixerHealthy = _serverSupportsAudioMix;
            }

            _isE2eeChannel = false;
            _isModeSwitchInFlight = false;
            _mixerIdentity = AudioMixConstants.DefaultMixerIdentity;
            _mixTrackName = string.Empty;
            _pendingRevision = null;
            _appliedRevision = 0;
            _lastPushedNativeRevision = 0;

            _confirmedSplitIdentities.Clear();
            _pendingSplitIdentities.Clear();
            _failedSplitErrors.Clear();
            _seenRemoteIdentities.Clear();
        }

        CancelAndDispose(prevDebounceCts);
        CancelAndDispose(prevModeSwitchCts);
        CancelAndDispose(prevRoomCts);
        RaiseStatusChanged();
    }

    /// <summary>Enforces fail-closed Direct (e2ee) when E2EE is enabled mid-session.</summary>
    public void NotifyE2eeActivated()
    {
        CancellationTokenSource? prevDebounceCts;
        CancellationTokenSource? prevModeSwitchCts;
        List<string> presentRemotes;

        _transport.SetMixTrackPlayoutMuted(false);

        lock (_sync)
        {
            if (!_inRoom || _isE2eeChannel)
            {
                return;
            }

            prevDebounceCts = _debounceCts;
            prevModeSwitchCts = _modeSwitchCts;
            _debounceCts = null;
            _modeSwitchCts = null;
            _isE2eeChannel = true;
            _serverSupportsAudioMix = false;
            _isMixerHealthy = false;
            _effectiveMode = DownlinkAudioMode.Direct;
            _reason = AudioMixReason.E2ee;
            _rawReason = "e2ee";
            _isModeSwitchInFlight = false;
            _pendingSplitIdentities.Clear();
            _failedSplitErrors.Clear();
            presentRemotes = _seenRemoteIdentities.ToList();
        }

        CancelAndDispose(prevDebounceCts);
        CancelAndDispose(prevModeSwitchCts);
        ApplyLocalGainsForParticipants(presentRemotes);
        RaiseStatusChanged();
    }

    /// <summary>
    /// Observes the latest remote participant list to detect late-joining speakers with
    /// persisted manual splits or active local plugins, and cleans up departed speakers.
    /// </summary>
    public void OnRemoteParticipantsObserved(IReadOnlyList<ParticipantState> participants)
    {
        ArgumentNullException.ThrowIfNull(participants);

        ulong gen;
        List<string> lateJoinedToSplit = [];
        List<string> lateJoinedDirect = [];
        bool changed = false;

        lock (_sync)
        {
            if (_disposed || !_inRoom)
            {
                return;
            }

            gen = _sessionGeneration;
            var currentRemotes = new HashSet<string>(StringComparer.Ordinal);
            foreach (ParticipantState p in participants)
            {
                if (p.IsLocal
                    || string.IsNullOrWhiteSpace(p.Identity)
                    || AudioMixConstants.IsMixerIdentity(p.Identity, _mixerIdentity))
                {
                    continue;
                }

                currentRemotes.Add(p.Identity);
                if (_seenRemoteIdentities.Add(p.Identity))
                {
                    if (_effectiveMode == DownlinkAudioMode.Mixed
                        && IsSpeakerDesiredSplitLocked(p.Identity)
                        && !_confirmedSplitIdentities.Contains(p.Identity)
                        && !_pendingSplitIdentities.Contains(p.Identity))
                    {
                        lateJoinedToSplit.Add(p.Identity);
                    }
                    else if (_effectiveMode == DownlinkAudioMode.Direct)
                    {
                        lateJoinedDirect.Add(p.Identity);
                    }
                }
            }

            List<string> leftRemotes = _seenRemoteIdentities
                .Where(id => !currentRemotes.Contains(id))
                .ToList();
            foreach (string departed in leftRemotes)
            {
                _seenRemoteIdentities.Remove(departed);
                if (_confirmedSplitIdentities.Remove(departed)
                    | _pendingSplitIdentities.Remove(departed)
                    | _failedSplitErrors.Remove(departed))
                {
                    changed = true;
                }
            }
        }

        if (lateJoinedDirect.Count > 0)
        {
            ApplyLocalGainsForParticipants(lateJoinedDirect);
        }

        foreach (string identity in lateJoinedToSplit)
        {
            _ = TriggerSpeakerSplitSafeAsync(identity, gen);
        }

        if (changed)
        {
            RaiseStatusChanged();
        }
    }

    /// <summary>
    /// Handles a per-speaker volume or mute mutation synchronously (non-blocking):
    /// applies local track gain ONLY when the speaker is locally routed (Direct or confirmed Split),
    /// and coalesces server-side updates onto the <c>~50 ms</c> debounce queue.
    /// </summary>
    public void OnSpeakerVolumeOrMuteChanged(string identity, ParticipantAudioPreference updatedPref)
    {
        if (string.IsNullOrWhiteSpace(identity) || AudioMixConstants.IsMixerIdentity(identity))
        {
            return;
        }

        bool applyLocal;
        bool scheduleServerSync;
        lock (_sync)
        {
            if (_disposed || !_inRoom)
            {
                return;
            }

            if (AudioMixConstants.IsMixerIdentity(identity, _mixerIdentity)
                || string.Equals(identity, _ownIdentity, StringComparison.Ordinal))
            {
                return;
            }

            bool isLocallyRouted = _effectiveMode == DownlinkAudioMode.Direct
                || _confirmedSplitIdentities.Contains(identity)
                || _transport.SubscribedDirectAudioIdentities.Contains(identity);
            applyLocal = isLocallyRouted;
            scheduleServerSync = !_isE2eeChannel
                && _serverSupportsAudioMix
                && _apiClient is not null
                && _effectiveMode == DownlinkAudioMode.Mixed;
        }

        if (applyLocal)
        {
            float gain = updatedPref.IsLocalMuted
                ? 0f
                : (float)AudioMixConstants.ClampSpeakerVolume(updatedPref.Volume);
            _transport.SetLocalParticipantGain(identity, gain);
        }

        if (scheduleServerSync)
        {
            ScheduleDebouncedPreferencesSync(useDeleteIfEmpty: false);
        }
    }

    /// <summary>
    /// Handles resetting a single speaker's audio preferences back to defaults,
    /// re-folding safely if the speaker was split without active local FX.
    /// </summary>
    public void OnSpeakerAudioReset(string identity)
    {
        if (string.IsNullOrWhiteSpace(identity))
        {
            return;
        }

        bool applyLocalDefault = false;
        bool shouldRefold = false;
        bool scheduleServerSync = false;
        bool useDeleteIfEmpty = false;
        ulong gen;

        lock (_sync)
        {
            if (_disposed || !_inRoom)
            {
                return;
            }

            gen = _sessionGeneration;
            bool isLocallyRouted = _effectiveMode == DownlinkAudioMode.Direct
                || _confirmedSplitIdentities.Contains(identity)
                || _transport.SubscribedDirectAudioIdentities.Contains(identity);
            applyLocalDefault = isLocallyRouted;

            bool stillNeedsSplit = _remoteIdentitiesWithEnabledPlugins.Contains(identity);
            bool currentlySplitOrPending = _confirmedSplitIdentities.Contains(identity)
                || _pendingSplitIdentities.Contains(identity);
            if (_effectiveMode == DownlinkAudioMode.Mixed && currentlySplitOrPending && !stillNeedsSplit)
            {
                shouldRefold = true;
            }
            else if (!_isE2eeChannel && _serverSupportsAudioMix && _apiClient is not null && _effectiveMode == DownlinkAudioMode.Mixed)
            {
                scheduleServerSync = true;
                Dictionary<string, SpeakerMixPreference> currentMap = BuildServerSpeakerMapLocked(_ownIdentity, _mixerIdentity);
                useDeleteIfEmpty = currentMap.Count == 0 && _preferredMode == DownlinkAudioMode.Mixed;
            }
        }

        if (applyLocalDefault)
        {
            _transport.SetLocalParticipantGain(identity, (float)AudioMixConstants.DefaultSpeakerVolume);
        }

        if (shouldRefold)
        {
            _ = TriggerSpeakerRefoldSafeAsync(identity, gen);
        }
        else if (scheduleServerSync)
        {
            ScheduleDebouncedPreferencesSync(useDeleteIfEmpty);
        }
    }

    /// <summary>
    /// Resets all server-side audio-mix preferences via <c>DELETE /api/v1/channels/{id}/audio-mix/preferences</c>,
    /// unsubscribing any split raw tracks first to prevent double audio.
    /// </summary>
    public async Task ResetAllPreferencesOnServerAsync(CancellationToken cancellationToken = default)
    {
        MumboApiClient? client;
        string? channelId;
        string? ownIdentity;
        Func<string?>? tokenProvider;
        ulong gen;
        List<string> splitsToUnsubscribe;

        lock (_sync)
        {
            if (_disposed || !_inRoom || _apiClient is null || string.IsNullOrWhiteSpace(_channelId))
            {
                return;
            }

            gen = _sessionGeneration;
            client = _apiClient;
            channelId = _channelId;
            ownIdentity = _ownIdentity;
            tokenProvider = _joinTokenProvider;
            splitsToUnsubscribe = _effectiveMode == DownlinkAudioMode.Mixed
                ? _confirmedSplitIdentities.ToList()
                : [];
            _confirmedSplitIdentities.Clear();
            _pendingSplitIdentities.Clear();
            _failedSplitErrors.Clear();
        }

        // Anti-double-audio: drop any split direct tracks BEFORE calling DELETE.
        foreach (string id in splitsToUnsubscribe)
        {
            try
            {
                _ = await _transport.PushAudioMixEventAsync(
                    AudioMixNativeEventPayload.RequestRefold(id),
                    cancellationToken).ConfigureAwait(false);
            }
            catch
            {
                // Best-effort transport refold before DELETE.
            }
        }

        string? joinToken = tokenProvider?.Invoke();
        if (string.IsNullOrWhiteSpace(joinToken))
        {
            return;
        }

        try
        {
            AudioMixPreferences resetResp = await client
                .DeleteAudioMixPreferencesAsync(channelId, joinToken, ownIdentity, cancellationToken)
                .ConfigureAwait(false);
            if (!IsCurrentGeneration(gen))
            {
                return;
            }

            ApplyServerPreferencesSnapshot(resetResp, gen);
        }
        catch (MumboApiException ex) when (ex.IsAudioMixUnsupported)
        {
            // Legacy server: silent no-op.
        }
        catch (OperationCanceledException)
        {
            // Cancelled.
        }
        catch
        {
            // Keep local reset state cleanly; next sync reconciles.
        }
    }

    /// <summary>
    /// Updates a remote speaker's persisted manual split preference and executes anti-double-audio
    /// split-out or re-fold when in <see cref="DownlinkAudioMode.Mixed"/> mode (or persists + syncs
    /// without dropping the direct track when in non-E2EE <see cref="DownlinkAudioMode.Direct"/> mode).
    /// </summary>
    public async Task OnSpeakerManualSplitChangedAsync(
        string identity,
        bool manualSplit,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(identity))
        {
            return;
        }

        ulong gen;
        bool inRoom;
        DownlinkAudioMode effectiveMode;
        bool hasFx;
        bool isAlreadySplitOrPending;
        bool syncPreferenceOnly = false;

        lock (_sync)
        {
            if (_disposed)
            {
                return;
            }

            gen = _sessionGeneration;
            inRoom = _inRoom;
            effectiveMode = _effectiveMode;
            hasFx = _remoteIdentitiesWithEnabledPlugins.Contains(identity);
            isAlreadySplitOrPending = _confirmedSplitIdentities.Contains(identity)
                || _pendingSplitIdentities.Contains(identity);
            _failedSplitErrors.Remove(identity);

            if (inRoom
                && effectiveMode == DownlinkAudioMode.Direct
                && !_isE2eeChannel
                && _serverSupportsAudioMix
                && _apiClient is not null)
            {
                syncPreferenceOnly = true;
            }
        }

        if (!inRoom)
        {
            RaiseStatusChanged();
            return;
        }

        if (effectiveMode == DownlinkAudioMode.Direct)
        {
            // Non-E2EE Direct Per-User: keep direct subscription intact; persist & optionally sync choice.
            if (syncPreferenceOnly)
            {
                ScheduleDebouncedPreferencesSync(useDeleteIfEmpty: false);
            }

            RaiseStatusChanged();
            return;
        }

        bool desiredSplit = manualSplit || hasFx;
        if (desiredSplit && !isAlreadySplitOrPending)
        {
            await TriggerSpeakerSplitAsync(identity, gen, cancellationToken).ConfigureAwait(false);
        }
        else if (!desiredSplit && isAlreadySplitOrPending)
        {
            await TriggerSpeakerRefoldAsync(identity, gen, cancellationToken).ConfigureAwait(false);
        }
        else
        {
            RaiseStatusChanged();
        }
    }

    /// <summary>
    /// Synchronizes the set of remote participant identities having at least one enabled DSP plugin
    /// on <c>remoteUser:&lt;identity&gt;</c>, automatically splitting speakers when plugins are added
    /// and re-folding when all enabled plugins are removed (unless manual split is pinned).
    /// </summary>
    public async Task SyncRemoteTrackPluginsAsync(
        IReadOnlySet<string> remoteIdentitiesWithEnabledPlugins,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(remoteIdentitiesWithEnabledPlugins);

        ulong gen;
        List<string> toSplit = [];
        List<string> toRefold = [];
        bool changed = false;

        lock (_sync)
        {
            if (_disposed)
            {
                return;
            }

            gen = _sessionGeneration;
            var nextSet = new HashSet<string>(StringComparer.Ordinal);
            foreach (string rawId in remoteIdentitiesWithEnabledPlugins)
            {
                if (!string.IsNullOrWhiteSpace(rawId) && !AudioMixConstants.IsMixerIdentity(rawId, _mixerIdentity))
                {
                    nextSet.Add(rawId.Trim());
                }
            }

            var added = nextSet.Where(id => !_remoteIdentitiesWithEnabledPlugins.Contains(id)).ToList();
            var removed = _remoteIdentitiesWithEnabledPlugins.Where(id => !nextSet.Contains(id)).ToList();
            if (added.Count > 0 || removed.Count > 0)
            {
                changed = true;
                _remoteIdentitiesWithEnabledPlugins.Clear();
                foreach (string id in nextSet)
                {
                    _remoteIdentitiesWithEnabledPlugins.Add(id);
                }
            }

            if (_inRoom && _effectiveMode == DownlinkAudioMode.Mixed)
            {
                foreach (string id in added)
                {
                    if (!_confirmedSplitIdentities.Contains(id) && !_pendingSplitIdentities.Contains(id))
                    {
                        toSplit.Add(id);
                    }
                }

                foreach (string id in removed)
                {
                    bool manualSplit = _getSpeakerPref(id).IsManualSplit;
                    bool currentlySplitOrPending = _confirmedSplitIdentities.Contains(id)
                        || _pendingSplitIdentities.Contains(id);
                    if (!manualSplit && currentlySplitOrPending)
                    {
                        toRefold.Add(id);
                    }
                }
            }
        }

        if (changed)
        {
            RaiseStatusChanged();
        }

        foreach (string id in toSplit)
        {
            await TriggerSpeakerSplitAsync(id, gen, cancellationToken).ConfigureAwait(false);
        }

        foreach (string id in toRefold)
        {
            await TriggerSpeakerRefoldAsync(id, gen, cancellationToken).ConfigureAwait(false);
        }
    }

    /// <summary>
    /// Performs a live in-room <c>Mixed &lt;-&gt; Direct</c> hot-switch (zero reconnect, zero token re-mint)
    /// when connected to a non-E2EE mixer-capable room, or updates the persisted preference when idle.
    /// </summary>
    public async Task<bool> SetPreferredModeAsync(
        DownlinkAudioMode mode,
        CancellationToken cancellationToken = default)
    {
        CancellationTokenSource? prevDebounceCts;
        CancellationTokenSource? prevModeSwitchCts;
        CancellationTokenSource? nextModeSwitchCts = null;
        CancellationToken switchToken = default;
        ulong gen;
        bool inRoom;
        bool isE2ee;
        bool serverSupportsMix;
        bool isMixerHealthy;
        DownlinkAudioMode currentEffective;
        string? channelId;
        string? ownIdentity;
        MumboApiClient? client;
        Func<string?>? tokenProvider;
        Dictionary<string, SpeakerMixPreference> speakersSnapshot;
        List<string> presentRemotes;

        bool earlyReturn = false;
        bool earlyResult = false;
        lock (_sync)
        {
            if (_disposed)
            {
                return false;
            }

            _preferredMode = mode;
            gen = _sessionGeneration;
            inRoom = _inRoom;
            isE2ee = _isE2eeChannel;
            serverSupportsMix = _serverSupportsAudioMix;
            isMixerHealthy = _isMixerHealthy;
            currentEffective = _effectiveMode;
            channelId = _channelId;
            ownIdentity = _ownIdentity;
            client = _apiClient;
            tokenProvider = _joinTokenProvider;

            if (!inRoom)
            {
                earlyReturn = true;
                earlyResult = true;
            }
            else if (mode == DownlinkAudioMode.Mixed && (isE2ee || !serverSupportsMix || !isMixerHealthy))
            {
                // E2EE fail-closed or server lacks mixing or mixer unavailable: never enter Mixed.
                earlyReturn = true;
                earlyResult = false;
            }
            else if (mode == currentEffective && !_isModeSwitchInFlight)
            {
                earlyReturn = true;
                earlyResult = true;
            }

            if (earlyReturn)
            {
                prevDebounceCts = null;
                prevModeSwitchCts = null;
                speakersSnapshot = [];
                presentRemotes = [];
            }
            else
            {
                prevDebounceCts = _debounceCts;
                prevModeSwitchCts = _modeSwitchCts;
                _debounceCts = null;
                _debouncePendingDelete = false;
                nextModeSwitchCts = _roomCts is not null
                    ? CancellationTokenSource.CreateLinkedTokenSource(_roomCts.Token, cancellationToken)
                    : CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
                _modeSwitchCts = nextModeSwitchCts;
                switchToken = nextModeSwitchCts.Token;

                speakersSnapshot = BuildServerSpeakerMapLocked(_ownIdentity, _mixerIdentity);
                presentRemotes = _seenRemoteIdentities.ToList();

                if (mode == DownlinkAudioMode.Mixed)
                {
                    _isModeSwitchInFlight = true;
                }
                else
                {
                    _isModeSwitchInFlight = false;
                    _pendingSplitIdentities.Clear();
                    _failedSplitErrors.Clear();
                }
            }
        }

        if (earlyReturn)
        {
            RaiseStatusChanged();
            return earlyResult;
        }

        CancelAndDispose(prevDebounceCts);
        CancelAndDispose(prevModeSwitchCts);
        RaiseStatusChanged();

        if (mode == DownlinkAudioMode.Direct)
        {
            return await ExecuteSwitchToDirectAsync(
                gen,
                channelId!,
                ownIdentity,
                speakersSnapshot,
                presentRemotes,
                client,
                tokenProvider,
                switchToken).ConfigureAwait(false);
        }

        return await ExecuteSwitchToMixedAsync(
            gen,
            channelId!,
            ownIdentity,
            speakersSnapshot,
            presentRemotes,
            client,
            tokenProvider,
            switchToken).ConfigureAwait(false);
    }

    /// <summary>Synchronizes coordinator state from the transport's current native audio-mix status.</summary>
    public void SyncFromTransportStatus()
    {
        AudioMixNativeStatus nativeStatus = _transport.GetAudioMixStatus();
        bool changed = false;
        List<string>? restoreLocalGainsFor = null;

        lock (_sync)
        {
            if (_disposed || !_inRoom)
            {
                return;
            }

            if (nativeStatus.AppliedRevision > _appliedRevision)
            {
                _appliedRevision = nativeStatus.AppliedRevision;
                changed = true;
            }

            if (_pendingRevision != nativeStatus.PendingRevision)
            {
                _pendingRevision = nativeStatus.PendingRevision;
                changed = true;
            }

            if (nativeStatus.EffectiveMode == DownlinkAudioMode.Mixed)
            {
                var nextSplits = new HashSet<string>(nativeStatus.SplitIdentities, StringComparer.Ordinal);
                foreach (string s in nextSplits)
                {
                    if (_seenRemoteIdentities.Contains(s) && _confirmedSplitIdentities.Add(s))
                    {
                        _pendingSplitIdentities.Remove(s);
                        changed = true;
                    }
                }
            }
            else if (_effectiveMode == DownlinkAudioMode.Mixed
                     && nativeStatus.EffectiveMode == DownlinkAudioMode.Direct
                     && nativeStatus.Reason is AudioMixReason.E2ee or AudioMixReason.MixerUnavailable)
            {
                _effectiveMode = DownlinkAudioMode.Direct;
                _reason = nativeStatus.Reason;
                _rawReason = nativeStatus.RawReason;
                _isE2eeChannel |= nativeStatus.Reason == AudioMixReason.E2ee;
                _isMixerHealthy = false;
                _isModeSwitchInFlight = false;
                _pendingSplitIdentities.Clear();
                restoreLocalGainsFor = _seenRemoteIdentities.ToList();
                changed = true;
            }
        }

        if (restoreLocalGainsFor is not null)
        {
            _transport.SetMixTrackPlayoutMuted(false);
            ApplyLocalGainsForParticipants(restoreLocalGainsFor);
        }

        if (changed)
        {
            RaiseStatusChanged();
        }
    }

    /// <summary>Flushes any pending debounced volume/mute update immediately (used in shutdown or deterministic tests).</summary>
    public async Task FlushPendingPreferenceSyncAsync(CancellationToken cancellationToken = default)
    {
        CancellationTokenSource? debounceCts;
        bool useDelete;
        ulong gen;

        lock (_sync)
        {
            if (_disposed || !_inRoom || _debounceCts is null)
            {
                return;
            }

            debounceCts = _debounceCts;
            _debounceCts = null;
            useDelete = _debouncePendingDelete;
            _debouncePendingDelete = false;
            gen = _sessionGeneration;
        }

        CancelAndDispose(debounceCts);
        await SendCurrentPreferencesSnapshotAsync(gen, useDelete, cancellationToken).ConfigureAwait(false);
    }

    private async Task<bool> ExecuteSwitchToDirectAsync(
        ulong gen,
        string channelId,
        string? ownIdentity,
        Dictionary<string, SpeakerMixPreference> speakersSnapshot,
        List<string> presentRemotes,
        MumboApiClient? client,
        Func<string?>? tokenProvider,
        CancellationToken cancellationToken)
    {
        // Unconditionally release any crossover mute hold when entering Direct.
        _transport.SetMixTrackPlayoutMuted(false);

        try
        {
            _ = await _transport.PushAudioMixEventAsync(
                AudioMixNativeEventPayload.SetMode(DownlinkAudioMode.Direct),
                cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            return false;
        }
        catch
        {
            // Continue applying local Direct state cleanly.
        }

        if (!IsCurrentGeneration(gen))
        {
            return false;
        }

        lock (_sync)
        {
            if (_sessionGeneration != gen)
            {
                return false;
            }

            _effectiveMode = DownlinkAudioMode.Direct;
            _reason = _isE2eeChannel ? AudioMixReason.E2ee : AudioMixReason.ClientOverride;
            _rawReason = _reason.ToWireName();
            _isModeSwitchInFlight = false;
            _pendingSplitIdentities.Clear();
            _confirmedSplitIdentities.Clear();
        }

        ApplyLocalGainsForParticipants(presentRemotes);
        RaiseStatusChanged();

        string? joinToken = tokenProvider?.Invoke();
        if (client is not null && !string.IsNullOrWhiteSpace(joinToken))
        {
            try
            {
                var update = new AudioMixPreferencesUpdate(
                    Mode: DownlinkAudioMode.Direct.ToWireName(),
                    Speakers: speakersSnapshot);
                AudioMixPreferences resp = await client
                    .PutAudioMixPreferencesAsync(channelId, update, joinToken, ownIdentity, cancellationToken)
                    .ConfigureAwait(false);
                if (IsCurrentGeneration(gen))
                {
                    ApplyServerPreferencesSnapshot(resp, gen);
                }
            }
            catch (MumboApiException ex) when (ex.IsAudioMixUnsupported)
            {
                // Legacy server: silent degradation.
            }
            catch (OperationCanceledException)
            {
                return false;
            }
            catch
            {
                // Local direct subscription is already live with zero audio drop.
            }
        }

        return true;
    }

    private async Task<bool> ExecuteSwitchToMixedAsync(
        ulong gen,
        string channelId,
        string? ownIdentity,
        Dictionary<string, SpeakerMixPreference> speakersSnapshot,
        List<string> presentRemotes,
        MumboApiClient? client,
        Func<string?>? tokenProvider,
        CancellationToken cancellationToken)
    {
        // Anti-double-audio crossover: keep mix track playout muted until non-split raw tracks unsubscribe.
        _transport.SetMixTrackPlayoutMuted(true);

        try
        {
            // Push latest speaker map (including splits toggled while in Direct Per-User) BEFORE
            // entering SwitchingToMixed so the native router preserves all split speakers on crossover.
            _ = await _transport.PushAudioMixEventAsync(
                AudioMixNativeEventPayload.HydrateSpeakerPreferences(speakersSnapshot),
                cancellationToken).ConfigureAwait(false);

            _ = await _transport.PushAudioMixEventAsync(
                AudioMixNativeEventPayload.SetMode(DownlinkAudioMode.Mixed),
                cancellationToken).ConfigureAwait(false);

            string? joinToken = tokenProvider?.Invoke();
            if (client is null || string.IsNullOrWhiteSpace(joinToken))
            {
                await AbortSwitchToMixedAsync(gen, AudioMixReason.ClientOverride, presentRemotes).ConfigureAwait(false);
                return false;
            }

            AudioMixPreferences putResp;
            try
            {
                var update = new AudioMixPreferencesUpdate(
                    Mode: DownlinkAudioMode.Mixed.ToWireName(),
                    Speakers: speakersSnapshot);
                putResp = await client
                    .PutAudioMixPreferencesAsync(channelId, update, joinToken, ownIdentity, cancellationToken)
                    .ConfigureAwait(false);
            }
            catch (MumboApiException ex) when (ex.IsE2eeMixForbidden)
            {
                NotifyE2eeActivated();
                return false;
            }
            catch (MumboApiException ex) when (ex.IsAudioMixUnsupported)
            {
                lock (_sync)
                {
                    if (_sessionGeneration == gen)
                    {
                        _serverSupportsAudioMix = false;
                        _isMixerHealthy = false;
                    }
                }

                await AbortSwitchToMixedAsync(gen, AudioMixReason.MixerUnavailable, presentRemotes).ConfigureAwait(false);
                return false;
            }
            catch (OperationCanceledException)
            {
                return false;
            }
            catch
            {
                await AbortSwitchToMixedAsync(gen, AudioMixReason.ClientOverride, presentRemotes).ConfigureAwait(false);
                return false;
            }

            if (!IsCurrentGeneration(gen))
            {
                return false;
            }

            if (putResp.ParsedReason == AudioMixReason.E2ee)
            {
                NotifyE2eeActivated();
                return false;
            }

            if (putResp.ParsedReason == AudioMixReason.MixerUnavailable)
            {
                lock (_sync)
                {
                    if (_sessionGeneration == gen)
                    {
                        _isMixerHealthy = false;
                    }
                }

                await AbortSwitchToMixedAsync(gen, AudioMixReason.MixerUnavailable, presentRemotes).ConfigureAwait(false);
                return false;
            }

            ulong targetRevision = putResp.Revision;
            bool acked = putResp.AppliedRevision >= targetRevision
                || putResp.ParsedSyncState == AudioMixSyncState.Applied;
            ulong highestApplied = putResp.AppliedRevision;

            DateTimeOffset deadline = DateTimeOffset.UtcNow + ModeSwitchGraceTimeout;
            while (DateTimeOffset.UtcNow < deadline)
            {
                cancellationToken.ThrowIfCancellationRequested();
                if (!IsCurrentGeneration(gen))
                {
                    return false;
                }

                if (!acked)
                {
                    try
                    {
                        AudioMixPreferences pollResp = await client
                            .GetAudioMixPreferencesAsync(channelId, joinToken, ownIdentity, cancellationToken)
                            .ConfigureAwait(false);
                        if (pollResp.AppliedRevision > highestApplied)
                        {
                            highestApplied = pollResp.AppliedRevision;
                        }

                        if (pollResp.ParsedReason == AudioMixReason.E2ee)
                        {
                            NotifyE2eeActivated();
                            return false;
                        }

                        if (pollResp.AppliedRevision >= targetRevision
                            || pollResp.ParsedSyncState == AudioMixSyncState.Applied)
                        {
                            acked = true;
                        }
                    }
                    catch (OperationCanceledException)
                    {
                        return false;
                    }
                    catch
                    {
                        // Retry until grace deadline.
                    }
                }

                bool mixReady = _transport.IsMixTrackSubscribed
                    || _transport.AudioMixStatus.EffectiveMode == DownlinkAudioMode.Mixed;
                if (acked && mixReady)
                {
                    break;
                }

                TimeSpan remaining = deadline - DateTimeOffset.UtcNow;
                if (remaining <= TimeSpan.Zero)
                {
                    break;
                }

                TimeSpan delay = remaining < AckPollInterval ? remaining : AckPollInterval;
                await Task.Delay(delay, cancellationToken).ConfigureAwait(false);
            }

            if (!IsCurrentGeneration(gen))
            {
                return false;
            }

            bool finalMixReady = _transport.IsMixTrackSubscribed
                || _transport.AudioMixStatus.EffectiveMode == DownlinkAudioMode.Mixed;
            if (!acked || !finalMixReady)
            {
                // Grace timeout elapsed -> stay cleanly in Direct with zero audio drop.
                await AbortSwitchToMixedAsync(gen, AudioMixReason.MixerUnavailable, presentRemotes).ConfigureAwait(false);
                return false;
            }

            ulong ackRevision = Math.Max(highestApplied, targetRevision);
            ulong transportAckRevision = Math.Max(ackRevision, _transport.GetAudioMixStatus().PendingRevision ?? 0);
            _ = await _transport.PushAudioMixEventAsync(
                AudioMixNativeEventPayload.PreferencesAcked(transportAckRevision),
                cancellationToken).ConfigureAwait(false);

            lock (_sync)
            {
                if (_sessionGeneration != gen)
                {
                    return false;
                }

                _effectiveMode = DownlinkAudioMode.Mixed;
                _reason = AudioMixReason.Default;
                _rawReason = "default";
                _isMixerHealthy = true;
                _isModeSwitchInFlight = false;
                _appliedRevision = Math.Max(_appliedRevision, ackRevision);
                _pendingRevision = null;
                _confirmedSplitIdentities.Clear();
                foreach ((string id, SpeakerMixPreference sp) in speakersSnapshot)
                {
                    if (sp.Split && _seenRemoteIdentities.Contains(id))
                    {
                        _confirmedSplitIdentities.Add(id);
                    }
                }
            }

            RaiseStatusChanged();
            return true;
        }
        catch (OperationCanceledException)
        {
            lock (_sync)
            {
                if (_sessionGeneration == gen)
                {
                    _isModeSwitchInFlight = false;
                }
            }

            RaiseStatusChanged();
            return false;
        }
        finally
        {
            // Stage 2 red line: NEVER leave crossover playout mute stuck at 0.0 on any exit path.
            _transport.SetMixTrackPlayoutMuted(false);
        }
    }

    private async Task AbortSwitchToMixedAsync(
        ulong gen,
        AudioMixReason fallbackReason,
        List<string> presentRemotes)
    {
        _transport.SetMixTrackPlayoutMuted(false);
        try
        {
            _ = await _transport.PushAudioMixEventAsync(
                AudioMixNativeEventPayload.SetMode(DownlinkAudioMode.Direct),
                CancellationToken.None).ConfigureAwait(false);
        }
        catch
        {
            // Best-effort revert.
        }

        lock (_sync)
        {
            if (_sessionGeneration != gen)
            {
                return;
            }

            _effectiveMode = DownlinkAudioMode.Direct;
            _reason = fallbackReason;
            _rawReason = fallbackReason.ToWireName();
            if (fallbackReason == AudioMixReason.MixerUnavailable)
            {
                _isMixerHealthy = false;
            }

            _isModeSwitchInFlight = false;
        }

        ApplyLocalGainsForParticipants(presentRemotes);
        RaiseStatusChanged();
    }

    private async Task TriggerSpeakerSplitSafeAsync(string identity, ulong gen)
    {
        CancellationToken roomToken;
        lock (_sync)
        {
            if (_disposed || _sessionGeneration != gen || _roomCts is null)
            {
                return;
            }

            roomToken = _roomCts.Token;
        }

        try
        {
            await TriggerSpeakerSplitAsync(identity, gen, roomToken).ConfigureAwait(false);
        }
        catch
        {
            // Scoped single-speaker failure handled inside TriggerSpeakerSplitAsync.
        }
    }

    private async Task TriggerSpeakerSplitAsync(
        string identity,
        ulong gen,
        CancellationToken cancellationToken)
    {
        MumboApiClient? client;
        string? channelId;
        string? ownIdentity;
        Func<string?>? tokenProvider;
        Dictionary<string, SpeakerMixPreference> speakersMap;

        lock (_sync)
        {
            if (_disposed || _sessionGeneration != gen || !_inRoom || _effectiveMode != DownlinkAudioMode.Mixed)
            {
                return;
            }

            if (_confirmedSplitIdentities.Contains(identity))
            {
                return;
            }

            _failedSplitErrors.Remove(identity);
            _pendingSplitIdentities.Add(identity);
            client = _apiClient;
            channelId = _channelId;
            ownIdentity = _ownIdentity;
            tokenProvider = _joinTokenProvider;
            speakersMap = BuildServerSpeakerMapLocked(_ownIdentity, _mixerIdentity);
            if (!speakersMap.TryGetValue(identity, out SpeakerMixPreference? existing))
            {
                ParticipantAudioPreference pref = _getSpeakerPref(identity);
                speakersMap[identity] = new SpeakerMixPreference(
                    Volume: AudioMixConstants.ClampSpeakerVolume(pref.Volume),
                    Muted: pref.IsLocalMuted,
                    Split: true);
            }
            else if (!existing.Split)
            {
                speakersMap[identity] = existing with { Split = true };
            }
        }

        RaiseStatusChanged();

        // Step 1: Inform router of pending split (raw track MUST remain unsubscribed until ACK).
        try
        {
            _ = await _transport.PushAudioMixEventAsync(
                AudioMixNativeEventPayload.RequestSplit(identity),
                cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            ClearPendingSplit(identity, gen);
            return;
        }
        catch
        {
            // Continue with server handshake.
        }

        string? joinToken = tokenProvider?.Invoke();
        if (client is null || string.IsNullOrWhiteSpace(channelId) || string.IsNullOrWhiteSpace(joinToken))
        {
            FailSingleSpeakerSplit(identity, gen, "Unable to split track while disconnected.");
            return;
        }

        // Step 2: Push PUT { split: true } to control plane.
        AudioMixPreferences putResp;
        try
        {
            var update = new AudioMixPreferencesUpdate(
                Mode: DownlinkAudioMode.Mixed.ToWireName(),
                Speakers: speakersMap);
            putResp = await client
                .PutAudioMixPreferencesAsync(channelId, update, joinToken, ownIdentity, cancellationToken)
                .ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            ClearPendingSplit(identity, gen);
            return;
        }
        catch (Exception ex)
        {
            // Strictly scoped to this speaker: keep in Server Mix (zero double audio), NEVER drop room to Direct.
            // Server rejected the PUT, so record scoped failure (forcing split:false in future PUTs) and
            // revert local transport without re-pushing a redundant server PUT.
            string safeMessage = ChannelSwitchStatus.SanitizeError(ex.Message);
            FailSingleSpeakerSplit(identity, gen, string.IsNullOrWhiteSpace(safeMessage) ? "Split request failed." : safeMessage);
            await RevertPendingSplitOnTransportSafeAsync(identity).ConfigureAwait(false);
            return;
        }

        if (!IsCurrentGeneration(gen))
        {
            return;
        }

        // Step 3: Wait for mixer ACK (applied_revision >= revision) within bounded SpeakerAckTimeout.
        (bool acked, ulong appliedRev) = await WaitForRevisionAckAsync(
            gen,
            channelId,
            putResp,
            client,
            joinToken,
            ownIdentity,
            SpeakerAckTimeout,
            cancellationToken).ConfigureAwait(false);

        if (!IsCurrentGeneration(gen))
        {
            return;
        }

        if (!acked)
        {
            // Stage 2 red line: single-speaker ACK timeout stays strictly scoped to THIS speaker;
            // NEVER drops the whole room to Direct and NEVER subscribes raw track prematurely!
            // Record scoped failure FIRST (so BuildServerSpeakerMapLocked forces split:false),
            // revert local router, and align server back to split:false so the speaker is never left muted.
            FailSingleSpeakerSplit(identity, gen, "Mixer acknowledgement timed out; keeping speaker in Server Mix.");
            await RevertPendingSplitOnTransportSafeAsync(identity).ConfigureAwait(false);
            await SendCurrentPreferencesSnapshotAsync(gen, useDeleteIfEmpty: false, CancellationToken.None).ConfigureAwait(false);
            return;
        }

        // Step 4: ACK confirmed -> subscribe raw track and apply local gain/FX!
        ulong confirmedRev = Math.Max(appliedRev, putResp.Revision);
        ulong transportAckRev = Math.Max(confirmedRev, _transport.GetAudioMixStatus().PendingRevision ?? 0);
        try
        {
            _ = await _transport.PushAudioMixEventAsync(
                AudioMixNativeEventPayload.PreferencesAcked(transportAckRev),
                cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            ClearPendingSplit(identity, gen);
            return;
        }
        catch
        {
            // Best-effort transport ACK.
        }

        ParticipantAudioPreference latestPref;
        lock (_sync)
        {
            if (_sessionGeneration != gen)
            {
                return;
            }

            _pendingSplitIdentities.Remove(identity);
            _failedSplitErrors.Remove(identity);
            _confirmedSplitIdentities.Add(identity);
            _appliedRevision = Math.Max(_appliedRevision, confirmedRev);
            if (_pendingRevision is ulong p && _appliedRevision >= p)
            {
                _pendingRevision = null;
            }

            latestPref = _getSpeakerPref(identity);
        }

        float localGain = latestPref.IsLocalMuted
            ? 0f
            : (float)AudioMixConstants.ClampSpeakerVolume(latestPref.Volume);
        _transport.SetLocalParticipantGain(identity, localGain);
        RaiseStatusChanged();
    }

    private async Task TriggerSpeakerRefoldSafeAsync(string identity, ulong gen)
    {
        CancellationToken roomToken;
        lock (_sync)
        {
            if (_disposed || _sessionGeneration != gen || _roomCts is null)
            {
                return;
            }

            roomToken = _roomCts.Token;
        }

        try
        {
            await TriggerSpeakerRefoldAsync(identity, gen, roomToken).ConfigureAwait(false);
        }
        catch
        {
            // Raw track already unsubscribed; safe no-op.
        }
    }

    private async Task TriggerSpeakerRefoldAsync(
        string identity,
        ulong gen,
        CancellationToken cancellationToken)
    {
        MumboApiClient? client;
        string? channelId;
        string? ownIdentity;
        Func<string?>? tokenProvider;
        Dictionary<string, SpeakerMixPreference> speakersMap;

        lock (_sync)
        {
            if (_disposed || _sessionGeneration != gen || !_inRoom)
            {
                return;
            }

            _confirmedSplitIdentities.Remove(identity);
            _failedSplitErrors.Remove(identity);
            _pendingSplitIdentities.Add(identity);

            client = _apiClient;
            channelId = _channelId;
            ownIdentity = _ownIdentity;
            tokenProvider = _joinTokenProvider;
            speakersMap = BuildServerSpeakerMapLocked(_ownIdentity, _mixerIdentity);
            if (speakersMap.TryGetValue(identity, out SpeakerMixPreference? existing) && existing.Split)
            {
                SpeakerMixPreference folded = existing with { Split = false };
                if (folded.IsDefault)
                {
                    speakersMap.Remove(identity);
                }
                else
                {
                    speakersMap[identity] = folded;
                }
            }
        }

        RaiseStatusChanged();

        // Step 1 (Anti-Double-Audio): Unsubscribe raw direct SFU track FIRST before pushing split: false.
        try
        {
            _ = await _transport.PushAudioMixEventAsync(
                AudioMixNativeEventPayload.RequestRefold(identity),
                cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            ClearPendingSplit(identity, gen);
            return;
        }
        catch
        {
            // Continue pushing split: false.
        }

        // Step 2: Push PUT { split: false } to server.
        string? joinToken = tokenProvider?.Invoke();
        if (client is not null && !string.IsNullOrWhiteSpace(channelId) && !string.IsNullOrWhiteSpace(joinToken))
        {
            try
            {
                var update = new AudioMixPreferencesUpdate(
                    Mode: DownlinkAudioMode.Mixed.ToWireName(),
                    Speakers: speakersMap);
                AudioMixPreferences resp = await client
                    .PutAudioMixPreferencesAsync(channelId, update, joinToken, ownIdentity, cancellationToken)
                    .ConfigureAwait(false);
                if (IsCurrentGeneration(gen))
                {
                    ApplyServerPreferencesSnapshot(resp, gen);
                }
            }
            catch (OperationCanceledException)
            {
                // Cancelled.
            }
            catch
            {
                // Raw track is already unsubscribed (zero double audio); next sync reconciles.
            }
        }

        ClearPendingSplit(identity, gen);
    }

    private async Task SyncHydratedPreferencesAsync(
        ulong gen,
        string channelId,
        Dictionary<string, SpeakerMixPreference> speakers,
        List<string> splitTargets,
        MumboApiClient client,
        Func<string?> tokenProvider,
        CancellationToken cancellationToken)
    {
        string? joinToken = tokenProvider();
        if (string.IsNullOrWhiteSpace(joinToken))
        {
            foreach (string id in splitTargets)
            {
                ClearPendingSplit(id, gen);
            }

            return;
        }

        string? ownIdentity;
        lock (_sync)
        {
            ownIdentity = _ownIdentity;
        }

        AudioMixPreferences putResp;
        try
        {
            var update = new AudioMixPreferencesUpdate(
                Mode: DownlinkAudioMode.Mixed.ToWireName(),
                Speakers: speakers);
            putResp = await client
                .PutAudioMixPreferencesAsync(channelId, update, joinToken, ownIdentity, cancellationToken)
                .ConfigureAwait(false);
        }
        catch (MumboApiException ex) when (ex.IsAudioMixUnsupported)
        {
            lock (_sync)
            {
                if (_sessionGeneration == gen)
                {
                    _pendingSplitIdentities.Clear();
                }
            }

            RaiseStatusChanged();
            return;
        }
        catch (OperationCanceledException)
        {
            return;
        }
        catch (Exception ex)
        {
            string safeErr = ChannelSwitchStatus.SanitizeError(ex.Message);
            foreach (string id in splitTargets)
            {
                FailSingleSpeakerSplit(id, gen, string.IsNullOrWhiteSpace(safeErr) ? "Hydration sync failed." : safeErr);
            }

            return;
        }

        if (!IsCurrentGeneration(gen))
        {
            return;
        }

        if (splitTargets.Count == 0)
        {
            ApplyServerPreferencesSnapshot(putResp, gen);
            return;
        }

        (bool acked, ulong appliedRev) = await WaitForRevisionAckAsync(
            gen,
            channelId,
            putResp,
            client,
            joinToken,
            ownIdentity,
            SpeakerAckTimeout,
            cancellationToken).ConfigureAwait(false);

        if (!IsCurrentGeneration(gen))
        {
            return;
        }

        if (!acked)
        {
            foreach (string id in splitTargets)
            {
                FailSingleSpeakerSplit(id, gen, "Mixer acknowledgement timed out; keeping speaker in Server Mix.");
                await RevertPendingSplitOnTransportSafeAsync(id).ConfigureAwait(false);
            }

            // Re-align server preferences back to split:false for timed-out speakers so they remain audible in Server Mix.
            await SendCurrentPreferencesSnapshotAsync(gen, useDeleteIfEmpty: false, CancellationToken.None).ConfigureAwait(false);
            return;
        }

        ulong confirmedRev = Math.Max(appliedRev, putResp.Revision);
        ulong transportAckRev = Math.Max(confirmedRev, _transport.GetAudioMixStatus().PendingRevision ?? 0);
        try
        {
            _ = await _transport.PushAudioMixEventAsync(
                AudioMixNativeEventPayload.PreferencesAcked(transportAckRev),
                cancellationToken).ConfigureAwait(false);
        }
        catch
        {
            // Best effort.
        }

        List<string> confirmedPresent = [];
        lock (_sync)
        {
            if (_sessionGeneration != gen)
            {
                return;
            }

            _appliedRevision = Math.Max(_appliedRevision, confirmedRev);
            foreach (string id in splitTargets)
            {
                _pendingSplitIdentities.Remove(id);
                _failedSplitErrors.Remove(id);
                if (_seenRemoteIdentities.Contains(id))
                {
                    _confirmedSplitIdentities.Add(id);
                    confirmedPresent.Add(id);
                }
            }
        }

        if (confirmedPresent.Count > 0)
        {
            ApplyLocalGainsForParticipants(confirmedPresent);
        }

        RaiseStatusChanged();
    }

    private async Task<(bool Acked, ulong AppliedRevision)> WaitForRevisionAckAsync(
        ulong gen,
        string channelId,
        AudioMixPreferences initialResponse,
        MumboApiClient client,
        string joinToken,
        string? ownIdentity,
        TimeSpan timeout,
        CancellationToken cancellationToken)
    {
        ulong targetRevision = initialResponse.Revision;
        ulong highestApplied = initialResponse.AppliedRevision;
        if (highestApplied >= targetRevision
            || initialResponse.ParsedSyncState == AudioMixSyncState.Applied)
        {
            return (true, Math.Max(highestApplied, targetRevision));
        }

        DateTimeOffset deadline = DateTimeOffset.UtcNow + timeout;
        while (DateTimeOffset.UtcNow < deadline)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (!IsCurrentGeneration(gen))
            {
                return (false, highestApplied);
            }

            TimeSpan remaining = deadline - DateTimeOffset.UtcNow;
            if (remaining <= TimeSpan.Zero)
            {
                break;
            }

            TimeSpan delay = remaining < AckPollInterval ? remaining : AckPollInterval;
            await Task.Delay(delay, cancellationToken).ConfigureAwait(false);

            if (!IsCurrentGeneration(gen))
            {
                return (false, highestApplied);
            }

            try
            {
                AudioMixPreferences pollResp = await client
                    .GetAudioMixPreferencesAsync(channelId, joinToken, ownIdentity, cancellationToken)
                    .ConfigureAwait(false);
                if (pollResp.AppliedRevision > highestApplied)
                {
                    highestApplied = pollResp.AppliedRevision;
                }

                if (pollResp.AppliedRevision >= targetRevision
                    || pollResp.ParsedSyncState == AudioMixSyncState.Applied)
                {
                    return (true, Math.Max(highestApplied, targetRevision));
                }
            }
            catch (OperationCanceledException)
            {
                throw;
            }
            catch
            {
                // Keep retrying until bounded timeout expires.
            }
        }

        return (false, highestApplied);
    }

    private void ScheduleDebouncedPreferencesSync(bool useDeleteIfEmpty)
    {
        CancellationTokenSource? previousDebounce;
        CancellationTokenSource nextDebounce;
        ulong gen;
        TimeSpan delay;

        lock (_sync)
        {
            if (_disposed || !_inRoom || _roomCts is null)
            {
                return;
            }

            gen = _sessionGeneration;
            delay = VolumeDebounceInterval;
            previousDebounce = _debounceCts;
            _debouncePendingDelete = useDeleteIfEmpty;
            nextDebounce = CancellationTokenSource.CreateLinkedTokenSource(_roomCts.Token);
            _debounceCts = nextDebounce;
        }

        CancelAndDispose(previousDebounce);
        _ = RunDebouncedPreferencesSyncAsync(gen, delay, nextDebounce);
    }

    private async Task RunDebouncedPreferencesSyncAsync(
        ulong gen,
        TimeSpan delay,
        CancellationTokenSource debounceCts)
    {
        try
        {
            if (delay > TimeSpan.Zero)
            {
                await Task.Delay(delay, debounceCts.Token).ConfigureAwait(false);
            }

            bool useDelete;
            lock (_sync)
            {
                if (_disposed || _sessionGeneration != gen || !ReferenceEquals(_debounceCts, debounceCts))
                {
                    return;
                }

                _debounceCts = null;
                useDelete = _debouncePendingDelete;
                _debouncePendingDelete = false;
            }

            await SendCurrentPreferencesSnapshotAsync(gen, useDelete, debounceCts.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            // Superseded by a newer debounced write or room change.
        }
        catch
        {
            // Non-fatal background preference sync error.
        }
        finally
        {
            debounceCts.Dispose();
        }
    }

    private async Task SendCurrentPreferencesSnapshotAsync(
        ulong gen,
        bool useDeleteIfEmpty,
        CancellationToken cancellationToken)
    {
        MumboApiClient? client;
        string? channelId;
        string? ownIdentity;
        Func<string?>? tokenProvider;
        Dictionary<string, SpeakerMixPreference> speakersMap;
        DownlinkAudioMode modeToSend;

        lock (_sync)
        {
            if (_disposed || _sessionGeneration != gen || !_inRoom || _apiClient is null || string.IsNullOrWhiteSpace(_channelId))
            {
                return;
            }

            if (_isE2eeChannel || !_serverSupportsAudioMix)
            {
                return;
            }

            client = _apiClient;
            channelId = _channelId;
            ownIdentity = _ownIdentity;
            tokenProvider = _joinTokenProvider;
            speakersMap = BuildServerSpeakerMapLocked(_ownIdentity, _mixerIdentity);
            modeToSend = _effectiveMode;
        }

        string? joinToken = tokenProvider?.Invoke();
        if (string.IsNullOrWhiteSpace(joinToken))
        {
            return;
        }

        try
        {
            AudioMixPreferences resp;
            if (useDeleteIfEmpty && speakersMap.Count == 0 && modeToSend == DownlinkAudioMode.Mixed)
            {
                resp = await client
                    .DeleteAudioMixPreferencesAsync(channelId, joinToken, ownIdentity, cancellationToken)
                    .ConfigureAwait(false);
            }
            else
            {
                var update = new AudioMixPreferencesUpdate(
                    Mode: modeToSend.ToWireName(),
                    Speakers: speakersMap);
                resp = await client
                    .PutAudioMixPreferencesAsync(channelId, update, joinToken, ownIdentity, cancellationToken)
                    .ConfigureAwait(false);
            }

            if (IsCurrentGeneration(gen))
            {
                ApplyServerPreferencesSnapshot(resp, gen);
            }
        }
        catch (MumboApiException ex) when (ex.IsAudioMixUnsupported)
        {
            // Legacy server: silent no-op.
        }
        catch (OperationCanceledException)
        {
            // Cancelled.
        }
        catch
        {
            // Transient error: never drop the room.
        }
    }

    private void OnTransportAudioMixActionsAvailable(object? sender, IReadOnlyList<AudioMixNativeAction> actions)
    {
        if (actions is null || actions.Count == 0)
        {
            return;
        }

        bool changed = false;
        List<string>? restoreLocalGainsFor = null;
        List<(string Identity, float Gain)> localGains = [];
        AudioMixNativeAction? latestPushAction = null;
        ulong gen;

        lock (_sync)
        {
            if (_disposed || !_inRoom)
            {
                return;
            }

            gen = _sessionGeneration;
            foreach (AudioMixNativeAction action in actions)
            {
                switch (action.Kind)
                {
                    case AudioMixNativeActionKind.FallbackToDirect:
                        if (_effectiveMode != DownlinkAudioMode.Direct || _reason != action.Reason)
                        {
                            _effectiveMode = DownlinkAudioMode.Direct;
                            _reason = action.Reason;
                            _rawReason = string.IsNullOrWhiteSpace(action.RawReason)
                                ? action.Reason.ToWireName()
                                : action.RawReason;
                            if (action.Reason == AudioMixReason.E2ee)
                            {
                                _isE2eeChannel = true;
                                _serverSupportsAudioMix = false;
                            }

                            if (action.Reason == AudioMixReason.MixerUnavailable)
                            {
                                _isMixerHealthy = false;
                            }

                            _isModeSwitchInFlight = false;
                            _pendingSplitIdentities.Clear();
                            restoreLocalGainsFor = _seenRemoteIdentities.ToList();
                            changed = true;
                        }
                        break;

                    case AudioMixNativeActionKind.ReturnToMixed:
                        if (_effectiveMode != DownlinkAudioMode.Mixed)
                        {
                            _effectiveMode = DownlinkAudioMode.Mixed;
                            _reason = AudioMixReason.Default;
                            _rawReason = "default";
                            _isMixerHealthy = true;
                            _isModeSwitchInFlight = false;
                            changed = true;
                        }
                        break;

                    case AudioMixNativeActionKind.ApplyLocalGain when !string.IsNullOrWhiteSpace(action.Identity):
                        localGains.Add((action.Identity, action.Gain));
                        break;

                    case AudioMixNativeActionKind.PushPreferences:
                        if (action.Revision > _lastPushedNativeRevision)
                        {
                            _lastPushedNativeRevision = action.Revision;
                            latestPushAction = action;
                        }
                        break;
                }
            }
        }

        if (restoreLocalGainsFor is not null)
        {
            _transport.SetMixTrackPlayoutMuted(false);
            ApplyLocalGainsForParticipants(restoreLocalGainsFor);
        }

        foreach ((string id, float gain) in localGains)
        {
            _transport.SetLocalParticipantGain(id, gain);
        }

        if (latestPushAction is not null)
        {
            // Forward native-originated PushPreferences (e.g. from native late-join hydration) cleanly.
            _ = ForwardNativePushPreferencesSafeAsync(gen, latestPushAction);
        }

        if (changed)
        {
            RaiseStatusChanged();
        }
    }

    private async Task ForwardNativePushPreferencesSafeAsync(ulong gen, AudioMixNativeAction pushAction)
    {
        MumboApiClient? client;
        string? channelId;
        string? ownIdentity;
        Func<string?>? tokenProvider;
        CancellationToken roomToken;

        lock (_sync)
        {
            if (_disposed || _sessionGeneration != gen || !_inRoom || _apiClient is null || _roomCts is null || string.IsNullOrWhiteSpace(_channelId))
            {
                return;
            }

            // Avoid double-pushing during explicit C#-driven mode switch, split/refold, or failure rollback calls.
            if (_isModeSwitchInFlight || _pendingSplitIdentities.Count > 0 || _suppressNativePushDepth > 0)
            {
                return;
            }

            client = _apiClient;
            channelId = _channelId;
            ownIdentity = _ownIdentity;
            tokenProvider = _joinTokenProvider;
            roomToken = _roomCts.Token;
        }

        string? joinToken = tokenProvider?.Invoke();
        if (string.IsNullOrWhiteSpace(joinToken))
        {
            return;
        }

        try
        {
            var speakers = pushAction.Speakers is not null
                ? new Dictionary<string, SpeakerMixPreference>(pushAction.Speakers, StringComparer.Ordinal)
                : new Dictionary<string, SpeakerMixPreference>(StringComparer.Ordinal);
            var update = new AudioMixPreferencesUpdate(
                Mode: pushAction.Mode.ToWireName(),
                Speakers: speakers);
            AudioMixPreferences resp = await client
                .PutAudioMixPreferencesAsync(channelId, update, joinToken, ownIdentity, roomToken)
                .ConfigureAwait(false);
            if (!IsCurrentGeneration(gen))
            {
                return;
            }

            ApplyServerPreferencesSnapshot(resp, gen);
            if (resp.AppliedRevision >= resp.Revision || resp.ParsedSyncState == AudioMixSyncState.Applied)
            {
                _ = await _transport.PushAudioMixEventAsync(
                    AudioMixNativeEventPayload.PreferencesAcked(Math.Max(resp.AppliedRevision, pushAction.Revision)),
                    roomToken).ConfigureAwait(false);
            }
        }
        catch
        {
            // Best-effort background sync.
        }
    }

    private void ApplyServerPreferencesSnapshot(AudioMixPreferences resp, ulong gen)
    {
        bool changed = false;
        lock (_sync)
        {
            if (_disposed || _sessionGeneration != gen)
            {
                return;
            }

            if (resp.AppliedRevision > _appliedRevision)
            {
                _appliedRevision = resp.AppliedRevision;
                changed = true;
            }

            ulong? nextPending = resp.Revision > _appliedRevision && resp.ParsedSyncState == AudioMixSyncState.Pending
                ? resp.Revision
                : null;
            if (_pendingRevision != nextPending)
            {
                _pendingRevision = nextPending;
                changed = true;
            }
        }

        if (changed)
        {
            RaiseStatusChanged();
        }
    }

    private async Task RevertPendingSplitOnTransportSafeAsync(string identity)
    {
        lock (_sync)
        {
            _suppressNativePushDepth++;
        }

        try
        {
            _ = await _transport.PushAudioMixEventAsync(
                AudioMixNativeEventPayload.RequestRefold(identity),
                CancellationToken.None).ConfigureAwait(false);
        }
        catch
        {
            // Best-effort cleanup.
        }
        finally
        {
            lock (_sync)
            {
                if (_suppressNativePushDepth > 0)
                {
                    _suppressNativePushDepth--;
                }
            }
        }
    }

    private void FailSingleSpeakerSplit(string identity, ulong gen, string message)
    {
        lock (_sync)
        {
            if (_disposed || _sessionGeneration != gen)
            {
                return;
            }

            _pendingSplitIdentities.Remove(identity);
            _confirmedSplitIdentities.Remove(identity);
            _failedSplitErrors[identity] = message;
        }

        RaiseStatusChanged();
    }

    private void ClearPendingSplit(string identity, ulong gen)
    {
        bool changed;
        lock (_sync)
        {
            if (_disposed || _sessionGeneration != gen)
            {
                return;
            }

            changed = _pendingSplitIdentities.Remove(identity);
        }

        if (changed)
        {
            RaiseStatusChanged();
        }
    }

    private void ApplyLocalGainsForParticipants(IEnumerable<string> identities)
    {
        foreach (string id in identities)
        {
            if (string.IsNullOrWhiteSpace(id) || AudioMixConstants.IsMixerIdentity(id))
            {
                continue;
            }

            ParticipantAudioPreference pref = _getSpeakerPref(id);
            float gain = pref.IsLocalMuted
                ? 0f
                : (float)AudioMixConstants.ClampSpeakerVolume(pref.Volume);
            _transport.SetLocalParticipantGain(id, gain);
        }
    }

    private bool IsSpeakerDesiredSplitLocked(string identity) =>
        _getSpeakerPref(identity).IsManualSplit
        || _remoteIdentitiesWithEnabledPlugins.Contains(identity);

    private Dictionary<string, SpeakerMixPreference> BuildServerSpeakerMapLocked(
        string? ownIdentity,
        string? mixerIdentity)
    {
        IReadOnlyDictionary<string, ParticipantAudioPreference> allPrefs = _getAllSpeakerPrefs();
        var candidates = new Dictionary<string, SpeakerMixPreference>(StringComparer.Ordinal);

        foreach ((string id, ParticipantAudioPreference pref) in allPrefs)
        {
            if (!AudioMixConstants.IsValidSpeakerIdentity(id, mixerIdentity)
                || (!string.IsNullOrEmpty(ownIdentity) && string.Equals(id, ownIdentity, StringComparison.Ordinal)))
            {
                continue;
            }

            // Never push split:true for a speaker whose split failed/timed out until explicitly retried,
            // otherwise server would remove them from Server Mix while client has no raw subscription.
            bool splitFailed = _failedSplitErrors.ContainsKey(id);
            bool split = !splitFailed && (pref.IsManualSplit || _remoteIdentitiesWithEnabledPlugins.Contains(id));
            var entry = new SpeakerMixPreference(
                Volume: AudioMixConstants.ClampSpeakerVolume(pref.Volume),
                Muted: pref.IsLocalMuted,
                Split: split);
            if (!entry.IsDefault)
            {
                candidates[id] = entry;
            }
        }

        foreach (string fxIdentity in _remoteIdentitiesWithEnabledPlugins)
        {
            if (candidates.ContainsKey(fxIdentity)
                || _failedSplitErrors.ContainsKey(fxIdentity)
                || !AudioMixConstants.IsValidSpeakerIdentity(fxIdentity, mixerIdentity)
                || (!string.IsNullOrEmpty(ownIdentity) && string.Equals(fxIdentity, ownIdentity, StringComparison.Ordinal)))
            {
                continue;
            }

            ParticipantAudioPreference pref = _getSpeakerPref(fxIdentity);
            candidates[fxIdentity] = new SpeakerMixPreference(
                Volume: AudioMixConstants.ClampSpeakerVolume(pref.Volume),
                Muted: pref.IsLocalMuted,
                Split: true);
        }

        if (candidates.Count <= AudioMixConstants.MaxSpeakerPreferences)
        {
            return candidates;
        }

        // Prioritize active-room split speakers, then active-room speakers, then other split speakers,
        // before truncating deterministically to MaxSpeakerPreferences (128).
        var map = new Dictionary<string, SpeakerMixPreference>(AudioMixConstants.MaxSpeakerPreferences, StringComparer.Ordinal);
        foreach (KeyValuePair<string, SpeakerMixPreference> kv in candidates
                     .OrderByDescending(kv => _seenRemoteIdentities.Contains(kv.Key) && kv.Value.Split)
                     .ThenByDescending(kv => _seenRemoteIdentities.Contains(kv.Key))
                     .ThenByDescending(kv => kv.Value.Split)
                     .ThenBy(kv => kv.Key, StringComparer.Ordinal)
                     .Take(AudioMixConstants.MaxSpeakerPreferences))
        {
            map[kv.Key] = kv.Value;
        }

        return map;
    }

    private AudioMixDownlinkStatus BuildStatusSnapshotLocked()
    {
        int subscribedMix = _inRoom && _effectiveMode == DownlinkAudioMode.Mixed ? 1 : 0;
        int subscribedDirect = _inRoom
            ? (_effectiveMode == DownlinkAudioMode.Mixed
                ? _confirmedSplitIdentities.Count
                : Math.Max(_transport.SubscribedDirectAudioIdentities.Count, _seenRemoteIdentities.Count))
            : 0;

        return new AudioMixDownlinkStatus(
            RequestedMode: _preferredMode,
            EffectiveMode: _inRoom ? _effectiveMode : DownlinkAudioMode.Direct,
            Reason: _inRoom ? _reason : AudioMixReason.Default,
            RawReason: _inRoom ? _rawReason : "default",
            ServerSupportsAudioMix: _serverSupportsAudioMix,
            IsE2eeChannel: _inRoom && _isE2eeChannel,
            IsMixerHealthy: _isMixerHealthy,
            IsModeSwitchInFlight: _isModeSwitchInFlight,
            MixerIdentity: _mixerIdentity,
            MixTrackName: _mixTrackName,
            SampleRateHz: _sampleRateHz,
            Channels: _channels,
            SplitIdentities: new HashSet<string>(_confirmedSplitIdentities, StringComparer.Ordinal),
            PendingSplitIdentities: new HashSet<string>(_pendingSplitIdentities, StringComparer.Ordinal),
            FailedSplitErrors: new Dictionary<string, string>(_failedSplitErrors, StringComparer.Ordinal),
            SubscribedMixTrackCount: subscribedMix,
            SubscribedDirectTrackCount: subscribedDirect,
            PendingRevision: _pendingRevision,
            AppliedRevision: _appliedRevision);
    }

    private bool IsCurrentGeneration(ulong gen)
    {
        lock (_sync)
        {
            return !_disposed && _sessionGeneration == gen;
        }
    }

    private void RaiseStatusChanged() => StatusChanged?.Invoke(this, EventArgs.Empty);

    private static void CancelAndDispose(CancellationTokenSource? cts)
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

        try
        {
            cts.Dispose();
        }
        catch (ObjectDisposedException)
        {
        }
    }

    public void Dispose()
    {
        CancellationTokenSource? roomCts;
        CancellationTokenSource? debounceCts;
        CancellationTokenSource? modeSwitchCts;

        lock (_sync)
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            _sessionGeneration++;
            roomCts = _roomCts;
            debounceCts = _debounceCts;
            modeSwitchCts = _modeSwitchCts;
            _roomCts = null;
            _debounceCts = null;
            _modeSwitchCts = null;
        }

        _transport.AudioMixActionsAvailable -= OnTransportAudioMixActionsAvailable;
        _transport.SetMixTrackPlayoutMuted(false);
        CancelAndDispose(debounceCts);
        CancelAndDispose(modeSwitchCts);
        CancelAndDispose(roomCts);
    }
}
