using System.Diagnostics;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Net;
using Mumbo.Core.Models;

namespace Mumbo.Core.Services;

/// <summary>Outcome of one server status probe. <see cref="RttMs"/> is null when the server did not answer.</summary>
public sealed record ServerProbeResult(
    long? RttMs,
    int? ActiveUsers = null,
    int? MaxUsers = null)
{
    public bool Failed => RttMs is null;

    /// <summary>Whether the server reports a finite capacity and is currently at or above capacity.</summary>
    public bool IsFull => WorkspaceFormatting.IsServerFull(ActiveUsers, MaxUsers);
}

/// <summary>
/// Measures unauthenticated <c>GET /api/v1/status</c> round trips (with HTTP <c>404</c> fallback to <c>/healthz</c>)
/// and fast <c>1 s</c> <c>GET /healthz</c> RTT ticks for the Welcome Hub. Probes never sign in, send an
/// identity/cookies, or touch audio. Identical canonical URLs in a cycle share one request.
/// </summary>
public sealed class ServerLatencyBoard
{
    public static readonly TimeSpan DefaultHealthTimeout = TimeSpan.FromMilliseconds(2500);
    public static readonly TimeSpan DefaultHealthPollInterval = TimeSpan.FromSeconds(1);
    public static readonly TimeSpan DefaultRecoveryStatusCooldown = TimeSpan.FromSeconds(5);

    private static readonly TimeSpan DefaultTimeout = TimeSpan.FromSeconds(5);
    private static readonly TimeSpan DefaultRateLimitBackoff = TimeSpan.FromSeconds(60);
    private static readonly TimeSpan MinRateLimitBackoff = TimeSpan.FromSeconds(1);
    private static readonly TimeSpan MaxRateLimitBackoff = TimeSpan.FromMinutes(5);
    private static readonly HttpClient SharedHttpClient = new(new SocketsHttpHandler
    {
        UseCookies = false,
        PooledConnectionLifetime = TimeSpan.FromMinutes(2),
    })
    {
        Timeout = Timeout.InfiniteTimeSpan,
    };

    private readonly object _sync = new();
    private readonly Dictionary<string, Entry> _entries = new(StringComparer.Ordinal);
    private readonly Dictionary<string, DateTimeOffset> _backoffUntilByUrl = new(StringComparer.Ordinal);
    private readonly Dictionary<string, DateTimeOffset> _lastRecoveryStatusAttemptByUrl = new(StringComparer.Ordinal);
    private readonly HashSet<string> _pendingRecoveryUrls = new(StringComparer.Ordinal);
    private readonly Func<string, CancellationToken, Task<PublicStatusResponse?>> _statusProbe;
    private readonly Func<string, CancellationToken, Task> _healthProbe;
    private readonly TimeSpan _timeout;
    private readonly TimeSpan _healthTimeout;
    private readonly TimeSpan _recoveryCooldown;
    private readonly Func<DateTimeOffset> _clock;
    private ulong _statusGeneration;
    private ulong _healthGeneration;

    public ServerLatencyBoard()
        : this(DefaultStatusProbe, DefaultHealthProbe, DefaultTimeout, DefaultHealthTimeout, DefaultRecoveryStatusCooldown, clock: null)
    {
    }

    public ServerLatencyBoard(
        Func<string, CancellationToken, Task<PublicStatusResponse?>> statusProbe,
        TimeSpan? timeout = null,
        Func<DateTimeOffset>? clock = null)
        : this(statusProbe, DefaultHealthProbe, timeout, DefaultHealthTimeout, DefaultRecoveryStatusCooldown, clock)
    {
    }

    public ServerLatencyBoard(Func<string, CancellationToken, Task> healthCheck, TimeSpan? timeout = null)
        : this(AdaptHealthCheck(healthCheck), healthCheck, timeout, timeout ?? DefaultHealthTimeout, DefaultRecoveryStatusCooldown, clock: null)
    {
    }

    public ServerLatencyBoard(
        Func<string, CancellationToken, Task<PublicStatusResponse?>> statusProbe,
        Func<string, CancellationToken, Task> healthProbe,
        TimeSpan? timeout = null,
        TimeSpan? healthTimeout = null,
        TimeSpan? recoveryCooldown = null,
        Func<DateTimeOffset>? clock = null)
    {
        ArgumentNullException.ThrowIfNull(statusProbe);
        ArgumentNullException.ThrowIfNull(healthProbe);
        _statusProbe = statusProbe;
        _healthProbe = healthProbe;
        _timeout = timeout ?? DefaultTimeout;
        _healthTimeout = healthTimeout ?? DefaultHealthTimeout;
        _recoveryCooldown = recoveryCooldown ?? DefaultRecoveryStatusCooldown;
        _clock = clock ?? (() => DateTimeOffset.UtcNow);
    }

    internal TimeSpan HealthTimeout => _healthTimeout;

    internal TimeSpan RecoveryCooldown => _recoveryCooldown;

    /// <summary>
    /// Normalizes a server control-plane URL for unauthenticated probing and deduplication:
    /// lowercases scheme/host, strips default ports (<c>80</c>/<c>443</c>), preserves non-default ports and path prefixes,
    /// removes trailing slashes, strips query strings and fragments, and rejects non-HTTP(S) schemes, backslashes,
    /// control characters, embedded userinfo, missing hosts, or invalid ports.
    /// </summary>
    public static bool TryNormalizeProbeBaseUrl(
        string? rawUrl,
        [NotNullWhen(true)] out string? canonicalUrl)
    {
        canonicalUrl = null;
        if (string.IsNullOrWhiteSpace(rawUrl))
        {
            return false;
        }

        string trimmed = rawUrl.Trim();
        if (trimmed.Contains('\\', StringComparison.Ordinal) || trimmed.Any(char.IsControl))
        {
            return false;
        }

        int schemeSep = trimmed.IndexOf("://", StringComparison.Ordinal);
        if (schemeSep <= 0)
        {
            return false;
        }

        string rawScheme = trimmed[..schemeSep].ToLowerInvariant();
        if (rawScheme is not ("http" or "https"))
        {
            return false;
        }

        string afterScheme = trimmed[(schemeSep + 3)..];
        int authorityEnd = afterScheme.IndexOfAny(['/', '?', '#']);
        string authority = authorityEnd >= 0 ? afterScheme[..authorityEnd] : afterScheme;
        if (string.IsNullOrWhiteSpace(authority) || authority.Contains('@', StringComparison.Ordinal))
        {
            return false;
        }

        int colonIdx = authority.LastIndexOf(':');
        if (colonIdx >= 0 && !authority.EndsWith(']'))
        {
            string portText = authority[(colonIdx + 1)..];
            if (portText.Length == 0
                || !int.TryParse(portText, NumberStyles.None, CultureInfo.InvariantCulture, out int explicitPort)
                || explicitPort is <= 0 or > 65535)
            {
                return false;
            }
        }

        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out Uri? parsed))
        {
            return false;
        }

        if (!string.IsNullOrEmpty(parsed.UserInfo) || string.IsNullOrWhiteSpace(parsed.Host))
        {
            return false;
        }

        string host = parsed.Host.ToLowerInvariant();
        bool isDefaultPort = parsed.IsDefaultPort;
        int port = parsed.Port;
        if (!isDefaultPort && port is <= 0 or > 65535)
        {
            return false;
        }

        string origin = isDefaultPort
            ? $"{rawScheme}://{host}"
            : string.Create(CultureInfo.InvariantCulture, $"{rawScheme}://{host}:{port}");
        string path = parsed.AbsolutePath.TrimEnd('/');
        canonicalUrl = path.Length == 0 ? origin : origin + path;
        return true;
    }

    /// <summary>Latest finished result for the bookmark's current address, or null when there is none yet.</summary>
    public ServerProbeResult? GetResult(ServerBookmark bookmark)
    {
        ArgumentNullException.ThrowIfNull(bookmark);
        string matchKey = BuildMatchKey(bookmark.BaseUrl);
        lock (_sync)
        {
            return _entries.TryGetValue(bookmark.Id, out Entry? entry) && entry.Matches(matchKey)
                ? entry.Result
                : null;
        }
    }

    /// <summary>
    /// Probes the bookmarks concurrently and calls <paramref name="onResult"/> as each unique endpoint finishes.
    /// Without <paramref name="refresh"/>, servers that were already probed or are being probed are skipped.
    /// Identical canonical URLs within a single cycle share one HTTP request and fan out to matching generations.
    /// </summary>
    public Task ProbeAsync(
        IEnumerable<ServerBookmark> bookmarks,
        bool refresh,
        Action<ServerBookmark, ServerProbeResult> onResult,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(bookmarks);
        ArgumentNullException.ThrowIfNull(onResult);

        DateTimeOffset now = _clock();
        var invalidTargets = new List<PendingTarget>();
        var groupedByUrl = new Dictionary<string, List<PendingTarget>>(StringComparer.Ordinal);

        foreach (ServerBookmark bookmark in bookmarks)
        {
            bool hasValidUrl = TryNormalizeProbeBaseUrl(bookmark.BaseUrl, out string? canonicalUrl);
            string matchKey = hasValidUrl ? canonicalUrl! : bookmark.BaseUrl.Trim();
            ulong statusGen;
            ulong healthGen;

            lock (_sync)
            {
                _entries.TryGetValue(bookmark.Id, out Entry? previous);
                bool sameAddress = previous?.Matches(matchKey) == true;
                if (sameAddress && !refresh)
                {
                    continue;
                }

                if (hasValidUrl && IsBackedOffLocked(canonicalUrl!, now))
                {
                    continue;
                }

                statusGen = ++_statusGeneration;
                healthGen = ++_healthGeneration;
                _entries[bookmark.Id] = new Entry(matchKey, statusGen, healthGen, sameAddress ? previous!.Result : null);
            }

            var target = new PendingTarget(bookmark, statusGen);
            if (!hasValidUrl)
            {
                invalidTargets.Add(target);
                continue;
            }

            if (!groupedByUrl.TryGetValue(canonicalUrl!, out List<PendingTarget>? list))
            {
                groupedByUrl[canonicalUrl!] = list = [];
            }

            list.Add(target);
        }

        var probes = new List<Task>(invalidTargets.Count + groupedByUrl.Count);
        foreach (PendingTarget invalid in invalidTargets)
        {
            CompleteTarget(invalid, new ServerProbeResult(RttMs: null), onResult);
        }

        foreach ((string canonicalUrl, List<PendingTarget> targets) in groupedByUrl)
        {
            probes.Add(ProbeGroupAsync(canonicalUrl, targets, onResult, cancellationToken));
        }

        return Task.WhenAll(probes);
    }

    /// <summary>
    /// Performs a lightweight unauthenticated <c>GET /healthz</c> RTT cycle across <paramref name="bookmarks"/>.
    /// Identical canonical URLs share one request per cycle, cached <c>ActiveUsers</c>/<c>MaxUsers</c> are preserved
    /// on success (and cleared on failure), and offline-to-online recoveries trigger a single cooldown-guarded
    /// (<see cref="DefaultRecoveryStatusCooldown"/>) <c>GET /api/v1/status</c> refresh while honoring <c>429</c> backoff.
    /// </summary>
    public Task ProbeHealthAsync(
        IEnumerable<ServerBookmark> bookmarks,
        Action<ServerBookmark, ServerProbeResult> onResult,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(bookmarks);
        ArgumentNullException.ThrowIfNull(onResult);

        var invalidTargets = new List<PendingHealthTarget>();
        var groupedByUrl = new Dictionary<string, List<PendingHealthTarget>>(StringComparer.Ordinal);

        foreach (ServerBookmark bookmark in bookmarks)
        {
            bool hasValidUrl = TryNormalizeProbeBaseUrl(bookmark.BaseUrl, out string? canonicalUrl);
            string matchKey = hasValidUrl ? canonicalUrl! : bookmark.BaseUrl.Trim();
            ulong statusGen;
            ulong healthGen;
            bool hadFailure;

            lock (_sync)
            {
                _entries.TryGetValue(bookmark.Id, out Entry? previous);
                bool sameAddress = previous?.Matches(matchKey) == true;
                hadFailure = sameAddress && previous?.Result?.Failed == true;
                statusGen = sameAddress ? previous!.StatusGeneration : ++_statusGeneration;
                healthGen = ++_healthGeneration;
                _entries[bookmark.Id] = new Entry(matchKey, statusGen, healthGen, sameAddress ? previous!.Result : null);
            }

            var target = new PendingHealthTarget(bookmark, statusGen, healthGen, hadFailure);
            if (!hasValidUrl)
            {
                invalidTargets.Add(target);
                continue;
            }

            if (!groupedByUrl.TryGetValue(canonicalUrl!, out List<PendingHealthTarget>? list))
            {
                groupedByUrl[canonicalUrl!] = list = [];
            }

            list.Add(target);
        }

        var probes = new List<Task>(invalidTargets.Count + groupedByUrl.Count);
        foreach (PendingHealthTarget invalid in invalidTargets)
        {
            CompleteHealthTarget(invalid, rttMs: null, onResult, out _);
        }

        foreach ((string canonicalUrl, List<PendingHealthTarget> targets) in groupedByUrl)
        {
            probes.Add(ProbeHealthGroupAsync(canonicalUrl, targets, onResult, cancellationToken));
        }

        return Task.WhenAll(probes);
    }

    /// <summary>
    /// Runs a serial wait-after-complete <c>GET /healthz</c> polling loop (never overlapping in-flight cycles)
    /// until <paramref name="cancellationToken"/> is cancelled.
    /// </summary>
    public async Task RunPeriodicHealthLoopAsync(
        Func<IReadOnlyList<ServerBookmark>> getTargets,
        Action<ServerBookmark, ServerProbeResult> onResult,
        TimeSpan? interval = null,
        Func<TimeSpan, CancellationToken, Task>? delay = null,
        bool delayFirst = true,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(getTargets);
        ArgumentNullException.ThrowIfNull(onResult);

        TimeSpan resolvedInterval = interval ?? DefaultHealthPollInterval;
        if (resolvedInterval <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(interval), "Health poll interval must be positive.");
        }

        Func<TimeSpan, CancellationToken, Task> resolvedDelay = delay ?? Task.Delay;
        try
        {
            bool skipFirstDelay = !delayFirst;
            while (!cancellationToken.IsCancellationRequested)
            {
                if (!skipFirstDelay)
                {
                    await resolvedDelay(resolvedInterval, cancellationToken).ConfigureAwait(false);
                }

                skipFirstDelay = false;
                if (cancellationToken.IsCancellationRequested)
                {
                    break;
                }

                IReadOnlyList<ServerBookmark> targets = getTargets();
                if (targets.Count > 0)
                {
                    await ProbeHealthAsync(targets, onResult, cancellationToken).ConfigureAwait(false);
                }
            }
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            // Expected on deactivation, connect, busy, or window close.
        }
    }

    /// <summary>
    /// Performs a standalone unauthenticated probe for one URL (e.g., Quick Connect preview)
    /// without storing a bookmark entry. Honors client-side HTTP <c>429</c> backoff.
    /// Rethrows <see cref="OperationCanceledException"/> when <paramref name="cancellationToken"/> is cancelled.
    /// </summary>
    public async Task<ServerProbeResult> ProbeOneUrlAsync(
        string baseUrl,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (!TryNormalizeProbeBaseUrl(baseUrl, out string? canonicalUrl))
        {
            return new ServerProbeResult(RttMs: null);
        }

        DateTimeOffset now = _clock();
        lock (_sync)
        {
            if (IsBackedOffLocked(canonicalUrl, now))
            {
                return new ServerProbeResult(RttMs: null);
            }
        }

        return await MeasureAsync(canonicalUrl, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>
    /// Performs a standalone lightweight unauthenticated <c>GET /healthz</c> probe using the bounded health timeout.
    /// Rethrows <see cref="OperationCanceledException"/> when <paramref name="cancellationToken"/> is cancelled.
    /// </summary>
    public async Task<ServerProbeResult> ProbeHealthOneUrlAsync(
        string baseUrl,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (!TryNormalizeProbeBaseUrl(baseUrl, out string? canonicalUrl))
        {
            return new ServerProbeResult(RttMs: null);
        }

        long? rttMs = await MeasureHealthAsync(canonicalUrl, cancellationToken).ConfigureAwait(false);
        return new ServerProbeResult(RttMs: rttMs);
    }

    private async Task ProbeGroupAsync(
        string canonicalUrl,
        List<PendingTarget> targets,
        Action<ServerBookmark, ServerProbeResult> onResult,
        CancellationToken cancellationToken)
    {
        ServerProbeResult result;
        try
        {
            result = await MeasureAsync(canonicalUrl, cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            return;
        }

        foreach (PendingTarget target in targets)
        {
            CompleteTarget(target, result, onResult);
        }
    }

    private async Task ProbeHealthGroupAsync(
        string canonicalUrl,
        List<PendingHealthTarget> targets,
        Action<ServerBookmark, ServerProbeResult> onResult,
        CancellationToken cancellationToken)
    {
        long? rttMs;
        try
        {
            rttMs = await MeasureHealthAsync(canonicalUrl, cancellationToken).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            return;
        }

        bool anyRecovered = false;
        foreach (PendingHealthTarget target in targets)
        {
            CompleteHealthTarget(target, rttMs, onResult, out bool targetRecovered);
            if (targetRecovered)
            {
                anyRecovered = true;
            }
        }

        if (rttMs is null)
        {
            return;
        }

        bool shouldTriggerRecovery = false;
        DateTimeOffset now = _clock();
        lock (_sync)
        {
            if (anyRecovered || _pendingRecoveryUrls.Contains(canonicalUrl))
            {
                if (IsBackedOffLocked(canonicalUrl, now))
                {
                    _pendingRecoveryUrls.Add(canonicalUrl);
                }
                else if (!_lastRecoveryStatusAttemptByUrl.TryGetValue(canonicalUrl, out DateTimeOffset lastAttempt)
                    || (now - lastAttempt) >= _recoveryCooldown)
                {
                    _lastRecoveryStatusAttemptByUrl[canonicalUrl] = now;
                    _pendingRecoveryUrls.Remove(canonicalUrl);
                    shouldTriggerRecovery = true;
                }
                else
                {
                    _pendingRecoveryUrls.Add(canonicalUrl);
                }
            }
        }

        if (shouldTriggerRecovery)
        {
            await RunRecoveryStatusRefreshAsync(canonicalUrl, rttMs.Value, targets, onResult, cancellationToken)
                .ConfigureAwait(false);
        }
    }

    private void CompleteTarget(
        PendingTarget target,
        ServerProbeResult result,
        Action<ServerBookmark, ServerProbeResult> onResult)
    {
        lock (_sync)
        {
            if (!_entries.TryGetValue(target.Bookmark.Id, out Entry? entry)
                || entry.StatusGeneration != target.StatusGeneration)
            {
                return;
            }

            _entries[target.Bookmark.Id] = entry with { Result = result };
        }

        onResult(target.Bookmark, result);
    }

    private void CompleteHealthTarget(
        PendingHealthTarget target,
        long? rttMs,
        Action<ServerBookmark, ServerProbeResult> onResult,
        out bool recoveredFromFailure)
    {
        ServerProbeResult merged;
        recoveredFromFailure = false;
        lock (_sync)
        {
            if (!_entries.TryGetValue(target.Bookmark.Id, out Entry? entry)
                || entry.HealthGeneration != target.HealthGeneration)
            {
                return;
            }

            if (rttMs is null)
            {
                merged = new ServerProbeResult(RttMs: null);
            }
            else
            {
                ServerProbeResult? previous = entry.Result;
                recoveredFromFailure = target.HadFailure || previous?.Failed == true;
                merged = previous is { Failed: false }
                    ? new ServerProbeResult(rttMs, previous.ActiveUsers, previous.MaxUsers)
                    : new ServerProbeResult(rttMs, ActiveUsers: null, MaxUsers: null);
            }

            _entries[target.Bookmark.Id] = entry with { Result = merged };
        }

        onResult(target.Bookmark, merged);
    }

    private async Task RunRecoveryStatusRefreshAsync(
        string canonicalUrl,
        long healthRttMs,
        List<PendingHealthTarget> targets,
        Action<ServerBookmark, ServerProbeResult> onResult,
        CancellationToken cancellationToken)
    {
        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeoutCts.CancelAfter(_timeout);
        PublicStatusResponse? status;
        try
        {
            status = await _statusProbe(canonicalUrl, timeoutCts.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (MumboApiException ex) when (ex.StatusCode == HttpStatusCode.TooManyRequests)
        {
            TimeSpan backoff = ClampRetryAfter(ex.RetryAfter);
            DateTimeOffset until = _clock() + backoff;
            lock (_sync)
            {
                _backoffUntilByUrl[canonicalUrl] = until;
                _pendingRecoveryUrls.Add(canonicalUrl);
            }

            return;
        }
        catch (Exception)
        {
            // Keep the healthy /healthz RTT on recovery status failures (e.g. transient error or 404).
            return;
        }

        lock (_sync)
        {
            _backoffUntilByUrl.Remove(canonicalUrl);
            _pendingRecoveryUrls.Remove(canonicalUrl);
        }

        foreach (PendingHealthTarget target in targets)
        {
            ServerProbeResult updated;
            lock (_sync)
            {
                if (!_entries.TryGetValue(target.Bookmark.Id, out Entry? entry)
                    || entry.StatusGeneration != target.StatusGeneration
                    || !entry.Matches(canonicalUrl)
                    || entry.Result is not { Failed: false } current)
                {
                    continue;
                }

                updated = new ServerProbeResult(
                    RttMs: current.RttMs ?? healthRttMs,
                    ActiveUsers: status?.ActiveUsers,
                    MaxUsers: status?.MaxUsers);
                _entries[target.Bookmark.Id] = entry with { Result = updated };
            }

            onResult(target.Bookmark, updated);
        }
    }

    private async Task<ServerProbeResult> MeasureAsync(string canonicalUrl, CancellationToken cancellationToken)
    {
        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeoutCts.CancelAfter(_timeout);
        long start = Stopwatch.GetTimestamp();
        try
        {
            PublicStatusResponse? status = await _statusProbe(canonicalUrl, timeoutCts.Token).ConfigureAwait(false);
            lock (_sync)
            {
                _backoffUntilByUrl.Remove(canonicalUrl);
                _pendingRecoveryUrls.Remove(canonicalUrl);
            }

            return new ServerProbeResult(
                RttMs: (long)Stopwatch.GetElapsedTime(start).TotalMilliseconds,
                ActiveUsers: status?.ActiveUsers,
                MaxUsers: status?.MaxUsers);
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (MumboApiException ex) when (ex.StatusCode == HttpStatusCode.TooManyRequests)
        {
            TimeSpan backoff = ClampRetryAfter(ex.RetryAfter);
            DateTimeOffset until = _clock() + backoff;
            lock (_sync)
            {
                _backoffUntilByUrl[canonicalUrl] = until;
            }

            return new ServerProbeResult(RttMs: null);
        }
        catch (Exception)
        {
            // Any failure (bad address, refused, TLS, timeout, unexpected body) means "offline" on the card.
            return new ServerProbeResult(RttMs: null);
        }
    }

    private async Task<long?> MeasureHealthAsync(string canonicalUrl, CancellationToken cancellationToken)
    {
        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeoutCts.CancelAfter(_healthTimeout);
        long start = Stopwatch.GetTimestamp();
        try
        {
            await _healthProbe(canonicalUrl, timeoutCts.Token).ConfigureAwait(false);
            return (long)Stopwatch.GetElapsedTime(start).TotalMilliseconds;
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (MumboApiException ex) when (ex.StatusCode == HttpStatusCode.TooManyRequests)
        {
            TimeSpan backoff = ClampRetryAfter(ex.RetryAfter);
            DateTimeOffset until = _clock() + backoff;
            lock (_sync)
            {
                _backoffUntilByUrl[canonicalUrl] = until;
            }

            return null;
        }
        catch (Exception)
        {
            return null;
        }
    }

    private bool IsBackedOffLocked(string canonicalUrl, DateTimeOffset now)
    {
        if (!_backoffUntilByUrl.TryGetValue(canonicalUrl, out DateTimeOffset until))
        {
            return false;
        }

        if (now < until)
        {
            return true;
        }

        _backoffUntilByUrl.Remove(canonicalUrl);
        return false;
    }

    private static TimeSpan ClampRetryAfter(TimeSpan? retryAfter)
    {
        if (retryAfter is null)
        {
            return DefaultRateLimitBackoff;
        }

        if (retryAfter.Value < MinRateLimitBackoff)
        {
            return MinRateLimitBackoff;
        }

        return retryAfter.Value > MaxRateLimitBackoff ? MaxRateLimitBackoff : retryAfter.Value;
    }

    private static string BuildMatchKey(string rawUrl) =>
        TryNormalizeProbeBaseUrl(rawUrl, out string? canonicalUrl) ? canonicalUrl : rawUrl.Trim();

    private static async Task<PublicStatusResponse?> DefaultStatusProbe(string baseUrl, CancellationToken token) =>
        await new MumboApiClient(baseUrl, SharedHttpClient).GetPublicStatusAsync(token).ConfigureAwait(false);

    private static async Task DefaultHealthProbe(string baseUrl, CancellationToken token) =>
        await new MumboApiClient(baseUrl, SharedHttpClient).ProbeHealthAsync(token).ConfigureAwait(false);

    private static Func<string, CancellationToken, Task<PublicStatusResponse?>> AdaptHealthCheck(
        Func<string, CancellationToken, Task> healthCheck)
    {
        ArgumentNullException.ThrowIfNull(healthCheck);
        return async (baseUrl, token) =>
        {
            await healthCheck(baseUrl, token).ConfigureAwait(false);
            return null;
        };
    }

    private sealed record PendingTarget(ServerBookmark Bookmark, ulong StatusGeneration);

    private sealed record PendingHealthTarget(
        ServerBookmark Bookmark,
        ulong StatusGeneration,
        ulong HealthGeneration,
        bool HadFailure);

    private sealed record Entry(
        string MatchKey,
        ulong StatusGeneration,
        ulong HealthGeneration,
        ServerProbeResult? Result)
    {
        public bool Matches(string matchKey) =>
            string.Equals(MatchKey, matchKey, StringComparison.Ordinal);
    }
}
