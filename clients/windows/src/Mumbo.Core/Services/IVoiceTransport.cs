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

    float LocalAudioLevel => 0f;

    IReadOnlyList<ParticipantState> Participants { get; }

    event EventHandler? StateChanged;

    Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default);

    Task DisconnectAsync(CancellationToken cancellationToken = default);

    Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default);

    Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default);

    Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default);
}

/// <summary>
/// Offline in-memory <see cref="IVoiceTransport"/> used for unit testing and UI previews
/// until the LiveKit Rust voice adapter (<c>core/mumbo-voice</c>) is linked.
/// </summary>
public sealed class MockVoiceTransport : IVoiceTransport
{
    private readonly List<ParticipantState> _participants = [];

    public VoiceConnectionState ConnectionState { get; private set; } = VoiceConnectionState.Disconnected;

    public string? ActiveChannelId { get; private set; }

    public string? ActiveRoomName { get; private set; }

    public bool IsMuted { get; private set; }

    public bool IsDeafened { get; private set; }

    public bool IsTransmitting { get; private set; }

    public float LocalAudioLevel { get; private set; }

    public IReadOnlyList<ParticipantState> Participants => _participants.AsReadOnly();

    public event EventHandler? StateChanged;

    public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(token);
        cancellationToken.ThrowIfCancellationRequested();

        ConnectionState = VoiceConnectionState.Connected;
        ActiveChannelId = token.ChannelId;
        ActiveRoomName = token.RoomName;
        _participants.Clear();
        _participants.Add(new ParticipantState(
            Identity: token.Identity,
            DisplayName: string.IsNullOrWhiteSpace(token.DisplayName) ? token.Identity : token.DisplayName,
            IsSpeaking: IsTransmitting && !IsMuted,
            IsMuted: IsMuted,
            IsDeafened: IsDeafened,
            IsLocal: true));

        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task DisconnectAsync(CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();

        ConnectionState = VoiceConnectionState.Disconnected;
        ActiveChannelId = null;
        ActiveRoomName = null;
        IsTransmitting = false;
        LocalAudioLevel = 0f;
        _participants.Clear();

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
            LocalAudioLevel = 0f;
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
            LocalAudioLevel = 0f;
        }

        UpdateLocalParticipant();
        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        IsTransmitting = transmitting && !IsMuted && !IsDeafened;
        if (!IsTransmitting)
        {
            LocalAudioLevel = 0f;
        }
        UpdateLocalParticipant();
        RaiseStateChanged();
        return Task.CompletedTask;
    }

    public void SetLocalAudioLevel(float level)
    {
        float effective = ConnectionState == VoiceConnectionState.Connected && !IsMuted && !IsDeafened && IsTransmitting && float.IsFinite(level)
            ? Math.Clamp(level, 0f, 1f)
            : 0f;
        LocalAudioLevel = effective;
        UpdateLocalParticipant();
        RaiseStateChanged();
    }

    private void UpdateLocalParticipant()
    {
        for (int i = 0; i < _participants.Count; i++)
        {
            if (_participants[i].IsLocal)
            {
                ParticipantState local = _participants[i];
                bool speaking = IsTransmitting && !IsMuted && !IsDeafened;
                _participants[i] = local with
                {
                    IsMuted = IsMuted,
                    IsDeafened = IsDeafened,
                    IsSpeaking = speaking,
                    AudioLevel = speaking ? LocalAudioLevel : 0f,
                };
            }
        }
    }

    private void RaiseStateChanged() => StateChanged?.Invoke(this, EventArgs.Empty);
}
