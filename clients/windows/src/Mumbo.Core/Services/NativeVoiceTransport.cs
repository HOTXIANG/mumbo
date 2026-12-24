using System.Text.Json;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;

namespace Mumbo.Core.Services;

/// <summary>
/// <see cref="IVoiceTransport"/> adapter backed by the native <c>mumbo_voice</c> C ABI.
/// Falls back gracefully to <see cref="MockVoiceTransport"/> when <c>mumbo_voice.dll</c>
/// cannot be loaded at runtime.
/// </summary>
public sealed class NativeVoiceTransport : IVoiceTransport, IDisposable
{
    public const string NativeBackendName = "mumbo-voice-native";
    public const string FallbackBackendName = "mock-fallback";

    internal static readonly TimeSpan DefaultPollInterval = TimeSpan.FromMilliseconds(40);
    internal const float AudioLevelChangeEpsilon = 0.01f;

    private static readonly AsyncLocal<bool> InPollCallback = new();

    private readonly object _sync = new();
    private readonly IVoiceTransport? _fallback;
    private readonly Func<nint, string, int> _connectNative;
    private readonly Func<nint, int> _disconnectNative;
    private readonly Action<nint> _destroyNative;
    private readonly Func<string?>? _stateJsonProvider;
    private readonly Func<JoinTokenResponse, int>? _connectHandler;
    private readonly Func<int>? _disconnectHandler;
    private readonly Func<bool, int>? _setMutedHandler;
    private readonly Func<bool, int>? _setDeafenedHandler;
    private readonly Func<bool, int>? _setTransmittingHandler;
    private readonly TimeSpan _pollInterval;

    private IReadOnlyList<ParticipantState> _nativeParticipants = [];
    private CancellationTokenSource? _pollCts;
    private Task? _pollTask;
    private nint _handle;
    private bool _disposed;
    private VoiceConnectionState _connectionState = VoiceConnectionState.Disconnected;
    private string? _activeChannelId;
    private string? _activeRoomName;
    private string? _localIdentity;
    private bool _isMuted;
    private bool _isDeafened;
    private bool _isTransmitting;
    private float _localAudioLevel;

    private NativeVoiceTransport(nint handle)
    {
        _handle = handle;
        _connectNative = MumboVoiceNative.Connect;
        _disconnectNative = MumboVoiceNative.Disconnect;
        _destroyNative = MumboVoiceNative.DestroyHandle;
        _pollInterval = DefaultPollInterval;
    }

    internal NativeVoiceTransport(
        nint handle,
        Func<nint, string, int> connectNative,
        Func<nint, int> disconnectNative,
        Action<nint> destroyNative,
        Func<string?>? stateJsonProvider = null)
    {
        _handle = handle;
        _connectNative = connectNative ?? throw new ArgumentNullException(nameof(connectNative));
        _disconnectNative = disconnectNative ?? throw new ArgumentNullException(nameof(disconnectNative));
        _destroyNative = destroyNative ?? throw new ArgumentNullException(nameof(destroyNative));
        _stateJsonProvider = stateJsonProvider ?? (() => null);
        _pollInterval = DefaultPollInterval;
    }

    internal NativeVoiceTransport(IVoiceTransport fallback)
    {
        _fallback = fallback ?? throw new ArgumentNullException(nameof(fallback));
        _connectNative = MumboVoiceNative.Connect;
        _disconnectNative = MumboVoiceNative.Disconnect;
        _destroyNative = MumboVoiceNative.DestroyHandle;
        _pollInterval = DefaultPollInterval;
        _fallback.StateChanged += OnFallbackStateChanged;
    }

    internal NativeVoiceTransport(
        Func<string?> stateJsonProvider,
        TimeSpan? pollInterval = null,
        Func<JoinTokenResponse, int>? connectHandler = null,
        Func<int>? disconnectHandler = null,
        Func<bool, int>? setMutedHandler = null,
        Func<bool, int>? setDeafenedHandler = null,
        Func<bool, int>? setTransmittingHandler = null)
    {
        _connectNative = MumboVoiceNative.Connect;
        _disconnectNative = MumboVoiceNative.Disconnect;
        _destroyNative = MumboVoiceNative.DestroyHandle;
        _stateJsonProvider = stateJsonProvider ?? throw new ArgumentNullException(nameof(stateJsonProvider));
        TimeSpan resolvedInterval = pollInterval ?? DefaultPollInterval;
        if (resolvedInterval <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(pollInterval), "Poll interval must be positive.");
        }

        _pollInterval = resolvedInterval;
        _connectHandler = connectHandler ?? (_ => 0);
        _disconnectHandler = disconnectHandler ?? (() => 0);
        _setMutedHandler = setMutedHandler ?? (_ => 0);
        _setDeafenedHandler = setDeafenedHandler ?? (_ => 0);
        _setTransmittingHandler = setTransmittingHandler ?? (_ => 0);
    }

    ~NativeVoiceTransport()
    {
        Dispose(disposing: false);
    }

    /// <summary>
    /// Name of the active backend: <see cref="NativeBackendName"/> when backed by
    /// <c>mumbo_voice</c>, or <see cref="FallbackBackendName"/> when using the mock fallback.
    /// </summary>
    public string BackendName => _fallback is null ? NativeBackendName : FallbackBackendName;

    /// <summary>Whether the transport is actively backed by the native <c>mumbo_voice</c> handle.</summary>
    public bool IsUsingNativeBackend => _fallback is null;

    public VoiceConnectionState ConnectionState
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.ConnectionState;
            }

            lock (_sync)
            {
                return _connectionState;
            }
        }
    }

    public string? ActiveChannelId
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.ActiveChannelId;
            }

            lock (_sync)
            {
                return _activeChannelId;
            }
        }
    }

    public string? ActiveRoomName
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.ActiveRoomName;
            }

            lock (_sync)
            {
                return _activeRoomName;
            }
        }
    }

    public bool IsMuted
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.IsMuted;
            }

            lock (_sync)
            {
                return _isMuted;
            }
        }
    }

    public bool IsDeafened
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.IsDeafened;
            }

            lock (_sync)
            {
                return _isDeafened;
            }
        }
    }

    public bool IsTransmitting
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.IsTransmitting;
            }

            lock (_sync)
            {
                return _isTransmitting;
            }
        }
    }

    public float LocalAudioLevel
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.LocalAudioLevel;
            }

            lock (_sync)
            {
                return _localAudioLevel;
            }
        }
    }

    public IReadOnlyList<ParticipantState> Participants
    {
        get
        {
            if (_fallback is not null)
            {
                return _fallback.Participants;
            }

            lock (_sync)
            {
                return _nativeParticipants;
            }
        }
    }

    public event EventHandler? StateChanged;

    /// <summary>
    /// Attempts to initialize the native <c>mumbo_voice</c> handle and falls back to
    /// <see cref="MockVoiceTransport"/> if the native library is unavailable.
    /// </summary>
    public static NativeVoiceTransport CreateDefault()
    {
        try
        {
            nint handle = MumboVoiceNative.CreateHandle();
            if (handle != nint.Zero)
            {
                return new NativeVoiceTransport(handle);
            }
        }
        catch (DllNotFoundException)
        {
            // Native voice library is not present; fall back to in-memory transport.
        }
        catch (BadImageFormatException)
        {
            // Architecture mismatch while probing native library; fall back safely.
        }
        catch (EntryPointNotFoundException)
        {
            // Incompatible native ABI; fall back safely.
        }

        return new NativeVoiceTransport(new MockVoiceTransport());
    }

    public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(token);
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            return ConnectFallbackAsync(_fallback, token, cancellationToken);
        }

        CancellationTokenSource? previousCts = null;
        Task? previousTask = null;
        string tokenJson = JsonSerializer.Serialize(token);
        bool disconnectedPrevious = false;
        try
        {
            lock (_sync)
            {
                ThrowIfDisposed();
                if (_connectionState != VoiceConnectionState.Disconnected)
                {
                    (previousCts, previousTask) = DetachPollingLocked();
                    _ = _disconnectHandler is not null
                        ? _disconnectHandler()
                        : _disconnectNative(_handle);
                    _connectionState = VoiceConnectionState.Disconnected;
                    _activeChannelId = null;
                    _activeRoomName = null;
                    _localIdentity = null;
                    _isTransmitting = false;
                    _localAudioLevel = 0f;
                    _nativeParticipants = [];
                    disconnectedPrevious = true;
                }

                int code = _connectHandler is not null
                    ? _connectHandler(token)
                    : _connectNative(_handle, tokenJson);
                if (code != 0)
                {
                    throw new InvalidOperationException($"mumbo_voice_connect failed with code {code}.");
                }

                _connectionState = VoiceConnectionState.Connected;
                _activeChannelId = token.ChannelId;
                _activeRoomName = token.RoomName;
                _localIdentity = token.Identity;
                _nativeParticipants =
                [
                    new ParticipantState(
                        Identity: token.Identity,
                        DisplayName: string.IsNullOrWhiteSpace(token.DisplayName) ? token.Identity : token.DisplayName,
                        IsSpeaking: _isTransmitting && !_isMuted,
                        IsMuted: _isMuted,
                        IsDeafened: _isDeafened,
                        IsLocal: true),
                ];

                TrySyncFromNativeStateLocked(allowDisconnect: false, out _, out _);
                (CancellationTokenSource? staleCts, Task? staleTask) = StartPollingLocked();
                if (staleCts is not null || staleTask is not null)
                {
                    CancelAndDisposeWhenDone(staleCts, staleTask);
                }
            }
        }
        catch
        {
            CancelAndDisposeWhenDone(previousCts, previousTask);
            if (disconnectedPrevious)
            {
                RaiseStateChanged();
            }

            throw;
        }

        CancelAndDisposeWhenDone(previousCts, previousTask);
        RaiseStateChanged();
        return Task.CompletedTask;
    }

    private async Task ConnectFallbackAsync(
        IVoiceTransport fallback,
        JoinTokenResponse token,
        CancellationToken cancellationToken)
    {
        if (fallback.ConnectionState != VoiceConnectionState.Disconnected)
        {
            await fallback.DisconnectAsync(cancellationToken).ConfigureAwait(false);
        }

        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();
        await fallback.ConnectAsync(token, cancellationToken).ConfigureAwait(false);
    }

    public async Task DisconnectAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            await _fallback.DisconnectAsync(cancellationToken).ConfigureAwait(false);
            return;
        }

        CancellationTokenSource? pollCts;
        Task? pollTask;
        lock (_sync)
        {
            ThrowIfDisposed();
            (pollCts, pollTask) = DetachPollingLocked();
            _ = _disconnectHandler is not null
                ? _disconnectHandler()
                : _disconnectNative(_handle);
            _connectionState = VoiceConnectionState.Disconnected;
            _activeChannelId = null;
            _activeRoomName = null;
            _localIdentity = null;
            _isTransmitting = false;
            _localAudioLevel = 0f;
            _nativeParticipants = [];
        }

        await StopPollingAsync(pollCts, pollTask).ConfigureAwait(false);
        RaiseStateChanged();
    }

    public Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            return _fallback.SetMutedAsync(muted, cancellationToken);
        }

        lock (_sync)
        {
            ThrowIfDisposed();
            int code = _setMutedHandler is not null
                ? _setMutedHandler(muted)
                : MumboVoiceNative.SetMuted(_handle, muted);
            if (code != 0)
            {
                throw new InvalidOperationException($"mumbo_voice_set_muted failed with code {code}.");
            }

            _isMuted = muted;
            if (muted)
            {
                _isTransmitting = false;
                _localAudioLevel = 0f;
            }

            UpdateLocalParticipantLocked();
        }

        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            return _fallback.SetDeafenedAsync(deafened, cancellationToken);
        }

        lock (_sync)
        {
            ThrowIfDisposed();
            int code = _setDeafenedHandler is not null
                ? _setDeafenedHandler(deafened)
                : MumboVoiceNative.SetDeafened(_handle, deafened);
            if (code != 0)
            {
                throw new InvalidOperationException($"mumbo_voice_set_deafened failed with code {code}.");
            }

            _isDeafened = deafened;
            if (deafened)
            {
                _isMuted = true;
                _isTransmitting = false;
                _localAudioLevel = 0f;
            }

            UpdateLocalParticipantLocked();
        }

        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            return _fallback.SetTransmittingAsync(transmitting, cancellationToken);
        }

        lock (_sync)
        {
            ThrowIfDisposed();
            bool effective = transmitting && !_isMuted && !_isDeafened;
            int code = _setTransmittingHandler is not null
                ? _setTransmittingHandler(effective)
                : MumboVoiceNative.SetTransmitting(_handle, effective);
            if (code != 0)
            {
                string? detail = ExtractNativeLastErrorLocked();
                string message = string.IsNullOrWhiteSpace(detail)
                    ? $"mumbo_voice_set_transmitting failed with code {code}."
                    : $"mumbo_voice_set_transmitting failed (code {code}): {detail}";
                throw new InvalidOperationException(message);
            }

            _isTransmitting = effective;
            if (!effective)
            {
                _localAudioLevel = 0f;
            }

            UpdateLocalParticipantLocked();
        }

        RaiseStateChanged();
        return Task.CompletedTask;
    }

    /// <summary>
    /// Returns the raw state JSON snapshot from the native handle, or <see langword="null"/>
    /// when running in fallback mode or after disposal.
    /// </summary>
    public string? GetNativeStateJson()
    {
        lock (_sync)
        {
            if (_disposed || _fallback is not null)
            {
                return null;
            }

            return ReadNativeStateJsonLocked();
        }
    }

    /// <summary>
    /// Synchronizes connection state and participants from the native state JSON snapshot.
    /// Returns <see langword="true"/> when observable state changed.
    /// </summary>
    internal bool SyncFromNativeState() => SyncFromNativeState(CancellationToken.None, out _);

    private bool SyncFromNativeState(CancellationToken cancellationToken, out bool remoteDisconnected)
    {
        bool changed;
        bool shouldStopPolling;
        CancellationTokenSource? pollCts = null;
        Task? pollTask = null;

        lock (_sync)
        {
            if (_disposed || _fallback is not null || cancellationToken.IsCancellationRequested)
            {
                remoteDisconnected = false;
                return false;
            }

            TrySyncFromNativeStateLocked(allowDisconnect: true, out changed, out shouldStopPolling);
            remoteDisconnected = shouldStopPolling && changed;
            if (shouldStopPolling)
            {
                (pollCts, pollTask) = DetachPollingLocked();
            }
        }

        if (shouldStopPolling)
        {
            CancelAndDisposeWhenDone(pollCts, pollTask);
        }

        return changed;
    }

    /// <summary>
    /// Parses a JSON snapshot produced by <c>mumbo_voice_state_json</c> without throwing on
    /// malformed or unexpected payloads.
    /// </summary>
    internal static bool TryParseStateSnapshot(
        string? json,
        string? fallbackLocalIdentity,
        out NativeVoiceStateSnapshot? snapshot)
    {
        snapshot = null;
        if (string.IsNullOrWhiteSpace(json))
        {
            return false;
        }

        JsonDocument document;
        try
        {
            document = JsonDocument.Parse(json);
        }
        catch (JsonException)
        {
            return false;
        }

        using (document)
        {
            JsonElement root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return false;
            }

            if (!root.TryGetProperty("state", out JsonElement stateElement)
                || !TryParseConnectionState(stateElement, out VoiceConnectionState connectionState))
            {
                return false;
            }

            string? roomName = ReadOptionalString(root, "room_name");
            string? channelId = ReadOptionalString(root, "channel_id");
            string? snapshotIdentity = ReadOptionalString(root, "identity");
            bool muted = ReadOptionalBool(root, "muted");
            bool deafened = ReadOptionalBool(root, "deafened");
            bool transmitting = ReadOptionalBool(root, "transmitting");
            bool hasLocalAudioLevel = TryReadOptionalFloat(root, "local_audio_level", out float rawLocalLevel);
            float localAudioLevel = connectionState == VoiceConnectionState.Connected
                && !muted
                && !deafened
                && transmitting
                ? SanitizeAudioLevel(rawLocalLevel)
                : 0f;
            string? localIdentity = !string.IsNullOrWhiteSpace(snapshotIdentity)
                ? snapshotIdentity
                : fallbackLocalIdentity;

            var participantsByIdentity = new Dictionary<string, ParticipantState>(StringComparer.Ordinal);
            if (root.TryGetProperty("participants", out JsonElement participantsElement)
                && participantsElement.ValueKind != JsonValueKind.Null)
            {
                if (participantsElement.ValueKind != JsonValueKind.Array)
                {
                    return false;
                }

                foreach (JsonElement item in participantsElement.EnumerateArray())
                {
                    if (item.ValueKind != JsonValueKind.Object)
                    {
                        continue;
                    }

                    string? identity = ReadOptionalString(item, "identity");
                    if (string.IsNullOrWhiteSpace(identity))
                    {
                        continue;
                    }

                    string? rawDisplayName = ReadOptionalString(item, "display_name");
                    string displayName = string.IsNullOrWhiteSpace(rawDisplayName) ? identity : rawDisplayName;
                    bool isMuted = ReadOptionalBool(item, "is_muted");
                    bool isDeafened = ReadOptionalBool(item, "is_deafened");
                    bool isLocal = !string.IsNullOrWhiteSpace(localIdentity)
                        && string.Equals(identity, localIdentity, StringComparison.Ordinal);
                    float rawLevel = ReadOptionalFloat(item, "audio_level");
                    float audioLevel;
                    bool isSpeaking;

                    if (isLocal)
                    {
                        if (isMuted || isDeafened || !transmitting || connectionState != VoiceConnectionState.Connected)
                        {
                            audioLevel = 0f;
                            isSpeaking = false;
                        }
                        else if (hasLocalAudioLevel)
                        {
                            float parsedParticipantLevel = SanitizeAudioLevel(rawLevel);
                            audioLevel = parsedParticipantLevel > 0f ? parsedParticipantLevel : localAudioLevel;
                            isSpeaking = ReadOptionalBool(item, "is_speaking");
                        }
                        else
                        {
                            audioLevel = SanitizeAudioLevel(rawLevel);
                            isSpeaking = ReadOptionalBool(item, "is_speaking")
                                || (transmitting && !isMuted && !isDeafened);
                        }
                    }
                    else if (deafened || connectionState != VoiceConnectionState.Connected)
                    {
                        audioLevel = 0f;
                        isSpeaking = false;
                    }
                    else if (hasLocalAudioLevel && (isMuted || isDeafened))
                    {
                        audioLevel = 0f;
                        isSpeaking = false;
                    }
                    else
                    {
                        audioLevel = SanitizeAudioLevel(rawLevel);
                        isSpeaking = ReadOptionalBool(item, "is_speaking");
                    }

                    participantsByIdentity[identity] = new ParticipantState(
                        Identity: identity,
                        DisplayName: displayName,
                        IsSpeaking: isSpeaking,
                        IsMuted: isMuted,
                        IsDeafened: isDeafened,
                        IsLocal: isLocal,
                        AudioLevel: audioLevel);
                }
            }

            ParticipantState[] sorted = participantsByIdentity.Values
                .OrderBy(p => p.DisplayName, StringComparer.OrdinalIgnoreCase)
                .ThenBy(p => p.Identity, StringComparer.Ordinal)
                .ToArray();

            snapshot = new NativeVoiceStateSnapshot(
                ConnectionState: connectionState,
                RoomName: roomName,
                ChannelId: channelId,
                Identity: snapshotIdentity,
                Muted: muted,
                Deafened: deafened,
                Transmitting: transmitting,
                LocalAudioLevel: localAudioLevel,
                Participants: sorted);
            return true;
        }
    }

    public void Dispose()
    {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    private void Dispose(bool disposing)
    {
        nint handleToDestroy;
        CancellationTokenSource? pollCts = null;
        Task? pollTask = null;

        lock (_sync)
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            handleToDestroy = _handle;
            _handle = nint.Zero;
            if (disposing)
            {
                (pollCts, pollTask) = DetachPollingLocked();
                _connectionState = VoiceConnectionState.Disconnected;
                _activeChannelId = null;
                _activeRoomName = null;
                _localIdentity = null;
                _isTransmitting = false;
                _localAudioLevel = 0f;
                _nativeParticipants = [];
            }
        }

        if (disposing)
        {
            CancelAndDisposeWhenDone(pollCts, pollTask);
            if (_fallback is not null)
            {
                _fallback.StateChanged -= OnFallbackStateChanged;
                if (_fallback is IDisposable disposableFallback)
                {
                    disposableFallback.Dispose();
                }
            }
        }

        if (handleToDestroy != nint.Zero)
        {
            _destroyNative(handleToDestroy);
        }
    }

    private string? ReadNativeStateJsonLocked()
    {
        if (_stateJsonProvider is not null)
        {
            return _stateJsonProvider();
        }

        return _handle == nint.Zero ? null : MumboVoiceNative.GetStateJson(_handle);
    }

    private void TrySyncFromNativeStateLocked(
        bool allowDisconnect,
        out bool changed,
        out bool shouldStopPolling)
    {
        changed = false;
        shouldStopPolling = false;

        string? json = ReadNativeStateJsonLocked();
        if (!TryParseStateSnapshot(json, _localIdentity, out NativeVoiceStateSnapshot? snapshot)
            || snapshot is null)
        {
            return;
        }

        if (snapshot.ConnectionState == VoiceConnectionState.Disconnected)
        {
            if (!allowDisconnect)
            {
                return;
            }

            changed = _connectionState != VoiceConnectionState.Disconnected
                || _activeChannelId is not null
                || _activeRoomName is not null
                || _localIdentity is not null
                || _isTransmitting
                || _localAudioLevel != 0f
                || _nativeParticipants.Count > 0;
            _connectionState = VoiceConnectionState.Disconnected;
            _activeChannelId = null;
            _activeRoomName = null;
            _localIdentity = null;
            _isTransmitting = false;
            _localAudioLevel = 0f;
            _nativeParticipants = [];
            shouldStopPolling = true;
            return;
        }

        string? nextChannelId = !string.IsNullOrWhiteSpace(snapshot.ChannelId)
            ? snapshot.ChannelId
            : _activeChannelId;
        string? nextRoomName = !string.IsNullOrWhiteSpace(snapshot.RoomName)
            ? snapshot.RoomName
            : _activeRoomName;
        string? nextIdentity = !string.IsNullOrWhiteSpace(snapshot.Identity)
            ? snapshot.Identity
            : _localIdentity;

        if (_connectionState != snapshot.ConnectionState
            || !string.Equals(_activeChannelId, nextChannelId, StringComparison.Ordinal)
            || !string.Equals(_activeRoomName, nextRoomName, StringComparison.Ordinal)
            || !string.Equals(_localIdentity, nextIdentity, StringComparison.Ordinal)
            || _isMuted != snapshot.Muted
            || _isDeafened != snapshot.Deafened
            || _isTransmitting != snapshot.Transmitting
            || !AudioLevelsEqual(_localAudioLevel, snapshot.LocalAudioLevel)
            || !ParticipantsEqual(_nativeParticipants, snapshot.Participants))
        {
            _connectionState = snapshot.ConnectionState;
            _activeChannelId = nextChannelId;
            _activeRoomName = nextRoomName;
            _localIdentity = nextIdentity;
            _isMuted = snapshot.Muted;
            _isDeafened = snapshot.Deafened;
            _isTransmitting = snapshot.Transmitting;
            _localAudioLevel = snapshot.LocalAudioLevel;
            _nativeParticipants = snapshot.Participants;
            changed = true;
        }
    }

    private (CancellationTokenSource? PreviousCts, Task? PreviousTask) StartPollingLocked()
    {
        (CancellationTokenSource? previousCts, Task? previousTask) = DetachPollingLocked();
        var cts = new CancellationTokenSource();
        CancellationToken token = cts.Token;
        _pollCts = cts;
        _pollTask = Task.Run(() => PollLoopAsync(token), CancellationToken.None);
        return (previousCts, previousTask);
    }

    private (CancellationTokenSource? Cts, Task? Task) DetachPollingLocked()
    {
        CancellationTokenSource? cts = _pollCts;
        Task? task = _pollTask;
        _pollCts = null;
        _pollTask = null;
        return (cts, task);
    }

    private async Task PollLoopAsync(CancellationToken cancellationToken)
    {
        try
        {
            using var timer = new PeriodicTimer(_pollInterval);
            while (await timer.WaitForNextTickAsync(cancellationToken).ConfigureAwait(false))
            {
                if (cancellationToken.IsCancellationRequested)
                {
                    break;
                }

                bool changed = SyncFromNativeState(cancellationToken, out bool remoteDisconnected);
                if (changed
                    && (remoteDisconnected || !cancellationToken.IsCancellationRequested)
                    && !IsDisposed())
                {
                    bool previous = InPollCallback.Value;
                    InPollCallback.Value = true;
                    try
                    {
                        RaiseStateChanged();
                    }
                    finally
                    {
                        InPollCallback.Value = previous;
                    }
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

    private bool IsDisposed()
    {
        lock (_sync)
        {
            return _disposed;
        }
    }

    private static async Task StopPollingAsync(CancellationTokenSource? cts, Task? task)
    {
        if (cts is null && task is null)
        {
            return;
        }

        TryCancel(cts);
        if (task is not null && !InPollCallback.Value)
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

    private static bool TryParseConnectionState(JsonElement element, out VoiceConnectionState state)
    {
        if (element.ValueKind == JsonValueKind.String)
        {
            string? value = element.GetString();
            if (string.Equals(value, "Disconnected", StringComparison.OrdinalIgnoreCase))
            {
                state = VoiceConnectionState.Disconnected;
                return true;
            }

            if (string.Equals(value, "Connecting", StringComparison.OrdinalIgnoreCase))
            {
                state = VoiceConnectionState.Connecting;
                return true;
            }

            if (string.Equals(value, "Connected", StringComparison.OrdinalIgnoreCase))
            {
                state = VoiceConnectionState.Connected;
                return true;
            }
        }
        else if (element.ValueKind == JsonValueKind.Object)
        {
            if (element.TryGetProperty("Reconnecting", out _))
            {
                state = VoiceConnectionState.Reconnecting;
                return true;
            }

            if (element.TryGetProperty("Failed", out _))
            {
                state = VoiceConnectionState.Disconnected;
                return true;
            }
        }

        state = VoiceConnectionState.Disconnected;
        return false;
    }

    private static string? ReadOptionalString(JsonElement obj, string propertyName) =>
        obj.TryGetProperty(propertyName, out JsonElement element) && element.ValueKind == JsonValueKind.String
            ? element.GetString()
            : null;

    private static bool ReadOptionalBool(JsonElement obj, string propertyName) =>
        obj.TryGetProperty(propertyName, out JsonElement element) && element.ValueKind == JsonValueKind.True;

    private static bool TryReadOptionalFloat(JsonElement obj, string propertyName, out float value)
    {
        if (obj.TryGetProperty(propertyName, out JsonElement element)
            && element.ValueKind == JsonValueKind.Number
            && element.TryGetSingle(out float parsed))
        {
            value = parsed;
            return true;
        }

        value = 0f;
        return false;
    }

    private static float ReadOptionalFloat(JsonElement obj, string propertyName) =>
        TryReadOptionalFloat(obj, propertyName, out float value) ? value : 0f;

    private static float SanitizeAudioLevel(float value)
    {
        if (!float.IsFinite(value) || value <= 0.005f)
        {
            return 0f;
        }

        return Math.Clamp(value, 0f, 1f);
    }

    private static bool AudioLevelsEqual(float left, float right)
    {
        if ((left == 0f) != (right == 0f))
        {
            return false;
        }

        return MathF.Abs(left - right) < AudioLevelChangeEpsilon;
    }

    private static bool ParticipantsEqual(
        IReadOnlyList<ParticipantState> left,
        IReadOnlyList<ParticipantState> right)
    {
        if (left.Count != right.Count)
        {
            return false;
        }

        for (int i = 0; i < left.Count; i++)
        {
            ParticipantState l = left[i];
            ParticipantState r = right[i];
            if (!string.Equals(l.Identity, r.Identity, StringComparison.Ordinal)
                || !string.Equals(l.DisplayName, r.DisplayName, StringComparison.Ordinal)
                || l.IsSpeaking != r.IsSpeaking
                || l.IsMuted != r.IsMuted
                || l.IsDeafened != r.IsDeafened
                || l.IsLocal != r.IsLocal
                || !AudioLevelsEqual(l.AudioLevel, r.AudioLevel))
            {
                return false;
            }
        }

        return true;
    }

    private void UpdateLocalParticipantLocked()
    {
        var updated = new ParticipantState[_nativeParticipants.Count];
        for (int i = 0; i < _nativeParticipants.Count; i++)
        {
            ParticipantState current = _nativeParticipants[i];
            bool canSpeak = _isTransmitting && !_isMuted && !_isDeafened;
            updated[i] = current.IsLocal
                ? current with
                {
                    IsMuted = _isMuted,
                    IsDeafened = _isDeafened,
                    IsSpeaking = canSpeak,
                    AudioLevel = canSpeak ? _localAudioLevel : 0f,
                }
                : current;
        }

        _nativeParticipants = updated;
    }

    private void OnFallbackStateChanged(object? sender, EventArgs e) => RaiseStateChanged();

    private string? ExtractNativeLastErrorLocked()
    {
        string? json = ReadNativeStateJsonLocked();
        if (string.IsNullOrWhiteSpace(json))
        {
            return null;
        }

        try
        {
            using JsonDocument doc = JsonDocument.Parse(json);
            if (doc.RootElement.TryGetProperty("last_error", out JsonElement err)
                && err.ValueKind == JsonValueKind.String)
            {
                return err.GetString();
            }
        }
        catch (JsonException)
        {
            // Ignore malformed snapshot JSON when formatting error details.
        }

        return null;
    }

    private void RaiseStateChanged() => StateChanged?.Invoke(this, EventArgs.Empty);

    private void ThrowIfDisposed() => ObjectDisposedException.ThrowIf(_disposed, this);

    internal sealed record NativeVoiceStateSnapshot(
        VoiceConnectionState ConnectionState,
        string? RoomName,
        string? ChannelId,
        string? Identity,
        bool Muted,
        bool Deafened,
        bool Transmitting,
        float LocalAudioLevel,
        IReadOnlyList<ParticipantState> Participants);
}
