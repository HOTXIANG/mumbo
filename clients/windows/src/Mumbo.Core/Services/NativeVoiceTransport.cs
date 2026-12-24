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

    private readonly object _sync = new();
    private readonly IVoiceTransport? _fallback;
    private readonly Func<nint, string, int> _connectNative;
    private readonly Func<nint, int> _disconnectNative;
    private readonly Action<nint> _destroyNative;
    private readonly List<ParticipantState> _nativeParticipants = [];
    private nint _handle;
    private bool _disposed;
    private VoiceConnectionState _connectionState = VoiceConnectionState.Disconnected;
    private string? _activeChannelId;
    private string? _activeRoomName;
    private bool _isMuted;
    private bool _isDeafened;
    private bool _isTransmitting;

    private NativeVoiceTransport(nint handle)
        : this(handle, MumboVoiceNative.Connect, MumboVoiceNative.Disconnect, MumboVoiceNative.DestroyHandle)
    {
    }

    internal NativeVoiceTransport(
        nint handle,
        Func<nint, string, int> connectNative,
        Func<nint, int> disconnectNative,
        Action<nint> destroyNative)
    {
        _handle = handle;
        _connectNative = connectNative ?? throw new ArgumentNullException(nameof(connectNative));
        _disconnectNative = disconnectNative ?? throw new ArgumentNullException(nameof(disconnectNative));
        _destroyNative = destroyNative ?? throw new ArgumentNullException(nameof(destroyNative));
    }

    internal NativeVoiceTransport(IVoiceTransport fallback)
    {
        _fallback = fallback ?? throw new ArgumentNullException(nameof(fallback));
        _connectNative = MumboVoiceNative.Connect;
        _disconnectNative = MumboVoiceNative.Disconnect;
        _destroyNative = MumboVoiceNative.DestroyHandle;
        _fallback.StateChanged += OnFallbackStateChanged;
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

    public VoiceConnectionState ConnectionState => _fallback?.ConnectionState ?? _connectionState;

    public string? ActiveChannelId => _fallback?.ActiveChannelId ?? _activeChannelId;

    public string? ActiveRoomName => _fallback?.ActiveRoomName ?? _activeRoomName;

    public bool IsMuted => _fallback?.IsMuted ?? _isMuted;

    public bool IsDeafened => _fallback?.IsDeafened ?? _isDeafened;

    public bool IsTransmitting => _fallback?.IsTransmitting ?? _isTransmitting;

    public IReadOnlyList<ParticipantState> Participants =>
        _fallback?.Participants ?? _nativeParticipants.AsReadOnly();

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

        string tokenJson = JsonSerializer.Serialize(token);
        bool disconnectedPrevious = false;
        try
        {
            lock (_sync)
            {
                ThrowIfDisposed();
                if (_connectionState != VoiceConnectionState.Disconnected)
                {
                    _ = _disconnectNative(_handle);
                    _connectionState = VoiceConnectionState.Disconnected;
                    _activeChannelId = null;
                    _activeRoomName = null;
                    _isTransmitting = false;
                    _nativeParticipants.Clear();
                    disconnectedPrevious = true;
                }

                int code = _connectNative(_handle, tokenJson);
                if (code != 0)
                {
                    throw new InvalidOperationException($"mumbo_voice_connect failed with code {code}.");
                }

                _connectionState = VoiceConnectionState.Connected;
                _activeChannelId = token.ChannelId;
                _activeRoomName = token.RoomName;
                _nativeParticipants.Clear();
                _nativeParticipants.Add(new ParticipantState(
                    Identity: token.Identity,
                    DisplayName: string.IsNullOrWhiteSpace(token.DisplayName) ? token.Identity : token.DisplayName,
                    IsSpeaking: _isTransmitting && !_isMuted,
                    IsMuted: _isMuted,
                    IsDeafened: _isDeafened,
                    IsLocal: true));
            }
        }
        catch
        {
            if (disconnectedPrevious)
            {
                RaiseStateChanged();
            }

            throw;
        }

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

    public Task DisconnectAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        ThrowIfDisposed();

        if (_fallback is not null)
        {
            return _fallback.DisconnectAsync(cancellationToken);
        }

        lock (_sync)
        {
            ThrowIfDisposed();
            _ = _disconnectNative(_handle);
            _connectionState = VoiceConnectionState.Disconnected;
            _activeChannelId = null;
            _activeRoomName = null;
            _isTransmitting = false;
            _nativeParticipants.Clear();
        }

        RaiseStateChanged();
        return Task.CompletedTask;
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
            int code = MumboVoiceNative.SetMuted(_handle, muted);
            if (code != 0)
            {
                throw new InvalidOperationException($"mumbo_voice_set_muted failed with code {code}.");
            }

            _isMuted = muted;
            if (muted)
            {
                _isTransmitting = false;
            }

            UpdateLocalParticipant();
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
            int code = MumboVoiceNative.SetDeafened(_handle, deafened);
            if (code != 0)
            {
                throw new InvalidOperationException($"mumbo_voice_set_deafened failed with code {code}.");
            }

            _isDeafened = deafened;
            if (deafened)
            {
                _isMuted = true;
                _isTransmitting = false;
            }

            UpdateLocalParticipant();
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
            int code = MumboVoiceNative.SetTransmitting(_handle, effective);
            if (code != 0)
            {
                string? detail = ExtractNativeLastError(_handle);
                string message = string.IsNullOrWhiteSpace(detail)
                    ? $"mumbo_voice_set_transmitting failed with code {code}."
                    : $"mumbo_voice_set_transmitting failed (code {code}): {detail}";
                throw new InvalidOperationException(message);
            }

            _isTransmitting = effective;
            UpdateLocalParticipant();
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
            if (_disposed || _fallback is not null || _handle == nint.Zero)
            {
                return null;
            }

            return MumboVoiceNative.GetStateJson(_handle);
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
        lock (_sync)
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            handleToDestroy = _handle;
            _handle = nint.Zero;
        }

        if (disposing && _fallback is not null)
        {
            _fallback.StateChanged -= OnFallbackStateChanged;
            if (_fallback is IDisposable disposableFallback)
            {
                disposableFallback.Dispose();
            }
        }

        if (handleToDestroy != nint.Zero)
        {
            _destroyNative(handleToDestroy);
        }
    }

    private void UpdateLocalParticipant()
    {
        for (int i = 0; i < _nativeParticipants.Count; i++)
        {
            if (_nativeParticipants[i].IsLocal)
            {
                ParticipantState local = _nativeParticipants[i];
                _nativeParticipants[i] = local with
                {
                    IsMuted = _isMuted,
                    IsDeafened = _isDeafened,
                    IsSpeaking = _isTransmitting && !_isMuted,
                };
            }
        }
    }

    private void OnFallbackStateChanged(object? sender, EventArgs e) => RaiseStateChanged();

    private static string? ExtractNativeLastError(nint handle)
    {
        string? json = MumboVoiceNative.GetStateJson(handle);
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
}
