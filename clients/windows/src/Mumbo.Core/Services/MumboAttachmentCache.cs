using Mumbo.Core.Models;

namespace Mumbo.Core.Services;

/// <summary>
/// Cached image attachment blob and HTTP validation metadata.
/// Never stores bearer tokens or authentication headers.
/// </summary>
public sealed record CachedAttachmentEntry(
    byte[] Data,
    string MimeType,
    string? ETag);

/// <summary>
/// Thread-safe bounded in-memory LRU cache keyed strictly by
/// <c>(serverUrl, identity, attachmentId, variant)</c>.
/// Never includes bearer tokens in keys or writes tokens/bytes to disk.
/// </summary>
public sealed class MumboAttachmentCache
{
    public const long DefaultMaxTotalBytes = 32L * 1024L * 1024L;
    public const int DefaultMaxEntries = 256;

    private readonly record struct CacheKey(
        string ServerKey,
        string Identity,
        string AttachmentId,
        AttachmentVariant Variant);

    private sealed class CacheNode
    {
        public required CacheKey Key { get; init; }
        public required byte[] Data { get; init; }
        public required string MimeType { get; init; }
        public required string? ETag { get; init; }
        public required LinkedListNode<CacheKey> LruNode { get; init; }
    }

    private readonly object _sync = new();
    private readonly Dictionary<CacheKey, CacheNode> _entries = new();
    private readonly Dictionary<CacheKey, (int Width, int Height)> _dimensions = new();
    private readonly Dictionary<CacheKey, Task<byte[]?>> _inflightPrefetches = new();
    private readonly LinkedList<CacheKey> _lruOrder = new();
    private CancellationTokenSource _scopeCts = new();
    private long _totalBytes;

    public MumboAttachmentCache(
        long maxTotalBytes = DefaultMaxTotalBytes,
        int maxEntries = DefaultMaxEntries)
    {
        if (maxTotalBytes <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxTotalBytes), "Maximum cache bytes must be positive.");
        }

        if (maxEntries <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxEntries), "Maximum cache entry count must be positive.");
        }

        MaxTotalBytes = maxTotalBytes;
        MaxEntries = maxEntries;
    }

    public long MaxTotalBytes { get; }

    public int MaxEntries { get; }

    public int Count
    {
        get
        {
            lock (_sync)
            {
                return _entries.Count;
            }
        }
    }

    public long TotalBytes
    {
        get
        {
            lock (_sync)
            {
                return _totalBytes;
            }
        }
    }

    public bool TryGet(
        string attachmentId,
        AttachmentVariant variant,
        [System.Diagnostics.CodeAnalysis.NotNullWhen(true)] out CachedAttachmentEntry? entry,
        string serverUrl = "",
        string identity = "")
    {
        entry = null;
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            return false;
        }

        var key = BuildKey(serverUrl, identity, attachmentId, variant);
        lock (_sync)
        {
            if (!_entries.TryGetValue(key, out CacheNode? node))
            {
                return false;
            }

            _lruOrder.Remove(node.LruNode);
            _lruOrder.AddLast(node.LruNode);

            var copy = new byte[node.Data.Length];
            Buffer.BlockCopy(node.Data, 0, copy, 0, node.Data.Length);
            entry = new CachedAttachmentEntry(copy, node.MimeType, node.ETag);
            return true;
        }
    }

    public void Set(
        string attachmentId,
        AttachmentVariant variant,
        byte[] data,
        string mimeType,
        string? eTag = null,
        string serverUrl = "",
        string identity = "")
    {
        ArgumentNullException.ThrowIfNull(data);
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId) || data.Length == 0)
        {
            return;
        }

        string normalizedMime = AttachmentUploadLimits.NormalizeMimeType(mimeType);
        if (!AttachmentUploadLimits.IsAllowedMimeType(normalizedMime))
        {
            return;
        }

        if (data.Length > MaxTotalBytes)
        {
            return;
        }

        var copy = new byte[data.Length];
        Buffer.BlockCopy(data, 0, copy, 0, data.Length);
        string? trimmedEtag = string.IsNullOrWhiteSpace(eTag) ? null : eTag.Trim();
        var key = BuildKey(serverUrl, identity, attachmentId, variant);

        lock (_sync)
        {
            if (_entries.Remove(key, out CacheNode? existing))
            {
                _totalBytes -= existing.Data.Length;
                _lruOrder.Remove(existing.LruNode);
            }

            while ((_totalBytes + copy.Length > MaxTotalBytes || _entries.Count >= MaxEntries)
                && _lruOrder.First is { } oldest)
            {
                _lruOrder.RemoveFirst();
                if (_entries.Remove(oldest.Value, out CacheNode? evicted))
                {
                    _totalBytes -= evicted.Data.Length;
                }
            }

            LinkedListNode<CacheKey> lruNode = _lruOrder.AddLast(key);
            _entries[key] = new CacheNode
            {
                Key = key,
                Data = copy,
                MimeType = normalizedMime,
                ETag = trimmedEtag,
                LruNode = lruNode,
            };
            _totalBytes += copy.Length;
        }
    }

    public bool Remove(
        string attachmentId,
        AttachmentVariant variant,
        string serverUrl = "",
        string identity = "")
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            return false;
        }

        var key = BuildKey(serverUrl, identity, attachmentId, variant);
        lock (_sync)
        {
            if (!_entries.Remove(key, out CacheNode? removed))
            {
                return false;
            }

            _totalBytes -= removed.Data.Length;
            _lruOrder.Remove(removed.LruNode);
            return true;
        }
    }

    public void Clear()
    {
        CancellationTokenSource previousCts;
        lock (_sync)
        {
            _entries.Clear();
            _dimensions.Clear();
            _inflightPrefetches.Clear();
            _lruOrder.Clear();
            _totalBytes = 0;
            previousCts = _scopeCts;
            _scopeCts = new CancellationTokenSource();
        }

        try
        {
            previousCts.Cancel();
        }
        catch (ObjectDisposedException)
        {
        }

        previousCts.Dispose();
    }

    /// <summary>Records decoded pixel dimensions for an attachment variant so Quick Look opens with zero resize jump.</summary>
    public void SetDimensions(
        string attachmentId,
        AttachmentVariant variant,
        int width,
        int height,
        string serverUrl = "",
        string identity = "")
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId) || width <= 0 || height <= 0)
        {
            return;
        }

        var key = BuildKey(serverUrl, identity, attachmentId, variant);
        lock (_sync)
        {
            _dimensions[key] = (width, height);
        }
    }

    /// <summary>Retrieves previously recorded pixel dimensions for an attachment variant, if available.</summary>
    public bool TryGetDimensions(
        string attachmentId,
        AttachmentVariant variant,
        out int width,
        out int height,
        string serverUrl = "",
        string identity = "")
    {
        width = 0;
        height = 0;
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            return false;
        }

        var key = BuildKey(serverUrl, identity, attachmentId, variant);
        lock (_sync)
        {
            if (_dimensions.TryGetValue(key, out (int Width, int Height) dims))
            {
                width = dims.Width;
                height = dims.Height;
                return true;
            }
        }

        return false;
    }

    /// <summary>
    /// Deduplicates concurrent prefetch requests for <see cref="AttachmentVariant.Original"/>
    /// and cancels cleanly on <see cref="Clear"/> (disconnect / server or identity switch).
    /// </summary>
    public Task<byte[]?> PrefetchOriginalAsync(
        string attachmentId,
        Func<CancellationToken, Task<byte[]>> loader,
        string serverUrl = "",
        string identity = "",
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(loader);
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            return Task.FromResult<byte[]?>(null);
        }

        if (TryGet(attachmentId, AttachmentVariant.Original, out CachedAttachmentEntry? cached, serverUrl, identity))
        {
            return Task.FromResult<byte[]?>(cached.Data);
        }

        var key = BuildKey(serverUrl, identity, attachmentId, AttachmentVariant.Original);
        lock (_sync)
        {
            if (_inflightPrefetches.TryGetValue(key, out Task<byte[]?>? existing))
            {
                return existing;
            }

            CancellationToken scopeToken = _scopeCts.Token;
            Task<byte[]?> task = RunPrefetchAsync(key, loader, scopeToken, cancellationToken);
            _inflightPrefetches[key] = task;
            return task;
        }
    }

    private async Task<byte[]?> RunPrefetchAsync(
        CacheKey key,
        Func<CancellationToken, Task<byte[]>> loader,
        CancellationToken scopeToken,
        CancellationToken callerToken)
    {
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(scopeToken, callerToken);
        try
        {
            byte[] data = await loader(linked.Token).ConfigureAwait(false);
            if (linked.IsCancellationRequested || data.Length == 0)
            {
                return null;
            }

            return data;
        }
        catch (OperationCanceledException)
        {
            return null;
        }
        catch (Exception)
        {
            return null;
        }
        finally
        {
            lock (_sync)
            {
                _inflightPrefetches.Remove(key);
            }
        }
    }

    private static CacheKey BuildKey(
        string? serverUrl,
        string? identity,
        string attachmentId,
        AttachmentVariant variant) =>
        new(
            ServerKey: NormalizeServerKey(serverUrl),
            Identity: (identity ?? string.Empty).Trim(),
            AttachmentId: attachmentId,
            Variant: variant);

    private static string NormalizeServerKey(string? serverUrl)
    {
        string trimmed = (serverUrl ?? string.Empty).Trim();
        if (trimmed.Length == 0)
        {
            return string.Empty;
        }

        if (Uri.TryCreate(trimmed, UriKind.Absolute, out Uri? uri))
        {
            string normalized = uri.GetComponents(UriComponents.SchemeAndServer | UriComponents.Path, UriFormat.Unescaped);
            return normalized.TrimEnd('/').ToLowerInvariant();
        }

        return trimmed.TrimEnd('/').ToLowerInvariant();
    }
}
