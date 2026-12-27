using System.Diagnostics;
using Mumbo.Core.Models;

namespace Mumbo.Core.Services;

/// <summary>Outcome of one server health probe. <see cref="RttMs"/> is null when the server did not answer.</summary>
public sealed record ServerProbeResult(long? RttMs)
{
    public bool Failed => RttMs is null;
}

/// <summary>
/// Measures the <c>/healthz</c> round trip of saved servers for the Welcome hub. Probes never sign in,
/// send an identity or touch audio. A newer probe of a bookmark always supersedes an older one.
/// </summary>
public sealed class ServerLatencyBoard
{
    private static readonly TimeSpan DefaultTimeout = TimeSpan.FromSeconds(5);
    private static readonly HttpClient SharedHttpClient = new() { Timeout = Timeout.InfiniteTimeSpan };

    private readonly object _sync = new();
    private readonly Dictionary<string, Entry> _entries = new(StringComparer.Ordinal);
    private readonly Func<string, CancellationToken, Task> _healthCheck;
    private readonly TimeSpan _timeout;
    private ulong _generation;

    public ServerLatencyBoard(Func<string, CancellationToken, Task>? healthCheck = null, TimeSpan? timeout = null)
    {
        _healthCheck = healthCheck
            ?? ((baseUrl, token) => new MumboApiClient(baseUrl, SharedHttpClient).GetHealthAsync(token));
        _timeout = timeout ?? DefaultTimeout;
    }

    /// <summary>Latest finished result for the bookmark's current address, or null when there is none yet.</summary>
    public ServerProbeResult? GetResult(ServerBookmark bookmark)
    {
        ArgumentNullException.ThrowIfNull(bookmark);
        lock (_sync)
        {
            return _entries.TryGetValue(bookmark.Id, out Entry? entry) && entry.Matches(bookmark)
                ? entry.Result
                : null;
        }
    }

    /// <summary>
    /// Probes the bookmarks concurrently and calls <paramref name="onResult"/> as each one finishes.
    /// Without <paramref name="refresh"/>, servers that were already probed or are being probed are skipped.
    /// </summary>
    public Task ProbeAsync(
        IEnumerable<ServerBookmark> bookmarks,
        bool refresh,
        Action<ServerBookmark, ServerProbeResult> onResult)
    {
        ArgumentNullException.ThrowIfNull(bookmarks);
        ArgumentNullException.ThrowIfNull(onResult);

        var probes = new List<Task>();
        foreach (ServerBookmark bookmark in bookmarks)
        {
            ulong generation;
            lock (_sync)
            {
                _entries.TryGetValue(bookmark.Id, out Entry? previous);
                bool sameAddress = previous?.Matches(bookmark) == true;
                if (sameAddress && !refresh)
                {
                    continue;
                }

                generation = ++_generation;
                _entries[bookmark.Id] = new Entry(bookmark.BaseUrl, generation, sameAddress ? previous!.Result : null);
            }

            probes.Add(ProbeOneAsync(bookmark, generation, onResult));
        }

        return Task.WhenAll(probes);
    }

    private async Task ProbeOneAsync(
        ServerBookmark bookmark,
        ulong generation,
        Action<ServerBookmark, ServerProbeResult> onResult)
    {
        ServerProbeResult result = await MeasureAsync(bookmark.BaseUrl).ConfigureAwait(false);
        lock (_sync)
        {
            if (!_entries.TryGetValue(bookmark.Id, out Entry? entry) || entry.Generation != generation)
            {
                return;
            }

            _entries[bookmark.Id] = entry with { Result = result };
        }

        onResult(bookmark, result);
    }

    private async Task<ServerProbeResult> MeasureAsync(string baseUrl)
    {
        using var timeout = new CancellationTokenSource(_timeout);
        long start = Stopwatch.GetTimestamp();
        try
        {
            await _healthCheck(baseUrl, timeout.Token).ConfigureAwait(false);
            return new ServerProbeResult((long)Stopwatch.GetElapsedTime(start).TotalMilliseconds);
        }
        catch (Exception)
        {
            // Any failure (bad address, refused, TLS, timeout, unexpected body) means "offline" on the card.
            return new ServerProbeResult(RttMs: null);
        }
    }

    private sealed record Entry(string BaseUrl, ulong Generation, ServerProbeResult? Result)
    {
        public bool Matches(ServerBookmark bookmark) =>
            string.Equals(BaseUrl, bookmark.BaseUrl, StringComparison.Ordinal);
    }
}
