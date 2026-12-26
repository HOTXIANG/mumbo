using System.Globalization;

namespace Mumbo.Core.Models;

/// <summary>
/// Canonical UI geometry and timing tokens for channel and 1:1 DM typing indicators,
/// replicating Apple's <c>MumboTypingIndicatorUIStyle</c>.
/// Dot animation tokens are intentionally reused from <see cref="IMessageBubbleMetrics"/>.
/// </summary>
public static class TypingUiTokens
{
    public const double MiniAvatarSize = 18.0;
    public const double MiniAvatarOverlap = -4.0;
    public const double MiniAvatarRingWidth = 1.5;
    public const int MaxVisibleMiniAvatars = 3;
    public const double ContentSpacing = 6.0;

    public static readonly TimeSpan HeartbeatInterval = TimeSpan.FromSeconds(3.0);
    public static readonly TimeSpan IdleTimeout = TimeSpan.FromSeconds(4.0);
    public static readonly TimeSpan MinTtl = TimeSpan.FromSeconds(2.0);
    public static readonly TimeSpan DefaultTtl = TimeSpan.FromSeconds(6.0);
    public static readonly TimeSpan MaxTtl = TimeSpan.FromSeconds(10.0);
}

/// <summary>Resolved active typer displayed in the typing indicator bubble.</summary>
public sealed record TypingParticipant(
    string Identity,
    string DisplayName,
    bool? HasAvatar,
    string? AvatarETag,
    DateTimeOffset UpdatedAtUtc,
    DateTimeOffset ExpiresAtUtc);

/// <summary>Bounded visible mini-avatar slice plus overflow count.</summary>
public sealed record TypingAvatarSlice(
    IReadOnlyList<TypingParticipant> Visible,
    int OverflowCount);

/// <summary>Target channel or 1:1 DM conversation for outgoing typing updates.</summary>
public readonly record struct TypingTarget(bool IsDirect, string TargetId);

/// <summary>
/// Clock-injectable, thread-safe in-memory tracker for ephemeral channel and DM typing indicators.
/// Enforces self/ignored suppression, fail-closed bidirectional DM scope checks, <c>[2s, 10s]</c>
/// TTL clamping (dropping already-expired payloads), auto-clear on incoming messages, deterministic
/// sorting, and full wipe on disconnect.
/// </summary>
public sealed class TypingIndicatorTracker
{
    private sealed record StoredEntry(
        string Identity,
        string? PayloadDisplayName,
        bool? HasAvatar,
        string? AvatarETag,
        DateTimeOffset UpdatedAtUtc,
        DateTimeOffset ExpiresAtUtc);

    private readonly object _sync = new();
    private readonly Func<DateTimeOffset> _clock;
    private readonly Dictionary<string, Dictionary<string, StoredEntry>> _channelEntries = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Dictionary<string, StoredEntry>> _directEntries = new(StringComparer.Ordinal);

    public TypingIndicatorTracker(Func<DateTimeOffset>? clock = null)
    {
        _clock = clock ?? (() => DateTimeOffset.UtcNow);
    }

    /// <summary>
    /// Applies a decoded <c>typing_updated</c> payload. Returns <see langword="true"/> when
    /// tracked typing state changed.
    /// </summary>
    public bool ApplyEvent(
        TypingUpdatedPayload? payload,
        string? localIdentity,
        Func<string, bool>? isUserIgnored = null)
    {
        if (payload is null)
        {
            return false;
        }

        string? scope = NonEmptyTrimmed(payload.Scope);
        string? identity = NonEmptyTrimmed(payload.Identity);
        if (scope is null || identity is null)
        {
            return false;
        }

        string? local = NonEmptyTrimmed(localIdentity);
        if (local is not null && string.Equals(identity, local, StringComparison.Ordinal))
        {
            return false;
        }

        if (isUserIgnored is not null && isUserIgnored(identity))
        {
            return RemoveEverywhere(identity);
        }

        bool isDirect;
        string targetKey;
        if (string.Equals(scope, "channel", StringComparison.Ordinal))
        {
            string? channelId = NonEmptyTrimmed(payload.ChannelId);
            if (channelId is null)
            {
                return false;
            }

            isDirect = false;
            targetKey = channelId;
        }
        else if (string.Equals(scope, "direct", StringComparison.Ordinal))
        {
            // Fail-closed bidirectional DM guard: require authenticated local identity,
            // non-empty peer_identity, and participation by local identity.
            string? peerIdentity = NonEmptyTrimmed(payload.PeerIdentity);
            if (local is null || peerIdentity is null)
            {
                return false;
            }

            bool involvesLocal = string.Equals(identity, local, StringComparison.Ordinal)
                || string.Equals(peerIdentity, local, StringComparison.Ordinal);
            if (!involvesLocal)
            {
                return false;
            }

            // Self was already excluded above, so identity is the remote DM peer typing to us.
            isDirect = true;
            targetKey = identity;
        }
        else
        {
            return false;
        }

        lock (_sync)
        {
            Dictionary<string, Dictionary<string, StoredEntry>> table = isDirect ? _directEntries : _channelEntries;
            if (!payload.IsTyping)
            {
                return RemoveEntryUnderLock(table, targetKey, identity);
            }

            DateTimeOffset now = _clock();
            DateTimeOffset updatedAt = ParseTimestamp(payload.UpdatedAt) ?? now;
            DateTimeOffset? parsedExpiry = ParseTimestamp(payload.ExpiresAt);
            if (parsedExpiry is { } rawExpiry && rawExpiry <= now)
            {
                // Already expired on arrival: drop immediately rather than extending.
                return RemoveEntryUnderLock(table, targetKey, identity);
            }

            TimeSpan ttl = parsedExpiry is { } validExpiry
                ? ClampTtl(validExpiry - now)
                : TypingUiTokens.DefaultTtl;
            DateTimeOffset expiresAt = now + ttl;

            string? payloadName = NonEmptyTrimmed(payload.DisplayName);
            string? avatarETag = payload.HasAvatar == false ? null : NonEmptyTrimmed(payload.AvatarETag);

            if (!table.TryGetValue(targetKey, out Dictionary<string, StoredEntry>? bucket))
            {
                bucket = new Dictionary<string, StoredEntry>(StringComparer.Ordinal);
                table[targetKey] = bucket;
            }

            bucket[identity] = new StoredEntry(
                Identity: identity,
                PayloadDisplayName: payloadName,
                HasAvatar: payload.HasAvatar,
                AvatarETag: avatarETag,
                UpdatedAtUtc: updatedAt,
                ExpiresAtUtc: expiresAt);
            return true;
        }
    }

    /// <summary>Auto-clears a sender's channel typing entry when a message arrives.</summary>
    public bool ClearSenderForChannel(string? channelId, string? senderIdentity)
    {
        string? ch = NonEmptyTrimmed(channelId);
        string? sender = NonEmptyTrimmed(senderIdentity);
        if (ch is null || sender is null)
        {
            return false;
        }

        lock (_sync)
        {
            return RemoveEntryUnderLock(_channelEntries, ch, sender);
        }
    }

    /// <summary>Auto-clears a sender's DM typing entry when a direct message arrives.</summary>
    public bool ClearSenderForDirect(string? peerIdentity, string? senderIdentity)
    {
        string? peer = NonEmptyTrimmed(peerIdentity);
        string? sender = NonEmptyTrimmed(senderIdentity);
        if (peer is null || sender is null)
        {
            return false;
        }

        lock (_sync)
        {
            return RemoveEntryUnderLock(_directEntries, peer, sender);
        }
    }

    /// <summary>Removes all expired entries. Returns <see langword="true"/> when at least one entry expired.</summary>
    public bool PruneExpired()
    {
        DateTimeOffset now = _clock();
        lock (_sync)
        {
            bool removed = PruneTableUnderLock(_channelEntries, now);
            if (PruneTableUnderLock(_directEntries, now))
            {
                removed = true;
            }

            return removed;
        }
    }

    /// <summary>Returns the earliest upcoming expiry timestamp across all tracked entries, if any.</summary>
    public DateTimeOffset? GetNextExpiryUtc()
    {
        lock (_sync)
        {
            DateTimeOffset? earliest = null;
            UpdateEarliest(ref earliest, _channelEntries);
            UpdateEarliest(ref earliest, _directEntries);
            return earliest;
        }
    }

    /// <summary>Returns active channel typers sorted by <c>updated_at DESC</c>, name <c>ASC</c>, <c>identity ASC</c>.</summary>
    public IReadOnlyList<TypingParticipant> GetActiveChannelTypers(
        string? channelId,
        Func<string, bool>? isUserIgnored = null,
        Func<string, string?>? aliasProvider = null,
        Func<string, string?>? presenceNameProvider = null,
        Func<string, string?>? historyNameProvider = null) =>
        GetActiveFromTable(_channelEntries, channelId, isUserIgnored, aliasProvider, presenceNameProvider, historyNameProvider);

    /// <summary>Returns active DM typers for the specified peer sorted deterministically.</summary>
    public IReadOnlyList<TypingParticipant> GetActiveDirectTypers(
        string? peerIdentity,
        Func<string, bool>? isUserIgnored = null,
        Func<string, string?>? aliasProvider = null,
        Func<string, string?>? presenceNameProvider = null,
        Func<string, string?>? historyNameProvider = null) =>
        GetActiveFromTable(_directEntries, peerIdentity, isUserIgnored, aliasProvider, presenceNameProvider, historyNameProvider);

    /// <summary>Wipes every channel and DM typing entry (called on disconnect or server/session switch).</summary>
    public void ClearAll()
    {
        lock (_sync)
        {
            _channelEntries.Clear();
            _directEntries.Clear();
        }
    }

    /// <summary>Resolves effective display name via: alias -> payload -> presence -> history -> identity.</summary>
    public static string ResolveDisplayName(
        string identity,
        string? payloadDisplayName,
        Func<string, string?>? aliasProvider,
        Func<string, string?>? presenceNameProvider,
        Func<string, string?>? historyNameProvider)
    {
        string? alias = SafeInvoke(aliasProvider, identity);
        if (alias is not null)
        {
            return alias;
        }

        string? payloadName = NonEmptyTrimmed(payloadDisplayName);
        if (payloadName is not null)
        {
            return payloadName;
        }

        string? presenceName = SafeInvoke(presenceNameProvider, identity);
        if (presenceName is not null)
        {
            return presenceName;
        }

        string? historyName = SafeInvoke(historyNameProvider, identity);
        if (historyName is not null)
        {
            return historyName;
        }

        return identity;
    }

    public static TimeSpan ClampTtl(TimeSpan rawTtl)
    {
        if (rawTtl < TypingUiTokens.MinTtl)
        {
            return TypingUiTokens.MinTtl;
        }

        if (rawTtl > TypingUiTokens.MaxTtl)
        {
            return TypingUiTokens.MaxTtl;
        }

        return rawTtl;
    }

    private IReadOnlyList<TypingParticipant> GetActiveFromTable(
        Dictionary<string, Dictionary<string, StoredEntry>> table,
        string? rawKey,
        Func<string, bool>? isUserIgnored,
        Func<string, string?>? aliasProvider,
        Func<string, string?>? presenceNameProvider,
        Func<string, string?>? historyNameProvider)
    {
        string? key = NonEmptyTrimmed(rawKey);
        if (key is null)
        {
            return Array.Empty<TypingParticipant>();
        }

        DateTimeOffset now = _clock();
        List<StoredEntry> live;
        lock (_sync)
        {
            if (!table.TryGetValue(key, out Dictionary<string, StoredEntry>? bucket) || bucket.Count == 0)
            {
                return Array.Empty<TypingParticipant>();
            }

            List<string>? expiredKeys = null;
            live = new List<StoredEntry>(bucket.Count);
            foreach ((string id, StoredEntry entry) in bucket)
            {
                if (entry.ExpiresAtUtc <= now)
                {
                    expiredKeys ??= new List<string>();
                    expiredKeys.Add(id);
                }
                else
                {
                    live.Add(entry);
                }
            }

            if (expiredKeys is not null)
            {
                foreach (string expiredId in expiredKeys)
                {
                    bucket.Remove(expiredId);
                }

                if (bucket.Count == 0)
                {
                    table.Remove(key);
                }
            }
        }

        if (live.Count == 0)
        {
            return Array.Empty<TypingParticipant>();
        }

        var resolved = new List<TypingParticipant>(live.Count);
        foreach (StoredEntry entry in live)
        {
            if (isUserIgnored is not null && isUserIgnored(entry.Identity))
            {
                continue;
            }

            string displayName = ResolveDisplayName(
                entry.Identity,
                entry.PayloadDisplayName,
                aliasProvider,
                presenceNameProvider,
                historyNameProvider);
            resolved.Add(new TypingParticipant(
                entry.Identity,
                displayName,
                entry.HasAvatar,
                entry.AvatarETag,
                entry.UpdatedAtUtc,
                entry.ExpiresAtUtc));
        }

        resolved.Sort((a, b) =>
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

        return resolved;
    }

    private bool RemoveEverywhere(string identity)
    {
        lock (_sync)
        {
            bool removed = RemoveIdentityFromTableUnderLock(_channelEntries, identity);
            if (RemoveIdentityFromTableUnderLock(_directEntries, identity))
            {
                removed = true;
            }

            return removed;
        }
    }

    private static bool RemoveIdentityFromTableUnderLock(
        Dictionary<string, Dictionary<string, StoredEntry>> table,
        string identity)
    {
        bool removed = false;
        List<string>? emptyBuckets = null;
        foreach ((string key, Dictionary<string, StoredEntry> bucket) in table)
        {
            if (bucket.Remove(identity))
            {
                removed = true;
                if (bucket.Count == 0)
                {
                    emptyBuckets ??= new List<string>();
                    emptyBuckets.Add(key);
                }
            }
        }

        if (emptyBuckets is not null)
        {
            foreach (string key in emptyBuckets)
            {
                table.Remove(key);
            }
        }

        return removed;
    }

    private static bool RemoveEntryUnderLock(
        Dictionary<string, Dictionary<string, StoredEntry>> table,
        string key,
        string identity)
    {
        if (!table.TryGetValue(key, out Dictionary<string, StoredEntry>? bucket))
        {
            return false;
        }

        if (!bucket.Remove(identity))
        {
            return false;
        }

        if (bucket.Count == 0)
        {
            table.Remove(key);
        }

        return true;
    }

    private static bool PruneTableUnderLock(
        Dictionary<string, Dictionary<string, StoredEntry>> table,
        DateTimeOffset now)
    {
        bool removed = false;
        List<string>? emptyBuckets = null;
        foreach ((string key, Dictionary<string, StoredEntry> bucket) in table)
        {
            List<string>? expiredIds = null;
            foreach ((string id, StoredEntry entry) in bucket)
            {
                if (entry.ExpiresAtUtc <= now)
                {
                    expiredIds ??= new List<string>();
                    expiredIds.Add(id);
                }
            }

            if (expiredIds is not null)
            {
                foreach (string id in expiredIds)
                {
                    bucket.Remove(id);
                }

                removed = true;
                if (bucket.Count == 0)
                {
                    emptyBuckets ??= new List<string>();
                    emptyBuckets.Add(key);
                }
            }
        }

        if (emptyBuckets is not null)
        {
            foreach (string key in emptyBuckets)
            {
                table.Remove(key);
            }
        }

        return removed;
    }

    private static void UpdateEarliest(
        ref DateTimeOffset? earliest,
        Dictionary<string, Dictionary<string, StoredEntry>> table)
    {
        foreach (Dictionary<string, StoredEntry> bucket in table.Values)
        {
            foreach (StoredEntry entry in bucket.Values)
            {
                if (earliest is null || entry.ExpiresAtUtc < earliest.Value)
                {
                    earliest = entry.ExpiresAtUtc;
                }
            }
        }
    }

    private static DateTimeOffset? ParseTimestamp(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return null;
        }

        return DateTimeOffset.TryParse(
            raw.Trim(),
            CultureInfo.InvariantCulture,
            DateTimeStyles.AssumeUniversal | DateTimeStyles.AdjustToUniversal,
            out DateTimeOffset parsed)
            ? parsed
            : null;
    }

    private static string? SafeInvoke(Func<string, string?>? provider, string identity) =>
        provider is null ? null : NonEmptyTrimmed(provider(identity));

    private static string? NonEmptyTrimmed(string? value) =>
        string.IsNullOrWhiteSpace(value) ? null : value.Trim();
}

/// <summary>
/// Clock-injectable outgoing composer typing lease emitter:
/// immediate <c>true</c> on first non-empty edit, <c>3.0s</c> heartbeat while actively edited,
/// and immediate <c>false</c> on send, clear-to-empty, target switch, blur, or <c>4.0s</c> idle.
/// Suppresses duplicate stop requests when no lease is open and uses single-owner CTS disposal.
/// </summary>
public sealed class TypingComposerEmitter : IDisposable
{
    private readonly object _sync = new();
    private readonly Func<TypingTarget, bool, CancellationToken, Task> _sendAsync;
    private readonly Func<DateTimeOffset> _clock;
    private readonly Func<TimeSpan, CancellationToken, Task> _delayAsync;
    private readonly TimeSpan _heartbeatInterval;
    private readonly TimeSpan _idleTimeout;
    private readonly bool _enableBackgroundTimers;

    private TypingTarget? _activeTarget;
    private DateTimeOffset _lastActivityUtc;
    private DateTimeOffset _lastSentTrueUtc;
    private CancellationTokenSource? _idleCts;
    private bool _disposed;

    public TypingComposerEmitter(
        Func<TypingTarget, bool, CancellationToken, Task> sendAsync,
        Func<DateTimeOffset>? clock = null,
        TimeSpan? heartbeatInterval = null,
        TimeSpan? idleTimeout = null,
        Func<TimeSpan, CancellationToken, Task>? delayAsync = null,
        bool enableBackgroundTimers = true)
    {
        _sendAsync = sendAsync ?? throw new ArgumentNullException(nameof(sendAsync));
        _clock = clock ?? (() => DateTimeOffset.UtcNow);
        _heartbeatInterval = heartbeatInterval ?? TypingUiTokens.HeartbeatInterval;
        _idleTimeout = idleTimeout ?? TypingUiTokens.IdleTimeout;
        _delayAsync = delayAsync ?? Task.Delay;
        _enableBackgroundTimers = enableBackgroundTimers;
    }

    public bool HasActiveLease
    {
        get
        {
            lock (_sync)
            {
                return _activeTarget.HasValue;
            }
        }
    }

    public TypingTarget? ActiveTarget
    {
        get
        {
            lock (_sync)
            {
                return _activeTarget;
            }
        }
    }

    /// <summary>Handles composer text edits for <paramref name="target"/>.</summary>
    public void OnTextChanged(TypingTarget? target, string? text)
    {
        if (target is null || string.IsNullOrWhiteSpace(target.Value.TargetId) || string.IsNullOrWhiteSpace(text))
        {
            StopImmediately();
            return;
        }

        TypingTarget normalized = new(target.Value.IsDirect, target.Value.TargetId.Trim());
        TypingTarget? stopPrevious = null;
        bool shouldSendStart = false;
        CancellationTokenSource? newIdleCts = null;

        lock (_sync)
        {
            if (_disposed)
            {
                return;
            }

            DateTimeOffset now = _clock();
            if (_activeTarget is { } existing && existing != normalized)
            {
                stopPrevious = existing;
                _activeTarget = normalized;
                _lastActivityUtc = now;
                _lastSentTrueUtc = now;
                shouldSendStart = true;
            }
            else if (!_activeTarget.HasValue)
            {
                _activeTarget = normalized;
                _lastActivityUtc = now;
                _lastSentTrueUtc = now;
                shouldSendStart = true;
            }
            else
            {
                _lastActivityUtc = now;
                if (now - _lastSentTrueUtc >= _heartbeatInterval)
                {
                    _lastSentTrueUtc = now;
                    shouldSendStart = true;
                }
            }

            if (_enableBackgroundTimers)
            {
                CancelIdleTimerLocked();
                newIdleCts = new CancellationTokenSource();
                _idleCts = newIdleCts;
            }
        }

        if (stopPrevious is { } prev)
        {
            FireAndForgetSend(prev, isTyping: false);
        }

        if (shouldSendStart)
        {
            FireAndForgetSend(normalized, isTyping: true);
        }

        if (newIdleCts is not null)
        {
            ScheduleIdleTimer(newIdleCts, normalized);
        }
    }

    /// <summary>Evaluates heartbeat/idle deadlines against the injected clock (deterministic test hook).</summary>
    public void Tick()
    {
        TypingTarget? stopTarget = null;
        TypingTarget? heartbeatTarget = null;

        lock (_sync)
        {
            if (_disposed || !_activeTarget.HasValue)
            {
                return;
            }

            DateTimeOffset now = _clock();
            if (now - _lastActivityUtc >= _idleTimeout)
            {
                stopTarget = _activeTarget.Value;
                _activeTarget = null;
                CancelIdleTimerLocked();
            }
            else if (now - _lastSentTrueUtc >= _heartbeatInterval)
            {
                heartbeatTarget = _activeTarget.Value;
                _lastSentTrueUtc = now;
            }
        }

        if (stopTarget is { } stop)
        {
            FireAndForgetSend(stop, isTyping: false);
        }
        else if (heartbeatTarget is { } hb)
        {
            FireAndForgetSend(hb, isTyping: true);
        }
    }

    public void OnMessageSent() => StopImmediately();

    public void OnTargetChanged() => StopImmediately();

    public void OnLostFocus() => StopImmediately();

    /// <summary>Cancels timers and emits a single immediate <c>false</c> only if a typing lease is open.</summary>
    public void StopImmediately()
    {
        TypingTarget? targetToStop;
        lock (_sync)
        {
            CancelIdleTimerLocked();
            if (!_activeTarget.HasValue)
            {
                return;
            }

            targetToStop = _activeTarget.Value;
            _activeTarget = null;
        }

        FireAndForgetSend(targetToStop.Value, isTyping: false);
    }

    public void Dispose()
    {
        TypingTarget? targetToStop;
        lock (_sync)
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            CancelIdleTimerLocked();
            targetToStop = _activeTarget;
            _activeTarget = null;
        }

        if (targetToStop is { } target)
        {
            FireAndForgetSend(target, isTyping: false);
        }
    }

    private void CancelIdleTimerLocked()
    {
        CancellationTokenSource? prev = _idleCts;
        _idleCts = null;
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

    private void ScheduleIdleTimer(CancellationTokenSource cts, TypingTarget target)
    {
        CancellationToken token = cts.Token;
        _ = Task.Run(async () =>
        {
            try
            {
                await _delayAsync(_idleTimeout, token).ConfigureAwait(false);
                bool shouldStop = false;
                lock (_sync)
                {
                    if (!_disposed
                        && ReferenceEquals(_idleCts, cts)
                        && _activeTarget is { } active
                        && active == target)
                    {
                        _activeTarget = null;
                        _idleCts = null;
                        shouldStop = true;
                    }
                }

                if (shouldStop)
                {
                    FireAndForgetSend(target, isTyping: false);
                }
            }
            catch (OperationCanceledException)
            {
            }
            finally
            {
                lock (_sync)
                {
                    if (ReferenceEquals(_idleCts, cts))
                    {
                        _idleCts = null;
                    }
                }

                cts.Dispose();
            }
        });
    }

    private void FireAndForgetSend(TypingTarget target, bool isTyping)
    {
        try
        {
            Task sendTask = _sendAsync(target, isTyping, CancellationToken.None);
            if (!sendTask.IsCompleted)
            {
                _ = sendTask.ContinueWith(
                    static t => { _ = t.Exception; },
                    CancellationToken.None,
                    TaskContinuationOptions.OnlyOnFaulted | TaskContinuationOptions.ExecuteSynchronously,
                    TaskScheduler.Default);
            }
            else if (sendTask.IsFaulted)
            {
                _ = sendTask.Exception;
            }
        }
        catch
        {
            // Typing indicators are best-effort ephemeral UX signals; never crash the composer.
        }
    }
}

/// <summary>
/// Localization and mini-avatar slicing helpers replicating Apple's
/// <c>IMessageTypingIndicatorBubble.localizedCaption</c> and <c>sliceAvatars</c>.
/// </summary>
public static class TypingSummaryFormatter
{
    public static TypingAvatarSlice SliceAvatars(
        IReadOnlyList<TypingParticipant>? participants,
        int maxVisible = TypingUiTokens.MaxVisibleMiniAvatars)
    {
        if (participants is null || participants.Count == 0)
        {
            return new TypingAvatarSlice(Array.Empty<TypingParticipant>(), 0);
        }

        int cap = Math.Max(1, maxVisible);
        if (participants.Count <= cap)
        {
            return new TypingAvatarSlice(participants, 0);
        }

        var visible = new TypingParticipant[cap];
        for (int i = 0; i < cap; i++)
        {
            visible[i] = participants[i];
        }

        return new TypingAvatarSlice(visible, participants.Count - cap);
    }

    public static string Format(IReadOnlyList<TypingParticipant>? participants, CultureInfo? culture = null)
    {
        if (participants is null || participants.Count == 0)
        {
            return string.Empty;
        }

        var names = new List<string>(participants.Count);
        foreach (TypingParticipant p in participants)
        {
            string? candidate = !string.IsNullOrWhiteSpace(p.DisplayName)
                ? p.DisplayName.Trim()
                : (!string.IsNullOrWhiteSpace(p.Identity) ? p.Identity.Trim() : null);
            if (candidate is not null)
            {
                names.Add(candidate);
            }
        }

        return Format(names, culture);
    }

    public static string Format(IReadOnlyList<string>? names, CultureInfo? culture = null)
    {
        if (names is null || names.Count == 0)
        {
            return string.Empty;
        }

        var cleaned = new List<string>(names.Count);
        foreach (string raw in names)
        {
            if (!string.IsNullOrWhiteSpace(raw))
            {
                cleaned.Add(raw.Trim());
            }
        }

        if (cleaned.Count == 0)
        {
            return string.Empty;
        }

        CultureInfo effective = culture ?? CultureInfo.CurrentUICulture;
        bool isChinese = effective.Name.StartsWith("zh", StringComparison.OrdinalIgnoreCase)
            || string.Equals(effective.TwoLetterISOLanguageName, "zh", StringComparison.OrdinalIgnoreCase);

        return cleaned.Count switch
        {
            1 => isChinese
                ? $"{cleaned[0]} 正在输入…"
                : $"{cleaned[0]} is typing…",
            2 => isChinese
                ? $"{cleaned[0]}、{cleaned[1]} 正在输入…"
                : $"{cleaned[0]} and {cleaned[1]} are typing…",
            _ => isChinese
                ? $"{cleaned[0]}、{cleaned[1]} 等 {cleaned.Count} 人正在输入…"
                : $"{cleaned[0]}, {cleaned[1]}, and {cleaned.Count - 2} more are typing…",
        };
    }
}
