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
/// for the Welcome Hub. Probes never sign in, send an identity/cookies, or touch audio.
/// A newer probe of a bookmark always supersedes an older one, and identical canonical URLs in a cycle share one request.
/// </summary>
public sealed class ServerLatencyBoard
{
    private static readonly TimeSpan DefaultTimeout = TimeSpan.FromSeconds(5);
    private static readonly TimeSpan DefaultRateLimitBackoff = TimeSpan.FromSeconds(60);
    private static readonly TimeSpan MinRateLimitBackoff = TimeSpan.FromSeconds(1);
    private static readonly TimeSpan MaxRateLimitBackoff = TimeSpan.FromMinutes(5);
    private static readonly HttpClient SharedHttpClient = new() { Timeout = Timeout.InfiniteTimeSpan };

    private readonly object _sync = new();
    private readonly Dictionary<string, Entry> _entries = new(StringComparer.Ordinal);
    private readonly Dictionary<string, DateTimeOffset> _backoffUntilByUrl = new(StringComparer.Ordinal);
    private readonly Func<string, CancellationToken, Task<PublicStatusResponse?>> _statusProbe;
    private readonly TimeSpan _timeout;
    private readonly Func<DateTimeOffset> _clock;
    private ulong _generation;

    public ServerLatencyBoard()
        : this(DefaultStatusProbe, DefaultTimeout, clock: null)
    {
    }

    public ServerLatencyBoard(
        Func<string, CancellationToken, Task<PublicStatusResponse?>> statusProbe,
        TimeSpan? timeout = null,
        Func<DateTimeOffset>? clock = null)
    {
        ArgumentNullException.ThrowIfNull(statusProbe);
        _statusProbe = statusProbe;
        _timeout = timeout ?? DefaultTimeout;
        _clock = clock ?? (() => DateTimeOffset.UtcNow);
    }

    public ServerLatencyBoard(Func<string, CancellationToken, Task> healthCheck, TimeSpan? timeout = null)
        : this(AdaptHealthCheck(healthCheck), timeout, clock: null)
    {
    }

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
            ulong generation;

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

                generation = ++_generation;
                _entries[bookmark.Id] = new Entry(matchKey, generation, sameAddress ? previous!.Result : null);
            }

            var target = new PendingTarget(bookmark, generation);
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

    private void CompleteTarget(
        PendingTarget target,
        ServerProbeResult result,
        Action<ServerBookmark, ServerProbeResult> onResult)
    {
        lock (_sync)
        {
            if (!_entries.TryGetValue(target.Bookmark.Id, out Entry? entry)
                || entry.Generation != target.Generation)
            {
                return;
            }

            _entries[target.Bookmark.Id] = entry with { Result = result };
        }

        onResult(target.Bookmark, result);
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

    private sealed record PendingTarget(ServerBookmark Bookmark, ulong Generation);

    private sealed record Entry(string MatchKey, ulong Generation, ServerProbeResult? Result)
    {
        public bool Matches(string matchKey) =>
            string.Equals(MatchKey, matchKey, StringComparison.Ordinal);
    }
}
